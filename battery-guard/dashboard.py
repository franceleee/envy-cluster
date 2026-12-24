"""Local-only web dashboard for Battery Guard (127.0.0.1:4757) with dual-laptop monitoring, live charts, and HP check input."""

from __future__ import annotations

import json
import logging
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable, Optional
from urllib.parse import parse_qs, urlparse

from tracker import (
    compute_metrics,
    host_heartbeat_path,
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
<title>Battery Monitor — Envy Cluster</title>
<style>
  :root {
    --bg: #0d1117; --card: #161b22; --line: #30363d; --ink: #e6edf3; --soft: #8b949e;
    --blue: #58a6ff; --green: #3fb950; --amber: #d29922; --red: #f85149; --purple: #bc8cff;
  }
  * { box-sizing: border-box; margin: 0; }
  body { background: var(--bg); color: var(--ink); font: 14px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif; padding: 24px; }
  main { max-width: 1140px; margin: 0 auto; display: grid; gap: 18px; }
  header { display: flex; justify-content: space-between; align-items: baseline; flex-wrap: wrap; gap: 12px; }
  h1 { font-size: 22px; font-weight: 600; }
  h2 { font-size: 15px; font-weight: 600; margin-bottom: 10px; }
  .soft { color: var(--soft); font-size: 13px; }
  .fleet { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 14px; }
  .host-card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 14px 16px; cursor: pointer; transition: border-color .15s, background .15s; }
  .host-card:hover { border-color: var(--blue); }
  .host-card.active { border-color: var(--blue); background: #192231; box-shadow: 0 0 0 1px rgba(88,166,255,.35); }
  .host-top { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 6px; }
  .host-name { font-size: 15px; font-weight: 600; }
  .host-stats { display: flex; gap: 14px; flex-wrap: wrap; align-items: baseline; }
  .host-pct { font-size: 24px; font-weight: 600; font-variant-numeric: tabular-nums; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 14px; }
  .two { display: grid; grid-template-columns: repeat(auto-fit, minmax(360px, 1fr)); gap: 16px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px; }
  .kpi { font-size: 26px; font-weight: 600; font-variant-numeric: tabular-nums; margin: 4px 0; }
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
  th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid var(--line); }
  th { color: var(--soft); font-weight: 500; }
  svg { width: 100%; height: 230px; display: block; }
  .msg { font-size: 13px; color: var(--green); min-height: 1.2em; }
  .err { color: var(--red); }
  .tip { position: relative; display: inline-flex; align-items: center; justify-content: center; width: 16px; height: 16px; margin-left: 5px; border-radius: 50%; background: #21262d; border: 1px solid var(--line); color: var(--soft); font-size: 11px; font-weight: 700; cursor: help; vertical-align: middle; user-select: none; }
  .tip:hover, .tip.open { color: var(--blue); border-color: var(--blue); }
  .tip .tip-box { display: none; position: absolute; bottom: calc(100% + 8px); left: 50%; transform: translateX(-50%); width: 260px; padding: 8px 10px; border-radius: 8px; background: #1f242d; border: 1px solid var(--blue); color: var(--ink); font-size: 12px; font-weight: 400; line-height: 1.45; text-align: left; z-index: 50; box-shadow: 0 8px 24px rgba(0,0,0,.45); white-space: normal; }
  .tip:hover .tip-box, .tip.open .tip-box { display: block; }
  .stat-bar { display: flex; flex-wrap: wrap; gap: 8px; margin-top: 6px; align-items: center; }
  .stat-chip { display: inline-flex; align-items: center; gap: 2px; background: var(--card); border: 1px solid var(--line); border-radius: 999px; padding: 2px 10px; font-size: 12px; color: var(--soft); }
  .stat-chip b { color: var(--ink); font-weight: 600; margin-right: 2px; }
</style>
</head>
<body>
<main>
  <header>
    <div>
      <h1>Battery Monitor <span id="host" class="soft"></span> <span id="mode-pill" class="pill info" style="display:none">MONITOR ONLY</span></h1>
      <div class="stat-bar" id="subtitle">Loading telemetry...</div>
    </div>
    <div class="row">
      <button onclick="refresh()">Refresh</button>
      <span id="plug-buttons" class="row" style="display:none">
        <button class="primary" onclick="post('/api/override', {mode:'force_on'})">Plug ON</button>
        <button class="danger" onclick="post('/api/override', {mode:'force_off'})">Plug OFF</button>
        <button onclick="post('/api/override', {mode:'force_on', minutes:120})">AC ON (2h)</button>
        <button onclick="post('/api/override', {mode:'auto'})">Auto Mode</button>
      </span>
    </div>
  </header>

  <section id="fleet" class="fleet"></section>

  <div id="cal-banner" class="banner" style="display:none">
    <div>
      <span class="pill cal">CALIBRATION ACTIVE</span>
      <span id="cal-text" style="margin-left:8px"></span>
    </div>
    <button class="danger" onclick="post('/api/calibrate/cancel', {})">Cancel Calibration</button>
  </div>

  <div class="grid">
    <div class="card">
      <div class="soft">Battery Charge (Real mWh) <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Real mWh vs. OS %:</b> Calculated straight from RemainingCapacity / FullChargeCapacity in milliwatt-hours via Windows WMI, instead of Windows' smoothed taskbar percentage.</span></span></div>
      <div class="kpi" id="k-pct">--</div>
      <div class="soft" id="k-mwh">--</div>
    </div>
    <div class="card">
      <div class="soft">Pack Health (vs. Design) <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Pack Health &amp; EFC:</b> Current FullChargeCapacity divided by factory design capacity. Note: HP Adaptive Battery Optimizer can lower reported full capacity slightly while active to protect cells.</span></span></div>
      <div class="kpi" id="k-health">--</div>
      <div class="soft" id="k-cycles">--</div>
    </div>
    <div class="card">
      <div class="soft" id="k-power-label">Power &amp; Float Voltage <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Float Voltage (mV):</b> Average pack voltage while plugged in at 95–100% (not charging). Lets you verify whether HP Adaptive Battery Optimizer is holding a gentler float voltage instead of pinning cells at ~13,100 mV.</span></span></div>
      <div class="kpi" id="k-plug">--</div>
      <div class="soft" id="k-volt">--</div>
    </div>
    <div class="card">
      <div class="soft" id="k-fourth-label">24h Activity &amp; Voltage <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>24h Activity:</b> Shows Equivalent Full Cycles discharged in the last 24h, % of time on AC power, and min/avg/max pack voltage across tracked history.</span></span></div>
      <div class="kpi" id="k-eff">--</div>
      <div class="soft" id="k-proj">--</div>
    </div>
  </div>

  <div class="card">
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;flex-wrap:wrap;gap:8px">
      <h2 style="margin:0" id="chart-title">Charge % &amp; Pack Voltage History</h2>
      <div class="soft" id="chart-meta"></div>
    </div>
    <svg id="chart" viewBox="0 0 1000 230" preserveAspectRatio="none"></svg>
  </div>

  <div class="two">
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

    <div class="card">
      <h2 id="hp-title">Paste HP Battery Check Snapshot <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>HP Battery Check &amp; BMS:</b> Paste the report from HP Support Assistant anytime to log pack Temperature (°C), hardware Cycle Count, Current (mA), Design Capacity, and Full Charge Capacity for the selected laptop.</span></span></h2>
      <textarea id="hp-text" placeholder="Paste your HP Battery Check text here (Cycle count, Temperature, Current, Full Charge Capacity...)"></textarea>
      <div class="row" style="margin-top:8px;justify-content:space-between">
        <span class="soft" id="empirical-note"></span>
        <button class="primary" onclick="saveHp()">Save HP Check</button>
      </div>
      <div class="msg" id="hp-msg" style="margin-top:6px"></div>
    </div>

    <div class="card">
      <h2 id="trans-title">Recent Power Transitions</h2>
      <table>
        <thead><tr><th>Time</th><th>State</th><th>Batt</th><th>mV</th><th>Reason</th></tr></thead>
        <tbody id="tbl-trans"></tbody>
      </table>
    </div>
  </div>

  <div class="card">
    <h2 id="hp-table-title">HP Battery Checks &amp; Calibrations</h2>
    <table>
      <thead><tr><th>Time</th><th>Cycles</th><th>Temp</th><th>Full mWh</th><th>Design mWh</th><th>Current</th><th>Adaptive Optimizer</th></tr></thead>
      <tbody id="tbl-hp"></tbody>
    </table>
  </div>
</main>
<script>
let selectedHost = 'local';
let bandLoaded = false;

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

function selectHost(id) {
  selectedHost = id;
  refresh();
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
    msg.textContent = `Saved HP check (${selectedHost}): cycles=${d.entry.cycle_count ?? '?'}, temp=${d.entry.temp_c ?? '?'}°C, full=${d.entry.full_charge_mwh ?? '?'} mWh`;
    document.getElementById('hp-text').value = '';
    refresh();
  } catch (e) { msg.className = 'msg err'; msg.textContent = e.message; }
}

function renderFleet(hosts) {
  const el = document.getElementById('fleet');
  if (!hosts || hosts.length <= 1) { el.style.display = 'none'; return; }
  el.style.display = 'grid';
  el.innerHTML = hosts.map(h => {
    const t = h.telemetry || {};
    const active = h.id === selectedHost ? 'active' : '';
    const online = h.online !== false;
    const acPill = !online
      ? '<span class="pill err-pill">OFFLINE</span>'
      : (t.charging ? '<span class="pill on">CHARGING</span>'
        : (t.power_online ? '<span class="pill info">AC ONLINE</span>' : '<span class="pill off">BATTERY</span>'));
    const pct = t.effective_pct != null ? `${t.effective_pct.toFixed(1)}%` : '--';
    const health = h.health_pct != null ? `${h.health_pct.toFixed(1)}% health` : (t.full_charge_mwh ? `${t.full_charge_mwh.toLocaleString()} mWh full` : '--');
    const volt = t.voltage_mv ? `${t.voltage_mv.toLocaleString()} mV` : '-- mV';
    const floatV = h.voltage_float_avg_mv ? ` · float ${h.voltage_float_avg_mv.toLocaleString()} mV` : '';
    return `
      <div class="host-card ${active}" onclick="selectHost('${h.id}')">
        <div class="host-top">
          <span class="host-name">${h.name}</span>
          ${acPill}
        </div>
        <div class="host-stats">
          <span class="host-pct">${pct}</span>
          <span class="soft">${health} · ${volt}${floatV}</span>
        </div>
        <div class="soft" style="margin-top:4px">${t.remaining_mwh ? `${t.remaining_mwh.toLocaleString()} / ${t.full_charge_mwh.toLocaleString()} mWh` : (h.error || 'Waiting for first sample...')} · 24h: ${h.efc_24h ?? 0} EFC</div>
      </div>`;
  }).join('');
}

function renderChart(pts, band, monitorOnly) {
  const svg = document.getElementById('chart');
  if (!pts || pts.length < 2) { svg.innerHTML = '<text x="20" y="115" fill="#8b949e">Collecting history points (1 sample/min)...</text>'; return; }
  const W = 1000, H = 230, padL = 42, padR = 54, padT = 14, padB = 24;
  const cw = W - padL - padR, ch = H - padT - padB;
  const t0 = pts[0].ts, t1 = Math.max(t0 + 60, pts[pts.length - 1].ts);
  const x = t => padL + ((t - t0) / (t1 - t0)) * cw;
  const y = p => padT + (1 - Math.max(0, Math.min(100, p)) / 100) * ch;

  let out = '';
  if (!monitorOnly && band) {
    const yHi = y(band.high_pct), yLo = y(band.low_pct);
    out += `<rect x="${padL}" y="${yHi}" width="${cw}" height="${Math.max(2, yLo - yHi)}" fill="rgba(88,166,255,0.12)" />`;
  }
  for (const g of [0, 25, 50, 75, 100]) {
    const yg = y(g);
    out += `<line x1="${padL}" y1="${yg}" x2="${W-padR}" y2="${yg}" stroke="#30363d" stroke-dasharray="3,4" />`;
    out += `<text x="6" y="${yg+4}" fill="#8b949e" font-size="11">${g}%</text>`;
  }
  // AC / Plug ON shading
  for (let i = 0; i < pts.length - 1; i++) {
    const shaded = monitorOnly ? pts[i].ac : pts[i].plug;
    if (shaded) {
      const x1 = x(pts[i].ts), x2 = x(pts[i+1].ts);
      out += `<rect x="${x1}" y="${padT}" width="${Math.max(1, x2 - x1)}" height="${ch}" fill="rgba(63,185,80,0.08)" />`;
    }
  }
  // Voltage polyline (amber, right axis)
  const mvs = pts.map(p => p.mv).filter(v => v != null && v > 0);
  if (mvs.length >= 2) {
    const vMin = Math.floor((Math.min(...mvs) - 150) / 100) * 100;
    const vMax = Math.ceil((Math.max(...mvs) + 150) / 100) * 100;
    const yv = v => padT + (1 - (v - vMin) / Math.max(100, vMax - vMin)) * ch;
    const vPath = pts.filter(p => p.mv != null && p.mv > 0).map(p => `${x(p.ts).toFixed(1)},${yv(p.mv).toFixed(1)}`).join(' ');
    out += `<polyline fill="none" stroke="#d29922" stroke-width="1.6" stroke-opacity="0.85" points="${vPath}" />`;
    out += `<text x="${W-padR+5}" y="${padT+8}" fill="#d29922" font-size="10">${(vMax/1000).toFixed(1)}V</text>`;
    out += `<text x="${W-padR+5}" y="${padT+ch}" fill="#d29922" font-size="10">${(vMin/1000).toFixed(1)}V</text>`;
  }
  // Battery % polyline (blue, left axis)
  const path = pts.filter(p => p.pct != null).map(p => `${x(p.ts).toFixed(1)},${y(p.pct).toFixed(1)}`).join(' ');
  out += `<polyline fill="none" stroke="#58a6ff" stroke-width="2.2" points="${path}" />`;
  const fmt = ts => new Date(ts * 1000).toLocaleTimeString([], {hour:'2-digit', minute:'2-digit'});
  out += `<text x="${padL}" y="${H-6}" fill="#8b949e" font-size="11">${fmt(t0)}</text>`;
  out += `<text x="${W-padR-45}" y="${H-6}" fill="#8b949e" font-size="11">${fmt(t1)}</text>`;
  svg.innerHTML = out;
}

async function refresh() {
  const r = await fetch(`/api/dashboard?host=${encodeURIComponent(selectedHost)}`);
  const d = await r.json();
  const hb = d.heartbeat || {};
  const t = hb.telemetry || {};
  const m = d.metrics || {};
  const monitorOnly = Boolean(m.monitor_only);
  const hostLabel = hb.host || selectedHost;

  renderFleet(d.hosts || []);

  document.getElementById('host').textContent = `(${hostLabel})`;
  document.getElementById('mode-pill').style.display = monitorOnly ? 'inline-block' : 'none';
  document.getElementById('plug-buttons').style.display = monitorOnly ? 'none' : 'flex';
  document.getElementById('plug-controls-card').style.display = monitorOnly ? 'none' : 'block';

  if (monitorOnly) {
    document.getElementById('subtitle').innerHTML = [
      `<span class="stat-chip"><b>${m.ac_pct_24h ?? '--'}%</b> AC (24h)${tipHtml('<b>AC Online (24h):</b> Percentage of samples in the last 24 hours where this laptop was running on wall power.')}</span>`,
      `<span class="stat-chip"><b>${m.efc_24h ?? 0}</b> EFC (24h)${tipHtml('<b>EFC (24h):</b> Equivalent Full Cycles discharged in the last 24 hours. Near 0.0 when plugged in 24/7.')}</span>`,
      `<span class="stat-chip"><b>${m.voltage_float_avg_mv ? (m.voltage_float_avg_mv / 1000).toFixed(2) + 'V' : '--'}</b> float avg${tipHtml('<b>Float Voltage:</b> Average pack voltage while plugged in and not charging (95–100%). Lower float voltage means HP Adaptive Battery Optimizer is reducing cell stress.')}</span>`,
      `<span class="stat-chip"><b>${m.samples_total}</b> samples (${m.span_days}d)</span>`
    ].join('');
  } else {
    document.getElementById('subtitle').innerHTML = [
      `<span class="stat-chip"><b>${m.band.low_pct}%–${m.band.high_pct}%</b> band</span>`,
      `<span class="stat-chip"><b>${m.toggles_24h}</b> toggles/24h</span>`,
      `<span class="stat-chip"><b>${m.efc_24h ?? 0}</b> EFC (24h)</span>`,
      `<span class="stat-chip"><b>${m.workload_override_pct_24h}%</b> CPU override</span>`,
      `<span class="stat-chip"><b>${m.samples_total}</b> samples (${m.span_days}d)</span>`
    ].join('');
  }

  document.getElementById('k-pct').textContent = t.effective_pct != null ? `${t.effective_pct.toFixed(1)}%` : '--';
  document.getElementById('k-mwh').textContent = t.remaining_mwh ? `${t.remaining_mwh.toLocaleString()} / ${t.full_charge_mwh.toLocaleString()} mWh (OS ${t.os_pct ?? '?'}%)` : 'Waiting for sample';

  document.getElementById('k-health').textContent = m.health_pct != null ? `${m.health_pct.toFixed(1)}%` : (m.latest_full_mwh ? `${m.latest_full_mwh.toLocaleString()} mWh` : '--');
  document.getElementById('k-cycles').textContent = m.initial_cycles > 0
    ? `Est. ${m.lifetime_cycles_est} / ${m.rated_cycles} cycles (+${m.tracked_efc} tracked EFC)`
    : `+${m.tracked_efc} tracked EFC (paste HP Check for BMS cycle count)`;

  if (monitorOnly) {
    const online = hb.online !== false;
    const statePill = !online
      ? '<span class="pill err-pill">OFFLINE</span>'
      : (t.charging ? '<span class="pill on">CHARGING</span>'
        : (t.power_online ? '<span class="pill info">AC BYPASS</span>' : '<span class="pill off">ON BATTERY</span>'));
    const rateW = t.charging && t.charge_rate_mw ? ` · +${(t.charge_rate_mw/1000).toFixed(1)}W`
      : (t.discharging && t.discharge_rate_mw ? ` · -${(t.discharge_rate_mw/1000).toFixed(1)}W` : '');
    document.getElementById('k-plug').innerHTML = `${statePill}${rateW}`;
    document.getElementById('k-volt').textContent = `${t.voltage_mv ? t.voltage_mv.toLocaleString() : '?'} mV · float avg ${m.voltage_float_avg_mv ? m.voltage_float_avg_mv.toLocaleString() : '--'} mV · CPU ${hb.cpu_pct ?? '?'}%`;

    document.getElementById('k-eff').textContent = `${m.efc_24h ?? 0} EFC / 24h`;
    document.getElementById('k-proj').textContent = `Voltage range: ${m.voltage_min_mv ? m.voltage_min_mv.toLocaleString() : '--'} – ${m.voltage_max_mv ? m.voltage_max_mv.toLocaleString() : '--'} mV · avg ${m.voltage_avg_mv ? m.voltage_avg_mv.toLocaleString() : '--'} mV`;
  } else {
    const plugOn = hb.plug_is_on;
    document.getElementById('k-plug').innerHTML = `${hb.plug_name || 'WP6'} <span class="pill ${plugOn ? 'on' : 'off'}">${plugOn ? 'ON' : 'OFF'}</span>`;
    document.getElementById('k-volt').textContent = `${t.voltage_mv ?? '?'} mV · avg ${m.voltage_avg_mv ?? '?'} mV · CPU ${hb.cpu_pct ?? '?'}%`;
    const eff = m.efficiency || {};
    document.getElementById('k-eff').textContent = `~${eff.wear_savings_pct ?? 0}% less wear`;
    document.getElementById('k-proj').textContent = `+100 EFC: ${eff.proj_health_plus_100_efc_band}% vs ${eff.proj_health_plus_100_efc_full}% (0–100%)`;
  }

  document.getElementById('chart-title').textContent = `Charge % & Pack Voltage History — ${hostLabel}`;
  document.getElementById('chart-meta').textContent = monitorOnly
    ? 'Blue = Charge % · Amber = Pack Voltage (V) · Green shading = AC Online'
    : `Avg charge: ${m.avg_charge_min ?? '--'}m · Avg discharge: ${m.avg_discharge_min ?? '--'}m · Blue = % · Amber = V`;
  renderChart(m.chart, m.band, monitorOnly);

  document.getElementById('hp-title').firstChild.textContent = `Paste HP Battery Check Snapshot — ${hostLabel} `;
  document.getElementById('hp-table-title').textContent = `HP Battery Checks — ${hostLabel}`;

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
        hosts.append(
            {
                "id": rid,
                "name": rhb.get("host") or rc.get("name") or rid,
                "online": rhb.get("online", False),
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
) -> Optional[ThreadingHTTPServer]:
    """Start a local-only (127.0.0.1) background HTTP server for the Battery Guard dashboard."""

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
                if path == "/api/hp-check":
                    host_id = body.get("host_id") or "local"
                    entry = save_hp_check(str(body.get("text", "")), host_id=host_id)
                    self._send_json(200, {"message": f"Saved HP Battery Check ({host_id})", "entry": entry})
                    return
                self._send_json(404, {"error": "not found"})
            except Exception as exc:
                self._send_json(400, {"error": str(exc)})

    try:
        server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    except OSError as exc:
        log.warning("Could not bind local dashboard on 127.0.0.1:%d (%s)", port, exc)
        return None

    thread = threading.Thread(target=server.serve_forever, name="battery-guard-web", daemon=True)
    thread.start()
    log.info("Local dashboard listening at http://127.0.0.1:%d/", port)
    return server
