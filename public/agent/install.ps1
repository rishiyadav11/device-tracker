<#
  DeviceTracker agent installer.

  Downloads the agent and registers a Scheduled Task for the current user that
  runs it every 2 minutes, and right after logon, unlock, waking from sleep
  and connecting to a network.

  Credentials are read from environment variables so the whole thing can be
  run with a single `irm ... | iex` command:

    $env:DT_DEVICE='<device-id>'; $env:DT_SECRET='<secret>'; $env:DT_URL='<https url>'; irm <url>/agent/install.ps1 | iex

  Safe to run again: locations still waiting to upload are kept.
#>

$DeviceId = $env:DT_DEVICE
$Secret   = $env:DT_SECRET
$BaseUrl  = $env:DT_URL

if (-not $DeviceId -or -not $Secret -or -not $BaseUrl) {
  Write-Error "Set DT_DEVICE, DT_SECRET and DT_URL before running this installer."
  return
}

$BaseUrl = $BaseUrl.TrimEnd("/")
$taskName = "DeviceTracker Agent"
$dir = Join-Path $env:LOCALAPPDATA "DeviceTracker"
$agentPath = Join-Path $dir "agent.ps1"
$configPath = Join-Path $dir "config.json"
$psExe = (Get-Command powershell.exe).Source

New-Item -ItemType Directory -Force -Path $dir | Out-Null

$old = $null
if (Test-Path $configPath) {
  try { $old = Get-Content -Raw -Path $configPath | ConvertFrom-Json } catch {}
}
# Being set up as a different device: send what the old one still has queued
# while its credentials are still here.
if ($old -and $old.deviceId -and $old.deviceId -ne $DeviceId -and (Test-Path $agentPath)) {
  Write-Host "Uploading locations saved for the previous device..."
  & $psExe -NoProfile -ExecutionPolicy Bypass -File $agentPath -FlushOnly
}

# Downloaded beside the current agent and swapped in only when complete, so a
# dropped connection can't leave a broken one behind.
Write-Host "Downloading agent..."
try {
  Invoke-WebRequest -Uri "$BaseUrl/agent/devicetracker-agent.ps1" -OutFile "$agentPath.new" -UseBasicParsing
  $parseErrors = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile("$agentPath.new", [ref]$null, [ref]$parseErrors)
  if ($parseErrors.Count -gt 0) { throw "the downloaded file is not a valid script" }
  Move-Item -Force -Path "$agentPath.new" -Destination $agentPath
} catch {
  Write-Error "Could not download the agent: $($_.Exception.Message)"
  return
}

$config = [ordered]@{ deviceId = $DeviceId; secret = $Secret; baseUrl = $BaseUrl }
if ($old.port) { $config.port = $old.port }
if ($old.browserPath) { $config.browserPath = $old.browserPath }
$config | ConvertTo-Json | Set-Content -Path "$configPath.new" -Encoding UTF8
Move-Item -Force -Path "$configPath.new" -Destination $configPath

# Stop an older startup-folder loop so two copies don't run side by side.
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -like "*loop-agent.ps1*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# Before the task exists, so the window asking for location access is this one.
Write-Host "Sending a first location now..."
& $psExe -NoProfile -ExecutionPolicy Bypass -File $agentPath -Setup

# --- Background Scheduled Task ----------------------------------------------
# ExecutionTimeLimit matters: only one copy may run at a time, so without it a
# single stuck run would block tracking for 3 days (the Windows default).
function ConvertTo-XmlText([string]$Text) { [Security.SecurityElement]::Escape($Text) }
$user = ConvertTo-XmlText ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
$wakeQuery = ConvertTo-XmlText "<QueryList><Query Id='0' Path='System'><Select Path='System'>*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]</Select></Query></QueryList>"
$netLog = "Microsoft-Windows-NetworkProfile/Operational"
$netQuery = ConvertTo-XmlText "<QueryList><Query Id='0' Path='$netLog'><Select Path='$netLog'>*[System[EventID=10000]]</Select></Query></QueryList>"
$taskArgs = ConvertTo-XmlText "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$agentPath`""
$startAt = (Get-Date).ToString("yyyy-MM-ddTHH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)

function Get-TaskXml([string]$EventTriggers) {
  @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Reports this PC's location to DeviceTracker in the background.</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <Repetition><Interval>PT2M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
      <StartBoundary>$startAt</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
    <LogonTrigger><Enabled>true</Enabled><UserId>$user</UserId></LogonTrigger>
    <SessionStateChangeTrigger><Enabled>true</Enabled><StateChange>SessionUnlock</StateChange><UserId>$user</UserId></SessionStateChangeTrigger>
    $EventTriggers
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$user</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT5M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>$(ConvertTo-XmlText $psExe)</Command><Arguments>$taskArgs</Arguments></Exec>
  </Actions>
</Task>
"@
}
$fullXml = Get-TaskXml ("<EventTrigger><Enabled>true</Enabled><Subscription>$wakeQuery</Subscription></EventTrigger>" +
  "<EventTrigger><Enabled>true</Enabled><Subscription>$netQuery</Subscription></EventTrigger>")

# Some PCs refuse event triggers or the cmdlet, so try simpler ways in turn.
$taskInstalled = $false
foreach ($xml in @($fullXml, (Get-TaskXml ""))) {
  if ($taskInstalled) { break }
  try {
    Register-ScheduledTask -TaskName $taskName -Xml $xml -Force -ErrorAction Stop | Out-Null
    $taskInstalled = $true
  } catch {
    Write-Host "Task registration was refused: $($_.Exception.Message)" -ForegroundColor Yellow
  }
}

$xmlPath = Join-Path $dir "task.xml"
if (-not $taskInstalled) {
  $fullXml | Set-Content -Path $xmlPath -Encoding Unicode
  try {
    schtasks.exe /Create /TN $taskName /XML $xmlPath /F 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $taskInstalled = $true }
  } catch {}
}
if (-not $taskInstalled) {
  Write-Host "Requesting administrator access to finish installing (approve the prompt that appears)..." -ForegroundColor Yellow
  try {
    $proc = Start-Process -FilePath "schtasks.exe" -Verb RunAs -Wait -PassThru -ErrorAction Stop `
      -ArgumentList "/Create /TN `"$taskName`" /XML `"$xmlPath`" /F"
    if ($proc.ExitCode -eq 0) { $taskInstalled = $true }
  } catch {
    Write-Host "Elevated install did not complete: $($_.Exception.Message)" -ForegroundColor Yellow
  }
}
Remove-Item -Force -Path $xmlPath -ErrorAction SilentlyContinue

# --- Last resort: startup-folder loop ----------------------------------------
# For PCs where Task Scheduler is blocked entirely. It survives sleep, lost
# Wi-Fi and the agent being killed, but nothing restarts the loop itself
# before the next logon.
$lnkPath = Join-Path ([Environment]::GetFolderPath("Startup")) "DeviceTracker Agent.lnk"
$usedStartupFallback = $false
if ($taskInstalled) {
  Remove-Item -Force -Path $lnkPath -ErrorAction SilentlyContinue
} else {
  Write-Host "Falling back to a startup-folder method that needs no special permissions..." -ForegroundColor Yellow
  $loopScript = Join-Path $dir "loop-agent.ps1"
  @'
param([string]$AgentPath)
while ($true) {
  try {
    $p = Start-Process -FilePath "powershell.exe" -WindowStyle Hidden -PassThru `
      -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$AgentPath`""
    if (-not $p.WaitForExit(300000)) { Stop-Process -Id $p.Id -Force }
  } catch {}
  Start-Sleep -Seconds 120
}
'@ | Set-Content -Path $loopScript -Encoding UTF8

  try {
    $loopArgs = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$loopScript`" -AgentPath `"$agentPath`""
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($lnkPath)
    $shortcut.TargetPath = $psExe
    $shortcut.Arguments = $loopArgs
    $shortcut.WindowStyle = 7
    $shortcut.Save()
    Start-Process -FilePath $psExe -WindowStyle Hidden -ArgumentList $loopArgs
    $usedStartupFallback = $true
  } catch {
    Write-Host "Startup-folder fallback also failed: $($_.Exception.Message)" -ForegroundColor Red
  }
}

Write-Host ""
if ($taskInstalled) {
  Write-Host "Done. This PC reports its location every 2 minutes. Offline locations are saved and sent later." -ForegroundColor Green
} elseif ($usedStartupFallback) {
  Write-Host "Done. This PC reports its location every 2 minutes while you're logged in. Task Scheduler" -ForegroundColor Green
  Write-Host "is blocked here, so if the background process is stopped it restarts at your next login." -ForegroundColor Green
} else {
  Write-Host "Background tracking could not be installed by any method, so the location won't" -ForegroundColor Yellow
  Write-Host "update again until you re-run this command." -ForegroundColor Yellow
}
if (-not (Test-Path (Join-Path $dir "browser-location-allowed"))) {
  Write-Host "The browser wasn't allowed to share a location, so less accurate methods are used." -ForegroundColor Yellow
  Write-Host "To change that, run this command again and click Allow." -ForegroundColor Yellow
}
Write-Host "To stop tracking, run:  irm $BaseUrl/agent/uninstall.ps1 | iex"
