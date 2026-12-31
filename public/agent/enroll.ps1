<#
  DeviceTracker self-enroll installer.

  Run this on ANY Windows PC you want to track - no browser needed on that PC.
  It enrolls the PC as a new device under your account (using your account
  enrollment token), then runs install.ps1 to set up the background agent.

  Run with a single command (copy it from the website):

    $env:DT_TOKEN='<enrollment-token>'; $env:DT_URL='<https url>'; irm <url>/agent/enroll.ps1 | iex
#>

$Token   = $env:DT_TOKEN
$BaseUrl = $env:DT_URL

if (-not $Token -or -not $BaseUrl) {
  Write-Error "Set DT_TOKEN and DT_URL before running this installer."
  return
}

$BaseUrl = $BaseUrl.TrimEnd("/")
$deviceName = $env:COMPUTERNAME
if (-not $deviceName) { $deviceName = "Windows PC" }

Write-Host "Enrolling this PC ($deviceName)..."
$enrollBody = @{ token = $Token; name = $deviceName } | ConvertTo-Json
try {
  $resp = Invoke-RestMethod -Uri "$BaseUrl/api/enroll" -Method Post `
    -ContentType "application/json" -Body $enrollBody -TimeoutSec 30
} catch {
  Write-Error "Enrollment failed: $($_.Exception.Message). Check that the command is current (re-generate it on the website if needed)."
  return
}

$DeviceId = $resp.deviceId
$Secret   = $resp.secret
if (-not $DeviceId -or -not $Secret) {
  Write-Error "Enrollment did not return device credentials."
  return
}

# From here on it's the same as setting up a device added on the website.
$env:DT_DEVICE = $DeviceId
$env:DT_SECRET = $Secret
try {
  Invoke-RestMethod -Uri "$BaseUrl/agent/install.ps1" | Invoke-Expression
} finally {
  Remove-Item Env:DT_DEVICE, Env:DT_SECRET -ErrorAction SilentlyContinue
}
