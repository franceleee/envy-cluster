"""Unit tests for Battery Guard decision engine and telemetry parsing."""

import unittest

from battery_guard import (
    ControllerState,
    ControllerThresholds,
    WorkloadConfig,
    decide_action,
)
from telemetry import BatteryTelemetry, parse_wmi_payload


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

    def test_emergency_floor_overrides_manual_off_and_cooldown(self) -> None:
        st = ControllerState(plug_is_on=False, last_switch_ts=995.0)
        d = decide_action(
            make_telem(24.5, power_online=False),
            5.0,
            st,
            self.thresholds,
            self.workload,
            {"mode": "force_off"},
            1000.0,
        )
        self.assertEqual(d.action, "ON")
        self.assertTrue(d.emergency)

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
            },
            now=1234.0,
        )
        self.assertEqual(t.real_pct, 50.0)
        self.assertEqual(t.effective_pct, 50.0)
        self.assertEqual(t.source, "wmi_mwh")
        self.assertIsNone(t.discharge_rate_mw)


if __name__ == "__main__":
    unittest.main()
