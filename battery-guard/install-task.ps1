<#
.SYNOPSIS
  Install or uninstall the Battery Guard Windows Scheduled Task and Desktop shortcut.
#>
param(
    [switch]$Watchdog,
    [switch]$Uninstall,
    [switch]$NoShortcut
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$Pyw = Join-Path $Root ".venv\Scripts\pythonw.exe"
$Script = Join-Path $Root "battery_guard.py"
$TaskName = if ($Watchdog) { "BatteryGuardWatchdog" } else { "BatteryGuard" }

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task '$TaskName'." -ForegroundColor Yellow
    return
}

if (-not (Test-Path $Pyw)) {
    throw "Missing $Pyw. Run setup-plug.ps1 first."
}
if (-not (Test-Path (Join-Path $Root "config.local.json"))) {
    throw "Missing config.local.json. Run setup-plug.ps1 first."
}

$ArgList = if ($Watchdog) { "`"$Script`" --watchdog" } else { "`"$Script`"" }
$Action = New-ScheduledTaskAction -Execute $Pyw -Argument $ArgList -WorkingDirectory $Root
$TriggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME

# Crucial: NEVER stop or block on battery, because Battery Guard intentionally runs on battery between 70% and 40%!
$Settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Days 0) `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $Action `
    -Trigger $TriggerLogon `
    -Settings $Settings `
    -Description "Smart-plug 40%-70% battery charge controller for HP Envy laptops" `
    -Force | Out-Null

Start-ScheduledTask -TaskName $TaskName
Write-Host "Installed and started scheduled task '$TaskName'." -ForegroundColor Green

if (-not $NoShortcut -and -not $Watchdog) {
    $Desktop = [Environment]::GetFolderPath("Desktop")
    $ShortcutPath = Join-Path $Desktop "Battery Guard Status.lnk"
    $Wsh = New-Object -ComObject WScript.Shell
    $Sc = $Wsh.CreateShortcut($ShortcutPath)
    $Sc.TargetPath = "powershell.exe"
    $Sc.Arguments = "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$Root\status.ps1`""
    $Sc.WorkingDirectory = $Root
    $Sc.Description = "Show live Battery Guard telemetry and GHome WP6 smart plug status"
    $Sc.Save()
    Write-Host "Created Desktop shortcut: $ShortcutPath" -ForegroundColor Green

    $DashShortcutPath = Join-Path $Desktop "Battery Guard Dashboard.lnk"
    $ScDash = $Wsh.CreateShortcut($DashShortcutPath)
    $ScDash.TargetPath = "http://127.0.0.1:4757/"
    $ScDash.Description = "Open Battery Guard live web dashboard (charts, calibration, HP checks)"
    $ScDash.Save()
    Write-Host "Created Desktop shortcut: $DashShortcutPath" -ForegroundColor Green
}
