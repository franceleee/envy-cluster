<#
.SYNOPSIS
  One-time setup helper for GHome WP6 smart plug (runs tinytuya wizard and writes config.local.json).
#>
param(
    [switch]$FromDevicesJson,
    [string]$TargetHost = $env:COMPUTERNAME,
    [string]$WatchdogSshAlias = "worker"
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$Py = Join-Path $Root ".venv\Scripts\python.exe"

if (-not (Test-Path $Py)) {
    Write-Host "Creating .venv and installing tinytuya..." -ForegroundColor Cyan
    python -m venv (Join-Path $Root ".venv")
    & $Py -m pip install -r (Join-Path $Root "requirements.txt")
}

Push-Location $Root
try {
    $DevicesPath = Join-Path $Root "devices.json"
    if (-not $FromDevicesJson) {
        Write-Host ""
        Write-Host "Running 'python -m tinytuya wizard'..." -ForegroundColor Cyan
        Write-Host "Have your Tuya IoT API Key, API Secret, and one Device ID ready." -ForegroundColor Yellow
        Write-Host ""
        & $Py -m tinytuya wizard
    }

    if (-not (Test-Path $DevicesPath)) {
        throw "devices.json was not created. Finish 'tinytuya wizard' first."
    }

    $devices = Get-Content $DevicesPath -Raw | ConvertFrom-Json
    if ($devices -isnot [System.Array]) { $devices = @($devices) }
    if ($devices.Count -eq 0) {
        throw "No devices found in devices.json."
    }

    Write-Host "`nDiscovered Tuya devices:" -ForegroundColor Green
    for ($i = 0; $i -lt $devices.Count; $i++) {
        $d = $devices[$i]
        Write-Host ("  [{0}] {1} | id={2} | ip={3} | ver={4}" -f $i, $d.name, $d.id, $d.ip, $d.version)
    }

    if ($devices.Count -eq 1) {
        $chosen = $devices[0]
    } else {
        $idx = [int](Read-Host "Pick device index to control")
        $chosen = $devices[$idx]
    }

    $cfg = Get-Content (Join-Path $Root "config.example.json") -Raw | ConvertFrom-Json
    $cfg.target_host = $TargetHost
    $cfg.plug.name = if ($chosen.name) { [string]$chosen.name } else { "GHome-WP6" }
    $cfg.plug.device_id = [string]$chosen.id
    $cfg.plug.ip = if ($chosen.ip) { [string]$chosen.ip } else { "Auto" }
    $cfg.plug.local_key = [string]$chosen.key
    $cfg.plug.version = if ($chosen.version) { [double]$chosen.version } else { 3.3 }
    $cfg.watchdog.target_ssh_alias = $WatchdogSshAlias

    $OutPath = Join-Path $Root "config.local.json"
    $cfg | ConvertTo-Json -Depth 6 | Set-Content -Encoding UTF8 $OutPath
    Write-Host "`nWrote $OutPath (gitignored)." -ForegroundColor Green
    Write-Host "Probing plug over local LAN..." -ForegroundColor Cyan
    & $Py (Join-Path $Root "battery_guard.py") --probe
}
finally {
    Pop-Location
}
