<#
  Installs the agent with the real installer and Task Scheduler, then checks
  that Windows itself starts it again after it is killed. Run it on a
  throwaway Windows machine (it's what CI does): it replaces any installed
  DeviceTracker agent.
#>
$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
$work = Join-Path $env:TEMP "dt install test"
$dir = Join-Path $env:LOCALAPPDATA "DeviceTracker"
New-Item -ItemType Directory -Force -Path $work, $dir | Out-Null
$received = Join-Path $work "received.txt"
$acked = Join-Path $work "acked.txt"
Set-Content -Path $received, $acked -Value $null

function Get-Lines($Path) { @(Get-Content $Path | Where-Object { $_ }) }
function Assert($Ok, $Message) { if (-not $Ok) { throw "FAILED: $Message" }; Write-Host "ok - $Message" }
function Wait-For($Seconds, $Message, [scriptblock]$Check) {
  $clock = [Diagnostics.Stopwatch]::StartNew()
  while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
    if (& $Check) { Write-Host "ok - $Message ($([int]$clock.Elapsed.TotalSeconds) s)"; return }
    Start-Sleep -Milliseconds 200
  }
  throw "FAILED: $Message (waited $Seconds s)"
}
function Get-AgentProcess {
  Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.CommandLine -like "*DeviceTracker\agent.ps1*" }
}

$node = (Get-Command node.exe).Source
$browser = Join-Path $work "browser.cmd"
Set-Content -Path $browser -Encoding ASCII -Value "@set DT_TEST_ACKED=$acked`r`n@`"$node`" `"$here\fake-browser.mjs`" %*"
@{ port = 47690; browserPath = $browser } | ConvertTo-Json | Set-Content (Join-Path $dir "config.json")

$server = Start-Process $node -PassThru -NoNewWindow -ArgumentList "`"$here\install-server.mjs`" 47691 `"$received`""
try {
  Start-Sleep -Seconds 2
  # enroll.ps1 creates the device, then runs install.ps1, so this covers both.
  $env:DT_TOKEN = "token"; $env:DT_URL = "http://127.0.0.1:47691"
  Invoke-RestMethod "$env:DT_URL/agent/enroll.ps1" | Invoke-Expression
  $ErrorActionPreference = "Stop"

  Assert ((Get-Lines $received).Count -ge 1) "the installer sent a first location"
  $task = Get-ScheduledTask -TaskName "DeviceTracker Agent"
  Assert ($task.Triggers.Count -eq 5) "all 5 triggers are registered (timer, logon, unlock, wake, network)"
  Assert ($task.Settings.ExecutionTimeLimit -eq "PT5M") "a stuck run is stopped after 5 minutes"
  Assert (-not $task.Settings.DisallowStartIfOnBatteries) "it runs on battery"

  $n = (Get-Lines $received).Count
  Wait-For 200 "Task Scheduler ran the agent and a location arrived" { (Get-Lines $received).Count -gt $n }

  Start-ScheduledTask -TaskName "DeviceTracker Agent"
  Wait-For 30 "a run to kill has started" { @(Get-AgentProcess).Count -gt 0 }
  Get-AgentProcess | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
  $n = (Get-Lines $received).Count
  Assert (@(Get-AgentProcess).Count -eq 0) "the running agent was killed"
  Wait-For 200 "Windows started it again by itself and a location arrived" { (Get-Lines $received).Count -gt $n }

  $got = Get-Lines $received
  $lost = @(Get-Lines $acked | Where-Object { $got -notcontains $_ })
  $queued = @(Get-ChildItem (Join-Path $dir "queue\dev1") -Filter *.json | ForEach-Object { (Get-Content -Raw $_.FullName | ConvertFrom-Json).id })
  Assert (@($lost | Where-Object { $queued -notcontains $_ }).Count -eq 0) "every saved location was delivered or is still queued"

  Invoke-RestMethod "$env:DT_URL/agent/uninstall.ps1" | Invoke-Expression
  $ErrorActionPreference = "Stop"
  Assert (-not (Get-ScheduledTask -TaskName "DeviceTracker Agent" -ErrorAction SilentlyContinue)) "uninstall removed the task"
} catch {
  # Shown as an annotation on the run's summary page.
  $log = Join-Path $dir "agent.log"
  $tail = if (Test-Path $log) { (Get-Content $log -Tail 15) -join "%0A" } else { "no agent.log" }
  $info = Get-ScheduledTaskInfo -TaskName "DeviceTracker Agent" -ErrorAction SilentlyContinue
  Write-Host "::error::$($_.Exception.Message)%0ALastTaskResult: $($info.LastTaskResult) LastRunTime: $($info.LastRunTime)%0A$tail"
  exit 1
} finally {
  Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
}
exit 0
