# Quick health check for the HP-ENVY-4700U worker laptop.
# Usage: .\worker-status.ps1

param(
    [string]$HostAlias = "worker"
)

$script = @'
$ProgressPreference = 'SilentlyContinue'
$os = Get-CimInstance Win32_OperatingSystem
$cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
$bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
$disks = Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Used -gt 0 -or $_.Free -gt 0 } | ForEach-Object {
    "{0}: {1:N1} GB free / {2:N1} GB" -f $_.Name, ($_.Free / 1GB), (($_.Used + $_.Free) / 1GB)
}
$tools = @("git","cargo","rustc","python","ffmpeg","blender") | ForEach-Object {
    if (Get-Command $_ -ErrorAction SilentlyContinue) { "${_}:ok" } else { "${_}:no" }
}
$freeRamGb = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
$totRamGb  = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
$batStr    = if ($bat) { "$($bat.EstimatedChargeRemaining)% (status=$($bat.BatteryStatus))" } else { "none" }
Write-Output "Host:    $env:COMPUTERNAME ($env:USERNAME)"
Write-Output "CPU:     $cpu% load"
Write-Output "RAM:     $freeRamGb GB free / $totRamGb GB"
Write-Output "Battery: $batStr"
Write-Output "Disks:   $($disks -join ' | ')"
Write-Output "Tools:   $($tools -join '  ')"
'@

$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
ssh $HostAlias "powershell -NoProfile -EncodedCommand $encoded"
exit $LASTEXITCODE
