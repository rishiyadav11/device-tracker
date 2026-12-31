<#
  DeviceTracker background agent.

  Each run finds this PC's location, saves it to disk, then uploads everything
  saved so far. It is started every 2 minutes (and on logon, unlock, wake and
  network connect) by a Scheduled Task, so being killed, losing Wi-Fi or going
  to sleep only delays a report:

    1. A location is written to the queue folder BEFORE any upload is tried.
    2. A queued file is deleted only after the server confirms that exact id.
    3. Every location has its own id, so sending one twice stores it once.

  Location sources, in order of preference:
    1. The installed Edge/Chrome, opened on a small page this script serves on
       localhost. The page hands the location back to this script, so it is
       saved locally even when the website can't be reached.
    2. Windows Location service.
    3. IP-based lookup (ip-api.com) - coarse, city-level.

  Files, all in %LOCALAPPDATA%\DeviceTracker:
    config.json           device id, secret, website address
    queue\<device id>\    locations not yet confirmed by the server
    rejected\             files the server refused or that can't be read
    agent.log             what happened on recent runs

  -Setup      visible browser window, so location access can be allowed once
  -FlushOnly  upload what is queued without taking a new location
#>
param(
  [string]$DeviceId,
  [string]$Secret,
  [string]$BaseUrl,
  [switch]$Setup,
  [switch]$FlushOnly
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol =
  [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$dir = Join-Path $env:LOCALAPPDATA "DeviceTracker"
$configPath = Join-Path $dir "config.json"
$port = 47631
$browserPath = $null

if (Test-Path $configPath) {
  $config = Get-Content -Raw -Path $configPath | ConvertFrom-Json
  if (-not $DeviceId) { $DeviceId = $config.deviceId }
  if (-not $Secret)   { $Secret = $config.secret }
  if (-not $BaseUrl)  { $BaseUrl = $config.baseUrl }
  if ($config.port) { $port = [int]$config.port }
  if ($config.browserPath) { $browserPath = $config.browserPath }
}
if (-not $DeviceId -or -not $Secret -or -not $BaseUrl) {
  Write-Error "Not configured. Re-run the install command from the website."
  exit 1
}

$BaseUrl = $BaseUrl.TrimEnd("/")
$queueDir = Join-Path (Join-Path $dir "queue") $DeviceId
$rejectedDir = Join-Path $dir "rejected"
$logPath = Join-Path $dir "agent.log"
$browserOkPath = Join-Path $dir "browser-location-allowed"
New-Item -ItemType Directory -Force -Path $queueDir, $rejectedDir | Out-Null

$utf8 = New-Object System.Text.UTF8Encoding($false)
$invariant = [Globalization.CultureInfo]::InvariantCulture

function Write-Log([string]$Message) {
  Write-Host $Message
  try {
    if ((Test-Path $logPath) -and (Get-Item $logPath).Length -gt 256KB) {
      Move-Item -Force -Path $logPath -Destination "$logPath.old"
    }
    $stamp = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", $invariant)
    [IO.File]::AppendAllText($logPath, "$stamp $Message`r`n", $utf8)
  } catch {}
}

# --- Queue ------------------------------------------------------------------
# Written to a .tmp file, forced to the physical disk, then renamed. A kill or
# power cut at any point leaves either a whole .json file or a .tmp that
# Restore-Queue sorts out on the next run.
function Save-Location($Loc) {
  $id = [Guid]::NewGuid().ToString()
  $now = [DateTimeOffset]::UtcNow
  $at = $Loc.at
  if (-not $at -or $at -gt $now.AddMinutes(1) -or $at.Year -lt 2020) { $at = $now }
  $at = $at.ToUniversalTime()

  $json = [ordered]@{
    id             = $id
    capturedAt     = $at.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", $invariant)
    lat            = [double]$Loc.lat
    lng            = [double]$Loc.lng
    accuracyMeters = [double]$Loc.accuracyMeters
    source         = $Loc.source
  } | ConvertTo-Json -Compress

  $path = Join-Path $queueDir ($at.ToString("yyyyMMddTHHmmssfff", $invariant) + "-$id.json")
  $bytes = $utf8.GetBytes($json)
  $stream = [IO.File]::Open("$path.tmp", [IO.FileMode]::CreateNew)
  try {
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush($true)
  } finally {
    $stream.Dispose()
  }
  [IO.File]::Move("$path.tmp", $path)
  Write-Log "Saved $($Loc.source) location $id (+/- $([math]::Round($Loc.accuracyMeters)) m)"
  return $id
}

function Read-QueueFile([string]$Path) {
  try {
    $raw = [IO.File]::ReadAllText($Path)
    $item = $raw | ConvertFrom-Json
    if ($item.id -and $item.capturedAt -and $null -ne $item.lat -and $null -ne $item.lng) {
      return [pscustomobject]@{ path = $Path; id = [string]$item.id; raw = $raw }
    }
  } catch [System.IO.IOException] {
    throw   # Locked or unreadable right now is not the same as damaged.
  } catch {}
  return $null
}

# Set aside, never deleted, so one bad file can't block the ones behind it.
function Move-ToRejected([string]$Path, [string]$Reason) {
  Write-Log "Set aside $(Split-Path -Leaf $Path): $Reason"
  Move-Item -Force -Path $Path -Destination $rejectedDir
}

function Restore-Queue {
  foreach ($f in @(Get-ChildItem -Path $queueDir -Filter "*.tmp")) {
    if (Read-QueueFile $f.FullName) {
      Move-Item -Force -Path $f.FullName -Destination ($f.FullName -replace '\.tmp$', '')
      Write-Log "Recovered $($f.Name) from an interrupted run"
    } else {
      Move-ToRejected $f.FullName "incomplete write"
    }
  }
}

function Send-Queue {
  $clock = [Diagnostics.Stopwatch]::StartNew()
  while ($clock.Elapsed.TotalSeconds -lt 60) {
    $files = @(Get-ChildItem -Path $queueDir -Filter "*.json" | Sort-Object Name | Select-Object -First 100)
    if ($files.Count -eq 0) { return }

    $batch = @()
    foreach ($f in $files) {
      $item = Read-QueueFile $f.FullName
      if ($item) { $batch += $item } else { Move-ToRejected $f.FullName "unreadable" }
    }
    if ($batch.Count -eq 0) { continue }

    # The files' own text is sent as is: parsing and re-writing it would let
    # PowerShell reformat the timestamps. sentAt lets the server correct for
    # this PC's clock being wrong.
    $sentAt = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ", $invariant)
    $body = '{"sentAt":"' + $sentAt + '","locations":[' + (($batch | ForEach-Object { $_.raw }) -join ",") + "]}"
    try {
      $resp = Invoke-RestMethod -Uri "$BaseUrl/api/devices/$DeviceId/locations" -Method Post `
        -Headers @{ Authorization = "Bearer $Secret" } `
        -ContentType "application/json" -Body $body -TimeoutSec 30
    } catch {
      Write-Log "Upload failed, keeping everything for the next run: $($_.Exception.Message)"
      return
    }

    $accepted = @($resp.accepted)
    $rejected = @{}
    foreach ($r in @($resp.rejected)) { if ($r.id) { $rejected[[string]$r.id] = [string]$r.error } }

    $handled = 0
    foreach ($item in $batch) {
      if ($accepted -contains $item.id) {
        Remove-Item -Force -Path $item.path
        $handled++
      } elseif ($rejected.ContainsKey($item.id)) {
        Move-ToRejected $item.path "server refused it: $($rejected[$item.id])"
        $handled++
      }
    }
    Write-Log "Uploaded $handled of $($batch.Count) queued location(s)"
    if ($handled -eq 0) { return }
  }
}

# --- Source 1: browser, via a page served from this script -------------------
function Get-BrowserExe {
  if ($browserPath) { return $browserPath }
  $regKeys = @(
    "HKLM:\SOFTWARE\Clients\StartMenuInternet\Microsoft Edge\shell\open\command",
    "HKLM:\SOFTWARE\Clients\StartMenuInternet\Google Chrome\shell\open\command",
    "HKLM:\SOFTWARE\WOW6432Node\Clients\StartMenuInternet\Google Chrome\shell\open\command"
  )
  foreach ($key in $regKeys) {
    try {
      $val = (Get-ItemProperty -Path $key -ErrorAction Stop).'(default)'
      if ($val) {
        $exePath = $val.Trim('"')
        if (Test-Path $exePath) { return $exePath }
      }
    } catch {}
  }

  $candidates = @(
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe"
  )
  foreach ($c in $candidates) {
    if ($c -and (Test-Path $c)) { return $c }
  }
  return $null
}

# The 12s search starts only once location access is granted, so a slow click
# on "Allow" doesn't use it up. The most accurate reading wins.
$relayPage = @'
<!doctype html><meta charset="utf-8"><title>DeviceTracker</title>
<body style="font:14px sans-serif;padding:16px"><p id="s">Getting this PC's location...</p>
<script>
const token = "__TOKEN__";
let best = null, done = false, timer = null, watch = null;
const say = (t) => { document.getElementById("s").textContent = t; };
async function send(path, body) {
  for (let i = 0; i < 3; i++) {
    try {
      const r = await fetch(path + "?t=" + token, { method: "POST", body: JSON.stringify(body) });
      if (r.ok) return true;
    } catch (e) {}
    await new Promise((r) => setTimeout(r, 300));
  }
  return false;
}
async function finish(reason) {
  if (done) return;
  done = true;
  clearTimeout(timer);
  if (watch !== null) navigator.geolocation.clearWatch(watch);
  const ok = best
    ? await send("/fix", { lat: best.coords.latitude, lng: best.coords.longitude,
        accuracyMeters: best.coords.accuracy, timestamp: Math.round(best.timestamp) })
    : (await send("/fail", { reason }), false);
  say(ok ? "Location saved. You can close this window." : "Could not get a location.");
  setTimeout(() => window.close(), 400);
}
const startTimer = () => { timer = timer || setTimeout(() => finish("timeout"), 12000); };
(async () => {
  setTimeout(() => window.close(), __CLOSE_MS__);
  let state = "granted";
  try {
    const p = await navigator.permissions.query({ name: "geolocation" });
    state = p.state;
    p.onchange = () => { if (p.state === "granted") startTimer(); };
  } catch (e) {}
  if (state === "prompt") say("Click Allow so this PC can report its location.");
  else startTimer();
  watch = navigator.geolocation.watchPosition(
    (pos) => {
      startTimer();
      if (!best || pos.coords.accuracy < best.coords.accuracy) best = pos;
      if (best.coords.accuracy <= 25) finish();
    },
    (err) => { if (!best) finish(err.code === 1 ? "denied" : "unavailable"); },
    { enableHighAccuracy: true, maximumAge: 0 });
})();
</script>
'@

function Send-Response($Context, [int]$Status, [string]$Type, [string]$Text) {
  $bytes = $utf8.GetBytes($Text)
  $Context.Response.StatusCode = $Status
  $Context.Response.ContentType = $Type
  $Context.Response.ContentLength64 = $bytes.Length
  $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
  $Context.Response.Close()
}

# Returns $true once a location is safely in the queue.
function Save-BrowserLocation {
  # Without access already granted, a background run would open a window
  # nobody asked for (or an off-screen prompt nobody can click).
  if (-not $Setup -and -not (Test-Path $browserOkPath)) { return $false }
  $browser = Get-BrowserExe
  if (-not $browser) { return $false }

  $waitSeconds = 25
  if ($Setup) { $waitSeconds = 90 }
  $token = [Guid]::NewGuid().ToString("N")
  $proc = $null
  $listener = New-Object System.Net.HttpListener
  try {
    # The port is fixed because the browser remembers "Allow" per address.
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()

    $browserArgs = @(
      "--app=http://localhost:$port/?t=$token",
      "--user-data-dir=`"$(Join-Path $dir 'BrowserProfile')`"",
      "--no-first-run", "--no-default-browser-check"
    )
    if ($Setup) {
      Write-Host "A small browser window will open. Click 'Allow' when it asks for your location." -ForegroundColor Cyan
      $browserArgs += "--window-size=420,320"
    } else {
      $browserArgs += @("--window-size=200,150", "--window-position=-3000,-3000")
    }
    $proc = Start-Process -FilePath $browser -ArgumentList $browserArgs -PassThru

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $pending = $listener.GetContextAsync()
    while ($clock.Elapsed.TotalSeconds -lt $waitSeconds) {
      if (-not $pending.Wait(500)) { continue }
      $ctx = $pending.Result
      $pending = $listener.GetContextAsync()
      try {
        # The token keeps other programs and web pages from posting here.
        if ($ctx.Request.QueryString["t"] -ne $token) {
          Send-Response $ctx 403 "text/plain" "forbidden"
          continue
        }
        $route = "$($ctx.Request.HttpMethod) $($ctx.Request.Url.AbsolutePath)"
        if ($route -eq "GET /") {
          $html = $relayPage.Replace("__TOKEN__", $token).Replace("__CLOSE_MS__", [string](($waitSeconds + 5) * 1000))
          Send-Response $ctx 200 "text/html; charset=utf-8" $html
          continue
        }
        if ($route -ne "POST /fix" -and $route -ne "POST /fail") {
          Send-Response $ctx 404 "text/plain" "not found"
          continue
        }
        $reader = New-Object System.IO.StreamReader($ctx.Request.InputStream, $utf8)
        $data = $reader.ReadToEnd() | ConvertFrom-Json
      } catch {
        Write-Log "Browser request failed: $($_.Exception.Message)"
        continue
      }

      if ($route -eq "POST /fail") {
        Write-Log "Browser found no location: $($data.reason)"
        if ($data.reason -eq "denied") { Remove-Item -Force -Path $browserOkPath -ErrorAction SilentlyContinue }
        try { Send-Response $ctx 200 "text/plain" "ok" } catch {}
        return $false
      }

      # Saved first, acknowledged second.
      $id = Save-Location ([pscustomobject]@{
        lat = $data.lat; lng = $data.lng; accuracyMeters = $data.accuracyMeters; source = "gps"
        at = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$data.timestamp)
      })
      if (-not (Test-Path $browserOkPath)) { New-Item -ItemType File -Path $browserOkPath | Out-Null }
      try {
        Send-Response $ctx 200 "application/json" "{`"id`":`"$id`"}"
        Start-Sleep -Milliseconds 700   # let the window close itself
      } catch {}
      return $true
    }
    Write-Log "Browser did not answer within $waitSeconds s"
    return $false
  } catch {
    Write-Log "Browser location unavailable: $($_.Exception.Message)"
    return $false
  } finally {
    try { $listener.Close() } catch {}
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
  }
}

# --- Source 2: Windows Location service --------------------------------------
# The wait is limited: an endless one would hold the lock, and no later run
# could start until something killed this one.
function Await($WinRtTask, $ResultType, [int]$Seconds) {
  $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() |
    Where-Object {
      $_.Name -eq 'AsTask' -and
      $_.GetParameters().Count -eq 1 -and
      $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    })[0]
  $netTask = $asTask.MakeGenericMethod($ResultType).Invoke($null, @($WinRtTask))
  if (-not $netTask.Wait($Seconds * 1000)) { throw "no answer within $Seconds s" }
  $netTask.Result
}

function Get-WindowsLocation {
  try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    [void][Windows.Devices.Geolocation.Geolocator, Windows.Devices.Geolocation, ContentType = WindowsRuntime]
    [void][Windows.Devices.Geolocation.GeolocationAccessStatus, Windows.Devices.Geolocation, ContentType = WindowsRuntime]

    $access = Await ([Windows.Devices.Geolocation.Geolocator]::RequestAccessAsync()) ([Windows.Devices.Geolocation.GeolocationAccessStatus]) 20
    if ($access -ne [Windows.Devices.Geolocation.GeolocationAccessStatus]::Allowed) {
      Write-Log "Windows Location is not allowed ($access). Turn it on in Settings > Privacy & security > Location."
      return $null
    }

    $locator = New-Object Windows.Devices.Geolocation.Geolocator
    $locator.DesiredAccuracy = [Windows.Devices.Geolocation.PositionAccuracy]::High
    $request = $locator.GetGeopositionAsync([TimeSpan]::FromMinutes(1), [TimeSpan]::FromSeconds(20))
    $c = (Await $request ([Windows.Devices.Geolocation.Geoposition]) 25).Coordinate
    return [pscustomobject]@{
      lat = $c.Point.Position.Latitude; lng = $c.Point.Position.Longitude
      accuracyMeters = $c.Accuracy; source = "gps"; at = $c.Timestamp
    }
  } catch {
    Write-Log "Windows Location unavailable: $($_.Exception.Message)"
    return $null
  }
}

# --- Source 3: IP lookup ------------------------------------------------------
function Get-IpLocation {
  try {
    $r = Invoke-RestMethod -Uri "http://ip-api.com/json/?fields=status,lat,lon" -TimeoutSec 15
    if ($r.status -ne "success") { return $null }
    return [pscustomobject]@{
      lat = $r.lat; lng = $r.lon; accuracyMeters = 5000; source = "ip"; at = [DateTimeOffset]::UtcNow
    }
  } catch {
    return $null
  }
}

# --- Run ----------------------------------------------------------------------
# One run at a time. The operating system releases this lock when the process
# ends for any reason, so a killed run can't leave it behind.
$lock = $null
$lockClock = [Diagnostics.Stopwatch]::StartNew()
while (-not $lock) {
  try {
    $lock = [IO.File]::Open((Join-Path $dir "agent.lock"), [IO.FileMode]::OpenOrCreate,
      [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
  } catch {
    if (-not ($Setup -or $FlushOnly) -or $lockClock.Elapsed.TotalSeconds -gt 90) {
      Write-Host "Another run is in progress."
      exit 0
    }
    Start-Sleep -Milliseconds 500
  }
}

try {
  Restore-Queue
  # Older locations go first: the PC may only be awake for a moment.
  Send-Queue
  if (-not $FlushOnly) {
    if (-not (Save-BrowserLocation)) {
      $loc = Get-WindowsLocation
      if (-not $loc) { $loc = Get-IpLocation }
      if ($loc) { Save-Location $loc | Out-Null }
      else { Write-Log "No location source worked this time." }
    }
    Send-Queue
  }
  $left = @(Get-ChildItem -Path $queueDir -Filter "*.json").Count
  if ($left -gt 0) { Write-Log "$left location(s) saved on this PC, waiting to upload." }
} catch {
  Write-Log "Run failed: $($_.Exception.Message)"
  exit 1
} finally {
  $lock.Dispose()
}
exit 0
