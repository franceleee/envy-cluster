"""Real Windows battery telemetry (root/wmi + Win32_Battery) and CPU load sampler."""

from __future__ import annotations

import base64
import ctypes
import json
import subprocess
import time
from dataclasses import asdict, dataclass
from typing import Optional


@dataclass
class BatteryTelemetry:
    timestamp: float
    remaining_mwh: Optional[int]
    full_charge_mwh: Optional[int]
    designed_mwh: Optional[int]
    real_pct: Optional[float]
    os_pct: Optional[float]
    effective_pct: Optional[float]
    voltage_mv: Optional[int]
    power_online: Optional[bool]
    charging: Optional[bool]
    discharging: Optional[bool]
    charge_rate_mw: Optional[int]
    discharge_rate_mw: Optional[int]
    health_pct: Optional[float]
    source: str
    pkg_power_w: Optional[float] = None
    temp_c: Optional[float] = None
    mem_used_pct: Optional[float] = None
    has_battery: bool = True
    gpu_power_w: Optional[float] = None
    gpu_temp_c: Optional[float] = None
    gpu_util_pct: Optional[float] = None
    wall_power_w: Optional[float] = None

    def to_dict(self) -> dict:
        return asdict(self)


_WMI_PS_SCRIPT = r"""
$ErrorActionPreference = 'SilentlyContinue'
$bs = Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus | Select-Object -First 1
$bf = Get-CimInstance -Namespace root/wmi -ClassName BatteryFullChargedCapacity | Select-Object -First 1
$sd = Get-CimInstance -Namespace root/wmi -ClassName BatteryStaticData | Select-Object -First 1
$wb = Get-CimInstance -ClassName Win32_Battery | Select-Object -First 1
$pkg = Get-CimInstance -ClassName Win32_PerfFormattedData_PowerMeterCounter_EnergyMeter | Where-Object { $_.Name -like '*_PKG' } | Select-Object -First 1
$tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Where-Object { $_.Name -like '*TSZ0*' } | Select-Object -First 1
if (-not $tz) { $tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Sort-Object -Property HighPrecisionTemperature -Descending | Select-Object -First 1 }
$os = Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -First 1
[PSCustomObject]@{
  RemainingCapacity = if ($bs) { $bs.RemainingCapacity } else { $null }
  FullChargedCapacity = if ($bf) { $bf.FullChargedCapacity } else { $null }
  DesignedCapacity = if ($sd) { $sd.DesignedCapacity } else { $null }
  Voltage = if ($bs) { $bs.Voltage } else { $null }
  PowerOnline = if ($bs) { $bs.PowerOnline } else { $null }
  Charging = if ($bs) { $bs.Charging } else { $null }
  Discharging = if ($bs) { $bs.Discharging } else { $null }
  ChargeRate = if ($bs) { $bs.ChargeRate } else { $null }
  DischargeRate = if ($bs) { $bs.DischargeRate } else { $null }
  OsPct = if ($wb) { $wb.EstimatedChargeRemaining } else { $null }
  Win32Status = if ($wb) { $wb.BatteryStatus } else { $null }
  PkgPowerMw = if ($pkg) { $pkg.Power } else { $null }
  TempC = if ($tz -and $tz.HighPrecisionTemperature -gt 2731) { [math]::Round(($tz.HighPrecisionTemperature / 10.0) - 273.15, 1) } else { $null }
  MemUsedPct = if ($os -and $os.TotalVisibleMemorySize -gt 0) { [math]::Round((($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize) * 100.0, 1) } else { $null }
} | ConvertTo-Json -Compress
""".strip()


def _clean_rate(val: object) -> Optional[int]:
    if val is None:
        return None
    try:
        num = int(val)
    except (TypeError, ValueError):
        return None
    # Windows reports 0x80000000 (-2147483648) when rate is unknown.
    if num < 0 or num >= 0x7FFFFFFF:
        return None
    return num


def _clean_positive_int(val: object) -> Optional[int]:
    if val is None:
        return None
    try:
        num = int(val)
    except (TypeError, ValueError):
        return None
    return num if num > 0 else None


def parse_wmi_payload(payload: dict, now: Optional[float] = None) -> BatteryTelemetry:
    ts = time.time() if now is None else now
    rem = _clean_positive_int(payload.get("RemainingCapacity"))
    full = _clean_positive_int(payload.get("FullChargedCapacity"))
    designed = _clean_positive_int(payload.get("DesignedCapacity"))
    voltage = _clean_positive_int(payload.get("Voltage"))

    os_pct_raw = payload.get("OsPct")
    os_pct = float(os_pct_raw) if os_pct_raw is not None else None

    real_pct: Optional[float] = None
    if rem is not None and full is not None and full > 0:
        real_pct = round(min(100.0, max(0.0, (rem / full) * 100.0)), 2)

    health_pct: Optional[float] = None
    if full is not None and designed is not None and designed > 0:
        health_pct = round((full / designed) * 100.0, 2)

    if real_pct is not None:
        effective_pct = real_pct
        source = "wmi_mwh"
    elif os_pct is not None:
        effective_pct = os_pct
        source = "win32_battery"
    else:
        effective_pct = None
        source = "unavailable"

    power_online = payload.get("PowerOnline")
    if power_online is None and payload.get("Win32Status") is not None:
        # Win32_Battery BatteryStatus: 1 = discharging, 2 = AC online, 6-9 = charging
        power_online = int(payload["Win32Status"]) != 1

    pkg_mw = _clean_rate(payload.get("PkgPowerMw"))
    pkg_power_w = round(pkg_mw / 1000.0, 1) if (pkg_mw is not None and pkg_mw >= 0) else None

    temp_c: Optional[float] = None
    if payload.get("TempC") is not None:
        try:
            tc = float(payload["TempC"])
            if 0.0 < tc < 130.0:
                temp_c = round(tc, 1)
        except (TypeError, ValueError):
            pass

    mem_used_pct: Optional[float] = None
    if payload.get("MemUsedPct") is not None:
        try:
            mp = float(payload["MemUsedPct"])
            if 0.0 <= mp <= 100.0:
                mem_used_pct = round(mp, 1)
        except (TypeError, ValueError):
            pass

    def _opt_float(key: str, lo: float = 0.0, hi: float = 5000.0) -> Optional[float]:
        raw = payload.get(key)
        if raw is None or raw == "":
            return None
        try:
            v = float(raw)
            if lo <= v <= hi:
                return round(v, 1)
        except (TypeError, ValueError):
            pass
        return None

    gpu_power_w = _opt_float("GpuPowerW", 0.0, 2000.0)
    gpu_temp_c = _opt_float("GpuTempC", 0.0, 130.0)
    gpu_util_pct = _opt_float("GpuUtilPct", 0.0, 100.0)
    wall_power_w = _opt_float("WallPowerW", 0.0, 5000.0)

    has_battery_raw = payload.get("HasBattery")
    if has_battery_raw is not None:
        has_battery = bool(has_battery_raw)
    else:
        has_battery = (rem is not None) or (full is not None) or (os_pct is not None)

    return BatteryTelemetry(
        timestamp=ts,
        remaining_mwh=rem,
        full_charge_mwh=full,
        designed_mwh=designed,
        real_pct=real_pct,
        os_pct=os_pct,
        effective_pct=effective_pct,
        voltage_mv=voltage,
        power_online=bool(power_online) if power_online is not None else (True if not has_battery else None),
        charging=bool(payload["Charging"]) if payload.get("Charging") is not None else (False if not has_battery else None),
        discharging=bool(payload["Discharging"]) if payload.get("Discharging") is not None else (False if not has_battery else None),
        charge_rate_mw=_clean_rate(payload.get("ChargeRate")),
        discharge_rate_mw=_clean_rate(payload.get("DischargeRate")),
        health_pct=health_pct,
        source=source if has_battery else "desktop_sensors",
        pkg_power_w=pkg_power_w,
        temp_c=temp_c,
        mem_used_pct=mem_used_pct,
        has_battery=has_battery,
        gpu_power_w=gpu_power_w,
        gpu_temp_c=gpu_temp_c,
        gpu_util_pct=gpu_util_pct,
        wall_power_w=wall_power_w,
    )


def read_battery_local(timeout: float = 10.0) -> BatteryTelemetry:
    """Query local Windows WMI battery classes."""
    proc = subprocess.run(
        [
            "powershell.exe",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            _WMI_PS_SCRIPT,
        ],
        capture_output=True,
        text=True,
        timeout=timeout,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RuntimeError(f"WMI query failed (rc={proc.returncode}): {proc.stderr.strip()}")
    data = json.loads(proc.stdout.strip())
    return parse_wmi_payload(data)


_REMOTE_WMI_PS_SCRIPT = r"""
$ErrorActionPreference = 'SilentlyContinue'
$bs = Get-CimInstance -Namespace root/wmi -ClassName BatteryStatus | Select-Object -First 1
$bf = Get-CimInstance -Namespace root/wmi -ClassName BatteryFullChargedCapacity | Select-Object -First 1
$sd = Get-CimInstance -Namespace root/wmi -ClassName BatteryStaticData | Select-Object -First 1
$wb = Get-CimInstance -ClassName Win32_Battery | Select-Object -First 1
$cpu = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
$pkg = Get-CimInstance -ClassName Win32_PerfFormattedData_PowerMeterCounter_EnergyMeter | Where-Object { $_.Name -like '*_PKG' } | Select-Object -First 1
$tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Where-Object { $_.Name -like '*TSZ0*' } | Select-Object -First 1
if (-not $tz) { $tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Sort-Object -Property HighPrecisionTemperature -Descending | Select-Object -First 1 }
$os = Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -First 1
[PSCustomObject]@{
  Host = $env:COMPUTERNAME
  CpuPct = if ($cpu -ne $null) { [math]::Round([double]$cpu, 1) } else { $null }
  RemainingCapacity = if ($bs) { $bs.RemainingCapacity } else { $null }
  FullChargedCapacity = if ($bf) { $bf.FullChargedCapacity } else { $null }
  DesignedCapacity = if ($sd) { $sd.DesignedCapacity } else { $null }
  Voltage = if ($bs) { $bs.Voltage } else { $null }
  PowerOnline = if ($bs) { $bs.PowerOnline } else { $null }
  Charging = if ($bs) { $bs.Charging } else { $null }
  Discharging = if ($bs) { $bs.Discharging } else { $null }
  ChargeRate = if ($bs) { $bs.ChargeRate } else { $null }
  DischargeRate = if ($bs) { $bs.DischargeRate } else { $null }
  OsPct = if ($wb) { $wb.EstimatedChargeRemaining } else { $null }
  Win32Status = if ($wb) { $wb.BatteryStatus } else { $null }
  PkgPowerMw = if ($pkg) { $pkg.Power } else { $null }
  TempC = if ($tz -and $tz.HighPrecisionTemperature -gt 2731) { [math]::Round(($tz.HighPrecisionTemperature / 10.0) - 273.15, 1) } else { $null }
  MemUsedPct = if ($os -and $os.TotalVisibleMemorySize -gt 0) { [math]::Round((($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize) * 100.0, 1) } else { $null }
} | ConvertTo-Json -Compress
""".strip()


def _encode_ps_command(script: str) -> str:
    return base64.b64encode(script.encode("utf-16-le")).decode("ascii")


def read_remote_sample_ssh(
    ssh_alias: str, timeout: float = 15.0
) -> tuple[BatteryTelemetry, Optional[float], Optional[str]]:
    """Query remote Windows laptop battery telemetry + CPU % + hostname over SSH."""
    encoded = _encode_ps_command(_REMOTE_WMI_PS_SCRIPT)
    proc = subprocess.run(
        [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=5",
            ssh_alias,
            "powershell",
            "-NoProfile",
            "-NonInteractive",
            "-EncodedCommand",
            encoded,
        ],
        capture_output=True,
        text=True,
        timeout=timeout,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RuntimeError(
            f"Remote WMI query on '{ssh_alias}' failed (rc={proc.returncode}): {proc.stderr.strip()}"
        )
    # Grab last JSON line in case SSH or PowerShell printed banners/CLIXML.
    lines = [line.strip() for line in proc.stdout.splitlines() if line.strip().startswith("{")]
    if not lines:
        raise RuntimeError(f"No JSON telemetry from '{ssh_alias}': {proc.stdout.strip()}")
    data = json.loads(lines[-1])
    telem = parse_wmi_payload(data)
    cpu_raw = data.get("CpuPct")
    cpu_pct = float(cpu_raw) if cpu_raw is not None else None
    host = str(data["Host"]) if data.get("Host") else None
    return telem, cpu_pct, host


def read_battery_ssh(ssh_alias: str, timeout: float = 15.0) -> BatteryTelemetry:
    """Query remote Windows laptop WMI battery classes over SSH."""
    telem, _, _ = read_remote_sample_ssh(ssh_alias, timeout=timeout)
    return telem


class _FILETIME(ctypes.Structure):
    _fields_ = [("dwLowDateTime", ctypes.c_uint32), ("dwHighDateTime", ctypes.c_uint32)]


def _filetime_to_int(ft: _FILETIME) -> int:
    return (ft.dwHighDateTime << 32) | ft.dwLowDateTime


class CpuLoadSampler:
    """Zero-dependency Windows CPU utilization sampler via GetSystemTimes."""

    def __init__(self) -> None:
        self._last_idle: Optional[int] = None
        self._last_kernel: Optional[int] = None
        self._last_user: Optional[int] = None

    def _read_times(self) -> tuple[int, int, int]:
        idle = _FILETIME()
        kernel = _FILETIME()
        user = _FILETIME()
        ok = ctypes.windll.kernel32.GetSystemTimes(
            ctypes.byref(idle), ctypes.byref(kernel), ctypes.byref(user)
        )
        if not ok:
            raise OSError("GetSystemTimes failed")
        return _filetime_to_int(idle), _filetime_to_int(kernel), _filetime_to_int(user)

    def sample(self, blocking_initial_seconds: float = 0.5) -> float:
        """Return total CPU usage percentage (0.0 - 100.0) since the last call."""
        if self._last_idle is None:
            self._last_idle, self._last_kernel, self._last_user = self._read_times()
            time.sleep(blocking_initial_seconds)

        idle, kernel, user = self._read_times()
        d_idle = idle - self._last_idle
        d_kernel = kernel - self._last_kernel
        d_user = user - self._last_user
        self._last_idle, self._last_kernel, self._last_user = idle, kernel, user

        total = d_kernel + d_user
        if total <= 0:
            return 0.0
        busy = max(0, total - d_idle)
        return round(min(100.0, (busy / total) * 100.0), 1)
