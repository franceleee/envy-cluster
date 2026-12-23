"""Local-only web dashboard for Battery Guard (127.0.0.1:4757) with live charts, calibration, and HP check input."""

from __future__ import annotations

import json
import logging
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlparse

from tracker import (
    compute_metrics,
    load_calibration_state,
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
<title>Battery Guard — HP-ENVY</title>
<style>
  :root {
    --bg: #0d1117; --card: #161b22; --line: #30363d; --ink: #e6edf3; --soft: #8b949e;
    --blue: #58a6ff; --green: #3fb950; --amber: #d29922; --red: #f85149; --purple: #bc8cff;
  }
  * { box-sizing: border-box; margin: 0; }
  body { background: var(--bg); color: var(--ink); font: 14px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif; padding: 24px; }
  main { max-width: 1120px; margin: 0 auto; display: grid; gap: 20px; }
  header { display: flex; justify-content: space-between; align-items: baseline; flex-wrap: wrap; gap: 12px; }
  h1 { font-size: 22px; font-weight: 600; }
  h2 { font-size: 15px; font-weight: 600; margin-bottom: 10px; }
  .soft { color: var(--soft); font-size: 13px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: 14px; }
  .two { display: grid; grid-template-columns: repeat(auto-fit, minmax(360px, 1fr)); gap: 16px; }
  .card { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px; }
  .kpi { font-size: 26px; font-weight: 600; font-variant-numeric: tabular-nums; margin: 4px 0; }
  .pill { display: inline-block; padding: 2px 9px; border-radius: 999px; font-size: 12px; font-weight: 600; }
  .on { background: rgba(63,185,80,.18); color: var(--green); }
  .off { background: rgba(210,153,34,.18); color: var(--amber); }
  .cal { background: rgba(188,140,255,.2); color: var(--purple); }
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
  svg { width: 100%; height: 220px; display: block; }
  .msg { font-size: 13px; color: var(--green); min-height: 1.2em; }
  .err { color: var(--red); }
  .tip { position: relative; display: inline-flex; align-items: center; justify-content: center; width: 16px; height: 16px; margin-left: 5px; border-radius: 50%; background: #21262d; border: 1px solid var(--line); color: var(--soft); font-size: 11px; font-weight: 700; cursor: help; vertical-align: middle; user-select: none; }
  .tip:hover, .tip.open { color: var(--blue); border-color: var(--blue); }
  .tip .tip-box { display: none; position: absolute; bottom: calc(100% + 8px); left: 50%; transform: translateX(-50%); width: 260px; padding: 8px 10px; border-radius: 8px; background: #1f242d; border: 1px solid var(--blue); color: var(--ink); font-size: 12px; font-weight: 400; line-height: 1.45; text-align: left; z-index: 50; box-shadow: 0 8px 24px rgba(0,0,0,.45); white-space: normal; }
  .tip:hover .tip-box, .tip.open .tip-box { display: block; }
  .stat-bar { display: flex; flex-wrap: wrap; gap: 10px; margin-top: 4px; align-items: center; }
  .stat-chip { display: inline-flex; align-items: center; gap: 2px; background: var(--card); border: 1px solid var(--line); border-radius: 999px; padding: 2px 10px; font-size: 12px; color: var(--soft); }
  .stat-chip b { color: var(--ink); font-weight: 600; margin-right: 2px; }
</style>
</head>
<body>
<main>
  <header>
    <div>
      <h1>Battery Guard <span id="host" class="soft"></span></h1>
      <div class="stat-bar" id="subtitle">Loading telemetry...</div>
    </div>
    <div class="row">
      <button onclick="refresh()">Refresh</button>
      <button class="primary" onclick="post('/api/override', {mode:'force_on'})">Plug ON</button>
      <button class="danger" onclick="post('/api/override', {mode:'force_off'})">Plug OFF</button>
      <button onclick="post('/api/override', {mode:'force_on', minutes:120})">AC ON (2h)</button>
      <button onclick="post('/api/override', {mode:'auto'})">Auto Mode</button>
    </div>
  </header>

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
      <div class="soft">Pack Health (vs. HP Design) <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Pack Health &amp; EFC:</b> Current full capacity divided by the 51,000 mWh factory design capacity. <b>EFC</b> (Equivalent Full Cycles) counts total energy moved — e.g., ten 10% shallow cycles = 1.0 EFC.</span></span></div>
      <div class="kpi" id="k-health">--</div>
      <div class="soft" id="k-cycles">--</div>
    </div>
    <div class="card">
      <div class="soft">Smart Plug &amp; Power <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>WP6 &amp; Voltage (mV):</b> Local LAN state of your GHome WP6 plug. Lower pack voltage (~11,400–12,000 mV in the 45–55% band) is much gentler on lithium-ion cells than ~13,100 mV at 100%. While OFF, a 30-min hardware countdown auto-turns AC back ON if the laptop freezes.</span></span></div>
      <div class="kpi" id="k-plug">--</div>
      <div class="soft" id="k-volt">--</div>
    </div>
    <div class="card">
      <div class="soft">Cycle Efficiency Estimate <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Shallow-Cycle Wear Estimate:</b> Mid-band shallow cycles (45%–55%) cause roughly 70% less wear per EFC than full 0%–100% cycles and avoid 100% high-voltage swelling. Shows projected health after +100 and +300 more EFC.</span></span></div>
      <div class="kpi" id="k-eff">--</div>
      <div class="soft" id="k-proj">--</div>
    </div>
  </div>

  <div class="card">
    <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;flex-wrap:wrap;gap:8px">
      <h2 style="margin:0">Charge %, Voltage &amp; Plug History</h2>
      <div class="soft" id="chart-meta"></div>
    </div>
    <svg id="chart" viewBox="0 0 1000 220" preserveAspectRatio="none"></svg>
  </div>

  <div class="two">
    <div class="card">
      <h2>Charge Band &amp; Calibration <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Target Band:</b> Plug turns OFF at High % and back ON at Low %. Saving hot-reloads immediately without restarting the background service.</span></span></h2>
      <div class="row" style="margin-bottom:12px">
        <label class="soft">Low % <input id="in-low" type="number" min="25" max="95" step="1" /></label>
        <label class="soft">High % <input id="in-high" type="number" min="30" max="100" step="1" /></label>
        <button class="primary" onclick="saveBand()">Save Band (Hot-Reload)</button>
      </div>
      <div class="row" style="margin-bottom:10px">
        <label class="soft">Calibrate Floor % <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>Calibrate Floor %:</b> How low to drain before auto-charging to 100% (+15 min settle) so the battery's BMS chip re-learns true full capacity. 5% is safest so Windows doesn't hard-cut power.</span></span> <input id="in-floor" type="number" min="0" max="20" step="1" value="5" /></label>
        <button class="warn" onclick="startCal()">Start Full Calibration (Floor &rarr; 100% &rarr; Auto)</button>
      </div>
      <div class="soft" id="cal-help">Discharges to the floor %, then automatically turns WP6 ON to 100% (+15 min settle) to recalibrate FullChargeCapacity, then returns to auto mode.</div>
      <div class="msg" id="action-msg" style="margin-top:8px"></div>
    </div>

    <div class="card">
      <h2>Paste HP Battery Check Snapshot <span class="tip" onclick="toggleTip(event,this)">?<span class="tip-box"><b>HP Battery Check &amp; BMS:</b> Paste the report from HP Support Assistant anytime to log pack Temperature (°C), hardware Cycle Count, Current (mA: negative = discharging, positive = charging), and Full Charge Capacity so we can cross-check our tracked EFC against HP's BMS chip.</span></span></h2>
      <textarea id="hp-text" placeholder="Paste your HP Battery Check text here (Cycle count, Temperature, Current, Full Charge Capacity...)"></textarea>
      <div class="row" style="margin-top:8px;justify-content:space-between">
        <span class="soft" id="empirical-note"></span>
        <button class="primary" onclick="saveHp()">Save HP Check</button>
      </div>
      <div class="msg" id="hp-msg" style="margin-top:6px"></div>
    </div>
  </div>

  <div class="two">
    <div class="card">
      <h2>Recent Plug Transitions</h2>
      <table>
        <thead><tr><th>Time</th><th>Plug</th><th>Batt</th><th>mV</th><th>Reason</th></tr></thead>
        <tbody id="tbl-trans"></tbody>
      </table>
    </div>
    <div class="card">
      <h2>HP Battery Checks &amp; Calibrations</h2>
      <table>
        <thead><tr><th>Time</th><th>Cycles</th><th>Temp</th><th>Full mWh</th><th>Current</th></tr></thead>
        <tbody id="tbl-hp"></tbody>
      </table>
    </div>
  </div>
</main>
<script>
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

async function post(url, body) {
  const msg = document.getElementById('action-msg');
  msg.className = 'msg';
  try {
    const r = await fetch(url, {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body)});
    const d = await r.json();
    if (!r.ok) { msg.className = 'msg err'; msg.textContent = d.error || 'Request failed'; return; }
    msg.textContent = d.message || 'Done';
    setTimeout(refresh, 400);
  } catch (e) { msg.className = 'msg err'; msg.textContent = e.message; }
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
    const r = await fetch('/api/hp-check', {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({text})});
    const d = await r.json();
    if (!r.ok) { msg.className = 'msg err'; msg.textContent = d.error || 'Parse failed'; return; }
    msg.textContent = `Saved HP check: cycles=${d.entry.cycle_count ?? '?'}, temp=${d.entry.temp_c ?? '?'}°C, full=${d.entry.full_charge_mwh ?? '?'} mWh`;
    document.getElementById('hp-text').value = '';
    refresh();
  } catch (e) { msg.className = 'msg err'; msg.textContent = e.message; }
}

function renderChart(pts, band) {
  const svg = document.getElementById('chart');
  if (!pts || pts.length < 2) { svg.innerHTML = '<text x="20" y="110" fill="#8b949e">Collecting history points...</text>'; return; }
  const W = 1000, H = 220, padL = 42, padR = 12, padT = 14, padB = 24;
  const cw = W - padL - padR, ch = H - padT - padB;
  const t0 = pts[0].ts, t1 = Math.max(t0 + 60, pts[pts.length - 1].ts);
  const x = t => padL + ((t - t0) / (t1 - t0)) * cw;
  const y = p => padT + (1 - Math.max(0, Math.min(100, p)) / 100) * ch;

  let out = '';
  // Target band highlight
  const yHi = y(band.high_pct), yLo = y(band.low_pct);
  out += `<rect x="${padL}" y="${yHi}" width="${cw}" height="${Math.max(2, yLo - yHi)}" fill="rgba(88,166,255,0.12)" />`;
  // Grid lines
  for (const g of [0, 25, 50, 75, 100]) {
    const yg = y(g);
    out += `<line x1="${padL}" y1="${yg}" x2="${W-padR}" y2="${yg}" stroke="#30363d" stroke-dasharray="3,4" />`;
    out += `<text x="6" y="${yg+4}" fill="#8b949e" font-size="11">${g}%</text>`;
  }
  // Plug ON shading
  for (let i = 0; i < pts.length - 1; i++) {
    if (pts[i].plug) {
      const x1 = x(pts[i].ts), x2 = x(pts[i+1].ts);
      out += `<rect x="${x1}" y="${padT}" width="${Math.max(1, x2 - x1)}" height="${ch}" fill="rgba(63,185,80,0.09)" />`;
    }
  }
  // Battery % polyline
  const path = pts.filter(p => p.pct != null).map(p => `${x(p.ts).toFixed(1)},${y(p.pct).toFixed(1)}`).join(' ');
  out += `<polyline fill="none" stroke="#58a6ff" stroke-width="2.2" points="${path}" />`;
  // Time labels
  const fmt = ts => new Date(ts * 1000).toLocaleTimeString([], {hour:'2-digit', minute:'2-digit'});
  out += `<text x="${padL}" y="${H-6}" fill="#8b949e" font-size="11">${fmt(t0)}</text>`;
  out += `<text x="${W-padR-45}" y="${H-6}" fill="#8b949e" font-size="11">${fmt(t1)}</text>`;
  svg.innerHTML = out;
}

async function refresh() {
  const r = await fetch('/api/dashboard');
  const d = await r.json();
  const hb = d.heartbeat || {};
  const t = hb.telemetry || {};
  const m = d.metrics || {};

  document.getElementById('host').textContent = hb.host ? `(${hb.host})` : '';
  document.getElementById('subtitle').innerHTML = [
    `<span class="stat-chip"><b>${m.band.low_pct}%–${m.band.high_pct}%</b> band${tipHtml('<b>Charge Band:</b> Plug turns OFF at High % and ON at Low % during idle/light use.')}</span>`,
    `<span class="stat-chip"><b>${m.toggles_24h}</b> toggles/24h${tipHtml('<b>Toggles / 24h:</b> How many times the WP6 relay switched ON or OFF in the last 24 hours.')}</span>`,
    `<span class="stat-chip"><b>${m.efc_per_day}</b> EFC/day${tipHtml('<b>EFC / day:</b> Equivalent Full Cycles per day (total mWh discharged divided by FullChargeCapacity). Ten 10% shallow cycles = 1.0 EFC.')}</span>`,
    `<span class="stat-chip"><b>${m.workload_override_pct_24h}%</b> CPU override${tipHtml('<b>CPU Override:</b> % of the last 24h where sustained CPU >= 55% (for 10s) kept the WP6 forced ON so builds run at full wall power.')}</span>`,
    `<span class="stat-chip"><b>${m.samples_total}</b> samples (${m.span_days}d)</span>`
  ].join('');

  document.getElementById('k-pct').textContent = t.effective_pct != null ? `${t.effective_pct.toFixed(1)}%` : '--';
  document.getElementById('k-mwh').textContent = t.remaining_mwh ? `${t.remaining_mwh.toLocaleString()} / ${t.full_charge_mwh.toLocaleString()} mWh (OS ${t.os_pct ?? '?'}%)` : 'Waiting for sample';

  document.getElementById('k-health').textContent = m.health_pct != null ? `${m.health_pct.toFixed(1)}%` : '--';
  document.getElementById('k-cycles').textContent = `Est. ${m.lifetime_cycles_est} / ${m.rated_cycles} cycles (+${m.tracked_efc} tracked EFC)`;

  const plugOn = hb.plug_is_on;
  document.getElementById('k-plug').innerHTML = `${hb.plug_name || 'WP6'} <span class="pill ${plugOn ? 'on' : 'off'}">${plugOn ? 'ON' : 'OFF'}</span>`;
  document.getElementById('k-volt').textContent = `${t.voltage_mv ?? '?'} mV · avg ${m.voltage_avg_mv ?? '?'} mV · CPU ${hb.cpu_pct ?? '?'}%`;

  const eff = m.efficiency || {};
  document.getElementById('k-eff').textContent = `~${eff.wear_savings_pct ?? 0}% less wear`;
  document.getElementById('k-proj').textContent = `+100 EFC: ${eff.proj_health_plus_100_efc_band}% vs ${eff.proj_health_plus_100_efc_full}% (0–100%) · +300 EFC: ${eff.proj_health_plus_300_efc_band}% vs ${eff.proj_health_plus_300_efc_full}%`;

  document.getElementById('chart-meta').textContent = `Avg charge: ${m.avg_charge_min ?? '--'}m · Avg discharge: ${m.avg_discharge_min ?? '--'}m · Green = WP6 ON · Blue band = target`;
  renderChart(m.chart, m.band);

  if (!bandLoaded) {
    document.getElementById('in-low').value = m.band.low_pct;
    document.getElementById('in-high').value = m.band.high_pct;
    bandLoaded = true;
  }

  const cal = m.calibration_state;
  const banner = document.getElementById('cal-banner');
  if (cal) {
    banner.style.display = 'flex';
    document.getElementById('cal-text').textContent = `Phase: ${cal.phase.toUpperCase()} (floor ${cal.floor_pct}%, min seen ${cal.min_pct_reached ?? '--'}%)`;
  } else {
    banner.style.display = 'none';
  }

  document.getElementById('empirical-note').textContent = (m.empirical && m.empirical.note) || '';

  const transRows = (m.transitions || []).slice().reverse().map(x =>
    `<tr><td>${(x.iso || '').replace('T',' ').slice(5,16)}</td><td><span class="pill ${x.to==='ON'?'on':'off'}">${x.to}</span></td><td>${x.pct ?? '?'}%</td><td>${x.mv ?? '?'}</td><td class="soft">${x.reason || ''}</td></tr>`
  ).join('');
  document.getElementById('tbl-trans').innerHTML = transRows || '<tr><td colspan="5" class="soft">No transitions recorded yet</td></tr>';

  const hpRows = (m.hp_checks || []).slice().reverse().map(x =>
    `<tr><td>${(x.iso_time || '').replace('T',' ').slice(5,16)}</td><td>${x.cycle_count ?? '?'}/${x.rated_cycles ?? 1000}</td><td>${x.temp_c != null ? x.temp_c + '°C' : '--'}</td><td>${x.full_charge_mwh ? x.full_charge_mwh.toLocaleString() : '--'}</td><td>${x.current_ma != null ? x.current_ma + ' mA' : '--'}</td></tr>`
  ).join('');
  document.getElementById('tbl-hp').innerHTML = hpRows || '<tr><td colspan="5" class="soft">No HP checks saved yet</td></tr>';
}

refresh();
setInterval(refresh, 10000);
</script>
</body>
</html>
"""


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
            path = urlparse(self.path).path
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
                    cfg = load_cfg_fn(cfg_path)
                    hb = json.loads(heartbeat_path.read_text(encoding="utf-8")) if heartbeat_path.exists() else {}
                    metrics = compute_metrics(cfg)
                    self._send_json(200, {"heartbeat": hb, "metrics": metrics})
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
                    hb = json.loads(heartbeat_path.read_text(encoding="utf-8")) if heartbeat_path.exists() else {}
                    full_mwh = (hb.get("telemetry") or {}).get("full_charge_mwh")
                    cal = start_calibration(float(body.get("floor_pct", 5.0)), current_full_mwh=full_mwh)
                    self._send_json(200, {"message": f"Calibration started (floor {cal['floor_pct']}%)", "calibration": cal})
                    return
                if path == "/api/calibrate/cancel":
                    save_calibration_state(None)
                    self._send_json(200, {"message": "Calibration cancelled — returning to auto mode"})
                    return
                if path == "/api/hp-check":
                    entry = save_hp_check(str(body.get("text", "")))
                    self._send_json(200, {"message": "Saved HP Battery Check", "entry": entry})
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
