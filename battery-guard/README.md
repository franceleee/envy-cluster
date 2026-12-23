# Battery Guard (40%–70% Smart-Plug Charge Controller)

Lightweight local-LAN background controller for **GHome WP6** (Tuya / Smart Life) smart plugs so 24/7 plugged-in HP Envy laptops keep their battery between **40% and 70%** instead of sitting at 100% under heat.

## Features
- **Local LAN control (`tinytuya`)**: No cloud dependency during normal operation once the one-time local key is extracted.
- **Real WMI battery telemetry**: Uses `root/wmi` (`BatteryStatus` + `BatteryFullChargedCapacity` + `BatteryStaticData`) for true `RemainingCapacity / FullChargedCapacity` mWh ratio and pack voltage, with `Win32_Battery` fallback.
- **45%–55% hysteresis (configurable live)**: Plug turns **OFF** at `>= 55%`, **ON** at `<= 45%`, with anti-flapping cooldown and automatic config hot-reload.
- **Workload-aware override**: Keeps the plug **ON** when sustained CPU load stays `>= 55%` for `10s` (with `180s` cooldown) so heavy builds/renders run on wall power at 100% performance regardless of battery %.
- **Dual-layer failsafe**:
  1. Arms the WP6 hardware countdown timer (DP `11` on `WP6-A-AR`, default 30 min) whenever the plug is OFF and refreshes it periodically so a frozen laptop auto-reverts to AC power.
  2. Sibling-laptop `--watchdog` mode monitors the target laptop over SSH and forces its WP6 **ON** if it goes unreachable or drops below 25%.

## Quick Start
1. Pair the GHome WP6 in the **Smart Life** (or **Tuya Smart**) app on 2.4 GHz Wi-Fi.
2. Run `.\setup-plug.ps1` to extract the local key via `tinytuya wizard` and generate gitignored `config.local.json`.
3. Dry-run once:
   ```powershell
   .\.venv\Scripts\python.exe .\battery_guard.py --once --dry-run
   ```
4. Install the background Scheduled Task + Desktop shortcut:
   ```powershell
   .\install-task.ps1
   ```
   (On the sibling laptop, run `.\install-task.ps1 -Watchdog` to enable the LAN failsafe watchdog.)

## Manual Overrides, Dashboard & Calibration
```powershell
.\status.ps1                           # live battery, health, efficiency, and WP6 state
.\status.ps1 -Dashboard                # open live web dashboard (http://127.0.0.1:4757/)
.\status.ps1 -Low 45 -High 55          # change charge band live (hot-reloads automatically)
.\status.ps1 -Action on -Minutes 120   # force AC ON for 2 hours (e.g. before travel)
.\status.ps1 -Action off               # force WP6 OFF manually (down to 5% safety floor)
.\status.ps1 -Action calibrate -Floor 5 # guided calibration: discharge to 5% -> 100% + 15m settle -> auto
.\status.ps1 -Action auto              # return to auto mode
```
