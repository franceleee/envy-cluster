"""Unit tests for Battery Guard decision engine and telemetry parsing."""

from datetime import datetime
import unittest

from battery_guard import (
    ControllerState,
    ControllerThresholds,
    WorkloadConfig,
    decide_action,
    evaluate_calibration,
)
from telemetry import BatteryTelemetry, _encode_ps_command, parse_wmi_payload
from tracker import host_heartbeat_path, host_history_path, host_hp_checks_path, ladwp_rate_for_timestamp, parse_hp_check


def make_telem(pct: float, power_online: bool = True) -> BatteryTelemetry:
    return BatteryTelemetry(
        timestamp=1000.0,
        remaining_mwh=int(pct * 450),
        full_charge_mwh=45000,
        designed_mwh=51000,
        real_pct=pct,
        os_pct=pct,
        effective_pct=pct,
        voltage_mv=12100,
        power_online=power_online,
        charging=power_online,
        discharging=not power_online,
        charge_rate_mw=None,
        discharge_rate_mw=None,
        health_pct=88.24,
        source="wmi_mwh",
    )


class BatteryGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.thresholds = ControllerThresholds(
            low_pct=40.0,
            high_pct=70.0,
            emergency_floor_pct=25.0,
            min_switch_interval_seconds=120,
        )
        self.workload = WorkloadConfig(
            cpu_override_pct=55.0,
            cpu_sustain_seconds=60,
            cpu_cooldown_seconds=180,
        )

    def test_hysteresis_band(self) -> None:
        st = ControllerState(plug_is_on=True)
        d = decide_action(make_telem(55.0), 10.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d.action, "HOLD")

        d = decide_action(make_telem(70.0), 10.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d.action, "OFF")

        st.plug_is_on = False
        d = decide_action(make_telem(40.0), 10.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d.action, "ON")

    def test_workload_override_and_cooldown(self) -> None:
        st = ControllerState(plug_is_on=False)
        # First high CPU sample starts sustain timer, does not override yet.
        d1 = decide_action(make_telem(75.0), 75.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d1.action, "OFF")
        self.assertFalse(st.workload_override)

        # After 60s of sustained load, workload override forces plug ON even at 75%.
        d2 = decide_action(make_telem(75.0), 75.0, st, self.thresholds, self.workload, None, 1061.0)
        self.assertEqual(d2.action, "ON")
        self.assertTrue(st.workload_override)

        # Brief drop in CPU keeps override active during cooldown.
        d3 = decide_action(make_telem(75.0), 15.0, st, self.thresholds, self.workload, None, 1120.0)
        self.assertEqual(d3.action, "ON")
        self.assertTrue(st.workload_override)

        # After 180s of low CPU, override clears and normal 70% cutoff resumes.
        d4 = decide_action(make_telem(75.0), 15.0, st, self.thresholds, self.workload, None, 1301.0)
        self.assertEqual(d4.action, "OFF")
        self.assertFalse(st.workload_override)

    def test_emergency_floor_overrides_auto_and_manual_off_has_5pct_safety_floor(self) -> None:
        st = ControllerState(plug_is_on=False, last_switch_ts=995.0)
        d = decide_action(
            make_telem(24.5, power_online=False),
            5.0,
            st,
            self.thresholds,
            self.workload,
            None,
            1000.0,
        )
        self.assertEqual(d.action, "ON")
        self.assertTrue(d.emergency)

        # Manual force_off allows discharging below 25% for calibration, but still enforces 5% floor.
        d_manual = decide_action(
            make_telem(18.0, power_online=False),
            5.0,
            st,
            self.thresholds,
            self.workload,
            {"mode": "force_off"},
            1000.0,
        )
        self.assertEqual(d_manual.action, "OFF")

        d_floor = decide_action(
            make_telem(4.5, power_online=False),
            5.0,
            st,
            self.thresholds,
            self.workload,
            {"mode": "force_off"},
            1000.0,
        )
        self.assertEqual(d_floor.action, "ON")
        self.assertTrue(d_floor.emergency)

    def test_guided_calibration_lifecycle(self) -> None:
        cal = {"phase": "discharging", "floor_pct": 5.0, "before_full_mwh": 44250}
        d1, cal, done1 = evaluate_calibration(cal, make_telem(40.0, False), 1000.0, settle_seconds=900)
        self.assertEqual(d1.action, "OFF")
        self.assertEqual(cal["phase"], "discharging")
        self.assertFalse(done1)

        d2, cal, done2 = evaluate_calibration(cal, make_telem(4.8, False), 2000.0, settle_seconds=900)
        self.assertEqual(d2.action, "ON")
        self.assertEqual(cal["phase"], "charging")
        self.assertFalse(done2)

        d3, cal, done3 = evaluate_calibration(cal, make_telem(99.6, True), 5000.0, settle_seconds=900)
        self.assertEqual(d3.action, "ON")
        self.assertEqual(cal["phase"], "settling")
        self.assertFalse(done3)

        d4, cal4, done4 = evaluate_calibration(cal, make_telem(100.0, True), 6000.0, settle_seconds=900)
        self.assertIsNone(d4)
        self.assertIsNone(cal4)
        self.assertTrue(done4)

    def test_hp_battery_check_parser(self) -> None:
        sample = """
        Cycle count: 365 / 1000
        Temperature: 34 °C
        Current: -1555 mA
        Terminal Voltage: 11379 mV
        Design Voltage: 11550 mV
        Design Capacity: 51 WHr
        Full Charge Capacity: 44 WHr (86%)
        Remaining Capacity: 24 WHr
        Adaptive Battery Optimizer: Enabled/Activated
        """
        parsed = parse_hp_check(sample)
        self.assertEqual(parsed["cycle_count"], 365)
        self.assertEqual(parsed["rated_cycles"], 1000)
        self.assertEqual(parsed["temp_c"], 34.0)
        self.assertEqual(parsed["current_ma"], -1555)
        self.assertEqual(parsed["design_capacity_mwh"], 51000)
        self.assertEqual(parsed["full_charge_mwh"], 44000)
        self.assertEqual(parsed["hp_health_pct"], 86)

    def test_telemetry_failure_failsafe_on(self) -> None:
        st = ControllerState(plug_is_on=False)
        d = decide_action(None, 5.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d.action, "ON")
        self.assertTrue(d.emergency)

    def test_anti_flapping_cooldown(self) -> None:
        st = ControllerState(plug_is_on=True, last_switch_ts=950.0)
        d = decide_action(make_telem(72.0), 5.0, st, self.thresholds, self.workload, None, 1000.0)
        self.assertEqual(d.action, "HOLD")

    def test_wmi_parser_uses_mwh_ratio(self) -> None:
        t = parse_wmi_payload(
            {
                "RemainingCapacity": 22390,
                "FullChargedCapacity": 44780,
                "DesignedCapacity": 51000,
                "Voltage": 11900,
                "PowerOnline": False,
                "Charging": False,
                "Discharging": True,
                "ChargeRate": 0,
                "DischargeRate": -2147483648,
                "OsPct": 52,
                "PkgPowerMw": 14500,
                "TempC": 62.4,
                "MemUsedPct": 48.2,
            },
            now=1234.0,
        )
        self.assertEqual(t.real_pct, 50.0)
        self.assertEqual(t.effective_pct, 50.0)
        self.assertEqual(t.source, "wmi_mwh")
        self.assertIsNone(t.discharge_rate_mw)
        self.assertEqual(t.pkg_power_w, 14.5)
        self.assertEqual(t.temp_c, 62.4)
        self.assertEqual(t.mem_used_pct, 48.2)

    def test_host_paths_and_ps_encoding(self) -> None:
        self.assertEqual(host_history_path(None).name, "history.csv")
        self.assertEqual(host_history_path("local").name, "history.csv")
        self.assertEqual(host_history_path("worker").name, "history_worker.csv")
        self.assertEqual(host_hp_checks_path("worker").name, "hp_checks_worker.json")
        self.assertEqual(host_heartbeat_path("worker").name, "heartbeat_worker.json")
        enc = _encode_ps_command("Write-Output 'ok'")
        self.assertTrue(len(enc) > 0 and enc.isascii())

    def test_ladwp_seasonal_rates(self) -> None:
        dec_ts = datetime(2026, 12, 24, 15, 0).timestamp()
        jul_ts = datetime(2026, 7, 15, 15, 0).timestamp()
        eff_dec, season_dec, pre_dec = ladwp_rate_for_timestamp(dec_ts, tier_override=2)
        self.assertEqual(season_dec, "low_season")
        self.assertAlmostEqual(pre_dec, 0.3315, places=4)
        self.assertAlmostEqual(eff_dec, 0.3315 * 1.10, places=4)

        eff_jul3, season_jul, pre_jul3 = ladwp_rate_for_timestamp(jul_ts, tier_override=3)
        self.assertEqual(season_jul, "high_season")
        self.assertAlmostEqual(pre_jul3, 0.4097, places=4)
        self.assertAlmostEqual(eff_jul3, 0.4097 * 1.10, places=4)


if __name__ == "__main__":
    unittest.main()
