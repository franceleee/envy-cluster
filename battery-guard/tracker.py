"""Persistent battery history, HP Battery Check parser, calibration log, and cycle efficiency metrics."""

from __future__ import annotations

import csv
import json
import re
import shutil
import socket
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Optional

BASE_DIR = Path(__file__).resolve().parent
LOGS_DIR = BASE_DIR / "logs"
HISTORY_CSV = LOGS_DIR / "history.csv"
CALIBRATIONS_PATH = LOGS_DIR / "calibrations.json"
CALIBRATION_STATE_PATH = LOGS_DIR / "calibration_state.json"
HP_CHECKS_PATH = LOGS_DIR / "hp_checks.json"
LOG_FILE = LOGS_DIR / "battery-guard.log"

HISTORY_FIELDS = [
    "timestamp",
    "iso_time",
    "real_pct",
    "os_pct",
    "remaining_mwh",
    "full_charge_mwh",
    "voltage_mv",
    "ac_online",
    "charging",
    "charge_rate_mw",
    "discharge_rate_mw",
    "cpu_pct",
    "plug_is_on",
    "workload_override",
    "mode",
    "action",
    "reason",
    "pkg_power_w",
    "temp_c",
    "mem_used_pct",
    "gpu_power_w",
    "gpu_temp_c",
    "gpu_util_pct",
    "wall_power_w",
]


def _normalize_host_id(host_id: Optional[str]) -> Optional[str]:
    if not host_id or host_id == "local":
        return None
    safe = re.sub(r"[^a-zA-Z0-9_-]+", "_", str(host_id).strip()).strip("_").lower()
    return safe or None


def host_history_path(host_id: Optional[str] = None) -> Path:
    hid = _normalize_host_id(host_id)
    return HISTORY_CSV if hid is None else (LOGS_DIR / f"history_{hid}.csv")


def host_hp_checks_path(host_id: Optional[str] = None) -> Path:
    hid = _normalize_host_id(host_id)
    return HP_CHECKS_PATH if hid is None else (LOGS_DIR / f"hp_checks_{hid}.json")


def host_calibrations_path(host_id: Optional[str] = None) -> Path:
    hid = _normalize_host_id(host_id)
    return CALIBRATIONS_PATH if hid is None else (LOGS_DIR / f"calibrations_{hid}.json")


def host_heartbeat_path(host_id: Optional[str] = None) -> Path:
    hid = _normalize_host_id(host_id)
    return (LOGS_DIR / "heartbeat.json") if hid is None else (LOGS_DIR / f"heartbeat_{hid}.json")


def ensure_history_header(host_id: Optional[str] = None) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    path = host_history_path(host_id)
    if not path.exists():
        with path.open("w", newline="", encoding="utf-8") as f:
            writer = csv.DictWriter(f, fieldnames=HISTORY_FIELDS)
            writer.writeheader()
        return

    # Upgrade legacy CSV header in-place if new telemetry columns were added.
    with path.open("r", newline="", encoding="utf-8", errors="ignore") as f:
        first_line = f.readline().strip()
    existing_cols = [c.strip() for c in first_line.split(",") if c.strip()]
    if existing_cols == HISTORY_FIELDS:
        return

    with path.open("r", newline="", encoding="utf-8", errors="ignore") as f:
        old_rows = list(csv.DictReader(f))
    tmp = path.with_suffix(".tmp")
    with tmp.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=HISTORY_FIELDS)
        writer.writeheader()
        for r in old_rows:
            writer.writerow({k: r.get(k, "") for k in HISTORY_FIELDS})
    tmp.replace(path)


def append_history(row: dict[str, Any], host_id: Optional[str] = None) -> None:
    ensure_history_header(host_id)
    path = host_history_path(host_id)
    clean = {k: row.get(k, "") for k in HISTORY_FIELDS}
    with path.open("a", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=HISTORY_FIELDS)
        writer.writerow(clean)


_LOG_LINE_RE = re.compile(
    r"^(?P<dt>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) \[INFO\] "
    r"batt=(?P<pct>[\d.]+)% \((?P<rem>\d+)/(?P<full>\d+)mWh, (?P<mv>\d+)mV, ac=(?P<ac>\w+)\) "
    r"cpu=(?P<cpu>[\d.]+)% plug=(?P<plug>\w+) -> (?P<act>\w+) \((?P<reason>.*)\)$"
)


def backfill_history_from_log() -> int:
    """One-time backfill of existing battery-guard.log lines into history.csv (1 sample/min + transitions)."""
    if HISTORY_CSV.exists() or not LOG_FILE.exists():
        return 0
    ensure_history_header()
    written = 0
    last_ts = 0.0
    last_plug = None
    with LOG_FILE.open("r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            m = _LOG_LINE_RE.match(line.strip())
            if not m:
                continue
            dt = datetime.strptime(m.group("dt"), "%Y-%m-%d %H:%M:%S")
            ts = dt.timestamp()
            plug_on = m.group("plug") == "ON"
            is_transition = last_plug is not None and plug_on != last_plug
            if not is_transition and (ts - last_ts) < 55:
                continue
            append_history(
                {
                    "timestamp": round(ts, 1),
                    "iso_time": dt.isoformat(timespec="seconds"),
                    "real_pct": float(m.group("pct")),
                    "os_pct": "",
                    "remaining_mwh": int(m.group("rem")),
                    "full_charge_mwh": int(m.group("full")),
                    "voltage_mv": int(m.group("mv")),
                    "ac_online": m.group("ac") == "True",
                    "charging": m.group("ac") == "True",
                    "charge_rate_mw": "",
                    "discharge_rate_mw": "",
                    "cpu_pct": float(m.group("cpu")),
                    "plug_is_on": plug_on,
                    "workload_override": "workload_override" in m.group("reason"),
                    "mode": "auto",
                    "action": m.group("act"),
                    "reason": m.group("reason"),
                }
            )
            last_ts = ts
            last_plug = plug_on
            written += 1
    return written


def parse_hp_check(text: str) -> dict[str, Any]:
    """Parse an HP Battery Check / HP Support Assistant report block."""
    out: dict[str, Any] = {
        "timestamp": time.time(),
        "iso_time": datetime.now().isoformat(timespec="seconds"),
    }

    def find(pattern: str) -> Optional[re.Match[str]]:
        return re.search(pattern, text, re.IGNORECASE | re.MULTILINE)

    if m := find(r"Cycle\s+count\s*:\s*(\d+)\s*(?:/\s*(\d+))?"):
        out["cycle_count"] = int(m.group(1))
        if m.group(2):
            out["rated_cycles"] = int(m.group(2))
    if m := find(r"Temperature\s*:\s*(-?\d+(?:\.\d+)?)\s*(?:°|deg)?\s*C"):
        out["temp_c"] = float(m.group(1))
    if m := find(r"Current\s*:\s*(-?\d+)\s*mA"):
        out["current_ma"] = int(m.group(1))
    if m := find(r"Terminal\s+Voltage\s*:\s*(\d+)\s*mV"):
        out["terminal_voltage_mv"] = int(m.group(1))
    if m := find(r"Design\s+Voltage\s*:\s*(\d+)\s*mV"):
        out["design_voltage_mv"] = int(m.group(1))
    if m := find(r"Design\s+Capacity\s*:\s*(\d+(?:\.\d+)?)\s*(m?WHr|mWh|Wh)"):
        val = float(m.group(1))
        unit = m.group(2).lower()
        out["design_capacity_mwh"] = int(round(val if unit.startswith("m") else val * 1000))
    if m := find(r"Full\s+Charge\s+Capacity\s*:\s*(\d+(?:\.\d+)?)\s*(m?WHr|mWh|Wh)(?:\s*\((\d+)%\))?"):
        val = float(m.group(1))
        unit = m.group(2).lower()
        out["full_charge_mwh"] = int(round(val if unit.startswith("m") else val * 1000))
        if m.group(3):
            out["hp_health_pct"] = int(m.group(3))
    if m := find(r"Remaining\s+Capacity\s*:\s*(\d+(?:\.\d+)?)\s*(m?WHr|mWh|Wh)"):
        val = float(m.group(1))
        unit = m.group(2).lower()
        out["remaining_mwh"] = int(round(val if unit.startswith("m") else val * 1000))
    if m := find(r"Adaptive\s+Battery\s+Optimizer\s*:\s*(.+)"):
        out["adaptive_optimizer"] = m.group(1).strip()
    if m := find(r"AC\s+Power\s*:\s*(Yes|No|True|False)"):
        out["ac_power"] = m.group(1).strip().lower() in ("yes", "true")
    if m := find(r"Serial\s+Number\s*:\s*(.+)"):
        out["serial_number"] = m.group(1).strip()
    if m := find(r"Manufacturer\s*:\s*(.+)"):
        out["manufacturer"] = m.group(1).strip()

    if len(out) <= 2:
        raise ValueError("Could not recognize any HP Battery Check fields in the pasted text.")
    return out


def load_json_list(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except Exception:
        return []


def save_hp_check(text: str, host_id: Optional[str] = None) -> dict[str, Any]:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    entry = parse_hp_check(text)
    path = host_hp_checks_path(host_id)
    items = load_json_list(path)
    items.append(entry)
    path.write_text(json.dumps(items, indent=2), encoding="utf-8")
    return entry


def load_calibration_state() -> Optional[dict[str, Any]]:
    if not CALIBRATION_STATE_PATH.exists():
        return None
    try:
        return json.loads(CALIBRATION_STATE_PATH.read_text(encoding="utf-8"))
    except Exception:
        return None


def save_calibration_state(state: Optional[dict[str, Any]]) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    if state is None:
        CALIBRATION_STATE_PATH.unlink(missing_ok=True)
        return
    CALIBRATION_STATE_PATH.write_text(json.dumps(state, indent=2), encoding="utf-8")


def start_calibration(floor_pct: float = 5.0, current_full_mwh: Optional[int] = None) -> dict[str, Any]:
    floor = max(0.0, min(20.0, float(floor_pct)))
    state = {
        "phase": "discharging",
        "floor_pct": floor,
        "started_at": time.time(),
        "started_iso": datetime.now().isoformat(timespec="seconds"),
        "before_full_mwh": current_full_mwh,
        "min_pct_reached": None,
        "min_voltage_mv": None,
        "max_voltage_mv": None,
        "charge_start_mwh": None,
        "settle_until": None,
    }
    save_calibration_state(state)
    return state


def record_completed_calibration(cal_state: dict[str, Any], after_full_mwh: Optional[int], end_mwh: Optional[int]) -> dict[str, Any]:
    now = time.time()
    record = {
        "started_at": cal_state.get("started_at"),
        "started_iso": cal_state.get("started_iso"),
        "finished_at": now,
        "finished_iso": datetime.now().isoformat(timespec="seconds"),
        "floor_pct": cal_state.get("floor_pct"),
        "before_full_mwh": cal_state.get("before_full_mwh"),
        "after_full_mwh": after_full_mwh,
        "min_pct_reached": cal_state.get("min_pct_reached"),
        "min_voltage_mv": cal_state.get("min_voltage_mv"),
        "max_voltage_mv": cal_state.get("max_voltage_mv"),
        "mwh_charged": (
            (end_mwh - cal_state["charge_start_mwh"])
            if (end_mwh is not None and cal_state.get("charge_start_mwh") is not None)
            else None
        ),
    }
    items = load_json_list(CALIBRATIONS_PATH)
    items.append(record)
    CALIBRATIONS_PATH.write_text(json.dumps(items, indent=2), encoding="utf-8")
    save_calibration_state(None)
    return record


def _to_float(val: Any) -> Optional[float]:
    if val in (None, ""):
        return None
    try:
        return float(val)
    except (TypeError, ValueError):
        return None


def _to_int(val: Any) -> Optional[int]:
    if val in (None, ""):
        return None
    try:
        return int(float(val))
    except (TypeError, ValueError):
        return None


def _to_bool(val: Any) -> Optional[bool]:
    if isinstance(val, bool):
        return val
    if val in (None, ""):
        return None
    s = str(val).strip().lower()
    if s in ("true", "1", "yes"):
        return True
    if s in ("false", "0", "no"):
        return False
    return None


def _shallow_wear_factor(low_pct: float, high_pct: float) -> float:
    """Rough Li-ion wear multiplier per Equivalent Full Cycle relative to 0%-100% cycling."""
    dod = max(5.0, high_pct - low_pct)
    mid = (low_pct + high_pct) / 2.0
    # Shallow mid-band cycling (e.g. 45-55%, DoD=10%, mid=50%) causes ~0.25-0.30x wear per EFC.
    # Wider or higher-voltage bands increase stress.
    dod_factor = min(1.0, 0.22 + (dod / 100.0) * 0.78)
    voltage_factor = 1.0 if mid <= 55.0 else (1.0 + ((mid - 55.0) / 45.0) * 0.8)
    return round(min(1.5, dod_factor * voltage_factor), 2)


def _remote_cfg_for_host(cfg: dict[str, Any], host_id: Optional[str]) -> dict[str, Any]:
    hid = _normalize_host_id(host_id)
    if hid is None:
        return {}
    for item in cfg.get("remote_hosts", []) or []:
        if _normalize_host_id(item.get("id") or item.get("ssh_alias")) == hid:
            return item
    return {}


def _baseline_for_host(cfg: dict[str, Any], host_id: Optional[str]) -> dict[str, Any]:
    hid = _normalize_host_id(host_id)
    if hid is None:
        return cfg.get("baseline", {}) or {}
    return (_remote_cfg_for_host(cfg, hid).get("baseline") or {})


def _host_has_battery(cfg: dict[str, Any], host_id: Optional[str]) -> bool:
    hid = _normalize_host_id(host_id)
    if hid is None:
        return bool(cfg.get("has_battery", True))
    rc = _remote_cfg_for_host(cfg, hid)
    if "has_battery" in rc:
        return bool(rc["has_battery"])
    return rc.get("device_type", "laptop") != "desktop"


def compute_metrics(
    cfg: dict[str, Any],
    max_chart_points: int = 360,
    host_id: Optional[str] = None,
) -> dict[str, Any]:
    """Compute cycle counts, float voltage, wear efficiency estimates, empirical fade, and chart series."""
    now = time.time()
    hid = _normalize_host_id(host_id)
    monitor_only = bool(cfg.get("monitor_only", False)) or (hid is not None)

    baseline = _baseline_for_host(cfg, hid)
    hp_checks = load_json_list(host_hp_checks_path(hid))
    calibrations = load_json_list(host_calibrations_path(hid))
    cal_state = load_calibration_state() if hid is None else None

    design_mwh = _to_int(baseline.get("design_capacity_mwh"))
    initial_cycles = _to_float(baseline.get("initial_cycle_count"))
    rated_cycles = _to_int(baseline.get("rated_cycles")) or 1000

    # Auto-enrich design capacity / cycle baseline from saved HP Battery Checks if not set in config.
    if hp_checks:
        if design_mwh is None:
            for hc in reversed(hp_checks):
                if hc.get("design_capacity_mwh"):
                    design_mwh = _to_int(hc["design_capacity_mwh"])
                    break
        if initial_cycles is None:
            for hc in hp_checks:
                if hc.get("cycle_count") is not None:
                    initial_cycles = float(hc["cycle_count"])
                    break
        for hc in reversed(hp_checks):
            if hc.get("rated_cycles"):
                rated_cycles = int(hc["rated_cycles"])
                break
    if initial_cycles is None:
        initial_cycles = 0.0

    th = cfg.get("thresholds", {})
    low_pct = float(th.get("low_pct", 45.0))
    high_pct = float(th.get("high_pct", 55.0))

    rows: list[dict[str, Any]] = []
    hist_path = host_history_path(hid)
    if hist_path.exists():
        with hist_path.open("r", encoding="utf-8", errors="ignore") as f:
            for r in csv.DictReader(f):
                ts = _to_float(r.get("timestamp"))
                if ts is None:
                    continue
                rows.append(
                    {
                        "ts": ts,
                        "iso": r.get("iso_time", ""),
                        "pct": _to_float(r.get("real_pct")),
                        "rem_mwh": _to_int(r.get("remaining_mwh")),
                        "full_mwh": _to_int(r.get("full_charge_mwh")),
                        "mv": _to_int(r.get("voltage_mv")),
                        "cpu": _to_float(r.get("cpu_pct")),
                        "ac": _to_bool(r.get("ac_online")),
                        "charging": _to_bool(r.get("charging")),
                        "plug": _to_bool(r.get("plug_is_on")),
                        "wl": _to_bool(r.get("workload_override")) or False,
                        "mode": r.get("mode", "auto"),
                        "action": r.get("action", ""),
                        "reason": r.get("reason", ""),
                        "pkg_power_w": _to_float(r.get("pkg_power_w")),
                        "temp_c": _to_float(r.get("temp_c")),
                        "mem_used_pct": _to_float(r.get("mem_used_pct")),
                        "gpu_power_w": _to_float(r.get("gpu_power_w")),
                        "gpu_temp_c": _to_float(r.get("gpu_temp_c")),
                        "gpu_util_pct": _to_float(r.get("gpu_util_pct")),
                        "wall_power_w": _to_float(r.get("wall_power_w")),
                    }
                )

    total_discharged_mwh = 0
    total_charged_mwh = 0
    discharged_24h_mwh = 0
    toggles_24h = 0
    transitions: list[dict[str, Any]] = []
    charge_legs_min: list[float] = []
    discharge_legs_min: list[float] = []
    voltages: list[int] = []
    float_voltages: list[int] = []
    power_24h: list[float] = []
    gpu_power_24h: list[float] = []
    wall_power_24h: list[float] = []
    temp_24h: list[float] = []
    gpu_temp_24h: list[float] = []
    mem_24h: list[float] = []
    energy_wh_24h = 0.0
    wl_samples = 0
    ac_samples_24h = 0
    total_samples_24h = 0

    prev = None
    leg_start_ts: Optional[float] = None
    leg_plug: Optional[bool] = None
    latest_full_mwh = _to_int(baseline.get("baseline_full_charge_mwh"))

    for r in rows:
        if r["full_mwh"]:
            latest_full_mwh = r["full_mwh"]
        if r["mv"]:
            voltages.append(r["mv"])
            if r["ac"] is True and (r["charging"] is False or (r["pct"] is not None and r["pct"] >= 95.0)):
                float_voltages.append(r["mv"])
        if (now - r["ts"]) <= 86400:
            total_samples_24h += 1
            if r["wl"]:
                wl_samples += 1
            if r["ac"] is True:
                ac_samples_24h += 1
            if r["pkg_power_w"] is not None:
                power_24h.append(r["pkg_power_w"])
            if r["gpu_power_w"] is not None:
                gpu_power_24h.append(r["gpu_power_w"])
            if r["wall_power_w"] is not None:
                wall_power_24h.append(r["wall_power_w"])
            if r["temp_c"] is not None:
                temp_24h.append(r["temp_c"])
            if r["gpu_temp_c"] is not None:
                gpu_temp_24h.append(r["gpu_temp_c"])
            if r["mem_used_pct"] is not None:
                mem_24h.append(r["mem_used_pct"])

        if prev is not None:
            dt_s = r["ts"] - prev["ts"]
            if 0 < dt_s < 600 and (now - r["ts"]) <= 86400 and r["pkg_power_w"] is not None and prev["pkg_power_w"] is not None:
                avg_w = (r["pkg_power_w"] + prev["pkg_power_w"]) / 2.0
                energy_wh_24h += avg_w * (dt_s / 3600.0)
            if 0 < dt_s < 3600 and r["rem_mwh"] is not None and prev["rem_mwh"] is not None:
                diff = r["rem_mwh"] - prev["rem_mwh"]
                if diff < 0:
                    total_discharged_mwh += -diff
                    if (now - r["ts"]) <= 86400:
                        discharged_24h_mwh += -diff
                elif diff > 0:
                    total_charged_mwh += diff

            if monitor_only:
                if r["ac"] is not None and prev["ac"] is not None and r["ac"] != prev["ac"]:
                    if (now - r["ts"]) <= 86400:
                        toggles_24h += 1
                    transitions.append(
                        {
                            "ts": r["ts"],
                            "iso": r["iso"],
                            "to": "AC ON" if r["ac"] else "BATTERY",
                            "pct": r["pct"],
                            "mv": r["mv"],
                            "reason": "power_change",
                        }
                    )
            elif r["plug"] is not None and prev["plug"] is not None and r["plug"] != prev["plug"]:
                if (now - r["ts"]) <= 86400:
                    toggles_24h += 1
                transitions.append(
                    {
                        "ts": r["ts"],
                        "iso": r["iso"],
                        "to": "ON" if r["plug"] else "OFF",
                        "pct": r["pct"],
                        "mv": r["mv"],
                        "reason": r["reason"],
                    }
                )
                if leg_start_ts is not None and leg_plug is not None:
                    dur_min = round((r["ts"] - leg_start_ts) / 60.0, 1)
                    if 1.0 <= dur_min <= 720.0:
                        if leg_plug:
                            charge_legs_min.append(dur_min)
                        else:
                            discharge_legs_min.append(dur_min)
                leg_start_ts = r["ts"]
                leg_plug = r["plug"]
        else:
            leg_start_ts = r["ts"]
            leg_plug = r["plug"]
        prev = r

    ref_full = latest_full_mwh or design_mwh or 44250
    tracked_efc = round(total_discharged_mwh / ref_full, 3) if ref_full > 0 else 0.0
    efc_24h = round(discharged_24h_mwh / ref_full, 3) if ref_full > 0 else 0.0
    span_days = max(1 / 24, (rows[-1]["ts"] - rows[0]["ts"]) / 86400.0) if len(rows) >= 2 else (1 / 24)
    efc_per_day = round(tracked_efc / span_days, 2) if len(rows) >= 2 else 0.0

    health_pct = round((latest_full_mwh / design_mwh) * 100.0, 2) if (latest_full_mwh and design_mwh) else None
    wear_factor = _shallow_wear_factor(low_pct, high_pct)
    effective_wear_efc = round(tracked_efc * wear_factor, 3)
    lifetime_cycles_est = round(initial_cycles + tracked_efc, 2)

    # Historical fade rate from HP baseline (e.g. 51000 -> 44250 over 365 cycles = ~0.036% / cycle)
    hist_fade_per_cycle_pct = None
    if design_mwh and latest_full_mwh and initial_cycles > 0:
        lost_pct = max(0.0, (1.0 - (latest_full_mwh / design_mwh)) * 100.0)
        hist_fade_per_cycle_pct = round(lost_pct / initial_cycles, 4)

    # Modeled efficiency projection after +100 and +300 EFC at current band vs. 0-100% / 100% float
    base_fade = hist_fade_per_cycle_pct if (hist_fade_per_cycle_pct and hist_fade_per_cycle_pct > 0.005) else 0.035
    cur_h = health_pct if health_pct is not None else 86.8
    proj_100_band = round(max(50.0, cur_h - (100.0 * base_fade * wear_factor)), 1)
    proj_100_full = round(max(50.0, cur_h - (100.0 * base_fade)), 1)
    proj_300_band = round(max(40.0, cur_h - (300.0 * base_fade * wear_factor)), 1)
    proj_300_full = round(max(40.0, cur_h - (300.0 * base_fade)), 1)

    # Empirical fade fit if we have >= 2 calibrations or >= 2 HP checks with >= 1 cycle delta
    empirical: dict[str, Any] = {
        "ready": False,
        "note": "Need 2+ calibrations (or HP checks over time) to fit your empirical fade curve.",
    }
    if len(calibrations) >= 2:
        c0, c1 = calibrations[0], calibrations[-1]
        if c0.get("after_full_mwh") and c1.get("after_full_mwh") and c1["finished_at"] > c0["finished_at"]:
            days = (c1["finished_at"] - c0["finished_at"]) / 86400.0
            delta_mwh = c1["after_full_mwh"] - c0["after_full_mwh"]
            empirical = {
                "ready": True,
                "source": "calibrations",
                "span_days": round(days, 1),
                "delta_mwh": delta_mwh,
                "mwh_per_30d": round((delta_mwh / days) * 30.0, 1) if days >= 0.5 else None,
                "note": f"Measured across {len(calibrations)} calibrations ({days:.1f} days).",
            }
    elif len(hp_checks) >= 2:
        h0, h1 = hp_checks[0], hp_checks[-1]
        if h0.get("full_charge_mwh") and h1.get("full_charge_mwh") and h1["timestamp"] > h0["timestamp"]:
            days = (h1["timestamp"] - h0["timestamp"]) / 86400.0
            c_delta = (h1.get("cycle_count", 0) or 0) - (h0.get("cycle_count", 0) or 0)
            delta_mwh = h1["full_charge_mwh"] - h0["full_charge_mwh"]
            empirical = {
                "ready": True,
                "source": "hp_checks",
                "span_days": round(days, 1),
                "cycle_delta": c_delta,
                "delta_mwh": delta_mwh,
                "note": f"Measured across {len(hp_checks)} HP checks ({days:.1f} days, +{c_delta} BMS cycles).",
            }

    # Downsample chart points evenly if history is long
    chart_rows = rows
    if len(rows) > max_chart_points:
        step = len(rows) / max_chart_points
        chart_rows = [rows[int(i * step)] for i in range(max_chart_points - 1)] + [rows[-1]]

    return {
        "host_id": hid or "local",
        "has_battery": _host_has_battery(cfg, hid),
        "monitor_only": monitor_only,
        "samples_total": len(rows),
        "span_days": round(span_days, 2),
        "design_mwh": design_mwh,
        "latest_full_mwh": latest_full_mwh,
        "health_pct": health_pct,
        "initial_cycles": initial_cycles,
        "rated_cycles": rated_cycles,
        "tracked_efc": tracked_efc,
        "efc_24h": efc_24h,
        "effective_wear_efc": effective_wear_efc,
        "lifetime_cycles_est": lifetime_cycles_est,
        "total_discharged_mwh": total_discharged_mwh,
        "total_charged_mwh": total_charged_mwh,
        "toggles_24h": toggles_24h,
        "efc_per_day": efc_per_day,
        "avg_charge_min": round(sum(charge_legs_min) / len(charge_legs_min), 1) if charge_legs_min else None,
        "avg_discharge_min": round(sum(discharge_legs_min) / len(discharge_legs_min), 1) if discharge_legs_min else None,
        "voltage_min_mv": min(voltages) if voltages else None,
        "voltage_avg_mv": round(sum(voltages) / len(voltages)) if voltages else None,
        "voltage_max_mv": max(voltages) if voltages else None,
        "voltage_float_avg_mv": round(sum(float_voltages) / len(float_voltages)) if float_voltages else None,
        "ac_pct_24h": round((ac_samples_24h / total_samples_24h) * 100.0, 1) if total_samples_24h else None,
        "power_avg_w_24h": round(sum(power_24h) / len(power_24h), 1) if power_24h else None,
        "power_max_w_24h": round(max(power_24h), 1) if power_24h else None,
        "gpu_power_avg_w_24h": round(sum(gpu_power_24h) / len(gpu_power_24h), 1) if gpu_power_24h else None,
        "gpu_power_max_w_24h": round(max(gpu_power_24h), 1) if gpu_power_24h else None,
        "wall_power_avg_w_24h": round(sum(wall_power_24h) / len(wall_power_24h), 1) if wall_power_24h else None,
        "wall_power_max_w_24h": round(max(wall_power_24h), 1) if wall_power_24h else None,
        "energy_wh_24h": round(energy_wh_24h, 1) if power_24h else None,
        "temp_avg_c_24h": round(sum(temp_24h) / len(temp_24h), 1) if temp_24h else None,
        "temp_max_c_24h": round(max(temp_24h), 1) if temp_24h else None,
        "temp_min_c_24h": round(min(temp_24h), 1) if temp_24h else None,
        "gpu_temp_avg_c_24h": round(sum(gpu_temp_24h) / len(gpu_temp_24h), 1) if gpu_temp_24h else None,
        "gpu_temp_max_c_24h": round(max(gpu_temp_24h), 1) if gpu_temp_24h else None,
        "mem_avg_pct_24h": round(sum(mem_24h) / len(mem_24h), 1) if mem_24h else None,
        "energy": compute_energy_cost(cfg, host_id=hid, range_key="all", include_points=False),
        "energy_24h": compute_energy_cost(cfg, host_id=hid, range_key="24h", include_points=False),
        "workload_override_pct_24h": round((wl_samples / total_samples_24h) * 100.0, 1) if total_samples_24h else 0.0,
        "band": {"low_pct": low_pct, "high_pct": high_pct},
        "efficiency": {
            "shallow_wear_factor": wear_factor,
            "wear_savings_pct": round((1.0 - wear_factor) * 100.0, 0),
            "hist_fade_per_cycle_pct": hist_fade_per_cycle_pct,
            "proj_health_plus_100_efc_band": proj_100_band,
            "proj_health_plus_100_efc_full": proj_100_full,
            "proj_health_plus_300_efc_band": proj_300_band,
            "proj_health_plus_300_efc_full": proj_300_full,
        },
        "empirical": empirical,
        "calibration_state": cal_state,
        "calibrations": calibrations[-10:],
        "hp_checks": hp_checks[-15:],
        "transitions": transitions[-15:],
        "chart": [
            {
                "ts": r["ts"],
                "iso": r["iso"],
                "pct": r["pct"],
                "mv": r["mv"],
                "full_mwh": r["full_mwh"],
                "cpu": r["cpu"],
                "ac": r["ac"],
                "plug": r["plug"],
                "w": r["pkg_power_w"],
                "gpu_w": r["gpu_power_w"],
                "wall_w": r["wall_power_w"],
                "temp": r["temp_c"],
                "gpu_temp": r["gpu_temp_c"],
                "mem": r["mem_used_pct"],
            }
            for r in chart_rows
        ],
    }


METRIC_SPECS: dict[str, dict[str, Any]] = {
    "pct": {"label": "Battery Charge", "column": "real_pct", "unit": "%", "scale": 1.0, "decimals": 1, "color": "#58a6ff"},
    "full_mwh": {"label": "Pack Full Capacity", "column": "full_charge_mwh", "unit": "mWh", "scale": 1.0, "decimals": 0, "color": "#3fb950"},
    "voltage_v": {"label": "Pack Voltage", "column": "voltage_mv", "unit": "V", "scale": 0.001, "decimals": 3, "color": "#d29922"},
    "wall_power_w": {"label": "Wall Power (UPS)", "column": "wall_power_w", "unit": "W", "scale": 1.0, "decimals": 1, "color": "#3fb950"},
    "pkg_power_w": {"label": "CPU Package Power", "column": "pkg_power_w", "unit": "W", "scale": 1.0, "decimals": 1, "color": "#bc8cff"},
    "gpu_power_w": {"label": "GPU Power", "column": "gpu_power_w", "unit": "W", "scale": 1.0, "decimals": 1, "color": "#f0883e"},
    "temp_c": {"label": "System Temperature", "column": "temp_c", "unit": "°C", "scale": 1.0, "decimals": 1, "color": "#f85149"},
    "gpu_temp_c": {"label": "GPU Temperature", "column": "gpu_temp_c", "unit": "°C", "scale": 1.0, "decimals": 1, "color": "#ff7b72"},
    "cpu_pct": {"label": "CPU Load", "column": "cpu_pct", "unit": "%", "scale": 1.0, "decimals": 1, "color": "#79c0ff"},
    "mem_used_pct": {"label": "RAM Usage", "column": "mem_used_pct", "unit": "%", "scale": 1.0, "decimals": 1, "color": "#56d364"},
}

_RANGE_SECONDS: dict[str, Optional[float]] = {
    "6h": 6 * 3600.0,
    "24h": 24 * 3600.0,
    "7d": 7 * 86400.0,
    "30d": 30 * 86400.0,
    "all": None,
}


def get_metric_series(
    cfg: dict[str, Any],
    host_id: Optional[str],
    metric: str,
    range_key: str = "all",
    max_points: int = 600,
) -> dict[str, Any]:
    """Return long-term time series + summary stats for a single metric on a host."""
    if metric not in METRIC_SPECS:
        raise ValueError(f"Unknown metric '{metric}'. Supported: {', '.join(METRIC_SPECS)}")
    spec = METRIC_SPECS[metric]
    hid = _normalize_host_id(host_id)
    now = time.time()
    window_s = _RANGE_SECONDS.get(range_key, None)
    cutoff = (now - window_s) if window_s is not None else None

    raw_pts: list[dict[str, Any]] = []
    hist_path = host_history_path(hid)
    col = spec["column"]
    scale = float(spec["scale"])
    dec = int(spec["decimals"])

    if hist_path.exists():
        with hist_path.open("r", encoding="utf-8", errors="ignore") as f:
            for r in csv.DictReader(f):
                ts = _to_float(r.get("timestamp"))
                val = _to_float(r.get(col))
                if ts is None or val is None:
                    continue
                if cutoff is not None and ts < cutoff:
                    continue
                scaled = round(val * scale, dec) if dec > 0 else int(round(val * scale))
                raw_pts.append({"ts": ts, "iso": r.get("iso_time", ""), "v": scaled})

    stats: dict[str, Any] = {
        "count": len(raw_pts),
        "min": None,
        "avg": None,
        "max": None,
        "first": None,
        "last": None,
        "delta": None,
        "span_hours": 0.0,
    }
    if raw_pts:
        vals = [p["v"] for p in raw_pts]
        stats["min"] = min(vals)
        stats["max"] = max(vals)
        avg_v = sum(vals) / len(vals)
        stats["avg"] = round(avg_v, dec) if dec > 0 else int(round(avg_v))
        stats["first"] = vals[0]
        stats["last"] = vals[-1]
        delta_v = vals[-1] - vals[0]
        stats["delta"] = round(delta_v, dec) if dec > 0 else int(round(delta_v))
        stats["span_hours"] = round(max(0.0, (raw_pts[-1]["ts"] - raw_pts[0]["ts"]) / 3600.0), 2)

    # Downsample while preserving first, last, and bucket min/max peaks so spikes stay visible.
    points = raw_pts
    if len(raw_pts) > max_points and max_points >= 4:
        buckets = max_points // 2
        step = len(raw_pts) / buckets
        sampled: list[dict[str, Any]] = [raw_pts[0]]
        for i in range(buckets):
            lo = int(i * step)
            hi = min(len(raw_pts), int((i + 1) * step))
            if lo >= hi:
                continue
            chunk = raw_pts[lo:hi]
            p_min = min(chunk, key=lambda p: p["v"])
            p_max = max(chunk, key=lambda p: p["v"])
            pair = sorted([p_min, p_max], key=lambda p: p["ts"])
            for p in pair:
                if p["ts"] != sampled[-1]["ts"]:
                    sampled.append(p)
        if sampled[-1]["ts"] != raw_pts[-1]["ts"]:
            sampled.append(raw_pts[-1])
        points = sampled

    # Recent/sampled table (up to 40 rows, newest first)
    if len(raw_pts) <= 40:
        table_pts = list(reversed(raw_pts))
    else:
        t_step = len(raw_pts) / 40
        table_pts = list(reversed([raw_pts[int(i * t_step)] for i in range(39)] + [raw_pts[-1]]))

    return {
        "host_id": hid or "local",
        "metric": metric,
        "range": range_key,
        "spec": {k: spec[k] for k in ("label", "unit", "decimals", "color")},
        "stats": stats,
        "points": points,
        "table": table_pts,
    }


def _safe_filename(name: str) -> str:
    cleaned = re.sub(r'[<>:"/\\|?*]+', "_", name.strip()).strip(" .")
    return cleaned or "host"


def sync_history_backups(cfg: dict[str, Any], local_host_name: Optional[str] = None) -> list[str]:
    """Copy each laptop's full history CSV into one in-place file per computer in the backup folder."""
    bcfg = cfg.get("backup") or {}
    if not bcfg.get("enabled", False):
        return []
    dir_raw = str(bcfg.get("directory") or "").strip()
    if not dir_raw:
        return []

    dest_dir = Path(dir_raw)
    # Fail softly if the drive (e.g. G:\ for Google Drive) isn't currently mounted.
    if dest_dir.anchor and not Path(dest_dir.anchor).exists():
        raise FileNotFoundError(f"Backup drive not mounted: {dest_dir.anchor}")
    dest_dir.mkdir(parents=True, exist_ok=True)

    targets: list[tuple[Optional[str], str]] = [
        ("local", str(local_host_name or cfg.get("target_host") or socket.gethostname())),
    ]
    for rc in cfg.get("remote_hosts", []) or []:
        rid = str(rc.get("id") or rc.get("ssh_alias") or "remote")
        rname = str(rc.get("name") or rid)
        hb_path = host_heartbeat_path(rid)
        if hb_path.exists():
            try:
                rhb = json.loads(hb_path.read_text(encoding="utf-8"))
                if rhb.get("host"):
                    rname = str(rhb["host"])
            except Exception:
                pass
        targets.append((rid, rname))

    synced: list[str] = []
    for hid, display_name in targets:
        src = host_history_path(hid)
        if not src.exists() or src.stat().st_size == 0:
            continue
        dst = dest_dir / f"{_safe_filename(display_name)}.csv"
        tmp = dest_dir / f".{_safe_filename(display_name)}.csv.tmp"
        shutil.copyfile(src, tmp)
        tmp.replace(dst)
        synced.append(dst.name)
    return synced


DEFAULT_ELECTRICITY_CFG: dict[str, Any] = {
    "utility": "LADWP",
    "plan": "R-1A",
    "marginal_tier": 2,
    "city_tax_pct": 10.0,
    "base_system_watts": 6.0,
    "adapter_efficiency": 0.85,
    "high_season_months": [6, 7, 8, 9],
    "rates_r1a": {
        "low_season": {"1": 0.2729, "2": 0.3315, "3": 0.3315},
        "high_season": {"1": 0.2641, "2": 0.3227, "3": 0.4097},
    },
}


def ladwp_rate_for_timestamp(
    ts: float,
    elec_cfg: Optional[dict[str, Any]] = None,
    tier_override: Optional[int] = None,
) -> tuple[float, str, float]:
    """Return (effective_usd_per_kwh, season_key, pre_tax_usd_per_kwh) for a timestamp under LADWP R-1A."""
    ec = {**DEFAULT_ELECTRICITY_CFG, **(elec_cfg or {})}
    tier = int(tier_override if tier_override in (1, 2, 3) else ec.get("marginal_tier", 2))
    tier = max(1, min(3, tier))
    high_months = set(int(m) for m in (ec.get("high_season_months") or [6, 7, 8, 9]))
    month = datetime.fromtimestamp(ts).month
    season = "high_season" if month in high_months else "low_season"
    rates = (ec.get("rates_r1a") or DEFAULT_ELECTRICITY_CFG["rates_r1a"]).get(season, {})
    base_rate = float(rates.get(str(tier), rates.get("2", 0.3315)))
    tax_mult = 1.0 + (float(ec.get("city_tax_pct", 10.0)) / 100.0)
    return round(base_rate * tax_mult, 5), season, round(base_rate, 5)


def compute_energy_cost(
    cfg: dict[str, Any],
    host_id: Optional[str] = None,
    range_key: str = "all",
    tier_override: Optional[int] = None,
    include_points: bool = True,
    max_points: int = 400,
) -> dict[str, Any]:
    """Integrate actual recorded package/GPU/UPS wall energy (Wh/kWh) and LADWP R-1A seasonal cost."""
    ec = {**DEFAULT_ELECTRICITY_CFG, **(cfg.get("electricity") or {})}
    hid = _normalize_host_id(host_id)
    rc = _remote_cfg_for_host(cfg, hid)
    tier = int(tier_override if tier_override in (1, 2, 3) else ec.get("marginal_tier", 2))
    tier = max(1, min(3, tier))
    base_w = float(rc.get("base_system_watts", ec.get("base_system_watts", 6.0)))
    eff = max(0.5, min(1.0, float(rc.get("adapter_efficiency", ec.get("adapter_efficiency", 0.85)))))

    now = time.time()
    window_s = _RANGE_SECONDS.get(range_key, None)
    cutoff = (now - window_s) if window_s is not None else None

    hist_path = host_history_path(hid)
    # tuple: (ts, iso, pkg_w, gpu_w, direct_wall_w)
    raw_rows: list[tuple[float, str, Optional[float], Optional[float], Optional[float]]] = []
    if hist_path.exists():
        with hist_path.open("r", encoding="utf-8", errors="ignore") as f:
            for r in csv.DictReader(f):
                ts = _to_float(r.get("timestamp"))
                pw = _to_float(r.get("pkg_power_w"))
                gw = _to_float(r.get("gpu_power_w"))
                ww = _to_float(r.get("wall_power_w"))
                if ts is None or (pw is None and gw is None and ww is None):
                    continue
                if cutoff is not None and ts < cutoff:
                    continue
                raw_rows.append((ts, r.get("iso_time", ""), pw, gw, ww))

    def _calc_wall(pw: Optional[float], gw: Optional[float], ww: Optional[float]) -> tuple[float, bool]:
        if ww is not None and ww > 0:
            return ww, True
        return ((pw or 0.0) + (gw or 0.0) + base_w) / eff, False

    pkg_wh = 0.0
    gpu_wh = 0.0
    wall_wh = 0.0
    cost_usd = 0.0
    high_kwh = 0.0
    low_kwh = 0.0
    high_cost = 0.0
    low_cost = 0.0
    monitored_s = 0.0
    direct_wall_samples = 0
    cum_points: list[dict[str, Any]] = []

    if raw_rows:
        t0, iso0, pw0, gw0, ww0 = raw_rows[0]
        w0, is_dir0 = _calc_wall(pw0, gw0, ww0)
        if is_dir0:
            direct_wall_samples += 1
        if include_points:
            cum_points.append({"ts": t0, "iso": iso0, "kwh": 0.0, "cost": 0.0, "wall_w": round(w0, 1)})
        for i in range(1, len(raw_rows)):
            t_prev, _, pw_prev, gw_prev, ww_prev = raw_rows[i - 1]
            t_cur, iso_cur, pw_cur, gw_cur, ww_cur = raw_rows[i]
            w_prev, _ = _calc_wall(pw_prev, gw_prev, ww_prev)
            w_cur, is_dir_cur = _calc_wall(pw_cur, gw_cur, ww_cur)
            if is_dir_cur:
                direct_wall_samples += 1
            dt_s = t_cur - t_prev
            if 0 < dt_s < 600:
                dt_h = dt_s / 3600.0
                avg_pkg_w = ((pw_prev or 0.0) + (pw_cur or 0.0)) / 2.0
                avg_gpu_w = ((gw_prev or 0.0) + (gw_cur or 0.0)) / 2.0
                avg_wall_w = (w_prev + w_cur) / 2.0
                d_wall_wh = avg_wall_w * dt_h
                d_wall_kwh = d_wall_wh / 1000.0
                eff_rate, season, _ = ladwp_rate_for_timestamp(t_cur, ec, tier_override=tier)
                d_cost = d_wall_kwh * eff_rate

                pkg_wh += avg_pkg_w * dt_h
                gpu_wh += avg_gpu_w * dt_h
                wall_wh += d_wall_wh
                cost_usd += d_cost
                monitored_s += dt_s
                if season == "high_season":
                    high_kwh += d_wall_kwh
                    high_cost += d_cost
                else:
                    low_kwh += d_wall_kwh
                    low_cost += d_cost
            if include_points:
                cum_points.append(
                    {
                        "ts": t_cur,
                        "iso": iso_cur,
                        "kwh": round(wall_wh / 1000.0, 4),
                        "cost": round(cost_usd, 4),
                        "wall_w": round(w_cur, 1),
                    }
                )

    monitored_h = monitored_s / 3600.0
    avg_pkg_w = (pkg_wh / monitored_h) if monitored_h > 0 else None
    avg_gpu_w = (gpu_wh / monitored_h) if (monitored_h > 0 and gpu_wh > 0) else None
    avg_wall_w = (wall_wh / monitored_h) if monitored_h > 0 else None
    cur_rate, cur_season, cur_base_rate = ladwp_rate_for_timestamp(now, ec, tier_override=tier)

    proj_month_kwh = round((avg_wall_w * 730.0) / 1000.0, 2) if avg_wall_w is not None else None
    proj_month_cost = round(proj_month_kwh * cur_rate, 2) if proj_month_kwh is not None else None

    if include_points and len(cum_points) > max_points:
        step = len(cum_points) / max_points
        cum_points = [cum_points[int(i * step)] for i in range(max_points - 1)] + [cum_points[-1]]

    out: dict[str, Any] = {
        "host_id": hid or "local",
        "range": range_key,
        "utility": ec.get("utility", "LADWP"),
        "plan": ec.get("plan", "R-1A"),
        "tier": tier,
        "city_tax_pct": float(ec.get("city_tax_pct", 10.0)),
        "current_season": "High Season (Jun–Sep)" if cur_season == "high_season" else "Low Season (Oct–May)",
        "current_rate_pre_tax": cur_base_rate,
        "current_rate_effective": cur_rate,
        "base_system_watts": base_w,
        "adapter_efficiency": eff,
        "direct_wall_measured": direct_wall_samples > 0,
        "samples": len(raw_rows),
        "monitored_hours": round(monitored_h, 2),
        "pkg_wh": round(pkg_wh, 1),
        "gpu_wh": round(gpu_wh, 1),
        "wall_wh": round(wall_wh, 1),
        "wall_kwh": round(wall_wh / 1000.0, 4),
        "cost_usd": round(cost_usd, 4),
        "avg_pkg_w": round(avg_pkg_w, 1) if avg_pkg_w is not None else None,
        "avg_gpu_w": round(avg_gpu_w, 1) if avg_gpu_w is not None else None,
        "avg_wall_w": round(avg_wall_w, 1) if avg_wall_w is not None else None,
        "proj_month_kwh": proj_month_kwh,
        "proj_month_cost_usd": proj_month_cost,
        "seasons": {
            "low_kwh": round(low_kwh, 4),
            "low_cost_usd": round(low_cost, 4),
            "high_kwh": round(high_kwh, 4),
            "high_cost_usd": round(high_cost, 4),
        },
    }
    if include_points:
        out["points"] = cum_points
    return out


_LAST_PUSH_HISTORY_TS: dict[str, float] = {}


def record_pushed_sample(host_id: str, payload: dict[str, Any]) -> dict[str, Any]:
    """Ingest a live telemetry push from a LAN desktop/PC (e.g. Franz-Desktop)."""
    hid = _normalize_host_id(host_id)
    if not hid:
        raise ValueError("host_id is required for pushed telemetry")
    now = time.time()
    telem = payload.get("telemetry") or {}
    host_name = str(payload.get("host") or hid)
    cpu_pct = _to_float(payload.get("cpu_pct"))
    has_battery = bool(telem.get("has_battery", False))

    hb = {
        "timestamp": now,
        "host_id": hid,
        "host": host_name,
        "monitor_only": True,
        "has_battery": has_battery,
        "online": True,
        "error": None,
        "plug_name": None,
        "plug_is_on": None,
        "cpu_pct": cpu_pct,
        "workload_override": False,
        "decision": {"action": "HOLD", "reason": "pushed_agent", "emergency": False},
        "telemetry": telem,
    }
    hb_path = host_heartbeat_path(hid)
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    tmp = hb_path.with_suffix(".tmp")
    tmp.write_text(json.dumps(hb, indent=2), encoding="utf-8")
    tmp.replace(hb_path)

    last_ts = _LAST_PUSH_HISTORY_TS.get(hid, 0.0)
    if (now - last_ts) >= 55.0:
        append_history(
            {
                "timestamp": round(now, 1),
                "iso_time": datetime.fromtimestamp(now).isoformat(timespec="seconds"),
                "real_pct": telem.get("effective_pct") if telem.get("effective_pct") is not None else "",
                "os_pct": telem.get("os_pct") if telem.get("os_pct") is not None else "",
                "remaining_mwh": telem.get("remaining_mwh") if telem.get("remaining_mwh") is not None else "",
                "full_charge_mwh": telem.get("full_charge_mwh") if telem.get("full_charge_mwh") is not None else "",
                "voltage_mv": telem.get("voltage_mv") if telem.get("voltage_mv") is not None else "",
                "ac_online": True if not has_battery else telem.get("power_online", True),
                "charging": False if not has_battery else telem.get("charging", False),
                "charge_rate_mw": telem.get("charge_rate_mw") if telem.get("charge_rate_mw") is not None else "",
                "discharge_rate_mw": telem.get("discharge_rate_mw") if telem.get("discharge_rate_mw") is not None else "",
                "cpu_pct": cpu_pct if cpu_pct is not None else "",
                "plug_is_on": "",
                "workload_override": False,
                "mode": "push",
                "action": "HOLD",
                "reason": "pushed_agent",
                "pkg_power_w": telem.get("pkg_power_w") if telem.get("pkg_power_w") is not None else "",
                "temp_c": telem.get("temp_c") if telem.get("temp_c") is not None else "",
                "mem_used_pct": telem.get("mem_used_pct") if telem.get("mem_used_pct") is not None else "",
                "gpu_power_w": telem.get("gpu_power_w") if telem.get("gpu_power_w") is not None else "",
                "gpu_temp_c": telem.get("gpu_temp_c") if telem.get("gpu_temp_c") is not None else "",
                "gpu_util_pct": telem.get("gpu_util_pct") if telem.get("gpu_util_pct") is not None else "",
                "wall_power_w": telem.get("wall_power_w") if telem.get("wall_power_w") is not None else "",
            },
            host_id=hid,
        )
        _LAST_PUSH_HISTORY_TS[hid] = now
    return hb


def compute_cluster_energy_cost(
    cfg: dict[str, Any],
    range_key: str = "all",
    tier_override: Optional[int] = None,
) -> dict[str, Any]:
    """Sum wall kWh, actual USD cost, and projected monthly cost across local + all remote hosts."""
    host_ids: list[str] = ["local"]
    for rc in cfg.get("remote_hosts", []) or []:
        rid = str(rc.get("id") or rc.get("ssh_alias") or "remote")
        host_ids.append(rid)

    per_host = [compute_energy_cost(cfg, host_id=h, range_key=range_key, tier_override=tier_override, include_points=False) for h in host_ids]
    total_kwh = sum(x["wall_kwh"] for x in per_host)
    total_cost = sum(x["cost_usd"] for x in per_host)
    proj_kwh = sum(x["proj_month_kwh"] or 0.0 for x in per_host)
    proj_cost = sum(x["proj_month_cost_usd"] or 0.0 for x in per_host)
    return {
        "hosts_count": len(per_host),
        "wall_kwh": round(total_kwh, 4),
        "cost_usd": round(total_cost, 4),
        "proj_month_kwh": round(proj_kwh, 2),
        "proj_month_cost_usd": round(proj_cost, 2),
    }
