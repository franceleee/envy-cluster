<#
.SYNOPSIS
  Show live Battery Guard status and optionally set a manual override.
#>
param(
    [ValidateSet("status", "on", "off", "auto", "calibrate", "cancel")]
    [string]$Action = "status",
    [int]$Minutes = 0,
    [double]$Low = -1,
    [double]$High = -1,
    [double]$Floor = 5,
    [switch]$Dashboard
)

$Root = $PSScriptRoot
$Py = Join-Path $Root ".venv\Scripts\python.exe"
$Script = Join-Path $Root "battery_guard.py"

if ($Dashboard) {
    Start-Process "http://127.0.0.1:4757/"
    return
}

if ($Low -ge 0 -or $High -ge 0) {
    if ($Low -lt 0 -or $High -lt 0) {
        throw "Provide both -Low and -High (for example: .\status.ps1 -Low 45 -High 55)"
    }
    & $Py $Script --set-band $Low $High
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

switch ($Action) {
    "on" {
        if ($Minutes -gt 0) { & $Py $Script --force-on --minutes $Minutes } else { & $Py $Script --force-on }
    }
    "off" {
        if ($Minutes -gt 0) { & $Py $Script --force-off --minutes $Minutes } else { & $Py $Script --force-off }
    }
    "auto" {
        & $Py $Script --auto
    }
    "calibrate" {
        & $Py $Script --calibrate --floor $Floor
    }
    "cancel" {
        & $Py $Script --cancel-calibrate
    }
}

Write-Host ""
& $Py $Script --status
Write-Host ""
$hb = Join-Path $Root "logs\heartbeat.json"
if (Test-Path $hb) {
    $data = Get-Content $hb -Raw | ConvertFrom-Json
    $ts = [DateTimeOffset]::FromUnixTimeSeconds([long]$data.timestamp).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
    Write-Host ("Last loop:  {0} -> {1} ({2})" -f $ts, $data.decision.action, $data.decision.reason)
}
