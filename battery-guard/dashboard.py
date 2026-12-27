"""Local-only web dashboard for Battery Guard (127.0.0.1:4757) with dual-laptop monitoring, live charts, and HP check input."""

from __future__ import annotations

import json
import logging
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Optional
from urllib.parse import parse_qs, urlparse

from tracker import (
    compute_cluster_energy_cost,
    compute_energy_cost,
    compute_metrics,
    get_metric_series,
    host_heartbeat_path,
    record_pushed_sample,
    save_calibration_state,
    save_hp_check,
    start_calibration,
)

log = logging.getLogger("battery_guard.dashboard")

DASHBOARD_HTML = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Energy Meter</title>
<style>
  :root {
    --bg: #0d1117; --card: #161b22; --line: #30363d; --ink: #e6edf3; --soft: #8b949e;
    --blue: #58a6ff; --green: #3fb950; --amber: #d29922; --red: #f85149; --purple: #bc8cff;
  }
  * { box-sizing: border-box; margin: 0; }
  body { background: var(--bg); color: var(--ink); font: 14px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif; padding: 24px; }
  main { max-width: 1100px; margin: 0 auto; display: grid; gap: 18px; }
  .topbar { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 14px; padding-bottom: 14px; border-bottom: 1px solid var(--line); }
  .brand { display: flex; align-items: center; gap: 14px; flex-wrap: wrap; }
  h1 { font-size: 20px; font-weight: 600; letter-spacing: -.01em; }
  h2 { font-size: 15px; font-weight: 600; margin-bottom: 10px; }
  .soft { color: var(--soft); font-size: 13px; }
  .tabs { display: inline-flex; gap: 4px; background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 4px; }
  .tab { display: inline-flex; align-items: center; gap: 8px; padding: 6px 14px; border-radius: 7px; border: 1px solid transparent; background: transparent; color: var(--soft); font-size: 13px; font-weight: 600; cursor: pointer; transition: all .15s; }
  .tab:hover { color: var(--ink); background: rgba(255,255,255,.04); }
  .tab.active { background: #1f6feb; color: #fff; border-color: #388bfd; }
  .dot { width: 8px; height: 8px; border-radius: 50%; display: inline-block; flex-shrink: 0; }
  .dot.green { background: var(--green); }
  .dot.amber { background: var(--amber); }
  .dot.red { background: var(--red); }
  .tab.active .dot.green { background: #7ee787; }
  .subhead { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 10px; }
  .active-title { font-size: 16px; font-weight: 600; display: flex; align-items: center; gap: 8px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(195px, 1fr)); gap: 14px; }
  .two { display: grid; grid-template-columns: repeat(auto-fit, minmax(360px, 1fr)); gap: 16px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px 18px; }
  .card.clickable { cursor: pointer; transition: border-color .15s, transform .12s, background .15s; position: relative; }
  .card.clickable:hover { border-color: var(--blue); background: #1a212c; transform: translateY(-1px); }
  .card-head { display: flex; justify-content: space-between; align-items: center; gap: 6px; }
  .drill-hint { font-size: 11px; color: var(--blue); opacity: 0; transition: opacity .15s; white-space: nowrap; }
  .card.clickable:hover .drill-hint { opacity: 1; }
  .detail-bar { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 10px; }
  .pill-group { display: inline-flex; gap: 4px; flex-wrap: wrap; background: var(--card); border: 1px solid var(--line); border-radius: 8px; padding: 3px; }
  .pill-btn { background: transparent; border: 1px solid transparent; color: var(--soft); border-radius: 6px; padding: 4px 10px; font-size: 12px; font-weight: 600; cursor: pointer; }
  .pill-btn:hover { color: var(--ink); background: rgba(255,255,255,.04); border-color: transparent; }
  .pill-btn.active { background: #1f6feb; color: #fff; border-color: #388bfd; }
  .chart-wrap { position: relative; }
  .chart-tip { display: none; position: absolute; pointer-events: none; background: #1f242d; border: 1px solid var(--blue); border-radius: 8px; padding: 6px 10px; font-size: 12px; color: var(--ink); box-shadow: 0 8px 24px rgba(0,0,0,.5); z-index: 30; white-space: nowrap; }
  svg.tall { height: 300px; }
  .kpi { font-size: 26px; font-weight: 600; font-variant-numeric: tabular-nums; margin: 6px 0 4px; }
  .pill { display: inline-block; padding: 2px 9px; border-radius: 999px; font-size: 12px; font-weight: 600; }
  .on { background: rgba(63,185,80,.18); color: var(--green); }
  .off { background: rgba(210,153,34,.18); color: var(--amber); }
  .cal { background: rgba(188,140,255,.2); color: var(--purple); }
  .info { background: rgba(88,166,255,.18); color: var(--blue); }
  .err-pill { background: rgba(248,81,73,.18); color: var(--red); }
  .banner { background: rgba(188,140,255,.12); border: 1px solid var(--purple); border-radius: 10px; padding: 12px 16px; display: flex; justify-content: space-between; align-items: center; gap: 12px; }
  .row { display: flex; gap: 8px; flex-wrap: wrap; align-items: center; }
  button { background: #21262d; color: var(--ink); border: 1px solid var(--line); border-radius: 6px; padding: 6px 12px; cursor: pointer; font: inherit; font-size: 13px; }
  button:hover { border-color: var(--blue); }
  button.primary { background: #1f6feb; border-color: #388bfd; color: #fff; }
  button.warn { background: #6e40c9; border-color: var(--purple); color: #fff; }
  button.danger { background: #8e1519; border-color: var(--red); color: #fff; }
  input[type=number] { width: 72px; background: var(--bg); color: var(--ink); border: 1px solid var(--line); border-radius: 6px; padding: 5px 8px; font: inherit; }
  textarea { width: 100%; min-height: 110px; background: var(--bg); color: var(--ink); border: 1px solid var(--line); border-radius: 6px; padding: 8px; font: 12px/1.4 Consolas,monospace; resize: vertical; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; font-variant-numeric: tabular-nums; }
  th, td { text-align: left; padding: 7px 8px; border-bottom: 1px solid var(--line); }
  th { color: var(--soft); font-weight: 500; }
  svg { width: 100%; height: 230px; display: block; }
  .legend { display: inline-flex; gap: 14px; flex-wrap: wrap; align-items: center; font-size: 12px; color: var(--soft); }
  .legend span { display: inline-flex; align-items: center; gap: 5px; }
  .swatch { width: 10px; height: 3px; border-radius: 2px; display: inline-block; }
  .swatch.box { height: 10px; opacity: .35; }
  .msg { font-size: 13px; color: var(--green); min-height: 1.2em; }
  .err { color: var(--red); }
  .tip { position: relative; display: inline-flex; align-items: center; justify-content: center; width: 16px; height: 16px; margin-left: 5px; border-radius: 50%; background: #21262d; border: 1px solid var(--line); color: var(--soft); font-size: 11px; font-weight: 700; cursor: help; vertical-align: middle; user-select: none; }
  .tip:hover, .tip.open { color: var(--blue); border-color: var(--blue); }
  .tip .tip-box { display: none; position: absolute; bottom: calc(100% + 8px); left: 50%; transform: translateX(-50%); width: 260px; padding: 8px 10px; border-radius: 8px; background: #1f242d; border: 1px solid var(--blue); color: var(--ink); font-size: 12px; font-weight: 400; line-height: 1.45; text-align: left; z-index: 50; box-shadow: 0 8px 24px rgba(0,0,0,.45); white-space: normal; }
  .tip:hover .tip-box, .tip.open .tip-box { display: block; }
  .stat-bar { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
  .stat-chip { display: inline-flex; align-items: center; gap: 2px; background: var(--card); border: 1px solid var(--line); border-radius: 999px; padding: 3px 10px; font-size: 12px; color: var(--soft); }
  .stat-chip b { color: var(--ink); font-weight: 600; margin-right: 2px; }
</style>
</head>
<body>
<main>
  <header class="topbar">
    <div class="brand">
      <h1>Energy Meter</h1>
      <nav id="tabs" class="tabs" aria-label="Select computer"></nav>
    </div>
    <div class="row">
      <span id="mode-pill" class="pill info" style="display:none">MONITOR ONLY</span>
      <button onclick="refresh()">Refresh</button>
      <span id="plug-buttons" class="row" style="display:none">
        <button class="primary" onclick="post('/api/override', {mode:'force_on'})">Plug ON</button>
        <button class="danger" onclick="post('/api/override', {mode:'force_off'})">Plug OFF</button>
        <button onclick="post('/api/override', {mode:'force_on', minutes:120})">AC ON (2h)</button>
        <button onclick="post('/api/override', {mode:'auto'})">Auto Mode</button>
      </span>
    </div>
  </header>

  <section class="subhead">
    <div class="active-title">
      <span id="host">Loading...</span>
      <span id="status-badge"></span>
    </div>
    <div class="stat-bar" id="subtitle"></div>
  </section>

  <div id="cal-banner" class="banner" style="display:none">
    <div>
      <span class="pill cal">CALIBRATION ACTIVE</span>
      <span id="cal-text" style="margin-left:8px"></span>
    </div>
    <button class="danger" onclick="post('/api/calibrate/cancel', {})">Cancel Calibration</button>
  </div>

  <div id="overview-view" style="display:grid;gap:18px">
  <div class="grid">
    <div class="card clickable" id="card-batt-pct" onclick="openMetric('pct')">
      <div class="card-head">
        <div class="soft">Battery Charge <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Real mWh vs. OS %:</b> Calculated straight from RemainingCapacity / FullChargeCapacity in milliwatt-hours via Windows WMI, instead of Windows' smoothed taskbar percentage.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-pct">--</div>
      <div class="soft" id="k-mwh">--</div>
    </div>
    <div class="card clickable" id="card-batt-health" onclick="openMetric('full_mwh')">
      <div class="card-head">
        <div class="soft">Pack Health <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Pack Health &amp; EFC:</b> Current FullChargeCapacity divided by factory design capacity. Note: HP Adaptive Battery Optimizer can lower reported full capacity slightly while active to protect cells.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-health">--</div>
      <div class="soft" id="k-cycles">--</div>
    </div>
    <div class="card clickable" id="card-batt-volt" onclick="openMetric('voltage_v')">
      <div class="card-head">
        <div class="soft" id="k-power-label">Power &amp; Float Voltage <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Float Voltage (V):</b> Average pack voltage while plugged in at 95–100% (not charging). Lets you verify whether HP Adaptive Battery Optimizer is holding a gentler float voltage instead of pinning cells at ~13.1 V.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-plug">--</div>
      <div class="soft" id="k-volt">--</div>
    </div>
    <div class="card clickable" id="card-wall-pwr" style="display:none" onclick="openMetric('wall_power_w')">
      <div class="card-head">
        <div class="soft">Wall Power <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Total Wall Power (W):</b> Direct AC load watts from your CyberPower UPS when available, or estimated total wall draw from CPU + GPU + PSU overhead.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-wall">--</div>
      <div class="soft" id="k-wall-sub">--</div>
    </div>
    <div class="card clickable" id="card-gpu" style="display:none" onclick="openMetric('gpu_power_w')">
      <div class="card-head">
        <div class="soft">GPU Power &amp; Temp <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Discrete GPU (nvidia-smi):</b> Live GPU watts, temperature (°C), and GPU utilization %.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-gpu">--</div>
      <div class="soft" id="k-gpu-sub">--</div>
    </div>
    <div class="card clickable" onclick="openMetric('pkg_power_w')">
      <div class="card-head">
        <div class="soft" id="k-fourth-label">CPU Package Power <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Package Power (W):</b> Live CPU/SoC power draw from Windows RAPL EnergyMeter, plus 24h average, peak watts, and estimated Wh consumed over the last 24 hours.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-pwr">--</div>
      <div class="soft" id="k-pwr-sub">--</div>
    </div>
    <div class="card clickable" onclick="openMetric('temp_c')">
      <div class="card-head">
        <div class="soft">Temp &amp; System <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Thermal Zone Temp (°C):</b> Live CPU/chassis thermal sensor via Windows WMI, plus 24h avg/max temperature, CPU %, and RAM %.</span></span></div>
        <span class="drill-hint">History &rarr;</span>
      </div>
      <div class="kpi" id="k-temp">--</div>
      <div class="soft" id="k-temp-sub">--</div>
    </div>
    <div class="card clickable" onclick="openEnergyView()">
      <div class="card-head">
        <div class="soft">Energy &amp; Cost <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>LADWP R-1A Seasonal Estimate:</b> Integrates actual recorded wall watts (UPS direct or CPU+GPU+overhead) using LADWP R-1A Low/High season rates + 10% LA City tax. Click for Tier 1/2/3 &amp; cluster totals.</span></span></div>
        <span class="drill-hint">Breakdown &rarr;</span>
      </div>
      <div class="kpi" id="k-cost">--</div>
      <div class="soft" id="k-cost-sub">--</div>
    </div>
  </div>

  <div class="two" id="batt-charts-row">
    <div class="card clickable" onclick="openMetric('pct')">
      <div class="card-head" style="margin-bottom:8px">
        <h2 style="margin:0">Battery Charge (%)</h2>
        <span class="drill-hint">Full history &rarr;</span>
      </div>
      <svg id="chart-pct" viewBox="0 0 600 190" preserveAspectRatio="none" style="height:190px"></svg>
    </div>
    <div class="card clickable" onclick="openMetric('voltage_v')">
      <div class="card-head" style="margin-bottom:8px">
        <h2 style="margin:0">Pack Voltage (V)</h2>
        <span class="drill-hint">Full history &rarr;</span>
      </div>
      <svg id="chart-volt" viewBox="0 0 600 190" preserveAspectRatio="none" style="height:190px"></svg>
    </div>
  </div>

  <div class="two" id="sys-charts-row">
    <div class="card clickable" id="card-pwr-chart" onclick="openPowerChartMetric()">
      <div class="card-head" style="margin-bottom:8px">
        <h2 style="margin:0" id="pwr-chart-title">Power Draw (W)</h2>
        <div class="legend" id="pwr-chart-legend"></div>
      </div>
      <svg id="chart-pwr" viewBox="0 0 600 190" preserveAspectRatio="none" style="height:190px"></svg>
    </div>
    <div class="card clickable" onclick="openMetric('temp_c')">
      <div class="card-head" style="margin-bottom:8px">
        <h2 style="margin:0" id="temp-chart-title">Temperature (&deg;C)</h2>
        <span class="drill-hint">Full history &rarr;</span>
      </div>
      <svg id="chart-temp" viewBox="0 0 600 190" preserveAspectRatio="none" style="height:190px"></svg>
    </div>
  </div>

  <div class="two" id="batt-bottom-row">
    <div class="card" id="plug-controls-card" style="display:none">
      <h2>Charge Band &amp; Calibration <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Target Band:</b> Plug turns OFF at High % and back ON at Low %. Saving hot-reloads immediately without restarting the background service.</span></span></h2>
      <div class="row" style="margin-bottom:12px">
        <label class="soft">Low % <input id="in-low" type="number" min="25" max="95" step="1" /></label>
        <label class="soft">High % <input id="in-high" type="number" min="30" max="100" step="1" /></label>
        <button class="primary" onclick="saveBand()">Save Band (Hot-Reload)</button>
      </div>
      <div class="row" style="margin-bottom:10px">
        <label class="soft">Calibrate Floor % <input id="in-floor" type="number" min="0" max="20" step="1" value="5" /></label>
        <button class="warn" onclick="startCal()">Start Full Calibration (Floor &rarr; 100% &rarr; Auto)</button>
      </div>
      <div class="soft" id="cal-help">Discharges to the floor %, then automatically turns WP6 ON to 100% (+15 min settle) to recalibrate FullChargeCapacity, then returns to auto mode.</div>
      <div class="msg" id="action-msg" style="margin-top:8px"></div>
    </div>

    <div class="card" id="card-hp-paste">
      <h2 id="hp-title">HP Battery Check Snapshot <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>HP Battery Check &amp; BMS:</b> Paste the report from HP Support Assistant anytime to log pack Temperature (°C), hardware Cycle Count, Current (mA), Design Capacity, and Full Charge Capacity for this laptop.</span></span></h2>
      <textarea id="hp-text" placeholder="Paste your HP Battery Check text here (Cycle count, Temperature, Current, Full Charge Capacity...)"></textarea>
      <div class="row" style="margin-top:8px;justify-content:space-between">
        <span class="soft" id="empirical-note"></span>
        <button class="primary" onclick="saveHp()">Save HP Check</button>
      </div>
      <div class="msg" id="hp-msg" style="margin-top:6px"></div>
    </div>

    <div class="card" id="card-trans">
      <h2 id="trans-title">Recent Power Transitions</h2>
      <table>
        <thead><tr><th>Time</th><th>State</th><th>Batt</th><th>mV</th><th>Reason</th></tr></thead>
        <tbody id="tbl-trans"></tbody>
      </table>
    </div>
  </div>

  <div class="card" id="card-hp-table">
    <h2 id="hp-table-title">HP Battery Checks</h2>
    <table>
      <thead><tr><th>Time</th><th>Cycles</th><th>Temp</th><th>Full mWh</th><th>Design mWh</th><th>Current</th><th>Adaptive Optimizer</th></tr></thead>
      <tbody id="tbl-hp"></tbody>
    </table>
  </div>
  </div>

  <section id="detail-view" style="display:none;gap:16px">
    <div class="detail-bar">
      <div class="row">
        <button onclick="closeMetric()">&larr; Back</button>
        <h2 id="d-title" style="margin:0;font-size:17px">Metric History</h2>
      </div>
      <div class="row">
        <div class="pill-group" id="d-ranges">
          <button type="button" class="pill-btn" data-range="6h" onclick="setRange('6h')">6h</button>
          <button type="button" class="pill-btn" data-range="24h" onclick="setRange('24h')">24h</button>
          <button type="button" class="pill-btn" data-range="7d" onclick="setRange('7d')">7d</button>
          <button type="button" class="pill-btn" data-range="30d" onclick="setRange('30d')">30d</button>
          <button type="button" class="pill-btn" data-range="all" onclick="setRange('all')">All</button>
        </div>
        <button onclick="downloadSeriesCsv()">Download CSV</button>
      </div>
    </div>

    <div class="pill-group" id="d-metrics">
      <button type="button" class="pill-btn" data-metric="pct" onclick="openMetric('pct')">Charge %</button>
      <button type="button" class="pill-btn" data-metric="full_mwh" onclick="openMetric('full_mwh')">Full Capacity (mWh)</button>
      <button type="button" class="pill-btn" data-metric="voltage_v" onclick="openMetric('voltage_v')">Voltage (V)</button>
      <button type="button" class="pill-btn" data-metric="wall_power_w" onclick="openMetric('wall_power_w')">Wall/UPS (W)</button>
      <button type="button" class="pill-btn" data-metric="pkg_power_w" onclick="openMetric('pkg_power_w')">CPU Power (W)</button>
      <button type="button" class="pill-btn" data-metric="gpu_power_w" onclick="openMetric('gpu_power_w')">GPU Power (W)</button>
      <button type="button" class="pill-btn" data-metric="temp_c" onclick="openMetric('temp_c')">Temp (&deg;C)</button>
      <button type="button" class="pill-btn" data-metric="gpu_temp_c" onclick="openMetric('gpu_temp_c')">GPU Temp (&deg;C)</button>
      <button type="button" class="pill-btn" data-metric="cpu_pct" onclick="openMetric('cpu_pct')">CPU %</button>
      <button type="button" class="pill-btn" data-metric="mem_used_pct" onclick="openMetric('mem_used_pct')">RAM %</button>
    </div>

    <div class="grid">
      <div class="card">
        <div class="soft">Latest</div>
        <div class="kpi" id="d-last">--</div>
        <div class="soft" id="d-span">--</div>
      </div>
      <div class="card">
        <div class="soft">Average</div>
        <div class="kpi" id="d-avg">--</div>
        <div class="soft" id="d-count">--</div>
      </div>
      <div class="card">
        <div class="soft">Min / Max</div>
        <div class="kpi" id="d-minmax">--</div>
        <div class="soft" id="d-range-lbl">--</div>
      </div>
      <div class="card">
        <div class="soft">Change (Start &rarr; End)</div>
        <div class="kpi" id="d-delta">--</div>
        <div class="soft" id="d-start-end">--</div>
      </div>
    </div>

    <div class="card">
      <div class="chart-wrap" id="d-chart-wrap">
        <svg id="d-chart" class="tall" viewBox="0 0 1000 300" preserveAspectRatio="none"></svg>
        <div id="d-tip" class="chart-tip"></div>
      </div>
    </div>

    <div class="card">
      <h2>Recorded Samples (newest first)</h2>
      <table>
        <thead><tr><th>Date &amp; Time</th><th>Value</th></tr></thead>
        <tbody id="d-tbl"></tbody>
      </table>
    </div>
  </section>

  <section id="energy-view" style="display:none;gap:16px">
    <div class="detail-bar">
      <div class="row">
        <button onclick="closeEnergyView()">&larr; Back</button>
        <h2 id="e-title" style="margin:0;font-size:17px">Energy &amp; LADWP Cost Breakdown</h2>
      </div>
      <div class="row">
        <div class="pill-group" id="e-tiers">
          <button type="button" class="pill-btn" data-tier="1" onclick="setEnergyTier(1)">Tier 1</button>
          <button type="button" class="pill-btn" data-tier="2" onclick="setEnergyTier(2)">Tier 2</button>
          <button type="button" class="pill-btn" data-tier="3" onclick="setEnergyTier(3)">Tier 3</button>
        </div>
        <div class="pill-group" id="e-ranges">
          <button type="button" class="pill-btn" data-range="6h" onclick="setEnergyRange('6h')">6h</button>
          <button type="button" class="pill-btn" data-range="24h" onclick="setEnergyRange('24h')">24h</button>
          <button type="button" class="pill-btn" data-range="7d" onclick="setEnergyRange('7d')">7d</button>
          <button type="button" class="pill-btn" data-range="30d" onclick="setEnergyRange('30d')">30d</button>
          <button type="button" class="pill-btn" data-range="all" onclick="setEnergyRange('all')">All</button>
        </div>
      </div>
    </div>

    <div class="grid">
      <div class="card">
        <div class="soft">Est. Wall Energy Used</div>
        <div class="kpi" id="e-kwh">--</div>
        <div class="soft" id="e-pkg-wh">--</div>
      </div>
      <div class="card">
        <div class="soft">Estimated Cost (LADWP)</div>
        <div class="kpi" id="e-cost">--</div>
        <div class="soft" id="e-rate">--</div>
      </div>
      <div class="card">
        <div class="soft">Projected Monthly</div>
        <div class="kpi" id="e-proj">--</div>
        <div class="soft" id="e-proj-sub">--</div>
      </div>
      <div class="card">
        <div class="soft">Combined Cluster (All PCs)</div>
        <div class="kpi" id="e-cluster">--</div>
        <div class="soft" id="e-cluster-sub">--</div>
      </div>
    </div>

    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;flex-wrap:wrap;gap:8px">
        <h2 style="margin:0">Cumulative Wall Energy (kWh) &amp; Cost ($)</h2>
        <div class="legend">
          <span><i class="swatch" style="background:#3fb950"></i>Cumulative Cost ($)</span>
          <span><i class="swatch" style="background:#bc8cff"></i>Cumulative Energy (kWh)</span>
        </div>
      </div>
      <div class="chart-wrap">
        <svg id="e-chart" class="tall" viewBox="0 0 1000 300" preserveAspectRatio="none"></svg>
        <div id="e-tip" class="chart-tip"></div>
      </div>
    </div>

    <div class="card">
      <h2>LADWP R-1A Seasonal Breakdown &amp; Model</h2>
      <table>
        <thead><tr><th>Season</th><th>Months</th><th>Wall kWh</th><th>Est. Cost</th></tr></thead>
        <tbody id="e-tbl"></tbody>
      </table>
      <div class="soft" id="e-note" style="margin-top:10px"></div>
    </div>
  </section>
</main>
<script>
const hashParts = (location.hash || '').replace(/^#/, '').split('/');
let selectedHost = hashParts[0] || sessionStorage.getItem('bm_host') || 'local';
let activeMetric = (hashParts[1] && hashParts[1] !== 'energy') ? hashParts[1] : null;
let energyViewOpen = hashParts[1] === 'energy';
let activeRange = 'all';
let energyRange = 'all';
let energyTier = 2;
let bandLoaded = false;
let lastDetailSeries = null;

function toggleTip(ev, el) {
  ev.stopPropagation();
  const wasOpen = el.classList.contains('open');
  document.querySelectorAll('.tip.open').forEach(t => t.classList.remove('open'));
  if (!wasOpen) el.classList.add('open');
}
document.addEventListener('click', () => {
  document.querySelectorAll('.tip.open').forEach(t => t.classList.remove('open'));
});
function tipHtml(text) {
  return `<span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box">${text}</span></span>`;
}

function syncHash() {
  const suffix = energyViewOpen ? '/energy' : (activeMetric ? `/${activeMetric}` : '');
  history.replaceState(null, '', `#${selectedHost}${suffix}`);
}

function selectHost(id) {
  selectedHost = id;
  sessionStorage.setItem('bm_host', id);
  syncHash();
  document.getElementById('hp-msg').textContent = '';
  refresh();
}

function openMetric(metric) {
  energyViewOpen = false;
  activeMetric = metric;
  syncHash();
  document.getElementById('overview-view').style.display = 'none';
  document.getElementById('energy-view').style.display = 'none';
  document.getElementById('detail-view').style.display = 'grid';
  loadMetricDetail();
}

function closeMetric() {
  activeMetric = null;
  syncHash();
  document.getElementById('detail-view').style.display = 'none';
  document.getElementById('overview-view').style.display = 'grid';
  refresh();
}

function openEnergyView() {
  activeMetric = null;
  energyViewOpen = true;
  syncHash();
  document.getElementById('overview-view').style.display = 'none';
  document.getElementById('detail-view').style.display = 'none';
  document.getElementById('energy-view').style.display = 'grid';
  loadEnergyDetail();
}

function closeEnergyView() {
  energyViewOpen = false;
  syncHash();
  document.getElementById('energy-view').style.display = 'none';
  document.getElementById('overview-view').style.display = 'grid';
  refresh();
}

function setEnergyRange(r) {
  energyRange = r;
  if (energyViewOpen) loadEnergyDetail();
}

function setEnergyTier(t) {
  energyTier = t;
  if (energyViewOpen) loadEnergyDetail();
}

function renderEnergyChart(pts) {
  const svg = document.getElementById('e-chart');
  const tip = document.getElementById('e-tip');
  tip.style.display = 'none';
  if (!pts || pts.length < 2) {
    svg.innerHTML = '<text x="24" y="150" fill="#8b949e">Collecting power samples to integrate cumulative kWh &amp; cost...</text>';
    return;
  }
  const W = 1000, H = 300, padL = 62, padR = 62, padT = 18, padB = 28;
  const cw = W - padL - padR, ch = H - padT - padB;
  const t0 = pts[0].ts, t1 = Math.max(t0 + 60, pts[pts.length - 1].ts);
  const maxCost = Math.max(0.01, pts[pts.length - 1].cost * 1.1);
  const maxKwh = Math.max(0.01, pts[pts.length - 1].kwh * 1.1);
  const x = t => padL + ((t - t0) / (t1 - t0)) * cw;
  const yc = c => padT + (1 - c / maxCost) * ch;
  const yk = k => padT + (1 - k / maxKwh) * ch;

  let out = '';
  for (let i = 0; i <= 4; i++) {
    const frac = i / 4;
    const yg = padT + (1 - frac) * ch;
    out += `<line x1="${padL}" y1="${yg}" x2="${W-padR}" y2="${yg}" stroke="#30363d" stroke-dasharray="3,4" />`;
    out += `<text x="6" y="${yg+4}" fill="#3fb950" font-size="11">$${(maxCost * frac).toFixed(2)}</text>`;
    out += `<text x="${W-padR+6}" y="${yg+4}" fill="#bc8cff" font-size="10">${(maxKwh * frac).toFixed(2)} kWh</text>`;
  }
  const cPts = pts.map(p => `${x(p.ts).toFixed(1)},${yc(p.cost).toFixed(1)}`).join(' ');
  const kPts = pts.map(p => `${x(p.ts).toFixed(1)},${yk(p.kwh).toFixed(1)}`).join(' ');
  const areaPts = `${x(pts[0].ts).toFixed(1)},${(padT+ch).toFixed(1)} ${cPts} ${x(pts[pts.length-1].ts).toFixed(1)},${(padT+ch).toFixed(1)}`;
  out += `<polygon fill="#3fb950" fill-opacity="0.10" points="${areaPts}" />`;
  out += `<polyline fill="none" stroke="#bc8cff" stroke-width="1.8" stroke-dasharray="5,4" points="${kPts}" />`;
  out += `<polyline fill="none" stroke="#3fb950" stroke-width="2.4" points="${cPts}" />`;
  out += `<line id="e-xhair" x1="0" y1="${padT}" x2="0" y2="${padT+ch}" stroke="#8b949e" stroke-dasharray="3,3" style="display:none" />`;
  out += `<circle id="e-dot" cx="0" cy="0" r="4.5" fill="#3fb950" stroke="#0d1117" stroke-width="2" style="display:none" />`;

  const fmtT = ts => new Date(ts * 1000).toLocaleString([], {month:'short', day:'numeric', hour:'2-digit', minute:'2-digit'});
  out += `<text x="${padL}" y="${H-8}" fill="#8b949e" font-size="11">${fmtT(t0)}</text>`;
  out += `<text x="${W-padR}" y="${H-8}" fill="#8b949e" font-size="11" text-anchor="end">${fmtT(t1)}</text>`;
  svg.innerHTML = out;

  svg.onmousemove = ev => {
    const rect = svg.getBoundingClientRect();
    const relX = ((ev.clientX - rect.left) / rect.width) * W;
    const targetTs = t0 + Math.max(0, Math.min(1, (relX - padL) / cw)) * (t1 - t0);
    let best = pts[0], bestDist = Math.abs(pts[0].ts - targetTs);
    for (let i = 1; i < pts.length; i++) {
      const dist = Math.abs(pts[i].ts - targetTs);
      if (dist < bestDist) { bestDist = dist; best = pts[i]; }
    }
    const cx = x(best.ts), cy = yc(best.cost);
    const xh = document.getElementById('e-xhair');
    const dot = document.getElementById('e-dot');
    if (xh && dot) {
      xh.setAttribute('x1', cx); xh.setAttribute('x2', cx); xh.style.display = 'block';
      dot.setAttribute('cx', cx); dot.setAttribute('cy', cy); dot.style.display = 'block';
    }
    tip.innerHTML = `<b>$${best.cost.toFixed(3)}</b> · ${best.kwh.toFixed(3)} kWh<br><span class="soft">${fmtT(best.ts)} · ${best.wall_w} W wall</span>`;
    tip.style.display = 'block';
    const px = (cx / W) * rect.width;
    const py = (cy / H) * rect.height;
    tip.style.left = `${Math.min(rect.width - 180, Math.max(8, px + 12))}px`;
    tip.style.top = `${Math.max(8, py - 42)}px`;
  };
  svg.onmouseleave = () => {
    tip.style.display = 'none';
    const xh = document.getElementById('e-xhair');
    const dot = document.getElementById('e-dot');
    if (xh) xh.style.display = 'none';
    if (dot) dot.style.display = 'none';
  };
}

async function loadEnergyDetail() {
  if (!energyViewOpen) return;
  document.querySelectorAll('#e-ranges .pill-btn').forEach(b => b.classList.toggle('active', b.dataset.range === energyRange));
  document.querySelectorAll('#e-tiers .pill-btn').forEach(b => b.classList.toggle('active', Number(b.dataset.tier) === energyTier));

  const r = await fetch(`/api/energy?host=${encodeURIComponent(selectedHost)}&range=${encodeURIComponent(energyRange)}&tier=${energyTier}`);
  const d = await r.json();
  if (!r.ok) return;
  const e = d.energy;
  const cl = d.cluster;

  document.getElementById('e-title').textContent = `Energy & ${e.utility} ${e.plan} Cost (Tier ${e.tier})`;
  document.getElementById('e-kwh').textContent = `${e.wall_kwh.toFixed(3)} kWh`;
  document.getElementById('e-pkg-wh').textContent = `CPU Pkg: ${e.pkg_wh.toFixed(1)} Wh · Wall: ${e.wall_wh.toFixed(1)} Wh (${e.monitored_hours}h monitored)`;
  document.getElementById('e-cost').textContent = `$${e.cost_usd.toFixed(3)}`;
  document.getElementById('e-rate').textContent = `${e.current_season} · $${e.current_rate_effective.toFixed(3)}/kWh (incl. ${e.city_tax_pct}% LA tax)`;
  document.getElementById('e-proj').textContent = e.proj_month_cost_usd != null ? `$${e.proj_month_cost_usd.toFixed(2)} / mo` : '--';
  document.getElementById('e-proj-sub').textContent = e.proj_month_kwh != null ? `${e.proj_month_kwh.toFixed(1)} kWh/mo · avg ${e.avg_wall_w} W wall (${e.avg_pkg_w} W pkg)` : 'Collecting samples...';
  document.getElementById('e-cluster').textContent = `$${cl.proj_month_cost_usd.toFixed(2)} / mo`;
  document.getElementById('e-cluster-sub').textContent = `Recorded (${energyRange}): ${cl.wall_kwh.toFixed(3)} kWh ($${cl.cost_usd.toFixed(3)}) across ${cl.hosts_count} laptops`;

  renderEnergyChart(e.points);

  const s = e.seasons || {};
  document.getElementById('e-tbl').innerHTML = [
    `<tr><td><b>Low Season</b></td><td>Oct 1 – May 31</td><td>${(s.low_kwh || 0).toFixed(4)} kWh</td><td><b>$${(s.low_cost_usd || 0).toFixed(4)}</b></td></tr>`,
    `<tr><td><b>High Season</b></td><td>Jun 1 – Sep 30</td><td>${(s.high_kwh || 0).toFixed(4)} kWh</td><td><b>$${(s.high_cost_usd || 0).toFixed(4)}</b></td></tr>`,
  ].join('');
  document.getElementById('e-note').textContent = `Wall power model: (RAPL Package W + ${e.base_system_watts} W board/screen/SSD overhead) ÷ ${Math.round(e.adapter_efficiency * 100)}% adapter efficiency. Pre-tax ${e.utility} ${e.plan} Tier ${e.tier} rate: $${e.current_rate_pre_tax.toFixed(4)}/kWh + ${e.city_tax_pct}% LA City tax = $${e.current_rate_effective.toFixed(4)}/kWh.`;
}

function setRange(r) {
  activeRange = r;
  if (activeMetric) loadMetricDetail();
}

function downloadSeriesCsv() {
  if (!activeMetric) return;
  window.location.href = `/api/series.csv?host=${encodeURIComponent(selectedHost)}&metric=${encodeURIComponent(activeMetric)}&range=${encodeURIComponent(activeRange)}`;
}

function fmtVal(v, spec) {
  if (v == null) return '--';
  const num = spec.decimals > 0 ? Number(v).toFixed(spec.decimals) : Number(v).toLocaleString();
  return `${num} ${spec.unit}`.trim();
}

function renderDetailChart(pts, spec) {
  const svg = document.getElementById('d-chart');
  const tip = document.getElementById('d-tip');
  tip.style.display = 'none';
  if (!pts || pts.length < 2) {
    svg.innerHTML = '<text x="24" y="150" fill="#8b949e">Not enough recorded samples yet for this time range.</text>';
    return;
  }
  const W = 1000, H = 300, padL = 62, padR = 18, padT = 18, padB = 28;
  const cw = W - padL - padR, ch = H - padT - padB;
  const t0 = pts[0].ts, t1 = Math.max(t0 + 60, pts[pts.length - 1].ts);
  const vals = pts.map(p => p.v);
  let vMin = Math.min(...vals), vMax = Math.max(...vals);
  if (vMax === vMin) {
    const pad = Math.max(1, Math.abs(vMax) * 0.05);
    vMin -= pad; vMax += pad;
  } else {
    const pad = (vMax - vMin) * 0.08;
    vMin -= pad; vMax += pad;
  }
  const x = t => padL + ((t - t0) / (t1 - t0)) * cw;
  const y = v => padT + (1 - (v - vMin) / (vMax - vMin)) * ch;

  let out = '';
  for (let i = 0; i <= 4; i++) {
    const frac = i / 4;
    const val = vMin + (vMax - vMin) * frac;
    const yg = padT + (1 - frac) * ch;
    out += `<line x1="${padL}" y1="${yg}" x2="${W-padR}" y2="${yg}" stroke="#30363d" stroke-dasharray="3,4" />`;
    const lbl = spec.decimals > 0 ? val.toFixed(spec.decimals) : Math.round(val).toLocaleString();
    out += `<text x="6" y="${yg+4}" fill="#8b949e" font-size="11">${lbl}</text>`;
  }
  const linePts = pts.map(p => `${x(p.ts).toFixed(1)},${y(p.v).toFixed(1)}`).join(' ');
  const areaPts = `${x(pts[0].ts).toFixed(1)},${(padT+ch).toFixed(1)} ${linePts} ${x(pts[pts.length-1].ts).toFixed(1)},${(padT+ch).toFixed(1)}`;
  out += `<polygon fill="${spec.color}" fill-opacity="0.12" points="${areaPts}" />`;
  out += `<polyline fill="none" stroke="${spec.color}" stroke-width="2.4" points="${linePts}" />`;
  out += `<line id="d-xhair" x1="0" y1="${padT}" x2="0" y2="${padT+ch}" stroke="#8b949e" stroke-dasharray="3,3" style="display:none" />`;
  out += `<circle id="d-dot" cx="0" cy="0" r="4.5" fill="${spec.color}" stroke="#0d1117" stroke-width="2" style="display:none" />`;

  const spanH = (t1 - t0) / 3600;
  const fmtT = ts => {
    const dt = new Date(ts * 1000);
    return spanH > 30
      ? dt.toLocaleDateString([], {month:'short', day:'numeric'}) + ' ' + dt.toLocaleTimeString([], {hour:'2-digit', minute:'2-digit'})
      : dt.toLocaleTimeString([], {hour:'2-digit', minute:'2-digit'});
  };
  out += `<text x="${padL}" y="${H-8}" fill="#8b949e" font-size="11">${fmtT(t0)}</text>`;
  out += `<text x="${W-padR}" y="${H-8}" fill="#8b949e" font-size="11" text-anchor="end">${fmtT(t1)}</text>`;
  svg.innerHTML = out;

  svg.onmousemove = ev => {
    const rect = svg.getBoundingClientRect();
    const relX = ((ev.clientX - rect.left) / rect.width) * W;
    const targetTs = t0 + Math.max(0, Math.min(1, (relX - padL) / cw)) * (t1 - t0);
    let best = pts[0], bestDist = Math.abs(pts[0].ts - targetTs);
    for (let i = 1; i < pts.length; i++) {
      const dist = Math.abs(pts[i].ts - targetTs);
      if (dist < bestDist) { bestDist = dist; best = pts[i]; }
    }
    const cx = x(best.ts), cy = y(best.v);
    const xh = document.getElementById('d-xhair');
    const dot = document.getElementById('d-dot');
    if (xh && dot) {
      xh.setAttribute('x1', cx); xh.setAttribute('x2', cx); xh.style.display = 'block';
      dot.setAttribute('cx', cx); dot.setAttribute('cy', cy); dot.style.display = 'block';
    }
    const dt = new Date(best.ts * 1000).toLocaleString([], {month:'short', day:'numeric', hour:'2-digit', minute:'2-digit'});
    tip.innerHTML = `<b>${fmtVal(best.v, spec)}</b><br><span class="soft">${dt}</span>`;
    tip.style.display = 'block';
    const px = (cx / W) * rect.width;
    const py = (cy / H) * rect.height;
    tip.style.left = `${Math.min(rect.width - 150, Math.max(8, px + 12))}px`;
    tip.style.top = `${Math.max(8, py - 38)}px`;
  };
  svg.onmouseleave = () => {
    tip.style.display = 'none';
    const xh = document.getElementById('d-xhair');
    const dot = document.getElementById('d-dot');
    if (xh) xh.style.display = 'none';
    if (dot) dot.style.display = 'none';
  };
}

async function loadMetricDetail() {
  if (!activeMetric) return;
  document.querySelectorAll('#d-metrics .pill-btn').forEach(b => b.classList.toggle('active', b.dataset.metric === activeMetric));
  document.querySelectorAll('#d-ranges .pill-btn').forEach(b => b.classList.toggle('active', b.dataset.range === activeRange));

  const r = await fetch(`/api/series?host=${encodeURIComponent(selectedHost)}&metric=${encodeURIComponent(activeMetric)}&range=${encodeURIComponent(activeRange)}`);
  const d = await r.json();
  if (!r.ok) return;
  lastDetailSeries = d;
  const spec = d.spec;
  const st = d.stats;

  document.getElementById('d-title').textContent = `${spec.label} — Long-Term Recording`;
  document.getElementById('d-last').textContent = fmtVal(st.last, spec);
  document.getElementById('d-span').textContent = st.span_hours >= 48 ? `Span: ${(st.span_hours/24).toFixed(1)} days` : `Span: ${st.span_hours} hours`;
  document.getElementById('d-avg').textContent = fmtVal(st.avg, spec);
  document.getElementById('d-count').textContent = `${st.count.toLocaleString()} recorded samples`;
  document.getElementById('d-minmax').textContent = st.min != null ? `${fmtVal(st.min, spec)} / ${fmtVal(st.max, spec)}` : '--';
  document.getElementById('d-range-lbl').textContent = `Window: ${activeRange.toUpperCase()}`;
  const sign = st.delta > 0 ? '+' : '';
  document.getElementById('d-delta').textContent = st.delta != null ? `${sign}${fmtVal(st.delta, spec)}` : '--';
  document.getElementById('d-start-end').textContent = st.first != null ? `${fmtVal(st.first, spec)} → ${fmtVal(st.last, spec)}` : '--';

  renderDetailChart(d.points, spec);

  const rows = (d.table || []).map(p =>
    `<tr><td>${(p.iso || '').replace('T', ' ')}</td><td><b>${fmtVal(p.v, spec)}</b></td></tr>`
  ).join('');
  document.getElementById('d-tbl').innerHTML = rows || '<tr><td colspan="2" class="soft">No samples recorded yet</td></tr>';
}

async function post(url, body) {
  const msg = document.getElementById('action-msg');
  if (msg) msg.className = 'msg';
  try {
    const r = await fetch(url, {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body)});
    const d = await r.json();
    if (!r.ok) { if (msg) { msg.className = 'msg err'; msg.textContent = d.error || 'Request failed'; } return; }
    if (msg) msg.textContent = d.message || 'Done';
    setTimeout(refresh, 400);
  } catch (e) { if (msg) { msg.className = 'msg err'; msg.textContent = e.message; } }
}

function saveBand() {
  post('/api/band', {low: Number(document.getElementById('in-low').value), high: Number(document.getElementById('in-high').value)});
}

function startCal() {
  const floor = Number(document.getElementById('in-floor').value);
  if (!confirm(`Start calibration? WP6 will turn OFF until ${floor}%, then charge to 100% and return to auto.`)) return;
  post('/api/calibrate/start', {floor_pct: floor});
}

async function saveHp() {
  const msg = document.getElementById('hp-msg');
  msg.className = 'msg';
  const text = document.getElementById('hp-text').value.trim();
  if (!text) return;
  try {
    const r = await fetch('/api/hp-check', {
      method:'POST',
      headers:{'Content-Type':'application/json'},
      body: JSON.stringify({host_id: selectedHost, text})
    });
    const d = await r.json();
    if (!r.ok) { msg.className = 'msg err'; msg.textContent = d.error || 'Parse failed'; return; }
    msg.textContent = `Saved HP check: cycles=${d.entry.cycle_count ?? '?'}, temp=${d.entry.temp_c ?? '?'}°C, full=${d.entry.full_charge_mwh ?? '?'} mWh`;
    document.getElementById('hp-text').value = '';
    refresh();
  } catch (e) { msg.className = 'msg err'; msg.textContent = e.message; }
}

function renderTabs(hosts) {
  const el = document.getElementById('tabs');
  if (!hosts || hosts.length <= 1) { el.style.display = 'none'; return; }
  el.style.display = 'inline-flex';
  el.innerHTML = hosts.map(h => {
    const t = h.telemetry || {};
    const active = h.id === selectedHost ? 'active' : '';
    const dotCls = h.online === false ? 'red' : (t.power_online ? 'green' : 'amber');
    return `<button type="button" class="tab ${active}" onclick="selectHost('${h.id}')"><span class="dot ${dotCls}"></span>${h.name}</button>`;
  }).join('');
}

let currentHasBattery = true;

function openPowerChartMetric() {
  openMetric(currentHasBattery ? 'pkg_power_w' : 'gpu_power_w');
}

function renderSingleChart(svgId, series, opts) {
  const svg = document.getElementById(svgId);
  if (!svg) return;
  const o = opts || {};
  const validSeries = (series || []).filter(s => s.pts && s.pts.length >= 2);
  if (!validSeries.length) {
    svg.innerHTML = `<text x="16" y="96" fill="#8b949e" font-size="12">${o.empty || 'Collecting samples (1/min)...'}</text>`;
    return;
  }
  const W = 600, H = 190, padL = 48, padR = 12, padT = 12, padB = 22;
  const cw = W - padL - padR, ch = H - padT - padB;
  const allPts = validSeries.flatMap(s => s.pts);
  const t0 = Math.min(...allPts.map(p => p.ts));
  const t1 = Math.max(t0 + 60, Math.max(...allPts.map(p => p.ts)));
  let vMin = o.min != null ? o.min : Math.min(...allPts.map(p => p.v));
  let vMax = o.max != null ? o.max : Math.max(...allPts.map(p => p.v));
  if (o.min == null || o.max == null) {
    if (vMax === vMin) {
      const pad = Math.max(1, Math.abs(vMax) * 0.05);
      if (o.min == null) vMin -= pad;
      if (o.max == null) vMax += pad;
    } else {
      const pad = (vMax - vMin) * 0.1;
      if (o.min == null) vMin = Math.max(o.floor != null ? o.floor : -Infinity, vMin - pad);
      if (o.max == null) vMax += pad;
    }
  }
  const x = t => padL + ((t - t0) / (t1 - t0)) * cw;
  const y = v => padT + (1 - Math.max(0, Math.min(1, (v - vMin) / Math.max(1e-6, vMax - vMin)))) * ch;

  let out = '';
  // Optional AC/Plug shading
  if (o.shadePts && o.shadePts.length >= 2) {
    for (let i = 0; i < o.shadePts.length - 1; i++) {
      if (o.shadePts[i].shaded) {
        const x1 = x(o.shadePts[i].ts), x2 = x(o.shadePts[i+1].ts);
        out += `<rect x="${x1.toFixed(1)}" y="${padT}" width="${Math.max(1, x2 - x1).toFixed(1)}" height="${ch}" fill="rgba(63,185,80,0.08)" />`;
      }
    }
  }
  const dec = o.decimals != null ? o.decimals : 0;
  const unit = o.unit || '';
  for (let i = 0; i <= 4; i++) {
    const frac = i / 4;
    const val = vMin + (vMax - vMin) * frac;
    const yg = padT + (1 - frac) * ch;
    out += `<line x1="${padL}" y1="${yg.toFixed(1)}" x2="${W-padR}" y2="${yg.toFixed(1)}" stroke="#30363d" stroke-dasharray="3,4" />`;
    out += `<text x="4" y="${(yg+3).toFixed(1)}" fill="#8b949e" font-size="10">${val.toFixed(dec)}${unit}</text>`;
  }
  for (const s of validSeries) {
    const linePts = s.pts.map(p => `${x(p.ts).toFixed(1)},${y(p.v).toFixed(1)}`).join(' ');
    if (validSeries.length === 1) {
      const area = `${x(s.pts[0].ts).toFixed(1)},${(padT+ch).toFixed(1)} ${linePts} ${x(s.pts[s.pts.length-1].ts).toFixed(1)},${(padT+ch).toFixed(1)}`;
      out += `<polygon fill="${s.color}" fill-opacity="0.12" points="${area}" />`;
    }
    out += `<polyline fill="none" stroke="${s.color}" stroke-width="${s.width || 2.0}" points="${linePts}" />`;
  }
  const fmt = ts => new Date(ts * 1000).toLocaleTimeString([], {hour:'2-digit', minute:'2-digit'});
  out += `<text x="${padL}" y="${H-5}" fill="#8b949e" font-size="10">${fmt(t0)}</text>`;
  out += `<text x="${W-padR}" y="${H-5}" fill="#8b949e" font-size="10" text-anchor="end">${fmt(t1)}</text>`;
  svg.innerHTML = out;
}

function renderOverviewCharts(pts, hasBattery, monitorOnly) {
  const rows = pts || [];
  if (hasBattery) {
    const pctPts = rows.filter(p => p.pct != null).map(p => ({ts: p.ts, v: p.pct}));
    const shadePts = rows.map(p => ({ts: p.ts, shaded: monitorOnly ? Boolean(p.ac) : Boolean(p.plug)}));
    renderSingleChart('chart-pct', [{pts: pctPts, color: '#58a6ff', width: 2.2}], {min: 0, max: 100, unit: '%', decimals: 0, shadePts});

    const vPts = rows.filter(p => p.mv != null && p.mv > 0).map(p => ({ts: p.ts, v: p.mv / 1000}));
    renderSingleChart('chart-volt', [{pts: vPts, color: '#d29922', width: 2.0}], {unit: 'V', decimals: 2});
  }

  const pwrSeries = [];
  const legendItems = [];
  const wallPts = rows.filter(p => p.wall_w != null).map(p => ({ts: p.ts, v: p.wall_w}));
  const pkgPts = rows.filter(p => p.w != null).map(p => ({ts: p.ts, v: p.w}));
  const gpuPts = rows.filter(p => p.gpu_w != null).map(p => ({ts: p.ts, v: p.gpu_w}));
  if (wallPts.length >= 2) { pwrSeries.push({pts: wallPts, color: '#3fb950', width: 2.2}); legendItems.push(['#3fb950', 'UPS Wall']); }
  if (gpuPts.length >= 2) { pwrSeries.push({pts: gpuPts, color: '#f0883e', width: 2.0}); legendItems.push(['#f0883e', 'GPU']); }
  if (pkgPts.length >= 2) { pwrSeries.push({pts: pkgPts, color: '#bc8cff', width: 2.0}); legendItems.push(['#bc8cff', 'CPU Pkg']); }

  document.getElementById('pwr-chart-title').textContent = hasBattery ? 'CPU Package Power (W)' : 'Power Draw (W)';
  document.getElementById('pwr-chart-legend').innerHTML = legendItems.map(([c, lbl]) => `<span><i class="swatch" style="background:${c}"></i>${lbl}</span>`).join('');
  renderSingleChart('chart-pwr', pwrSeries, {floor: 0, unit: 'W', decimals: 0});

  const tPts = rows.filter(p => p.temp != null).map(p => ({ts: p.ts, v: p.temp}));
  document.getElementById('temp-chart-title').textContent = hasBattery ? 'System Temperature (°C)' : 'GPU / System Temperature (°C)';
  renderSingleChart('chart-temp', [{pts: tPts, color: '#f85149', width: 2.0}], {floor: 0, unit: '°', decimals: 0});
}

async function refresh() {
  const r = await fetch(`/api/dashboard?host=${encodeURIComponent(selectedHost)}`);
  const d = await r.json();
  const hosts = d.hosts || [];
  if (hosts.length && !hosts.some(h => h.id === selectedHost)) {
    selectedHost = hosts[0].id;
  }
  const hb = d.heartbeat || {};
  const t = hb.telemetry || {};
  const m = d.metrics || {};
  const monitorOnly = Boolean(m.monitor_only);
  const hasBattery = m.has_battery !== false;
  currentHasBattery = hasBattery;
  const hostLabel = hb.host || (hosts.find(h => h.id === selectedHost)?.name) || selectedHost;
  const online = hb.online !== false;

  renderTabs(hosts);
  document.title = `Energy Meter — ${hostLabel}`;

  document.getElementById('host').textContent = hostLabel;
  document.getElementById('status-badge').innerHTML = !online
    ? '<span class="pill err-pill">OFFLINE</span>'
    : (!hasBattery
      ? '<span class="pill info">DESKTOP AC</span>'
      : (t.charging ? '<span class="pill on">CHARGING</span>'
        : (t.power_online ? '<span class="pill info">AC BYPASS</span>' : '<span class="pill off">ON BATTERY</span>')));

  // Toggle battery-only vs desktop cards cleanly
  ['card-batt-pct', 'card-batt-health', 'card-batt-volt', 'batt-charts-row', 'batt-bottom-row', 'card-hp-table'].forEach(id => {
    const el = document.getElementById(id);
    if (el) el.style.display = hasBattery ? '' : 'none';
  });
  const showWall = !hasBattery || t.wall_power_w != null;
  const showGpu = !hasBattery || t.gpu_power_w != null;
  document.getElementById('card-wall-pwr').style.display = showWall ? '' : 'none';
  document.getElementById('card-gpu').style.display = showGpu ? '' : 'none';

  document.getElementById('mode-pill').style.display = monitorOnly ? 'inline-block' : 'none';
  document.getElementById('plug-buttons').style.display = (monitorOnly || !hasBattery) ? 'none' : 'flex';
  document.getElementById('plug-controls-card').style.display = (monitorOnly || !hasBattery) ? 'none' : 'block';

  const en = m.energy || {};
  const en24 = m.energy_24h || {};

  if (!hasBattery) {
    document.getElementById('subtitle').innerHTML = [
      `<span class="stat-chip"><b>${en.direct_wall_measured ? 'UPS Direct' : 'Est. Wall'}</b> power source</span>`,
      `<span class="stat-chip"><b>${en24.wall_kwh != null ? en24.wall_kwh.toFixed(3) + ' kWh' : '--'}</b> (24h)</span>`,
      `<span class="stat-chip"><b>${en.proj_month_cost_usd != null ? '$' + en.proj_month_cost_usd.toFixed(2) + '/mo' : '--'}</b> LADWP T${en.tier || 2}</span>`,
      `<span class="stat-chip"><b>${m.samples_total}</b> samples (${m.span_days}d)</span>`
    ].join('');
  } else if (monitorOnly) {
    document.getElementById('subtitle').innerHTML = [
      `<span class="stat-chip"><b>${m.ac_pct_24h ?? '--'}%</b> AC (24h)${tipHtml('<b>AC Online (24h):</b> Percentage of samples in the last 24 hours where this laptop was running on wall power.')}</span>`,
      `<span class="stat-chip"><b>${m.efc_24h ?? 0}</b> EFC (24h)${tipHtml('<b>EFC (24h):</b> Equivalent Full Cycles discharged in the last 24 hours. Near 0.0 when plugged in 24/7.')}</span>`,
      `<span class="stat-chip"><b>${m.voltage_float_avg_mv ? (m.voltage_float_avg_mv / 1000).toFixed(2) + 'V' : '--'}</b> float avg${tipHtml('<b>Float Voltage:</b> Average pack voltage while plugged in and not charging (95–100%). Lower float voltage means HP Adaptive Battery Optimizer is reducing cell stress.')}</span>`,
      `<span class="stat-chip"><b>${m.energy_wh_24h != null ? m.energy_wh_24h + ' Wh' : '--'}</b> pkg (24h)${tipHtml('<b>24h Package Energy:</b> Integrated CPU/SoC energy draw over the last 24 hours from RAPL.')}</span>`,
      `<span class="stat-chip"><b>${m.samples_total}</b> samples (${m.span_days}d)</span>`
    ].join('');
  } else {
    document.getElementById('subtitle').innerHTML = [
      `<span class="stat-chip"><b>${m.band.low_pct}%–${m.band.high_pct}%</b> band</span>`,
      `<span class="stat-chip"><b>${m.toggles_24h}</b> toggles/24h</span>`,
      `<span class="stat-chip"><b>${m.efc_24h ?? 0}</b> EFC (24h)</span>`,
      `<span class="stat-chip"><b>${m.workload_override_pct_24h}%</b> CPU override</span>`
    ].join('');
  }

  if (showWall) {
    const estWallNow = t.wall_power_w != null
      ? t.wall_power_w
      : ((t.pkg_power_w != null || t.gpu_power_w != null)
        ? ((t.pkg_power_w || 0) + (t.gpu_power_w || 0) + (en.base_system_watts || 35)) / (en.adapter_efficiency || 0.88)
        : null);
    document.getElementById('k-wall').textContent = estWallNow != null ? `${estWallNow.toFixed(1)} W` : '--';
    document.getElementById('k-wall-sub').textContent = t.wall_power_w != null
      ? `UPS Direct · 24h avg ${m.wall_power_avg_w_24h ?? '--'} W · max ${m.wall_power_max_w_24h ?? '--'} W`
      : `Est. Wall (CPU+GPU+PSU) · avg ${en.avg_wall_w ?? '--'} W`;
  }
  if (showGpu) {
    document.getElementById('k-gpu').textContent = t.gpu_power_w != null ? `${t.gpu_power_w.toFixed(1)} W` : '--';
    document.getElementById('k-gpu-sub').textContent = t.gpu_temp_c != null
      ? `${t.gpu_temp_c.toFixed(0)}°C · ${t.gpu_util_pct ?? '--'}% load · 24h max ${m.gpu_power_max_w_24h ?? '--'} W`
      : 'Waiting for desktop agent (nvidia-smi)...';
  }

  document.getElementById('k-pct').textContent = t.effective_pct != null ? `${t.effective_pct.toFixed(1)}%` : '--';
  document.getElementById('k-mwh').textContent = t.remaining_mwh
    ? `${t.remaining_mwh.toLocaleString()} / ${t.full_charge_mwh.toLocaleString()} mWh · OS ${t.os_pct ?? '?'}%`
    : (hb.error || 'Waiting for sample');

  document.getElementById('k-health').textContent = m.health_pct != null ? `${m.health_pct.toFixed(1)}%` : (m.latest_full_mwh ? `${m.latest_full_mwh.toLocaleString()} mWh` : '--');
  document.getElementById('k-cycles').textContent = m.initial_cycles > 0
    ? `${m.lifetime_cycles_est} / ${m.rated_cycles} cycles (+${m.tracked_efc} EFC)`
    : `+${m.tracked_efc} EFC · paste HP Check for cycle count`;

  if (monitorOnly) {
    const rateW = t.charging && t.charge_rate_mw ? `+${(t.charge_rate_mw/1000).toFixed(1)} W`
      : (t.discharging && t.discharge_rate_mw ? `-${(t.discharge_rate_mw/1000).toFixed(1)} W` : (t.power_online ? '0.0 W batt' : '--'));
    document.getElementById('k-plug').textContent = `${t.voltage_mv ? (t.voltage_mv / 1000).toFixed(2) + ' V' : '--'}`;
    document.getElementById('k-volt').textContent = `${rateW} · float ${m.voltage_float_avg_mv ? (m.voltage_float_avg_mv / 1000).toFixed(2) + ' V' : '--'} · ${m.voltage_min_mv ? (m.voltage_min_mv/1000).toFixed(2) : '--'}–${m.voltage_max_mv ? (m.voltage_max_mv/1000).toFixed(2) : '--'} V`;
  } else {
    const plugOn = hb.plug_is_on;
    document.getElementById('k-plug').innerHTML = `${hb.plug_name || 'WP6'} <span class="pill ${plugOn ? 'on' : 'off'}">${plugOn ? 'ON' : 'OFF'}</span>`;
    document.getElementById('k-volt').textContent = `${t.voltage_mv ?? '?'} mV · avg ${m.voltage_avg_mv ?? '?'} mV`;
  }

  document.getElementById('k-pwr').textContent = t.pkg_power_w != null ? `${t.pkg_power_w.toFixed(1)} W` : '--';
  document.getElementById('k-pwr-sub').textContent = `24h avg ${m.power_avg_w_24h ?? '--'} W · max ${m.power_max_w_24h ?? '--'} W · ${m.energy_wh_24h ?? '--'} Wh`;

  document.getElementById('k-temp').textContent = t.temp_c != null ? `${t.temp_c.toFixed(1)} °C` : '--';
  document.getElementById('k-temp-sub').textContent = `24h avg ${m.temp_avg_c_24h ?? '--'}° · max ${m.temp_max_c_24h ?? '--'}° · CPU ${hb.cpu_pct ?? '?'}% · RAM ${t.mem_used_pct ?? '--'}%`;

  document.getElementById('k-cost').textContent = en.proj_month_cost_usd != null ? `$${en.proj_month_cost_usd.toFixed(2)}/mo` : '--';
  document.getElementById('k-cost-sub').textContent = en.wall_kwh != null
    ? `Total ${en.wall_kwh.toFixed(3)} kWh ($${en.cost_usd.toFixed(2)}) · 24h ${en24.wall_kwh != null ? en24.wall_kwh.toFixed(3) : '0.000'} kWh · ${en.utility || 'LADWP'} T${en.tier || 2}`
    : 'Collecting power samples...';

  renderOverviewCharts(m.chart, hasBattery, monitorOnly);

  if (!monitorOnly && !bandLoaded) {
    document.getElementById('in-low').value = m.band.low_pct;
    document.getElementById('in-high').value = m.band.high_pct;
    bandLoaded = true;
  }

  const cal = m.calibration_state;
  const banner = document.getElementById('cal-banner');
  if (cal && !monitorOnly) {
    banner.style.display = 'flex';
    document.getElementById('cal-text').textContent = `Phase: ${cal.phase.toUpperCase()} (floor ${cal.floor_pct}%, min seen ${cal.min_pct_reached ?? '--'}%)`;
  } else {
    banner.style.display = 'none';
  }

  document.getElementById('empirical-note').textContent = (m.empirical && m.empirical.note) || '';

  const transRows = (m.transitions || []).slice().reverse().map(x => {
    const isOn = x.to === 'ON' || x.to === 'AC ON';
    return `<tr><td>${(x.iso || '').replace('T',' ').slice(5,16)}</td><td><span class="pill ${isOn?'on':'off'}">${x.to}</span></td><td>${x.pct ?? '?'}%</td><td>${x.mv ?? '?'}</td><td class="soft">${x.reason || ''}</td></tr>`;
  }).join('');
  document.getElementById('tbl-trans').innerHTML = transRows || '<tr><td colspan="5" class="soft">No transitions recorded yet</td></tr>';

  const hpRows = (m.hp_checks || []).slice().reverse().map(x =>
    `<tr><td>${(x.iso_time || '').replace('T',' ').slice(5,16)}</td><td>${x.cycle_count ?? '?'}/${x.rated_cycles ?? 1000}</td><td>${x.temp_c != null ? x.temp_c + '°C' : '--'}</td><td>${x.full_charge_mwh ? x.full_charge_mwh.toLocaleString() : '--'}</td><td>${x.design_capacity_mwh ? x.design_capacity_mwh.toLocaleString() : '--'}</td><td>${x.current_ma != null ? x.current_ma + ' mA' : '--'}</td><td class="soft">${x.adaptive_optimizer || '--'}</td></tr>`
  ).join('');
  document.getElementById('tbl-hp').innerHTML = hpRows || '<tr><td colspan="7" class="soft">No HP checks saved yet for this laptop</td></tr>';

  if (energyViewOpen) {
    document.getElementById('overview-view').style.display = 'none';
    document.getElementById('detail-view').style.display = 'none';
    document.getElementById('energy-view').style.display = 'grid';
    loadEnergyDetail();
  } else if (activeMetric) {
    document.getElementById('overview-view').style.display = 'none';
    document.getElementById('energy-view').style.display = 'none';
    document.getElementById('detail-view').style.display = 'grid';
    loadMetricDetail();
  }
}

refresh();
setInterval(refresh, 10000);
</script>
</body>
</html>
"""


def _read_heartbeat(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return {}


def _build_fleet_summary(cfg: dict[str, Any], local_hb_path: Path) -> list[dict[str, Any]]:
    hosts: list[dict[str, Any]] = []

    local_hb = _read_heartbeat(local_hb_path)
    local_m = compute_metrics(cfg, max_chart_points=10, host_id="local")
    hosts.append(
        {
            "id": "local",
            "name": local_hb.get("host") or cfg.get("target_host") or socket.gethostname(),
            "online": True,
            "telemetry": local_hb.get("telemetry"),
            "health_pct": local_m.get("health_pct"),
            "efc_24h": local_m.get("efc_24h"),
            "voltage_float_avg_mv": local_m.get("voltage_float_avg_mv"),
            "error": None,
        }
    )

    for rc in cfg.get("remote_hosts", []) or []:
        rid = str(rc.get("id") or rc.get("ssh_alias") or "remote")
        rhb = _read_heartbeat(host_heartbeat_path(rid))
        rm = compute_metrics(cfg, max_chart_points=10, host_id=rid)
        is_push = str(rc.get("mode", "ssh")).lower() == "push"
        if is_push:
            ts = float(rhb.get("timestamp") or 0.0)
            is_online = ts > 0 and (time.time() - ts) <= 120.0
        else:
            is_online = bool(rhb.get("online", False))
        hosts.append(
            {
                "id": rid,
                "name": rhb.get("host") or rc.get("name") or rid,
                "online": is_online,
                "has_battery": rm.get("has_battery", True),
                "telemetry": rhb.get("telemetry"),
                "health_pct": rm.get("health_pct"),
                "efc_24h": rm.get("efc_24h"),
                "voltage_float_avg_mv": rm.get("voltage_float_avg_mv"),
                "error": rhb.get("error"),
            }
        )
    return hosts


def start_dashboard_server(
    cfg_path: Path,
    heartbeat_path: Path,
    load_cfg_fn: Callable[[Path], dict[str, Any]],
    save_override_fn: Callable[[str, Any], None],
    set_band_fn: Callable[[Path, float, float], int],
    port: int = 4757,
    host: str = "127.0.0.1",
) -> Optional[ThreadingHTTPServer]:
    """Start a background HTTP server for the Battery Monitor dashboard."""

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            log.debug("dashboard: " + fmt, *args)

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            raw = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0") or "0")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            return json.loads(raw.decode("utf-8"))

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path
            if path in ("/", "/index.html"):
                body = DASHBOARD_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if path in ("/agent/desktop_agent.ps1", "/agent/install-desktop-agent.ps1"):
                fname = path.rsplit("/", 1)[-1]
                fpath = Path(__file__).resolve().parent / fname
                if not fpath.exists():
                    self._send_json(404, {"error": f"{fname} not found"})
                    return
                raw = fpath.read_bytes()
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return

            if path == "/api/dashboard":
                try:
                    qs = parse_qs(parsed.query)
                    host_id = (qs.get("host") or ["local"])[0] or "local"
                    cfg = load_cfg_fn(cfg_path)
                    hb_path = heartbeat_path if host_id == "local" else host_heartbeat_path(host_id)
                    hb = _read_heartbeat(hb_path)
                    metrics = compute_metrics(cfg, host_id=host_id)
                    hosts = _build_fleet_summary(cfg, heartbeat_path)
                    self._send_json(200, {"host_id": host_id, "heartbeat": hb, "metrics": metrics, "hosts": hosts})
                except Exception as exc:
                    self._send_json(500, {"error": str(exc)})
                return

            if path == "/api/energy":
                try:
                    qs = parse_qs(parsed.query)
                    host_id = (qs.get("host") or ["local"])[0] or "local"
                    range_key = (qs.get("range") or ["all"])[0] or "all"
                    tier_raw = (qs.get("tier") or [None])[0]
                    tier = int(tier_raw) if tier_raw in ("1", "2", "3") else None
                    cfg = load_cfg_fn(cfg_path)
                    energy = compute_energy_cost(cfg, host_id=host_id, range_key=range_key, tier_override=tier)
                    cluster = compute_cluster_energy_cost(cfg, range_key=range_key, tier_override=tier)
                    self._send_json(200, {"host_id": host_id, "energy": energy, "cluster": cluster})
                except Exception as exc:
                    self._send_json(500, {"error": str(exc)})
                return

            if path == "/api/series":
                try:
                    qs = parse_qs(parsed.query)
                    host_id = (qs.get("host") or ["local"])[0] or "local"
                    metric = (qs.get("metric") or ["pct"])[0] or "pct"
                    range_key = (qs.get("range") or ["all"])[0] or "all"
                    cfg = load_cfg_fn(cfg_path)
                    data = get_metric_series(cfg, host_id, metric, range_key=range_key)
                    self._send_json(200, data)
                except ValueError as exc:
                    self._send_json(400, {"error": str(exc)})
                except Exception as exc:
                    self._send_json(500, {"error": str(exc)})
                return

            if path == "/api/series.csv":
                try:
                    qs = parse_qs(parsed.query)
                    host_id = (qs.get("host") or ["local"])[0] or "local"
                    metric = (qs.get("metric") or ["pct"])[0] or "pct"
                    range_key = (qs.get("range") or ["all"])[0] or "all"
                    cfg = load_cfg_fn(cfg_path)
                    data = get_metric_series(cfg, host_id, metric, range_key=range_key, max_points=100000)
                    unit = data["spec"]["unit"]
                    lines = [f"iso_time,{metric} ({unit})"] + [f"{p['iso']},{p['v']}" for p in data["points"]]
                    raw = ("\n".join(lines) + "\n").encode("utf-8")
                    fname = f"battery_{host_id}_{metric}_{range_key}.csv"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/csv; charset=utf-8")
                    self.send_header("Content-Disposition", f'attachment; filename="{fname}"')
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    self.wfile.write(raw)
                except Exception as exc:
                    self._send_json(400, {"error": str(exc)})
                return

            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            path = urlparse(self.path).path
            try:
                body = self._read_json()
                if path == "/api/band":
                    set_band_fn(cfg_path, float(body["low"]), float(body["high"]))
                    self._send_json(200, {"message": f"Band updated to {body['low']}%–{body['high']}% (hot-reloading)"})
                    return
                if path == "/api/override":
                    mode = str(body.get("mode", "auto"))
                    mins = body.get("minutes")
                    save_override_fn(mode, int(mins) if mins else None)
                    self._send_json(200, {"message": f"Override set: {mode}"})
                    return
                if path == "/api/calibrate/start":
                    hb = _read_heartbeat(heartbeat_path)
                    full_mwh = (hb.get("telemetry") or {}).get("full_charge_mwh")
                    cal = start_calibration(float(body.get("floor_pct", 5.0)), current_full_mwh=full_mwh)
                    self._send_json(200, {"message": f"Calibration started (floor {cal['floor_pct']}%)", "calibration": cal})
                    return
                if path == "/api/calibrate/cancel":
                    save_calibration_state(None)
                    self._send_json(200, {"message": "Calibration cancelled — returning to auto mode"})
                    return
                if path == "/api/ingest":
                    host_id = str(body.get("host_id") or "").strip()
                    hb = record_pushed_sample(host_id, body)
                    self._send_json(200, {"message": "ingested", "host_id": hb["host_id"]})
                    return
                if path == "/api/hp-check":
                    host_id = body.get("host_id") or "local"
                    entry = save_hp_check(str(body.get("text", "")), host_id=host_id)
                    self._send_json(200, {"message": f"Saved HP Battery Check ({host_id})", "entry": entry})
                    return
                self._send_json(404, {"error": "not found"})
            except Exception as exc:
                self._send_json(400, {"error": str(exc)})

    try:
        server = ThreadingHTTPServer((host, port), Handler)
    except OSError as exc:
        log.warning("Could not bind dashboard on %s:%d (%s)", host, port, exc)
        return None

    thread = threading.Thread(target=server.serve_forever, name="battery-guard-web", daemon=True)
    thread.start()
    log.info("Dashboard listening at http://%s:%d/", host, port)
    return server
