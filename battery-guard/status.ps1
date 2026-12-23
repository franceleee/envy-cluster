<#
.SYNOPSIS
  Show live Battery Guard status and optionally set a manual override.
#>
param(
    [ValidateSet("status", "on", "off", "auto")]
    [string]$Action = "status",
    [int]$Minutes = 0
)

$Root = $PSScriptRoot
$Py = Join-Path $Root ".venv\Scripts\python.exe"
$Script = Join-Path $Root "battery_guard.py"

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
