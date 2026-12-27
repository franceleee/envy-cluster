"""Lightweight zero-dependency Energy Meter push agent for desktop PCs (e.g. Franz-Desktop).

Collects CPU %, RAM %, CPU RAPL package watts, thermal zone temp, NVIDIA GPU watts/temp/load
(via nvidia-smi), and direct UPS wall watts (via CyberPower PowerPanel pwrstat if installed),
then POSTs telemetry every 15 seconds to the central Energy Meter server on HP-ENVY.
"""

from __future__ import annotations

import argparse
import base64
import json
import logging
from logging.handlers import RotatingFileHandler
import re
import shutil
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any, Optional

BASE_DIR = Path(__file__).resolve().parent
LOGS_DIR = BASE_DIR / "logs"

log = logging.getLogger("energy_agent")

_PS_SENSORS = r"""
$ErrorActionPreference = 'SilentlyContinue'
$pkg = Get-CimInstance -ClassName Win32_PerfFormattedData_PowerMeterCounter_EnergyMeter | Where-Object { $_.Name -like '*_PKG' } | Select-Object -First 1
$tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Where-Object { $_.Name -like '*TSZ0*' } | Select-Object -First 1
if (-not $tz) { $tz = Get-CimInstance -ClassName Win32_PerfFormattedData_Counters_ThermalZoneInformation | Sort-Object -Property HighPrecisionTemperature -Descending | Select-Object -First 1 }
$os = Get-CimInstance -ClassName Win32_OperatingSystem | Select-Object -First 1
$cpu = (Get-CimInstance -ClassName Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average
$wb = Get-CimInstance -ClassName Win32_Battery | Select-Object -First 1
[PSCustomObject]@{
  Host = $env:COMPUTERNAME
  HasBattery = [bool]($wb -ne $null)
  CpuPct = if ($cpu -ne $null) { [math]::Round([double]$cpu, 1) } else { $null }
  PkgPowerMw = if ($pkg) { $pkg.Power } else { $null }
  TempC = if ($tz -and $tz.HighPrecisionTemperature -gt 2731) { [math]::Round(($tz.HighPrecisionTemperature / 10.0) - 273.15, 1) } else { $null }
  MemUsedPct = if ($os -and $os.TotalVisibleMemorySize -gt 0) { [math]::Round((($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize) * 100.0, 1) } else { $null }
} | ConvertTo-Json -Compress
""".strip()

_PS_ENCODED = base64.b64encode(_PS_SENSORS.encode("utf-16-le")).decode("ascii")


def _run_quiet(cmd: list[str], timeout: float = 8.0) -> Optional[str]:
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    except Exception:
        pass
    return None


def read_nvidia_gpu() -> tuple[Optional[float], Optional[float], Optional[float]]:
    """Return (gpu_power_w, gpu_temp_c, gpu_util_pct) via nvidia-smi if present."""
    exe = shutil.which("nvidia-smi") or r"C:\Windows\System32\nvidia-smi.exe"
    if not Path(exe).exists():
        return None, None, None
    out = _run_quiet(
        [exe, "--query-gpu=power.draw,temperature.gpu,utilization.gpu", "--format=csv,noheader,nounits"],
        timeout=5.0,
    )
    if not out:
        return None, None, None
    first = out.splitlines()[0]
    parts = [p.strip() for p in first.split(",")]
    if len(parts) < 3:
        return None, None, None

    def _f(s: str) -> Optional[float]:
        try:
            return round(float(s), 1)
        except ValueError:
            return None

    return _f(parts[0]), _f(parts[1]), _f(parts[2])


def read_cyberpower_ups_watts() -> Optional[float]:
    """Read direct AC load watts from CyberPower PowerPanel (pwrstat) if installed."""
    candidates = [
        shutil.which("pwrstat"),
        r"C:\Program Files (x86)\CyberPower PowerPanel Personal\pwrstat.exe",
        r"C:\Program Files\CyberPower PowerPanel Personal\pwrstat.exe",
        r"C:\Program Files (x86)\CyberPower PowerPanel Business\pwrstat.exe",
        r"C:\Program Files\CyberPower PowerPanel Business\pwrstat.exe",
    ]
    exe = next((p for p in candidates if p and Path(p).exists()), None)
    if not exe:
        return None
    out = _run_quiet([exe, "-status"], timeout=5.0)
    if not out:
        return None
    # Matches e.g. "Load.................. 142 Watt(15 %)" or "Load: 142 W"
    m = re.search(r"Load[^\d\r\n]*(\d+(?:\.\d+)?)\s*(?:Watt|W\b)", out, re.IGNORECASE)
    if m:
        return round(float(m.group(1)), 1)
    return None


def sample_desktop() -> dict[str, Any]:
    raw = _run_quiet(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", _PS_ENCODED],
        timeout=10.0,
    )
    data = json.loads(raw.splitlines()[-1]) if raw else {}

    pkg_mw = data.get("PkgPowerMw")
    pkg_w = round(float(pkg_mw) / 1000.0, 1) if (pkg_mw is not None and float(pkg_mw) >= 0) else None
    temp_c = float(data["TempC"]) if data.get("TempC") is not None else None
    mem_pct = float(data["MemUsedPct"]) if data.get("MemUsedPct") is not None else None
    cpu_pct = float(data["CpuPct"]) if data.get("CpuPct") is not None else None
    has_battery = bool(data.get("HasBattery", False))
    host_name = str(data.get("Host") or socket.gethostname())

    gpu_w, gpu_temp, gpu_util = read_nvidia_gpu()
    ups_w = read_cyberpower_ups_watts()

    # If thermal zone temp is missing on desktop, fall back to GPU temp for chart continuity
    effective_temp = temp_c if (temp_c is not None and 0 < temp_c < 130) else gpu_temp

    return {
        "host": host_name,
        "cpu_pct": cpu_pct,
        "telemetry": {
            "timestamp": time.time(),
            "has_battery": has_battery,
            "power_online": True,
            "charging": False,
            "discharging": False,
            "pkg_power_w": pkg_w,
            "temp_c": effective_temp,
            "mem_used_pct": mem_pct,
            "gpu_power_w": gpu_w,
            "gpu_temp_c": gpu_temp,
            "gpu_util_pct": gpu_util,
            "wall_power_w": ups_w,
            "source": "desktop_agent",
        },
    }


def push_sample(server_url: str, host_id: str, payload: dict[str, Any]) -> None:
    body = json.dumps({"host_id": host_id, **payload}).encode("utf-8")
    req = urllib.request.Request(
        f"{server_url.rstrip('/')}/api/ingest",
        data=body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=8.0) as resp:
        resp.read()


def main() -> int:
    parser = argparse.ArgumentParser(description="Energy Meter background push agent for desktop PCs")
    parser.add_argument("--server", default="http://192.168.86.196:4757", help="Energy Meter server URL")
    parser.add_argument("--host-id", default="desktop", help="Host ID in server config (default: desktop)")
    parser.add_argument("--interval", type=int, default=15, help="Push interval in seconds (default: 15)")
    parser.add_argument("--once", action="store_true", help="Sample and push once, then exit")
    args = parser.parse_args()

    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s", "%Y-%m-%d %H:%M:%S")
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    fh = RotatingFileHandler(LOGS_DIR / f"agent-{args.host_id}.log", maxBytes=1024 * 1024, backupCount=2, encoding="utf-8")
    fh.setFormatter(fmt)
    root.addHandler(fh)
    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(fmt)
    root.addHandler(sh)

    log.info("Starting Energy Meter agent (host_id=%s, server=%s, interval=%ds)", args.host_id, args.server, args.interval)
    while True:
        try:
            sample = sample_desktop()
            push_sample(args.server, args.host_id, sample)
            t = sample["telemetry"]
            log.info(
                "[PUSH %s] cpu=%.1f%% pkg=%sW gpu=%sW(%sC) ups=%sW temp=%sC mem=%s%%",
                sample["host"],
                sample.get("cpu_pct") or 0.0,
                t.get("pkg_power_w"),
                t.get("gpu_power_w"),
                t.get("gpu_temp_c"),
                t.get("wall_power_w"),
                t.get("temp_c"),
                t.get("mem_used_pct"),
            )
        except Exception as exc:
            log.warning("Push failed: %s", exc)
        if args.once:
            return 0
        time.sleep(max(5, args.interval))


if __name__ == "__main__":
    raise SystemExit(main())
