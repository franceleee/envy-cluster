<#
.SYNOPSIS
  Install the zero-Python Energy Meter push agent (desktop_agent.ps1) and Desktop dashboard shortcut on Franz-Desktop.
#>
param(
    [string]$Server = "http://192.168.86.196:4757",
    [string]$HostId = "desktop",
    [switch]$Uninstall
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$TaskName = "EnergyMeterAgent"
$StartupLink = Join-Path ([Environment]::GetFolderPath("Startup")) "EnergyMeterAgent.lnk"

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -Path $StartupLink -Force -ErrorAction SilentlyContinue
    Write-Host "Removed '$TaskName' scheduled task and Startup shortcut." -ForegroundColor Yellow
    return
}

$Script = Join-Path $Root "desktop_agent.ps1"
if (-not (Test-Path $Script)) {
    throw "Missing $Script"
}

$PsExe = "powershell.exe"
$ArgList = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Script`" -Server `"$Server`" -HostId `"$HostId`""

# Stop any older running desktop_agent processes first
Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*desktop_agent.*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

$FullUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$TaskInstalled = $false
try {
    $Action = New-ScheduledTaskAction -Execute $PsExe -Argument $ArgList -WorkingDirectory $Root
    $TriggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $FullUser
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
        -Force -ErrorAction Stop | Out-Null

    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    Remove-Item -Path $StartupLink -Force -ErrorAction SilentlyContinue
    $TaskInstalled = $true
    Write-Host "Installed and started Scheduled Task '$TaskName' ($FullUser) -> $Server (host_id=$HostId)." -ForegroundColor Green
} catch {
    Write-Host "Task Scheduler skipped ($($_.Exception.Message)); using Startup folder + background launch instead." -ForegroundColor Yellow
}

$Wsh = New-Object -ComObject WScript.Shell
if (-not $TaskInstalled) {
    $s1 = $Wsh.CreateShortcut($StartupLink)
    $s1.TargetPath = $PsExe
    $s1.Arguments = $ArgList
    $s1.WorkingDirectory = $Root
    $s1.WindowStyle = 7
    $s1.Save()
    Start-Process -FilePath $PsExe -ArgumentList $ArgList -WorkingDirectory $Root -WindowStyle Hidden
    Write-Host "Started agent in background + created Startup shortcut: $StartupLink" -ForegroundColor Green
}

$Desktop = [Environment]::GetFolderPath("Desktop")
$ShortcutPath = Join-Path $Desktop "Energy Meter Dashboard.lnk"
$Sc = $Wsh.CreateShortcut($ShortcutPath)
$Sc.TargetPath = "$Server/#$HostId"
$Sc.Description = "Open Envy Cluster Energy Meter Dashboard"
$Sc.Save()
Write-Host "Created Desktop shortcut: $ShortcutPath" -ForegroundColor Green
