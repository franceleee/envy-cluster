"""Local LAN Tuya/GHome WP6 smart plug controller built on tinytuya."""

from __future__ import annotations

import logging
import time
from dataclasses import dataclass
from typing import Any, Optional

import tinytuya

log = logging.getLogger("battery_guard.plug")


@dataclass
class PlugConfig:
    name: str
    device_id: str
    ip: str
    local_key: str
    version: float = 3.3
    switch_dp: int = 1
    countdown_dp: int = 11
    use_hardware_countdown: bool = True
    hardware_countdown_seconds: int = 1800

    @classmethod
    def from_dict(cls, data: dict[str, Any]) -> "PlugConfig":
        return cls(
            name=str(data.get("name", "GHome-WP6")),
            device_id=str(data["device_id"]),
            ip=str(data.get("ip", "Auto")),
            local_key=str(data["local_key"]),
            version=float(data.get("version", 3.3)),
            switch_dp=int(data.get("switch_dp", 1)),
            countdown_dp=int(data.get("countdown_dp", 11)),
            use_hardware_countdown=bool(data.get("use_hardware_countdown", True)),
            hardware_countdown_seconds=int(data.get("hardware_countdown_seconds", 1800)),
        )


class TuyaPlug:
    """Wrapper around tinytuya.OutletDevice with IP caching and countdown failsafe."""

    def __init__(self, cfg: PlugConfig, socket_timeout: float = 5.0) -> None:
        self.cfg = cfg
        self.socket_timeout = socket_timeout
        self._resolved_ip: Optional[str] = None if cfg.ip.lower() == "auto" else cfg.ip
        self._countdown_supported: bool = cfg.use_hardware_countdown
        self._device: Optional[tinytuya.OutletDevice] = None

    def _build_device(self, force_rediscover: bool = False) -> tinytuya.OutletDevice:
        if force_rediscover and self.cfg.ip.lower() == "auto":
            self._resolved_ip = None

        ip = self._resolved_ip or self.cfg.ip
        dev = tinytuya.OutletDevice(
            dev_id=self.cfg.device_id,
            address=ip,
            local_key=self.cfg.local_key,
            version=self.cfg.version,
        )
        dev.set_socketTimeout(self.socket_timeout)
        dev.set_socketRetryLimit(2)
        if getattr(dev, "address", None) and str(dev.address).lower() != "auto":
            self._resolved_ip = str(dev.address)
        self._device = dev
        return dev

    def _get_device(self) -> tinytuya.OutletDevice:
        if self._device is None:
            return self._build_device()
        return self._device

    def status(self) -> tuple[Optional[bool], dict[str, Any], dict[str, Any]]:
        """Read current plug status. Returns (is_on, dps_dict, raw_response)."""
        raw = self._call_with_retry(lambda d: d.status())
        dps = raw.get("dps", {}) if isinstance(raw, dict) else {}
        dp_key = str(self.cfg.switch_dp)
        is_on = bool(dps[dp_key]) if dp_key in dps else None
        return is_on, dps, raw

    def set_power(self, turn_on: bool) -> dict[str, Any]:
        """Turn plug ON or OFF. Manages hardware countdown auto-ON failsafe."""
        if turn_on:
            # Turn ON first, then explicitly clear countdown DP so it cannot toggle back OFF.
            raw = self._set_single_required(self.cfg.switch_dp, True)
            if self._countdown_supported:
                self._call_with_retry(lambda d: d.set_value(self.cfg.countdown_dp, 0))
            log.info("Plug '%s' -> ON (countdown cleared)", self.cfg.name)
            return raw

        # Turning OFF: set switch OFF first, then arm hardware countdown in a separate command
        # (Tuya WP6-A-AR clears countdown_dp if both are sent in one multi-DP packet).
        raw = self._set_single_required(self.cfg.switch_dp, False)
        if self._countdown_supported and self.cfg.hardware_countdown_seconds > 0:
            time.sleep(0.3)
            self.refresh_off_countdown()
            if self._countdown_supported:
                log.info(
                    "Plug '%s' -> OFF (hardware auto-ON failsafe armed for %ds on DP %d)",
                    self.cfg.name,
                    self.cfg.hardware_countdown_seconds,
                    self.cfg.countdown_dp,
                )
            else:
                log.info("Plug '%s' -> OFF", self.cfg.name)
        else:
            log.info("Plug '%s' -> OFF", self.cfg.name)
        return raw

    def refresh_off_countdown(self) -> bool:
        """Reset the hardware countdown timer while plug is OFF so it stays OFF while alive."""
        if not self._countdown_supported or self.cfg.hardware_countdown_seconds <= 0:
            return False
        raw = self._call_with_retry(
            lambda d: d.set_value(self.cfg.countdown_dp, int(self.cfg.hardware_countdown_seconds))
        )
        if isinstance(raw, dict) and raw.get("Error"):
            log.warning(
                "Hardware countdown DP %d unsupported or failed (%s); disabling hardware countdown.",
                self.cfg.countdown_dp,
                raw.get("Error"),
            )
            self._countdown_supported = False
            return False
        log.debug(
            "Refreshed hardware auto-ON countdown on '%s' to %ds",
            self.cfg.name,
            self.cfg.hardware_countdown_seconds,
        )
        return True

    def _set_single_required(self, dp: int, value: Any) -> dict[str, Any]:
        raw = self._call_with_retry(lambda d: d.set_value(dp, value))
        if isinstance(raw, dict) and raw.get("Error"):
            raise RuntimeError(f"Tuya plug '{self.cfg.name}' error on DP {dp}: {raw}")
        return raw if isinstance(raw, dict) else {"raw": raw}

    def _call_with_retry(self, fn) -> Any:
        dev = self._get_device()
        res = fn(dev)
        if isinstance(res, dict) and res.get("Error") and self.cfg.ip.lower() == "auto":
            log.warning("Plug '%s' call error (%s); re-discovering LAN IP...", self.cfg.name, res.get("Error"))
            dev = self._build_device(force_rediscover=True)
            res = fn(dev)
        return res
