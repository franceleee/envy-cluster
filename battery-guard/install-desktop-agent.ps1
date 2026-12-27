<#
.SYNOPSIS
  Install the Energy Meter push agent Scheduled Task and Desktop dashboard shortcut on Franz-Desktop (or any Windows PC).
#>
param(
    [string]$Server = "http://192.168.86.196:4757",
    [string]$HostId = "desktop",
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$TaskName = "EnergyMeterAgent"

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task '$TaskName'." -ForegroundColor Yellow
    return
}

# Find pythonw.exe (prefer local .venv, fallback to system pythonw/python)
$Pyw = Join-Path $Root ".venv\Scripts\pythonw.exe"
if (-not (Test-Path $Pyw)) {
    $cmd = Get-Command pythonw.exe -ErrorAction SilentlyContinue
    if ($cmd) { $Pyw = $cmd.Source }
}
if (-not (Test-Path $Pyw)) {
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($cmd) { $Pyw = $cmd.Source }
}
if (-not (Test-Path $Pyw)) {
    throw "Could not find pythonw.exe or python.exe in PATH or $Root\.venv"
}

$Script = Join-Path $Root "desktop_agent.py"
$ArgList = "`"$Script`" --server `"$Server`" --host-id `"$HostId`""
$Action = New-ScheduledTaskAction -Execute $Pyw -Argument $ArgList -WorkingDirectory $Root
$TriggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME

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
    -Description "Energy Meter background telemetry push agent for $env:COMPUTERNAME" `
    -Force | Out-Null

Start-ScheduledTask -TaskName $TaskName
Write-Host "Installed and started scheduled task '$TaskName' -> $Server (host_id=$HostId)." -ForegroundColor Green

$Desktop = [Environment]::GetFolderPath("Desktop")
$ShortcutPath = Join-Path $Desktop "Energy Meter Dashboard.lnk"
$Wsh = New-Object -ComObject WScript.Shell
$Sc = $Wsh.CreateShortcut($ShortcutPath)
$Sc.TargetPath = "$Server/#$HostId"
$Sc.Description = "Open Envy Cluster Energy Meter Dashboard"
$Sc.Save()
Write-Host "Created Desktop shortcut: $ShortcutPath" -ForegroundColor Green
