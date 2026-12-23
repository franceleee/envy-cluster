"""Smart-plug 40%-70% battery charge controller with workload override and failsafe watchdog."""

from __future__ import annotations

import argparse
import json
import logging
from logging.handlers import RotatingFileHandler
import socket
import sys
import time
from collections import deque
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, Optional

from dashboard import start_dashboard_server
from plug import PlugConfig, TuyaPlug
from telemetry import BatteryTelemetry, CpuLoadSampler, read_battery_local, read_battery_ssh
from tracker import (
    append_history,
    backfill_history_from_log,
    compute_metrics,
    load_calibration_state,
    record_completed_calibration,
    save_calibration_state,
    save_hp_check,
    start_calibration,
)

BASE_DIR = Path(__file__).resolve().parent
DEFAULT_CONFIG_PATH = BASE_DIR / "config.local.json"
LOGS_DIR = BASE_DIR / "logs"
HEARTBEAT_PATH = LOGS_DIR / "heartbeat.json"
OVERRIDE_PATH = LOGS_DIR / "override.json"

log = logging.getLogger("battery_guard")


@dataclass
class ControllerThresholds:
    low_pct: float = 40.0
    high_pct: float = 70.0
    emergency_floor_pct: float = 25.0
    min_switch_interval_seconds: int = 120


@dataclass
class WorkloadConfig:
    cpu_override_pct: float = 55.0
    cpu_sustain_seconds: int = 60
    cpu_cooldown_seconds: int = 180


@dataclass
class ControllerState:
    plug_is_on: Optional[bool] = None
    last_switch_ts: float = 0.0
    last_countdown_refresh_ts: float = 0.0
    workload_override: bool = False
    high_cpu_since_ts: Optional[float] = None
    low_cpu_since_ts: Optional[float] = None


@dataclass
class Decision:
    action: str  # "ON", "OFF", "HOLD"
    reason: str
    emergency: bool = False


def load_override(path: Path = OVERRIDE_PATH, now: Optional[float] = None) -> Optional[dict[str, Any]]:
    if not path.exists():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None
    ts = time.time() if now is None else now
    expires_at = data.get("expires_at")
    if expires_at is not None and ts >= float(expires_at):
        try:
            path.unlink(missing_ok=True)
        except Exception:
            pass
        return None
    return data


def save_override(mode: str, minutes: Optional[int] = None, path: Path = OVERRIDE_PATH) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    if mode == "auto":
        path.unlink(missing_ok=True)
        return
    now = time.time()
    payload = {
        "mode": mode,
        "created_at": now,
        "expires_at": (now + minutes * 60) if minutes else None,
    }
    path.write_text(json.dumps(payload, indent=2), encoding="utf-8")


def update_workload_state(
    state: ControllerState,
    cpu_pct: float,
    cfg: WorkloadConfig,
    now: float,
) -> bool:
    """Update sustained high-CPU workload override state with hysteresis."""
    if cpu_pct >= cfg.cpu_override_pct:
        state.low_cpu_since_ts = None
        if state.high_cpu_since_ts is None:
            state.high_cpu_since_ts = now
        if not state.workload_override and (now - state.high_cpu_since_ts) >= cfg.cpu_sustain_seconds:
            state.workload_override = True
    else:
        state.high_cpu_since_ts = None
        if state.workload_override:
            if state.low_cpu_since_ts is None:
                state.low_cpu_since_ts = now
            if (now - state.low_cpu_since_ts) >= cfg.cpu_cooldown_seconds:
                state.workload_override = False
                state.low_cpu_since_ts = None
    return state.workload_override


def evaluate_calibration(
    cal_state: dict[str, Any],
    telemetry: BatteryTelemetry,
    now: float,
    settle_seconds: int = 900,
) -> tuple[Optional[Decision], Optional[dict[str, Any]], bool]:
    """Advance guided calibration state machine. Returns (decision, updated_state, completed)."""
    pct = telemetry.effective_pct
    if pct is None:
        return Decision("ON", "calibration_telemetry_failsafe", emergency=True), cal_state, False

    if cal_state.get("min_pct_reached") is None or pct < cal_state["min_pct_reached"]:
        cal_state["min_pct_reached"] = pct
    if telemetry.voltage_mv is not None:
        if cal_state.get("min_voltage_mv") is None or telemetry.voltage_mv < cal_state["min_voltage_mv"]:
            cal_state["min_voltage_mv"] = telemetry.voltage_mv
        if cal_state.get("max_voltage_mv") is None or telemetry.voltage_mv > cal_state["max_voltage_mv"]:
            cal_state["max_voltage_mv"] = telemetry.voltage_mv

    phase = cal_state.get("phase", "discharging")
    floor = float(cal_state.get("floor_pct", 5.0))

    if phase == "discharging":
        if pct <= floor:
            cal_state["phase"] = "charging"
            cal_state["charge_start_mwh"] = telemetry.remaining_mwh
            return Decision("ON", f"calibration_charging (reached {pct:.1f}% <= {floor:.0f}%)", emergency=True), cal_state, False
        return Decision("OFF", f"calibration_discharging ({pct:.1f}% -> {floor:.0f}%)"), cal_state, False

    if phase == "charging":
        full_reached = pct >= 99.5 or (telemetry.os_pct is not None and telemetry.os_pct >= 100.0 and telemetry.charging is False)
        if full_reached:
            cal_state["phase"] = "settling"
            cal_state["settle_until"] = now + settle_seconds
            return Decision("ON", f"calibration_settling ({pct:.1f}%, {settle_seconds // 60}m top-off)"), cal_state, False
        return Decision("ON", f"calibration_charging ({pct:.1f}% -> 100%)"), cal_state, False

    if phase == "settling":
        settle_until = float(cal_state.get("settle_until") or now)
        if now >= settle_until:
            return None, None, True
        rem_min = max(1, int((settle_until - now) / 60))
        return Decision("ON", f"calibration_settling ({rem_min}m left)"), cal_state, False

    return None, None, False


def decide_action(
    telemetry: Optional[BatteryTelemetry],
    cpu_pct: float,
    state: ControllerState,
    thresholds: ControllerThresholds,
    workload_cfg: WorkloadConfig,
    override: Optional[dict[str, Any]],
    now: float,
) -> Decision:
    """Pure decision engine for battery charge control + workload override + failsafes."""
    # 1. Telemetry failure -> fail-safe ON.
    if telemetry is None or telemetry.effective_pct is None:
        return Decision("ON", "telemetry_unavailable_failsafe", emergency=True)

    pct = telemetry.effective_pct

    # 2. Manual override (force_on / force_off).
    # Allow manual force_off down to 5% so the user can discharge for calibration,
    # while still keeping a hard 5% safety floor against accidental deep drain.
    if override and override.get("mode") == "force_on":
        return Decision("ON", "manual_override_force_on")
    if override and override.get("mode") == "force_off":
        if pct <= 5.0:
            return Decision("ON", f"manual_off_safety_floor ({pct:.1f}% <= 5%)", emergency=True)
        return Decision("OFF", "manual_override_force_off")

    # 3. Emergency low battery floor ALWAYS overrides auto mode.
    if pct <= thresholds.emergency_floor_pct:
        return Decision(
            "ON",
            f"emergency_floor ({pct:.1f}% <= {thresholds.emergency_floor_pct:.0f}%)",
            emergency=True,
        )

    # 4. Sustained CPU workload override -> keep plug ON so laptop doesn't throttle or cycle under load.
    busy = update_workload_state(state, cpu_pct, workload_cfg, now)
    if busy:
        return Decision("ON", f"workload_override (cpu={cpu_pct:.1f}%)")

    # 5. Normal hysteresis band (low_pct .. high_pct).
    if pct <= thresholds.low_pct:
        desired = "ON"
        reason = f"below_low_threshold ({pct:.1f}% <= {thresholds.low_pct:.0f}%)"
    elif pct >= thresholds.high_pct:
        desired = "OFF"
        reason = f"above_high_threshold ({pct:.1f}% >= {thresholds.high_pct:.0f}%)"
    else:
        return Decision("HOLD", f"in_band ({pct:.1f}% in {thresholds.low_pct:.0f}-{thresholds.high_pct:.0f}%)")

    # 6. Anti-flapping cooldown (applies only to state changes, never to emergency ON).
    target_bool = desired == "ON"
    if state.plug_is_on is not None and state.plug_is_on != target_bool:
        elapsed = now - state.last_switch_ts
        if state.last_switch_ts > 0 and elapsed < thresholds.min_switch_interval_seconds:
            return Decision(
                "HOLD",
                f"switch_cooldown ({int(elapsed)}s < {thresholds.min_switch_interval_seconds}s)",
            )

    return Decision(desired, reason)


def setup_logging(verbose: bool = False) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    level = logging.DEBUG if verbose else logging.INFO
    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s", "%Y-%m-%d %H:%M:%S")

    root = logging.getLogger()
    root.setLevel(level)
    root.handlers.clear()

    fh = RotatingFileHandler(LOGS_DIR / "battery-guard.log", maxBytes=2 * 1024 * 1024, backupCount=3, encoding="utf-8")
    fh.setFormatter(fmt)
    root.addHandler(fh)

    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(fmt)
    root.addHandler(sh)


def load_config(path: Path) -> dict[str, Any]:
    if not path.exists():
        raise FileNotFoundError(
            f"Config file not found: {path}\nRun .\\setup-plug.ps1 (or copy config.example.json to config.local.json)."
        )
    return json.loads(path.read_text(encoding="utf-8"))


def write_heartbeat(
    telemetry: Optional[BatteryTelemetry],
    cpu_pct: float,
    decision: Decision,
    state: ControllerState,
    plug_cfg: PlugConfig,
) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    payload = {
        "timestamp": time.time(),
        "host": socket.gethostname(),
        "plug_name": plug_cfg.name,
        "plug_is_on": state.plug_is_on,
        "cpu_pct": cpu_pct,
        "workload_override": state.workload_override,
        "decision": asdict(decision),
        "telemetry": telemetry.to_dict() if telemetry else None,
    }
    tmp = HEARTBEAT_PATH.with_suffix(".tmp")
    tmp.write_text(json.dumps(payload, indent=2), encoding="utf-8")
    tmp.replace(HEARTBEAT_PATH)


def parse_runtime_settings(cfg: dict[str, Any]) -> tuple[ControllerThresholds, WorkloadConfig, int, int]:
    th_raw = cfg.get("thresholds", {})
    thresholds = ControllerThresholds(
        low_pct=float(th_raw.get("low_pct", 45.0)),
        high_pct=float(th_raw.get("high_pct", 55.0)),
        emergency_floor_pct=float(th_raw.get("emergency_floor_pct", 25.0)),
        min_switch_interval_seconds=int(th_raw.get("min_switch_interval_seconds", 120)),
    )

    wl_raw = cfg.get("workload", {})
    workload_cfg = WorkloadConfig(
        cpu_override_pct=float(wl_raw.get("cpu_override_pct", 55.0)),
        cpu_sustain_seconds=int(wl_raw.get("cpu_sustain_seconds", 10)),
        cpu_cooldown_seconds=int(wl_raw.get("cpu_cooldown_seconds", 180)),
    )

    poll_raw = cfg.get("polling", {})
    interval_s = max(5, int(poll_raw.get("interval_seconds", 10)))
    refresh_s = int(poll_raw.get("countdown_refresh_seconds", 600))
    return thresholds, workload_cfg, interval_s, refresh_s


def set_charge_band(cfg_path: Path, low_pct: float, high_pct: float) -> int:
    if not (25.0 <= low_pct < high_pct <= 100.0):
        raise ValueError(f"Invalid band {low_pct}%-{high_pct}%: must satisfy 25 <= low < high <= 100")
    cfg = load_config(cfg_path)
    cfg.setdefault("thresholds", {})
    cfg["thresholds"]["low_pct"] = round(float(low_pct), 1)
    cfg["thresholds"]["high_pct"] = round(float(high_pct), 1)
    cfg_path.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
    print(f"Updated charge band in {cfg_path.name}: {low_pct:.1f}% - {high_pct:.1f}% (hot-reloads automatically)")
    return 0


def run_controller(cfg_path: Path, cfg: dict[str, Any], once: bool = False, dry_run: bool = False) -> int:
    plug_cfg = PlugConfig.from_dict(cfg["plug"])
    plug = TuyaPlug(plug_cfg)
    thresholds, workload_cfg, interval_s, refresh_s = parse_runtime_settings(cfg)
    last_cfg_mtime = cfg_path.stat().st_mtime if cfg_path.exists() else 0.0

    state = ControllerState()
    cpu_sampler = CpuLoadSampler()
    cpu_window: deque[float] = deque(maxlen=2)
    last_history_ts = 0.0
    last_logged_plug: Optional[bool] = None
    last_logged_mode: Optional[str] = None

    backfilled = backfill_history_from_log()
    if backfilled:
        log.info("Backfilled %d historical samples from battery-guard.log into history.csv", backfilled)

    if not once:
        web_port = int(cfg.get("dashboard", {}).get("port", 4757))
        start_dashboard_server(
            cfg_path=cfg_path,
            heartbeat_path=HEARTBEAT_PATH,
            load_cfg_fn=load_config,
            save_override_fn=save_override,
            set_band_fn=set_charge_band,
            port=web_port,
        )

    log.info(
        "Starting Battery Guard on %s (plug=%s, band=%.0f%%-%.0f%%, cpu_override=%.0f%%/%ds, poll=%ds, dry_run=%s)",
        socket.gethostname(),
        plug_cfg.name,
        thresholds.low_pct,
        thresholds.high_pct,
        workload_cfg.cpu_override_pct,
        workload_cfg.cpu_sustain_seconds,
        interval_s,
        dry_run,
    )

    while True:
        now = time.time()
        # Hot-reload thresholds/workload/polling if config.local.json changed on disk.
        try:
            if cfg_path.exists():
                mtime = cfg_path.stat().st_mtime
                if mtime != last_cfg_mtime:
                    new_cfg = load_config(cfg_path)
                    thresholds, workload_cfg, interval_s, refresh_s = parse_runtime_settings(new_cfg)
                    last_cfg_mtime = mtime
                    log.info(
                        "Reloaded config: band=%.0f%%-%.0f%%, cpu_override=%.0f%%/%ds, poll=%ds",
                        thresholds.low_pct,
                        thresholds.high_pct,
                        workload_cfg.cpu_override_pct,
                        workload_cfg.cpu_sustain_seconds,
                        interval_s,
                    )
        except Exception as exc:
            log.warning("Config hot-reload failed (keeping previous settings): %s", exc)
        telemetry: Optional[BatteryTelemetry] = None
        try:
            telemetry = read_battery_local()
        except Exception as exc:
            log.error("Failed to read battery telemetry: %s", exc)

        try:
            cpu_now = cpu_sampler.sample()
            cpu_window.append(cpu_now)
            cpu_avg = round(sum(cpu_window) / len(cpu_window), 1)
        except Exception as exc:
            log.warning("CPU sample failed (%s); assuming 0%%", exc)
            cpu_avg = 0.0

        # Sync actual plug state when reachable.
        try:
            is_on, _, _ = plug.status()
            if is_on is not None:
                state.plug_is_on = is_on
        except Exception as exc:
            log.warning("Could not read plug status: %s", exc)

        override = load_override(now=now)
        cal_state = load_calibration_state()
        active_mode = "auto"

        if cal_state is not None and telemetry is not None:
            active_mode = f"calibrate:{cal_state.get('phase', 'discharging')}"
            cal_decision, updated_cal, completed = evaluate_calibration(cal_state, telemetry, now)
            if completed:
                rec = record_completed_calibration(
                    cal_state,
                    after_full_mwh=telemetry.full_charge_mwh,
                    end_mwh=telemetry.remaining_mwh,
                )
                log.info(
                    "Calibration complete! FullChargeCapacity: %s -> %s mWh",
                    rec.get("before_full_mwh"),
                    rec.get("after_full_mwh"),
                )
                active_mode = "auto"
                decision = decide_action(telemetry, cpu_avg, state, thresholds, workload_cfg, override, now)
            else:
                save_calibration_state(updated_cal)
                decision = cal_decision or decide_action(telemetry, cpu_avg, state, thresholds, workload_cfg, override, now)
        else:
            if override:
                active_mode = str(override.get("mode", "override"))
            decision = decide_action(telemetry, cpu_avg, state, thresholds, workload_cfg, override, now)

        pct_str = f"{telemetry.effective_pct:.1f}%" if (telemetry and telemetry.effective_pct is not None) else "N/A"
        mwh_str = (
            f"{telemetry.remaining_mwh}/{telemetry.full_charge_mwh}mWh"
            if (telemetry and telemetry.remaining_mwh and telemetry.full_charge_mwh)
            else "N/A"
        )
        volt_str = f"{telemetry.voltage_mv}mV" if (telemetry and telemetry.voltage_mv) else "N/A"
        ac_str = str(telemetry.power_online) if telemetry else "N/A"

        log.info(
            "batt=%s (%s, %s, ac=%s) cpu=%.1f%% plug=%s -> %s (%s)",
            pct_str,
            mwh_str,
            volt_str,
            ac_str,
            cpu_avg,
            "ON" if state.plug_is_on else ("OFF" if state.plug_is_on is False else "UNKNOWN"),
            decision.action,
            decision.reason,
        )

        switched = False
        if not dry_run:
            try:
                if decision.action == "ON" and state.plug_is_on is not True:
                    plug.set_power(True)
                    state.plug_is_on = True
                    state.last_switch_ts = now
                    switched = True
                elif decision.action == "OFF" and state.plug_is_on is not False:
                    plug.set_power(False)
                    state.plug_is_on = False
                    state.last_switch_ts = now
                    state.last_countdown_refresh_ts = now
                    switched = True
                elif state.plug_is_on is False and (now - state.last_countdown_refresh_ts) >= refresh_s:
                    if plug.refresh_off_countdown():
                        state.last_countdown_refresh_ts = now
            except Exception as exc:
                log.error("Failed to command plug '%s': %s", plug_cfg.name, exc)

        # Persist structured history every 60s or on any plug/mode transition.
        if telemetry is not None and (
            switched
            or last_logged_plug != state.plug_is_on
            or last_logged_mode != active_mode
            or (now - last_history_ts) >= 60.0
        ):
            try:
                append_history(
                    {
                        "timestamp": round(now, 1),
                        "iso_time": datetime.fromtimestamp(now).isoformat(timespec="seconds"),
                        "real_pct": telemetry.effective_pct,
                        "os_pct": telemetry.os_pct,
                        "remaining_mwh": telemetry.remaining_mwh,
                        "full_charge_mwh": telemetry.full_charge_mwh,
                        "voltage_mv": telemetry.voltage_mv,
                        "ac_online": telemetry.power_online,
                        "charging": telemetry.charging,
                        "charge_rate_mw": telemetry.charge_rate_mw,
                        "discharge_rate_mw": telemetry.discharge_rate_mw,
                        "cpu_pct": cpu_avg,
                        "plug_is_on": state.plug_is_on,
                        "workload_override": state.workload_override,
                        "mode": active_mode,
                        "action": decision.action,
                        "reason": decision.reason,
                    }
                )
                last_history_ts = now
                last_logged_plug = state.plug_is_on
                last_logged_mode = active_mode
            except Exception as exc:
                log.warning("Could not append history.csv: %s", exc)

        write_heartbeat(telemetry, cpu_avg, decision, state, plug_cfg)

        if once:
            return 0
        time.sleep(interval_s)


def run_watchdog(cfg: dict[str, Any], once: bool = False, dry_run: bool = False) -> int:
    """Sibling-laptop watchdog: forces target laptop's plug ON if target goes unreachable or low."""
    wd = cfg.get("watchdog", {})
    ssh_alias = wd.get("target_ssh_alias", "worker")
    strikes_limit = int(wd.get("unreachable_strikes", 3))
    floor_pct = float(cfg.get("thresholds", {}).get("emergency_floor_pct", 25.0))
    interval_s = max(60, int(cfg.get("polling", {}).get("interval_seconds", 30)) * 2)

    plug_cfg = PlugConfig.from_dict(cfg["plug"])
    plug = TuyaPlug(plug_cfg)
    strikes = 0

    log.info(
        "Starting Battery Guard WATCHDOG on %s for '%s' (plug=%s, strikes=%d, floor=%.0f%%)",
        socket.gethostname(),
        ssh_alias,
        plug_cfg.name,
        strikes_limit,
        floor_pct,
    )

    while True:
        force_on_reason: Optional[str] = None
        try:
            telem = read_battery_ssh(ssh_alias)
            strikes = 0
            log.info(
                "Watchdog ok: %s batt=%.1f%% ac=%s voltage=%smV",
                ssh_alias,
                telem.effective_pct if telem.effective_pct is not None else -1.0,
                telem.power_online,
                telem.voltage_mv,
            )
            if telem.effective_pct is not None and telem.effective_pct <= floor_pct:
                force_on_reason = f"{ssh_alias} battery {telem.effective_pct:.1f}% <= {floor_pct:.0f}%"
        except Exception as exc:
            strikes += 1
            log.warning("Watchdog check failed for '%s' (strike %d/%d): %s", ssh_alias, strikes, strikes_limit, exc)
            if strikes >= strikes_limit:
                force_on_reason = f"{ssh_alias} unreachable for {strikes} consecutive checks"

        if force_on_reason:
            log.warning("WATCHDOG FAILSAFE TRIGGERED: %s -> forcing plug '%s' ON", force_on_reason, plug_cfg.name)
            if not dry_run:
                try:
                    plug.set_power(True)
                except Exception as exc:
                    log.error("Watchdog failed to turn plug ON: %s", exc)

        if once:
            return 0
        time.sleep(interval_s)


def show_status(cfg_path: Path) -> int:
    telem = read_battery_local()
    cpu = CpuLoadSampler().sample(0.4)
    override = load_override()

    print(f"Host:       {socket.gethostname()}")
    print(f"Battery:    {telem.effective_pct}% (OS: {telem.os_pct}%, source: {telem.source})")
    if telem.remaining_mwh and telem.full_charge_mwh:
        print(f"Capacity:   {telem.remaining_mwh} / {telem.full_charge_mwh} mWh (health: {telem.health_pct}%)")
    print(f"Voltage:    {telem.voltage_mv} mV | AC Online: {telem.power_online} | Charging: {telem.charging}")
    print(f"CPU Load:   {cpu:.1f}%")
    print(f"Override:   {override if override else 'auto'}")

    if cfg_path.exists():
        try:
            cfg = load_config(cfg_path)
            th, wl, poll_s, _ = parse_runtime_settings(cfg)
            print(f"Band:       {th.low_pct:.0f}% - {th.high_pct:.0f}% (heavy CPU >= {wl.cpu_override_pct:.0f}% for {wl.cpu_sustain_seconds}s -> AC ON, poll {poll_s}s)")
            plug = TuyaPlug(PlugConfig.from_dict(cfg["plug"]))
            is_on, dps, _ = plug.status()
            print(f"Plug:       {plug.cfg.name} ({plug._resolved_ip or plug.cfg.ip}) -> {'ON' if is_on else 'OFF'} | DPS={dps}")
            m = compute_metrics(cfg)
            if m["health_pct"] is not None:
                print(
                    f"Health:     {m['health_pct']:.1f}% ({m['latest_full_mwh']} / {m['design_mwh']} mWh) | "
                    f"Est. Cycles: {m['lifetime_cycles_est']} / {m['rated_cycles']} (+{m['tracked_efc']} EFC)"
                )
            eff = m["efficiency"]
            print(
                f"Efficiency: ~{eff['wear_savings_pct']:.0f}% less wear vs 0-100% | "
                f"+100 EFC est: {eff['proj_health_plus_100_efc_band']}% (band) vs {eff['proj_health_plus_100_efc_full']}% (full)"
            )
            print(
                f"Activity:   {m['toggles_24h']} toggles/24h | {m['efc_per_day']} EFC/day | "
                f"avg charge {m['avg_charge_min']}m / discharge {m['avg_discharge_min']}m | "
                f"dashboard http://127.0.0.1:4757/"
            )
            if m["calibration_state"]:
                cs = m["calibration_state"]
                print(f"Calibrate:  ACTIVE phase={cs['phase']} (floor {cs['floor_pct']}%, min {cs.get('min_pct_reached')}%)")
        except Exception as exc:
            print(f"Plug:       ERROR ({exc})")
    else:
        print(f"Plug:       Not configured yet ({cfg_path.name} missing)")
    return 0


def probe_plug(cfg_path: Path) -> int:
    cfg = load_config(cfg_path)
    plug = TuyaPlug(PlugConfig.from_dict(cfg["plug"]))
    is_on, dps, raw = plug.status()
    print(f"Plug:     {plug.cfg.name}")
    print(f"IP:       {plug._resolved_ip or plug.cfg.ip}")
    print(f"Version:  {plug.cfg.version}")
    print(f"Power:    {'ON' if is_on else ('OFF' if is_on is False else 'UNKNOWN')}")
    print(f"DPS:      {json.dumps(dps, indent=2)}")
    if not dps:
        print(f"Raw:      {json.dumps(raw, indent=2)}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="HP Envy Smart-Plug Battery Charge Controller (40%-70%)")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG_PATH, help="Path to config.local.json")
    parser.add_argument("--once", action="store_true", help="Run a single control/watchdog iteration and exit")
    parser.add_argument("--dry-run", action="store_true", help="Log decisions without switching the smart plug")
    parser.add_argument("--watchdog", action="store_true", help="Run in sibling-laptop watchdog mode")
    parser.add_argument("--status", action="store_true", help="Print live battery, CPU, and plug status")
    parser.add_argument("--probe", action="store_true", help="Probe configured WP6 plug and print DPS map")
    parser.add_argument("--force-on", action="store_true", help="Set manual override: keep plug ON")
    parser.add_argument("--force-off", action="store_true", help="Set manual override: keep plug OFF")
    parser.add_argument("--auto", action="store_true", help="Clear manual override and return to auto charge band")
    parser.add_argument("--set-band", nargs=2, type=float, metavar=("LOW", "HIGH"), help="Update charge band (e.g. --set-band 45 55)")
    parser.add_argument("--calibrate", action="store_true", help="Start guided calibration (discharge to floor -> 100%% -> auto)")
    parser.add_argument("--floor", type=float, default=5.0, help="Discharge floor %% for --calibrate (default 5.0)")
    parser.add_argument("--cancel-calibrate", action="store_true", help="Cancel active calibration and return to auto")
    parser.add_argument("--hp-check-file", type=Path, default=None, help="Parse and save an HP Battery Check text file")
    parser.add_argument("--minutes", type=int, default=None, help="Optional expiry in minutes for --force-on/--force-off")
    parser.add_argument("--verbose", action="store_true", help="Enable debug logging")
    args = parser.parse_args()

    if args.set_band:
        return set_charge_band(args.config, args.set_band[0], args.set_band[1])
    if args.calibrate:
        telem = None
        try:
            telem = read_battery_local()
        except Exception:
            pass
        cal = start_calibration(args.floor, current_full_mwh=telem.full_charge_mwh if telem else None)
        print(f"Calibration started: discharging to {cal['floor_pct']}%, then charging to 100% + 15m settle.")
        return 0
    if args.cancel_calibrate:
        save_calibration_state(None)
        print("Calibration cancelled: back to auto mode.")
        return 0
    if args.hp_check_file:
        entry = save_hp_check(args.hp_check_file.read_text(encoding="utf-8"))
        print(f"Saved HP Battery Check: {json.dumps(entry)}")
        return 0
    if args.force_on:
        save_override("force_on", args.minutes)
        print(f"Manual override set: force_on (minutes={args.minutes or 'indefinite'})")
        return 0
    if args.force_off:
        save_override("force_off", args.minutes)
        print(f"Manual override set: force_off (minutes={args.minutes or 'indefinite'})")
        return 0
    if args.auto:
        save_override("auto")
        print("Manual override cleared: back to auto charge band")
        return 0
    if args.status:
        return show_status(args.config)
    if args.probe:
        return probe_plug(args.config)

    setup_logging(verbose=args.verbose)
    cfg = load_config(args.config)
    if args.watchdog:
        return run_watchdog(cfg, once=args.once, dry_run=args.dry_run)
    return run_controller(args.config, cfg, once=args.once, dry_run=args.dry_run)


if __name__ == "__main__":
    raise SystemExit(main())
