<#
.SYNOPSIS
  Zero-dependency Windows PowerShell Energy Meter push agent for desktop PCs (e.g. Franz-Desktop).
  Collects CPU %, RAM %, CPU RAPL package watts, thermal zone temp, NVIDIA GPU watts/temp/load
  (via nvidia-smi), and CyberPower UPS wall watts (if available), then POSTs every 15s to HP-ENVY.
#>
param(
    [string]$Server = "http://192.168.86.196:4757",
    [string]$HostId = "desktop",
    [int]$IntervalSeconds = 15,
    [switch]$Once,
    [switch]$DryRun
)

$ErrorActionPreference = "SilentlyContinue"
$Root = $PSScriptRoot
$LogDir = Join-Path $Root "logs"
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
$LogFile = Join-Path $LogDir "agent-$HostId.log"

function Write-AgentLog([string]$Msg) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Msg"
    Add-Content -Path $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($Once -or $DryRun) { Write-Host $line }
}

function Get-NvidiaGpuMetrics {
    $nvExe = $null
    $cmd = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($cmd) { $nvExe = $cmd.Source }
    elseif (Test-Path "C:\Windows\System32\nvidia-smi.exe") { $nvExe = "C:\Windows\System32\nvidia-smi.exe" }
    if (-not $nvExe) { return @{ w = $null; temp = $null; util = $null } }

    try {
        $out = & $nvExe --query-gpu=power.draw,temperature.gpu,utilization.gpu --format=csv,noheader,nounits 2>$null | Select-Object -First 1
        if (-not $out) { return @{ w = $null; temp = $null; util = $null } }
        $parts = $out.Split(",") | ForEach-Object { $_.Trim() }
        if ($parts.Count -lt 3) { return @{ w = $null; temp = $null; util = $null } }
        $w = $null; $t = $null; $u = $null
        $tmp = 0.0
        if ([double]::TryParse($parts[0], [ref]$tmp)) { $w = [math]::Round($tmp, 1) }
        if ([double]::TryParse($parts[1], [ref]$tmp)) { $t = [math]::Round($tmp, 1) }
        if ([double]::TryParse($parts[2], [ref]$tmp)) { $u = [math]::Round($tmp, 1) }
        return @{ w = $w; temp = $t; util = $u }
    } catch {
        return @{ w = $null; temp = $null; util = $null }
    }
}

function Get-CyberPowerWatts {
    # 1. CyberPower PowerPanel CLI (pwrstat.exe)
    $candidates = @(
        "C:\Program Files (x86)\CyberPower PowerPanel Personal\pwrstat.exe",
        "C:\Program Files\CyberPower PowerPanel Personal\pwrstat.exe",
        "C:\Program Files (x86)\CyberPower PowerPanel Business\pwrstat.exe",
        "C:\Program Files\CyberPower PowerPanel Business\pwrstat.exe"
    )
    $cmd = Get-Command pwrstat.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates = @($cmd.Source) + $candidates }

    foreach ($exe in $candidates) {
        if ($exe -and (Test-Path $exe)) {
            try {
                $txt = (& $exe -status 2>$null) -join "`n"
                if ($txt -match 'Load[^\d\r\n]*(\d+(?:\.\d+)?)\s*(?:Watt|W\b)') {
                    return [math]::Round([double]$Matches[1], 1)
                }
            } catch {}
        }
    }

    # 2. PowerPanel Personal local web/API endpoint (if enabled on localhost:3052)
    try {
        $resp = Invoke-WebRequest -Uri "http://127.0.0.1:3052/local/rest/v1/ups/status" -TimeoutSec 1 -UseBasicParsing -ErrorAction Stop
        if ($resp.Content -match '"(?:loadWatt|outputLoadWatt|watt)"\s*:\s*(\d+(?:\.\d+)?)') {
            return [math]::Round([double]$Matches[1], 1)
        }
    } catch {}

    return $null
}

function Get-DesktopSample {
    $pkg = Get-CimInstance -ClassName Win32_PerfFormattedData_PowerMeterCounter_EnergyMeter -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '*_PKG' } | Select-Object -First 1
    $tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '*TSZ0*' } | Select-Object -First 1
    if (-not $tz) {
        $tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction SilentlyContinue |
            Sort-Object -Property HighPrecisionTemperature -Descending | Select-Object -First 1
    }
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue | Select-Object -First 1
    $cpuAvg = (Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Measure-Object -Property LoadPercentage -Average).Average

    $pkgW = if ($pkg -and $pkg.Power -ge 0) { [math]::Round(([double]$pkg.Power) / 1000.0, 1) } else { $null }
    $tempC = if ($tz -and $tz.HighPrecisionTemperature -gt 2731) {
        $c = [math]::Round(([double]$tz.HighPrecisionTemperature / 10.0) - 273.15, 1)
        if ($c -gt 0 -and $c -lt 130) { $c } else { $null }
    } else { $null }
    $memPct = if ($os -and $os.TotalVisibleMemorySize -gt 0) {
        [math]::Round((($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize) * 100.0, 1)
    } else { $null }
    $cpuPct = if ($null -ne $cpuAvg) { [math]::Round([double]$cpuAvg, 1) } else { $null }

    $gpu = Get-NvidiaGpuMetrics
    $upsW = Get-CyberPowerWatts
    $effectiveTemp = if ($null -ne $tempC) { $tempC } else { $gpu.temp }

    $epoch = [math]::Round(([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 1000.0, 1)
    return @{
        host_id = $HostId
        host    = $env:COMPUTERNAME
        cpu_pct = $cpuPct
        telemetry = @{
            timestamp    = $epoch
            has_battery  = $false
            power_online = $true
            charging     = $false
            discharging  = $false
            pkg_power_w  = $pkgW
            temp_c       = $effectiveTemp
            mem_used_pct = $memPct
            gpu_power_w  = $gpu.w
            gpu_temp_c   = $gpu.temp
            gpu_util_pct = $gpu.util
            wall_power_w = $upsW
            source       = "desktop_agent_ps1"
        }
    }
}

Write-AgentLog "Starting Energy Meter PS1 agent (host=$env:COMPUTERNAME, host_id=$HostId, server=$Server, interval=${IntervalSeconds}s)"

$IngestUrl = "$($Server.TrimEnd('/'))/api/ingest"

while ($true) {
    try {
        $sample = Get-DesktopSample
        $json = $sample | ConvertTo-Json -Depth 4 -Compress
        $t = $sample.telemetry
        if ($DryRun) {
            Write-AgentLog "[DRY-RUN] $json"
        } else {
            Invoke-RestMethod -Method Post -Uri $IngestUrl -ContentType "application/json" -Body $json -TimeoutSec 8 -ErrorAction Stop | Out-Null
            Write-AgentLog "[PUSH $($sample.host)] cpu=$($sample.cpu_pct)% pkg=$($t.pkg_power_w)W gpu=$($t.gpu_power_w)W($($t.gpu_temp_c)C) ups=$($t.wall_power_w)W temp=$($t.temp_c)C mem=$($t.mem_used_pct)%"
        }
    } catch {
        Write-AgentLog "[WARN] Push failed: $($_.Exception.Message)"
    }

    if ($Once -or $DryRun) { break }
    Start-Sleep -Seconds ([math]::Max(5, $IntervalSeconds))
}
