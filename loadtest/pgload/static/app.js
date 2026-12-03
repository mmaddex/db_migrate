'use strict';
/* pg-loadtest UI: polls /api/state every second and renders four tabs.
   Plain DOM, no framework. Everything from the server is escaped. */

const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const css = (name) => getComputedStyle(document.documentElement).getPropertyValue(name).trim();

const S = { state: null, catalog: null, validation: null, valFetchedFor: null, tab: 'traffic', window: 300,
  pgRenderedAt: null, eventsRendered: -1, dragging: false, openIx: new Set() };
const KIND_LABEL = { simple: 'Primary key', indexed: 'Btree, expression, partial, BRIN, GIN array', text: 'Collation-sensitive text',
  hstore: 'hstore (GIN)', spatial: 'PostGIS (GiST)', join: 'Multi-table joins', seq: 'Tables with no index (full scans)', write: 'Writes' };

// ------------------------------------------------------------- formatting
const fmt = {
  n: (x, d = 0) => (x == null || Number.isNaN(x) ? '–' : Number(x).toLocaleString(undefined, { maximumFractionDigits: d, minimumFractionDigits: d })),
  rate: (x) => (x == null ? '–' : x < 10 ? fmt.n(x, 1) : fmt.n(x)),
  ms: (x) => (x == null ? '–' : x < 1 ? x.toFixed(2) : x < 10 ? x.toFixed(1) : fmt.n(x)),
  pct: (x) => (x == null ? '–' : (x * 100).toFixed(x > 0.999 ? 2 : 1) + '%'),
  bytes: (b) => {
    if (b == null) return '–';
    const u = ['B', 'KB', 'MB', 'GB', 'TB']; let i = 0; let v = Number(b);
    while (Math.abs(v) >= 1024 && i < u.length - 1) { v /= 1024; i++; }
    return (i ? v.toFixed(v < 10 ? 2 : 1) : v) + ' ' + u[i];
  },
  clock: (t) => (t ? new Date(t * 1000).toLocaleTimeString([], { hour12: false }) : '–'),
  when: (t) => (t ? new Date(t * 1000).toLocaleString([], { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false }) : '–'),
  dur: (s) => {
    if (s == null) return '–';
    s = Math.max(0, Math.round(s));
    const h = Math.floor(s / 3600); const m = Math.floor((s % 3600) / 60); const r = s % 60;
    return h ? `${h}h ${String(m).padStart(2, '0')}m` : m ? `${m}m ${String(r).padStart(2, '0')}s` : `${r}s`;
  },
};

async function api(path, body) {
  const opts = body === undefined ? {} : {
    method: 'POST', body: JSON.stringify(body),
    headers: { 'Content-Type': 'application/json', 'X-Loadtest-Request': '1' },
  };
  const r = await fetch(path, opts);
  const data = await r.json().catch(() => ({}));
  if (!r.ok && r.status !== 409) throw new Error(data.error || `${r.status} ${r.statusText}`);
  return data;
}
const control = async (body) => { try { await api('/api/control', body); await poll(); } catch (e) { alert(e.message); } };

// ------------------------------------------------------------------ theme
function initTheme() {
  let t = null;
  try { t = localStorage.getItem('pgload-theme'); } catch { /* storage off */ }
  if (t) document.documentElement.dataset.theme = t;
  $('#theme-toggle').addEventListener('click', () => {
    const dark = document.documentElement.dataset.theme
      ? document.documentElement.dataset.theme === 'dark'
      : matchMedia('(prefers-color-scheme: dark)').matches;
    const next = dark ? 'light' : 'dark';
    document.documentElement.dataset.theme = next;
    try { localStorage.setItem('pgload-theme', next); } catch { /* storage off */ }
    Object.values(charts).forEach((c) => c && c.draw());
  });
}

// ------------------------------------------------------------------- tabs
function showTab() {
  const t = (location.hash || '#traffic').slice(1);
  S.tab = ['traffic', 'postgres', 'indexes', 'timeline'].includes(t) ? t : 'traffic';
  $$('[data-tab]').forEach((a) => a.classList.toggle('active', a.dataset.tab === S.tab));
  $$('[data-panel]').forEach((p) => p.classList.toggle('hidden', p.dataset.panel !== S.tab));
  if (S.tab === 'indexes') loadValidation();
  if (S.tab === 'postgres') S.pgRenderedAt = null;
  render();
}

// ---------------------------------------------------------------- charts
class LineChart {
  /* Time-series lines with a crosshair tooltip, target bands and event markers.
     series: [{key, label, color: '--css-var', dashed, get(point)}]
     Live charts show the last S.window seconds up to the newest point. The
     Timeline tab passes range() -> [t0, t1], bucket() (seconds per point),
     gap() (a line breaks where points are further apart: no traffic, or the
     app was down) and onBrush(t0, t1), called after a drag across the chart. */
  constructor(host, opts) {
    this.host = host; this.o = opts; this.data = []; this.events = []; this.hover = null; this.brush = null;
    host.classList.add('chart');
    host.innerHTML = `<canvas height="${opts.height || 180}" aria-label="${esc(opts.label)}" role="img"></canvas><div class="tip hidden"></div>`;
    this.canvas = $('canvas', host); this.tip = $('.tip', host);
    this.canvas.addEventListener('mousemove', (e) => { this.hover = e.offsetX; if (this.brush) this.brush.x1 = e.offsetX; this.draw(); });
    this.canvas.addEventListener('mouseleave', () => { this.hover = null; this.draw(); });
    if (opts.onBrush) {
      this.canvas.classList.add('brushable');
      this.canvas.addEventListener('mousedown', (e) => { if (e.button === 0) { this.brush = { x0: e.offsetX, x1: e.offsetX }; e.preventDefault(); } });
      this.onUp = () => {
        const b = this.brush; this.brush = null;
        if (!b || !this.map || Math.abs(b.x1 - b.x0) < 6) { this.draw(); return; }
        const ta = this.map.t(Math.min(b.x0, b.x1)); const tb = this.map.t(Math.max(b.x0, b.x1));
        this.draw(); this.o.onBrush(Math.floor(ta), Math.ceil(tb));
      };
      window.addEventListener('mouseup', this.onUp);
    }
    this.ro = new ResizeObserver(() => this.draw()); this.ro.observe(host);
  }
  destroy() { this.ro.disconnect(); if (this.onUp) window.removeEventListener('mouseup', this.onUp); }
  set(data, events) { this.data = data || []; this.events = events || []; this.draw(); }
  draw() {
    const c = this.canvas; const dpr = window.devicePixelRatio || 1;
    const W = this.host.clientWidth; const H = this.o.height || 180;
    if (!W) return;
    c.width = W * dpr; c.height = H * dpr; c.style.height = H + 'px';
    const g = c.getContext('2d'); g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.clearRect(0, 0, W, H);
    const pad = { l: 52, r: 12, t: 16, b: 22 };
    const d = this.data; const series = this.o.series;
    const bk = this.o.bucket ? this.o.bucket() : 1;
    const gap = this.o.gap ? this.o.gap() : Infinity;
    let t0; let t1;
    if (this.o.range) [t0, t1] = this.o.range();
    else { t1 = d.length ? d[d.length - 1].t + 1 : Date.now() / 1000; t0 = t1 - S.window; }
    const span = Math.max(1, t1 - t0);
    let ymax = 0;
    for (const p of d) for (const s of series) { const v = s.get(p); if (v != null && v > ymax) ymax = v; }
    ymax = niceMax(ymax || this.o.minMax || 1);
    const X = (t) => pad.l + ((t - t0) / span) * (W - pad.l - pad.r);
    const Y = (v) => H - pad.b - (v / ymax) * (H - pad.t - pad.b);
    this.map = { t: (x) => t0 + ((x - pad.l) / (W - pad.l - pad.r)) * span };
    const when = (t) => (span > 86400 ? fmt.when(t) : fmt.clock(t));
    // target bands
    if (this.o.bands && d.length) {
      let start = 0;
      for (let i = 1; i <= d.length; i++) {
        if (i === d.length || d[i].target !== d[start].target) {
          const end = i === d.length ? (this.o.range ? d[i - 1].t + bk : t1) : d[i].t;
          const x0 = Math.max(pad.l, X(d[start].t)); const x1 = Math.min(W - pad.r, X(end));
          if (x1 > x0) {
            g.fillStyle = css(d[start].target === 'render' ? '--band-render' : '--band-heroku');
            g.fillRect(x0, pad.t, x1 - x0, H - pad.t - pad.b);
            if (x1 - x0 > 50) {
              g.fillStyle = css('--text-faint'); g.font = '500 11px ' + css('--font-default');
              g.fillText(d[start].target === 'render' ? 'Render' : 'Heroku', x0 + 6, pad.t + 11);
            }
          }
          start = i;
        }
      }
    }
    // grid + y axis
    g.strokeStyle = css('--grid'); g.lineWidth = 1; g.fillStyle = css('--axis');
    g.font = '11px ' + css('--font-mono'); g.textAlign = 'right'; g.textBaseline = 'middle';
    for (let i = 0; i <= 4; i++) {
      const v = (ymax * i) / 4; const y = Math.round(Y(v)) + 0.5;
      g.beginPath(); g.moveTo(pad.l, y); g.lineTo(W - pad.r, y); g.stroke();
      g.fillText(this.o.yFormat ? this.o.yFormat(v) : fmt.rate(v), pad.l - 6, y);
    }
    // x axis: round times, at most one label per 90 px
    g.textAlign = 'center'; g.textBaseline = 'top';
    const most = Math.max(2, Math.min(7, Math.floor((W - pad.l - pad.r) / 90)));
    const step = TICK_STEPS.find((s) => span / s <= most) || 604800;
    const tick = (t) => {
      const dt = new Date(t * 1000);
      if (step >= 86400) return dt.toLocaleDateString([], { month: 'short', day: 'numeric' });
      const hm = dt.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: step < 60 ? '2-digit' : undefined, hour12: false });
      return span > 86400 ? dt.toLocaleDateString([], { month: 'short', day: 'numeric' }) + ' ' + hm : hm;
    };
    // Steps of a day or more start at local midnight.
    const offset = step >= 86400 ? new Date(t0 * 1000).getTimezoneOffset() * 60 : 0;
    for (let t = Math.ceil((t0 - offset) / step) * step + offset; t < t1; t += step) {
      const x = X(t); if (x < pad.l + 15 || x > W - pad.r - 15) continue;
      g.fillText(tick(t), x, H - pad.b + 6);
    }
    // events
    for (const e of this.events) {
      if (e.t < t0 || e.t > t1) continue;
      const x = Math.round(X(e.t)) + 0.5;
      g.strokeStyle = css('--text-faint'); g.setLineDash([2, 3]); g.beginPath(); g.moveTo(x, pad.t); g.lineTo(x, H - pad.b); g.stroke();
      g.setLineDash([]);
    }
    // series: a line per run of points, a dot for a point on its own
    for (const s of series) {
      const runs = []; let run = []; let last = null;
      for (const p of d) {
        const v = s.get(p);
        if (run.length && (v == null || p.t - last > gap)) { runs.push(run); run = []; }
        if (v == null) continue;
        run.push([X(p.t + bk / 2), Y(Math.min(v, ymax))]); last = p.t;
      }
      if (run.length) runs.push(run);
      g.strokeStyle = css(s.color); g.fillStyle = css(s.color); g.lineWidth = 2; g.lineJoin = 'round'; g.setLineDash(s.dashed ? [5, 4] : []);
      for (const r of runs) {
        if (r.length === 1) { g.beginPath(); g.arc(r[0][0], r[0][1], 2, 0, 7); g.fill(); continue; }
        g.beginPath(); g.moveTo(r[0][0], r[0][1]);
        for (let i = 1; i < r.length; i++) g.lineTo(r[i][0], r[i][1]);
        g.stroke();
      }
      g.setLineDash([]);
    }
    // drag selection
    if (this.brush) {
      const xa = Math.max(pad.l, Math.min(this.brush.x0, this.brush.x1)); const xb = Math.min(W - pad.r, Math.max(this.brush.x0, this.brush.x1));
      g.fillStyle = css('--brush'); g.fillRect(xa, pad.t, xb - xa, H - pad.t - pad.b);
    }
    // crosshair + tooltip
    this.tip.classList.add('hidden');
    if (this.hover != null && d.length && this.hover > pad.l && !this.brush) {
      const t = this.map.t(this.hover);
      let best = null;
      for (const p of d) if (!best || Math.abs(p.t + bk / 2 - t) < Math.abs(best.t + bk / 2 - t)) best = p;
      if (best && Math.abs(best.t + bk / 2 - t) <= Math.max(bk, span / 40)) {
        const x = Math.round(X(best.t + bk / 2)) + 0.5;
        g.strokeStyle = css('--border-strong'); g.beginPath(); g.moveTo(x, pad.t); g.lineTo(x, H - pad.b); g.stroke();
        for (const s of series) {
          const v = s.get(best); if (v == null) continue;
          g.fillStyle = css('--chart-surface'); g.beginPath(); g.arc(x, Y(Math.min(v, ymax)), 5, 0, 7); g.fill();
          g.fillStyle = css(s.color); g.beginPath(); g.arc(x, Y(Math.min(v, ymax)), 3.5, 0, 7); g.fill();
        }
        const evs = this.events.filter((e) => e.t >= best.t - Math.max(1, span / 300) && e.t < best.t + bk + Math.max(1, span / 300));
        this.tip.innerHTML = `<div class="faint">${when(best.t)}${bk > 1 ? ' + ' + fmt.dur(bk) : ''}${best.target ? ' · ' + (best.target === 'render' ? 'Render' : 'Heroku') : ''}</div>`
          + series.map((s) => `<div class="row"><span><span class="swatch" style="background:${css(s.color)}"></span> ${esc(s.label)}</span><b>${esc((this.o.yFormat || fmt.rate)(s.get(best)))}</b></div>`).join('')
          + evs.slice(0, 6).map((e) => `<div class="faint">◆ ${esc(e.text)}</div>`).join('') + (evs.length > 6 ? `<div class="faint">◆ and ${evs.length - 6} more</div>` : '');
        this.tip.classList.remove('hidden');
        const tw = this.tip.offsetWidth;
        this.tip.style.left = Math.min(W - tw - 4, Math.max(4, x + 12 + tw > W ? x - tw - 12 : x + 12)) + 'px';
        this.tip.style.top = pad.t + 'px';
      }
    }
  }
}
const TICK_STEPS = [1, 2, 5, 10, 15, 30, 60, 120, 180, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400, 172800, 604800];
function niceMax(v) {
  const p = Math.pow(10, Math.floor(Math.log10(v))); const m = v / p;
  return (m <= 1 ? 1 : m <= 2 ? 2 : m <= 2.5 ? 2.5 : m <= 5 ? 5 : 10) * p;
}
function legend(series) {
  return `<div class="legend">${series.map((s) => `<span><i class="line${s.dashed ? ' dashed' : ''}" style="background:var(${s.color});color:var(${s.color})"></i>${esc(s.label)}</span>`).join('')}</div>`;
}
const charts = {};

// ------------------------------------------------------------ control bar
const rpsToSlider = (r, max) => Math.round(Math.sqrt(Math.max(0, r) / max) * 1000);
const sliderToRps = (v, max) => { const r = max * (v / 1000) ** 2; return r < 20 ? Math.round(r * 2) / 2 : Math.round(r); };

function initControls() {
  const slider = $('#rps-slider'); const input = $('#rps-input');
  slider.addEventListener('input', () => { S.dragging = true; input.value = sliderToRps(+slider.value, S.state.engine.max_rps); });
  slider.addEventListener('change', () => { S.dragging = false; control({ rps: sliderToRps(+slider.value, S.state.engine.max_rps) }); });
  input.addEventListener('change', () => control({ rps: +input.value || 0 }));
  $('#writes-btn').addEventListener('click', () => control({ writes: !S.state.engine.writes }));
  $('#pause-btn').addEventListener('click', () => control({ paused: !S.state.engine.paused }));
}

function renderControls() {
  const e = S.state.engine;
  const seg = $('#target-seg');
  const tgts = [['heroku', 'Heroku'], ['render', 'Render']];
  const html = tgts.map(([k, l]) => {
    const t = e.targets[k];
    return `<button type="button" data-target="${k}" aria-pressed="${e.active === k}" ${t ? '' : 'disabled'} title="${esc(t ? t.display : 'not configured')}">${l}</button>`;
  }).join('');
  if (seg.dataset.html !== html) {
    seg.innerHTML = html; seg.dataset.html = html;
    $$('button', seg).forEach((b) => b.addEventListener('click', () => {
      if (b.dataset.target !== S.state.engine.active) control({ target: b.dataset.target });
    }));
  }
  const presets = [0, 10, 50, 100, 250, 500, 1000, 2000, 5000].filter((x) => x <= e.max_rps);
  const ph = presets.map((p) => `<button type="button" data-rps="${p}" aria-pressed="${e.rps === p}">${p}</button>`).join('');
  const ps = $('#rps-presets');
  if (ps.dataset.html !== ph) {
    ps.innerHTML = ph; ps.dataset.html = ph;
    $$('button', ps).forEach((b) => b.addEventListener('click', () => control({ rps: +b.dataset.rps })));
  }
  if (!S.dragging) $('#rps-slider').value = rpsToSlider(e.rps, e.max_rps);
  if (document.activeElement !== $('#rps-input') && !S.dragging) $('#rps-input').value = e.rps;
  $('#rps-input').max = e.max_rps;
  const wb = $('#writes-btn');
  wb.innerHTML = e.writes ? '<span class="dot on"></span> On' : `<span class="dot off"></span> Paused ${fmt.dur(Date.now() / 1000 - e.write_pause_started)}`;
  wb.title = e.writes ? 'Pause writes (like Heroku maintenance mode)' : 'Resume writes';
  $('#pause-btn').textContent = e.paused ? 'Resume traffic' : 'Pause traffic';
  const n = e.now;
  $('#live').innerHTML = `<span><b>${fmt.rate(n.rps)}</b> <span class="faint">req/s</span></span>`
    + `<span><b>${fmt.ms(n.p95)}</b> <span class="faint">ms p95</span></span>`
    + `<span class="${n.err > 0 ? 'err-text' : ''}"><b>${fmt.rate(n.err)}</b> <span class="faint">err/s</span></span>`
    + `<span><b>${e.inflight}</b> <span class="faint">in flight</span></span>`;
  $('#user-chip').textContent = S.state.user ? `signed in as ${S.state.user}` : '';
}

// ---------------------------------------------------------------- traffic
function buildTraffic() {
  const p = $('#panel-traffic');
  const thr = [
    { key: 'target', label: 'Target rate', color: '--axis', dashed: true, get: (x) => x.rps_target },
    { key: 'ok', label: 'Completed', color: '--series-1', get: (x) => x.ok },
    { key: 'err', label: 'Errors', color: '--status-critical', get: (x) => x.err },
    { key: 'shed', label: 'Shed (concurrency limit)', color: '--status-shed', get: (x) => x.shed },
  ];
  const lat = [
    { key: 'p50', label: 'p50', color: '--seq-1', get: (x) => x.p50 },
    { key: 'p95', label: 'p95', color: '--seq-2', get: (x) => x.p95 },
    { key: 'p99', label: 'p99', color: '--seq-3', get: (x) => x.p99 },
  ];
  p.innerHTML = `
    <div class="card" id="cutover-card">
      <div class="card-head"><h2>Cutover</h2><span class="faint small">Mirror pg-migrate's runbook: stop writes, cut over, move traffic, resume, validate.</span></div>
      <div class="card-body"><div class="steps" id="steps"></div>
        <div class="btn-row"><input class="input" id="marker-input" placeholder="Note on the timeline, e.g. Load schema started" style="flex:1;min-width:220px">
        <button class="btn btn-ghost btn-sm" id="marker-btn" type="button">Add to timeline</button></div>
      </div>
    </div>
    <div class="tiles" id="tiles"></div>
    <div class="grid-2">
      <div class="card"><div class="card-head"><h2>Throughput</h2><div class="btn-row"><span class="faint small">req/s</span>
        <div class="seg" id="window-seg"><button type="button" data-w="300">5 min</button><button type="button" data-w="900">15 min</button></div></div></div>
        <div class="card-body">${legend(thr)}<div id="chart-thr"></div></div></div>
      <div class="card"><div class="card-head"><h2>Latency</h2><span class="faint small">ms, completed requests, per second</span></div>
        <div class="card-body">${legend(lat)}<div id="chart-lat"></div></div></div>
    </div>
    <div class="card">
      <div class="card-head"><h2>Query mix</h2>
        <div class="btn-row"><span class="faint small">Weights are relative; 0 turns a query off. Stats cover both databases; hover a query for its SQL.</span>
        <button class="btn btn-ghost btn-sm" id="weights-default" type="button">Default weights</button>
        <button class="btn btn-ghost btn-sm" id="reset-stats" type="button">Reset stats</button></div></div>
      <div class="card-body flush table-wrap"><table class="t" id="qtable"></table></div>
    </div>
    <div class="card"><div class="card-head"><h2>Recent errors</h2><span class="faint small" id="err-count"></span></div>
      <div class="card-body flush table-wrap"><table class="t" id="errtable"></table></div></div>`;
  charts.thr = new LineChart($('#chart-thr'), { label: 'Throughput', series: thr, bands: true, height: 200 });
  charts.lat = new LineChart($('#chart-lat'), { label: 'Latency', series: lat, bands: true, height: 200, yFormat: fmt.ms });
  $$('#window-seg button').forEach((b) => b.addEventListener('click', () => { S.window = +b.dataset.w; poll(); }));
  $('#marker-btn').addEventListener('click', () => {
    const v = $('#marker-input').value.trim(); if (!v) return;
    $('#marker-input').value = ''; control({ marker: v });
  });
  $('#marker-input').addEventListener('keydown', (e) => { if (e.key === 'Enter') $('#marker-btn').click(); });
  $('#reset-stats').addEventListener('click', () => control({ reset_stats: true }));
  $('#weights-default').addEventListener('click', () => {
    const w = {}; S.catalog.queries.forEach((q) => { w[q.name] = q.default_weight; }); control({ weights: w });
  });
  buildQueryTable();
}

function buildQueryTable() {
  const t = $('#qtable');
  const byKind = {};
  S.catalog.queries.forEach((q) => { (byKind[q.kind] = byKind[q.kind] || []).push(q); });
  let h = `<thead><tr><th class="r">Weight</th><th>Query</th><th>Indexes it should use</th><th class="r">req/s</th>
    <th class="r">p50 ms</th><th class="r">p95 ms</th><th class="r">p99 ms</th><th class="r">OK</th><th class="r">Errors</th><th>Last error</th></tr></thead><tbody>`;
  for (const kind of S.catalog.kinds) {
    if (!byKind[kind]) continue;
    h += `<tr class="group"><td colspan="10"><div class="btn-row" style="justify-content:space-between">
      <span>${esc(KIND_LABEL[kind] || kind)}</span><span class="btn-row">
      <button class="btn btn-ghost btn-sm" type="button" data-kind-on="${kind}">${kind === 'seq' ? 'Turn on (slow on big tables)' : 'All on'}</button>
      <button class="btn btn-ghost btn-sm" type="button" data-kind-off="${kind}">All off</button></span></div></td></tr>`;
    for (const q of byKind[kind]) {
      h += `<tr data-q="${q.name}"><td class="r"><input class="input w-weight" type="number" min="0" step="1" data-weight="${q.name}" aria-label="Weight of ${esc(q.label)}"></td>
        <td title="${esc(q.sql)}${q.note ? '\n\n' + esc(q.note) : ''}">${esc(q.label)}${q.note ? ' <span class="faint">ⓘ</span>' : ''}<div class="faint small mono">${esc(q.name)}</div></td>
        <td class="small mono faint">${q.indexes.map(esc).join('<br>')}</td>
        <td class="r" data-c="rps"></td><td class="r" data-c="p50"></td><td class="r" data-c="p95"></td><td class="r" data-c="p99"></td>
        <td class="r" data-c="ok"></td><td class="r" data-c="err"></td><td class="small" data-c="last"><div class="trunc"></div></td></tr>`;
    }
  }
  t.innerHTML = h + '</tbody>';
  $$('input[data-weight]', t).forEach((inp) => inp.addEventListener('change', () => control({ weights: { [inp.dataset.weight]: +inp.value || 0 } })));
  $$('[data-kind-on]', t).forEach((b) => b.addEventListener('click', () => {
    const w = {}; S.catalog.queries.filter((q) => q.kind === b.dataset.kindOn).forEach((q) => { w[q.name] = q.default_weight || 1; }); control({ weights: w });
  }));
  $$('[data-kind-off]', t).forEach((b) => b.addEventListener('click', () => {
    const w = {}; S.catalog.queries.filter((q) => q.kind === b.dataset.kindOff).forEach((q) => { w[q.name] = 0; }); control({ weights: w });
  }));
}

function renderTraffic() {
  const st = S.state; const e = st.engine;
  if (!$('#qtable')) buildTraffic();
  $$('#window-seg button').forEach((b) => b.setAttribute('aria-pressed', String(+b.dataset.w === S.window)));
  // cutover steps
  const ev = e.events; const lastOf = (k, txt) => [...ev].reverse().find((x) => x.kind === k && (!txt || x.text.includes(txt)));
  const toRender = lastOf('target'); const paused = !e.writes;
  const valDone = st.validation && st.validation.finished_at;
  const steps = [
    { n: 1, title: 'Stop writes on Heroku', text: 'Like <code>heroku maintenance:on</code>: write queries leave the mix, reads continue.',
      done: paused || e.active === 'render', btn: paused || e.active !== 'heroku' ? '' : `<button class="btn btn-secondary btn-sm" data-act="pause-writes">Pause writes</button>` },
    { n: 2, title: 'Cut over in pg-migrate', text: 'Run <b>Cut over</b> on the migration page. It waits for Bucardo, compares row counts and indexes, sets sequences, hands ownership over.',
      done: !!lastOf('marker', 'cutover finished'), btn: `<button class="btn btn-ghost btn-sm" data-act="mark-start">Mark started</button><button class="btn btn-ghost btn-sm" data-act="mark-done">Mark finished</button>` },
    { n: 3, title: 'Move traffic to Render', text: e.targets.render ? `Reads and writes go to <span class="mono">${esc(e.targets.render.display)}</span>.` : 'Set RENDER_DATABASE_URL first.',
      done: e.active === 'render', btn: e.active === 'render' || !e.targets.render ? '' : `<button class="btn btn-secondary btn-sm" data-act="to-render">Switch to Render</button>` },
    { n: 4, title: 'Resume writes', text: 'Writes on Render fail with <i>permission denied</i> until cutover has handed ownership over.',
      done: e.writes && e.active === 'render', btn: paused ? `<button class="btn btn-primary btn-sm" data-act="resume-writes">Resume writes</button>` : '' },
  ];
  const down = paused ? Date.now() / 1000 - e.write_pause_started : (e.write_downtimes.length ? e.write_downtimes[e.write_downtimes.length - 1].seconds : null);
  const stepsHtml = steps.map((s) => `<div class="step ${s.done ? 'done' : ''}"><span class="n">${s.done ? '✓ ' : ''}Step ${s.n}</span><h3>${s.title}</h3><p class="small muted">${s.text}</p><div class="btn-row">${s.btn}</div></div>`).join('')
    + `<div class="step"><span class="n">Write downtime</span><div class="downtime ${paused ? 'warn-text' : ''}">${down == null ? '–' : fmt.dur(down)}</div>
      <p class="small muted">${paused ? 'Writes paused since ' + fmt.clock(e.write_pause_started) : down == null ? 'Starts when you pause writes.' : 'Last write pause.'}</p>
      <div class="btn-row"><button class="btn btn-ghost btn-sm" data-act="validate">${valDone ? 'Re-run' : 'Run'} index checks</button></div></div>`;
  const stepsEl = $('#steps');
  if (stepsEl.dataset.html !== stepsHtml) {
    stepsEl.innerHTML = stepsHtml; stepsEl.dataset.html = stepsHtml;
    stepsEl.style.gridTemplateColumns = '';
    $$('[data-act]', stepsEl).forEach((b) => b.addEventListener('click', () => {
      const a = b.dataset.act;
      if (a === 'pause-writes') control({ writes: false });
      if (a === 'resume-writes') control({ writes: true });
      if (a === 'to-render' && confirm('Send all traffic to Render now?')) control({ target: 'render' });
      if (a === 'mark-start') control({ marker: 'pg-migrate cutover started' });
      if (a === 'mark-done') control({ marker: 'pg-migrate cutover finished' });
      if (a === 'validate') { runValidation(); location.hash = '#indexes'; }
    }));
  }
  // tiles
  const n = e.now; const tot = e.totals;
  const tile = (label, v, unit, sub, cls = '') => `<div class="tile"><span class="overline">${label}</span><span class="v ${cls}">${v}<small>${unit}</small></span><span class="s">${sub}</span></div>`;
  $('#tiles').innerHTML = [
    tile('Target', fmt.rate(e.paused ? 0 : e.rps), 'req/s', e.paused ? 'paused' : `max ${fmt.n(e.max_rps)}`),
    tile('Achieved', fmt.rate(n.rps), 'req/s', `${fmt.n(tot.ok || 0)} ok total`),
    tile('p50', fmt.ms(n.p50), 'ms', 'last 10 s'),
    tile('p95', fmt.ms(n.p95), 'ms', 'last 10 s'),
    tile('p99', fmt.ms(n.p99), 'ms', 'last 10 s'),
    tile('Errors', fmt.rate(n.err), '/s', `${fmt.n(tot.err || 0)} total`, n.err > 0 ? 'err-text' : ''),
    tile('Shed', fmt.rate(n.shed), '/s', `limit ${e.limit} in flight${e.limit < e.concurrency ? ' (capped)' : ''}`, n.shed > 0 ? 'warn-text' : ''),
    tile('Traffic to', e.targets[e.active].label, '', esc(e.targets[e.active].display)),
  ].join('');
  const evs = e.events.filter((x) => ['target', 'writes', 'marker', 'pause', 'validation'].includes(x.kind));
  charts.thr.set(st.series, evs); charts.lat.set(st.series, evs);
  // query rows
  for (const tr of $$('#qtable tr[data-q]')) {
    const name = tr.dataset.q; const qs = e.queries[name]; const w = e.weights[name];
    const inp = $('input', tr);
    if (document.activeElement !== inp) inp.value = w;
    const isWrite = S.catalog.queries.find((q) => q.name === name).write;
    tr.classList.toggle('off', !w || (isWrite && !e.writes));
    const set = (c, v) => { const td = $(`[data-c="${c}"]`, tr); if (td.textContent !== v) td.textContent = v; };
    set('rps', fmt.rate(qs.rps)); set('p50', fmt.ms(qs.p50)); set('p95', fmt.ms(qs.p95)); set('p99', fmt.ms(qs.p99));
    set('ok', fmt.n(qs.ok)); set('err', fmt.n(qs.err));
    $('[data-c="err"]', tr).classList.toggle('err-text', qs.err_recent > 0);
    const le = qs.last_error; const lt = $('[data-c="last"] .trunc', tr);
    const txt = le ? `${fmt.clock(le.t)} ${le.target}: ${le.code} ${le.message}` : '';
    if (lt.textContent !== txt) { lt.textContent = txt; lt.title = txt; lt.classList.toggle('err-text', !!le && Date.now() / 1000 - le.t < 30); }
  }
  $('#err-count').textContent = e.errors.length ? `latest ${e.errors.length}` : 'none';
  $('#errtable').innerHTML = e.errors.length
    ? `<thead><tr><th>Time</th><th>Database</th><th>Query</th><th>Code</th><th>Message</th></tr></thead><tbody>${e.errors.slice(0, 15).map((x) => `<tr><td class="num">${fmt.clock(x.t)}</td><td>${esc(e.targets[x.target] ? e.targets[x.target].label : x.target)}</td><td class="mono small">${esc(x.query)}</td><td class="mono small">${esc(x.code)}</td><td class="err-text">${esc(x.message)}</td></tr>`).join('')}</tbody>`
    : '<tbody><tr><td class="faint">No errors.</td></tr></tbody>';
}

// --------------------------------------------------------------- postgres
function poolLine(t) {
  /* The load pool's size against the database user's connection limit (Target.pool_max). */
  const st = t.pool || {}; const lim = t.conn_limit;
  const open = `${fmt.n(st.pool_size)} open, up to ${fmt.n(t.pool_max)}`;
  if (!lim) return `${open} <span class="faint">· connection limit not read yet</span>`;
  const whose = lim.source === 'role' ? 'this user' : 'the server';
  const capped = t.pool_max < S.state.engine.concurrency;
  return `${open}${capped ? ' <span class="warn-text">(capped)</span>' : ''} <span class="faint">· ${whose} allows ${fmt.n(lim.limit)}; ${t.stats_pool_max} kept for stats, ${t.headroom} for others such as Bucardo</span>`;
}
function renderPostgres() {
  const st = S.state; const pg = st.pg; const names = Object.keys(pg);
  const stamp = names.map((k) => pg[k].at || pg[k].error_at || 0).join(',');
  if (S.pgRenderedAt === stamp && $('#pg-side')) return;
  S.pgRenderedAt = stamp;
  const L = (k) => st.engine.targets[k].label;
  const v = (k, f) => { try { return f(pg[k], k); } catch { return '–'; } };
  const rows = [
    ['Status', (p) => (p.ok ? `<span class="chip ok">polled ${fmt.clock(p.at)}</span>` : `<span class="chip bad">${esc(p.error)}</span>`)],
    ['Server', (p) => esc(p.info.version)],
    ['Collation', (p) => `<b>${esc(p.info.collate)}</b> <span class="faint">ctype ${esc(p.info.ctype)} · ${esc(p.info.provider)}${p.info.collversion ? ' ' + esc(p.info.collversion) : ''}${p.info.collversion_actual && p.info.collversion_actual !== p.info.collversion ? ' (OS now ' + esc(p.info.collversion_actual) + ')' : ''}</span>`],
    ['Database size', (p) => fmt.bytes(p.info.size)],
    ['App user can write', (p) => (p.privileges ? (p.privileges.insert ? '<span class="ok-text">yes</span>' : '<span class="warn-text">no (read-only until cutover)</span>') + ` <span class="faint">· tables owned by ${esc(p.privileges.owner)}</span>` : '–')],
    ['Connections', (p) => `${p.activity.active} active · ${p.activity.idle} idle · ${p.activity.idle_in_tx} idle in tx <span class="faint">· ${p.activity.total} of ${p.info.max_connections} · pgload ${p.activity.pgload}${p.activity.bucardo ? ' · bucardo ' + p.activity.bucardo : ''}</span>`],
    ['Load pool', (p, k) => poolLine(st.engine.targets[k])],
    ['Commits / rollbacks', (p) => `${fmt.rate(p.rates.commits)} <span class="faint">/s</span> · ${fmt.rate(p.rates.rollbacks)} <span class="faint">/s</span>`],
    ['Cache hit', (p) => fmt.pct(p.rates.cache_hit)],
    ['Rows read', (p) => `${fmt.n(p.rates.returned)} <span class="faint">returned/s</span> · ${fmt.n(p.rates.fetched)} <span class="faint">fetched/s</span>`],
    ['Rows written', (p) => `${fmt.rate(p.rates.inserted)} ins · ${fmt.rate(p.rates.updated)} upd · ${fmt.rate(p.rates.deleted)} del <span class="faint">/s</span>`],
    ['Waiting on locks', (p) => `${p.activity.waiting_on_locks} sessions · ${p.locks_waiting} lock requests`],
    ['Longest open transaction', (p) => `<span class="${p.activity.longest_tx_s > 30 ? 'warn-text' : ''}">${fmt.dur(p.activity.longest_tx_s)}</span>`],
    ['Temp / deadlocks', (p) => `${fmt.bytes(p.rates.temp_bytes)}<span class="faint">/s</span> · ${fmt.n(p.db.deadlocks)} deadlocks`],
    ['Bucardo on this side', (p) => (p.bucardo ? `${p.bucardo.delta_tables} delta tables · ≈${fmt.n(p.bucardo.delta_rows)} changes queued` : '<span class="faint">no bucardo schema</span>')],
  ];
  // replication catch-up from max ids
  let catchup = '';
  if (names.length === 2 && pg.heroku && pg.render && pg.heroku.max_ids && pg.render.max_ids) {
    const H = pg.heroku.max_ids; const R = pg.render.max_ids;
    catchup = `<div class="card"><div class="card-head"><h2>Replication catch-up</h2><span class="faint small">Newest ids on each side (through primary keys). Writes on Heroku should show up on Render within seconds while Bucardo runs.</span></div>
      <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Table</th><th class="r">Heroku</th><th class="r">Render</th><th class="r">Render behind by</th></tr></thead><tbody>
      ${['users', 'orders', 'payments', 'reviews'].map((k) => {
        const d = (H[k] ?? 0) - (R[k] ?? 0);
        return `<tr><td>${k}</td><td class="r">${fmt.n(H[k])}</td><td class="r">${fmt.n(R[k])}</td><td class="r ${d > 0 ? 'warn-text' : ''}">${d > 0 ? fmt.n(d) : d < 0 ? fmt.n(-d) + ' ahead' : '0'}</td></tr>`;
      }).join('')}
      <tr><td>newest order placed</td><td class="r">${fmt.clock(H.latest_order_at)}</td><td class="r">${fmt.clock(R.latest_order_at)}</td>
      <td class="r">${H.latest_order_at && R.latest_order_at ? fmt.dur(Math.max(0, H.latest_order_at - R.latest_order_at)) : '–'}</td></tr></tbody></table></div></div>`;
  }
  const tps = [
    { label: 'Heroku commits/s', color: '--series-1', get: (x) => x.heroku },
    { label: 'Render commits/s', color: '--series-2', get: (x) => x.render },
  ].filter((s) => names.includes(s.label.split(' ')[0].toLowerCase()));
  // table activity
  const tables = new Set(); names.forEach((k) => Object.keys((pg[k] && pg[k].tables) || {}).forEach((t) => tables.add(t)));
  const tcell = (k, t) => {
    const x = (pg[k] && pg[k].tables && pg[k].tables[t]) || null;
    if (!x) return '<td class="r faint">–</td><td class="r faint">–</td><td class="r faint">–</td><td class="r faint">–</td>';
    return `<td class="r">${fmt.rate(x.idx_scan_s)}</td><td class="r ${x.seq_scan_s > 0 && x.bytes > 64e6 ? 'warn-text' : ''}">${fmt.rate(x.seq_scan_s)}</td><td class="r">${fmt.rate(x.writes_s)}</td><td class="r">${fmt.bytes(x.bytes)}</td>`;
  };
  const tableRows = [...tables].sort().map((t) => `<tr><td>${esc(t)}</td>${names.map((k) => tcell(k, t)).join('')}</tr>`).join('');
  // indexes
  const idx = new Map();
  names.forEach((k) => Object.entries((pg[k] && pg[k].indexes) || {}).forEach(([n, x]) => {
    const r = idx.get(n) || { name: n, table: x.table }; r[k] = x; idx.set(n, r);
  }));
  const idxRows = [...idx.values()].sort((a, b) => Math.max(...names.map((k) => (b[k] && b[k].scans_s) || 0)) - Math.max(...names.map((k) => (a[k] && a[k].scans_s) || 0)));
  const unused = (k) => [...idx.values()].filter((r) => r[k] && r[k].scans === 0).length;
  const stmts = (k) => {
    const s = pg[k] && pg[k].statements;
    if (!s) return '<p class="faint small">pg_stat_statements isn\'t installed here.</p>';
    if (s.error) return `<p class="faint small">${esc(s.error)}</p>`;
    return `<table class="t"><thead><tr><th>Query</th><th class="r">Calls</th><th class="r">Mean ms</th><th class="r">Total s</th></tr></thead><tbody>${s.map((r) => `<tr><td class="mono small"><div class="trunc" title="${esc(r.query)}">${esc(r.query)}</div></td><td class="r">${fmt.n(r.calls)}</td><td class="r">${fmt.ms(r.mean_ms)}</td><td class="r">${fmt.n(r.total_ms / 1000, 1)}</td></tr>`).join('')}</tbody></table>`;
  };
  const longest = (k) => {
    const l = (pg[k] && pg[k].longest) || [];
    if (!l.length) return '<p class="faint small">No open transactions.</p>';
    return `<table class="t"><thead><tr><th class="r">Open</th><th>App</th><th>State</th><th>Query</th></tr></thead><tbody>${l.map((r) => `<tr><td class="r">${fmt.dur(r.tx_s)}</td><td class="small">${esc(r.app)}</td><td class="small">${esc(r.state)}${r.wait ? ' · ' + esc(r.wait) : ''}</td><td class="mono small"><div class="trunc" title="${esc(r.query)}">${esc(r.query)}</div></td></tr>`).join('')}</tbody></table>`;
  };
  $('#panel-postgres').innerHTML = `
    <div class="card" id="pg-side"><div class="card-head"><h2>Side by side</h2><span class="faint small">Polled every few seconds on a separate connection pool; rates are per second between polls.</span></div>
      <div class="card-body flush table-wrap"><table class="t"><thead><tr><th></th>${names.map((k) => `<th>${L(k)} <span class="faint mono">${esc(st.engine.targets[k].display)}</span></th>`).join('')}</tr></thead>
      <tbody>${rows.map(([label, f]) => `<tr><td class="faint">${label}</td>${names.map((k) => `<td>${v(k, f)}</td>`).join('')}</tr>`).join('')}</tbody></table></div></div>
    ${catchup}
    <div class="card"><div class="card-head"><h2>Commits per second</h2><span class="faint small">all sessions, not just this app</span></div>
      <div class="card-body">${legend(tps)}<div id="chart-tps"></div></div></div>
    <div class="card"><div class="card-head"><h2>Tables</h2><span class="faint small">Index scans, sequential scans and row writes per second. A sequential scan on a large table is highlighted: on Render it can mean an index is still being built.</span></div>
      <div class="card-body flush table-wrap"><table class="t"><thead>
        <tr><th></th>${names.map((k) => `<th colspan="4">${L(k)}</th>`).join('')}</tr>
        <tr><th>Table</th>${names.map(() => '<th class="r">idx scans/s</th><th class="r">seq scans/s</th><th class="r">writes/s</th><th class="r">size</th>').join('')}</tr></thead>
        <tbody>${tableRows}</tbody></table></div></div>
    <div class="card"><div class="card-head"><h2>Indexes</h2><span class="faint small">Busiest first. Never scanned since stats reset: ${names.map((k) => `${L(k)} ${unused(k)}`).join(' · ')}</span></div>
      <div class="card-body flush table-wrap" style="max-height:420px;overflow:auto"><table class="t"><thead><tr><th>Index</th><th>Table</th>${names.map((k) => `<th class="r">${L(k)} scans/s</th><th class="r">size</th>`).join('')}</tr></thead>
      <tbody>${idxRows.map((r) => `<tr><td class="mono small">${esc(r.name)}${names.some((k) => r[k] && r[k].valid === false) ? ' <span class="chip bad">invalid</span>' : ''}</td><td class="small">${esc(r.table)}</td>${names.map((k) => (r[k] ? `<td class="r">${fmt.rate(r[k].scans_s)}</td><td class="r">${fmt.bytes(r[k].bytes)}</td>` : '<td class="r faint">missing</td><td></td>')).join('')}</tr>`).join('')}</tbody></table></div></div>
    <div class="grid-2">${names.map((k) => `<div class="card"><div class="card-head"><h2>${L(k)}: top statements</h2><span class="faint small">pg_stat_statements, by total time</span></div><div class="card-body flush table-wrap">${stmts(k)}</div></div>`).join('')}</div>
    <div class="grid-2">${names.map((k) => `<div class="card"><div class="card-head"><h2>${L(k)}: oldest open transactions</h2><span class="faint small">Long ones hold up pg-migrate's cutover</span></div><div class="card-body flush table-wrap">${longest(k)}</div></div>`).join('')}</div>`;
  if (charts.tps) charts.tps.destroy();
  charts.tps = new LineChart($('#chart-tps'), { label: 'Commits per second', series: tps, height: 180 });
  const pts = []; const hist = st.pg_history;
  const times = new Set(); names.forEach((k) => (hist[k] || []).forEach((p) => times.add(Math.round(p.t))));
  [...times].sort((a, b) => a - b).forEach((t) => {
    const p = { t };
    names.forEach((k) => { const h = (hist[k] || []).find((x) => Math.round(x.t) === t); p[k] = h ? h.tps : null; });
    pts.push(p);
  });
  // stats poll on its own cadence: join points per database
  const merged = []; let last = {};
  for (const p of pts) { last = { ...last, ...Object.fromEntries(Object.entries(p).filter(([, x]) => x != null)) }; merged.push({ ...last, t: p.t }); }
  charts.tps.set(merged, st.engine.events.filter((x) => ['target', 'writes', 'marker'].includes(x.kind)));
}

// ------------------------------------------------------------ validation
async function loadValidation() {
  try { S.validation = await api('/api/validation'); S.valFetchedFor = S.validation.result && S.validation.result.finished_at; renderIndexes(); } catch (e) { /* shown on next poll */ }
}
async function runValidation() {
  try { await api('/api/validate', { parity: true }); await poll(); } catch (e) { alert(e.message); }
}

const VERDICT_LABEL = { pass: 'pass', expected: 'differs, as expected', fail: 'FAIL', error: 'error', mismatch: 'mismatch', skipped: 'skipped', incomplete: 'incomplete', single: 'one side' };
const verdict = (v) => `<span class="verdict ${esc(v)}">${v === 'pass' ? '✓ ' : v === 'fail' || v === 'mismatch' ? '✕ ' : ''}${esc(VERDICT_LABEL[v] || v)}</span>`;

function renderIndexes() {
  const p = $('#panel-indexes');
  const sv = S.state && S.state.validation;
  const running = sv && sv.running;
  const r = S.validation && S.validation.result;
  const head = `<div class="card"><div class="card-head"><h2>Indexes and collation</h2>
      <div class="btn-row"><span class="faint small" id="val-progress">${running ? 'Running: ' + esc(sv.progress) : r ? 'Last run ' + fmt.clock(r.finished_at) + ` (${fmt.dur(r.finished_at - r.started_at)})` : 'Not run yet.'}</span>
      <button class="btn btn-primary btn-sm" id="val-run" type="button" ${running ? 'disabled' : ''}>${r ? 'Run again' : 'Run checks'}</button></div></div>
    <div class="card-body"><p class="muted small">Checks every btree index whose key is text, on both databases, without full scans:
      each index's order is compared with its own server's sort, rows sampled by primary key are found again through the index,
      and the same lookups are compared across Heroku and Render. Only ids the seed created are used, so live writes don't skew results;
      data parity hashes every column and can differ while writes flow or replication lags. Every probe runs read-only with a 2 s lock timeout.</p></div></div>`;
  if (!r) { p.innerHTML = head; bindVal(); return; }
  if (r.error) { p.innerHTML = head + `<div class="notice bad">${esc(r.error)}</div>`; bindVal(); return; }
  const names = Object.keys(r.targets); const L = (k) => r.targets[k].label;
  const env = r.environment; const sm = r.summary;
  const both = names.length === 2;
  const [a, b] = names;
  const collLine = (k) => env[k] && env[k].collate ? `<b>${esc(env[k].collate)}</b> <span class="faint">(${esc(env[k].provider)}${env[k].collversion ? ' ' + esc(env[k].collversion) : ''}, ctype ${esc(env[k].ctype)})</span>` : `<span class="err-text">${esc((env[k] || {}).error || r.targets[k].error || 'unreachable')}</span>`;
  const fails = sm.indexes.fail + sm.queries.fail;
  const headline = `<div class="notice ${fails ? 'bad' : 'ok'}"><p class="headline">
    ${both ? (r.same_collation ? 'Both databases use the same collation: ' + collLine(a) + '.' : `Collation changes from ${collLine(a)} on ${L(a)} to ${collLine(b)} on ${L(b)}.`) : `${L(a)}: ${collLine(a)}.`}
    </p><p class="headline">${fails ? `<b>${fails} check${fails > 1 ? 's' : ''} failed.</b> ` : '<b>Indexes return correct results on both sides.</b> '}
    Equality lookups through ${sm.indexes.total} text indexes matched ${sm.equality_probes.matched} of ${sm.equality_probes.total} probes across databases.
    Index order agreed with each server's own collation in ${names.map((k) => `${sm.order_checks[k].ok}/${sm.order_checks[k].checked} checks on ${L(k)}`).join(' and ')}.
    ${both ? `Sorted results differ in ${sm.indexes.expected} indexes and ${sm.queries.expected} queries, as expected when collations differ; byte-order (COLLATE "C", text_pattern_ops) results match.` : ''}
    ${r.parity ? `Data parity: ${sm.parity.matched} of ${sm.parity.tables} tables identical in sampled id windows.` : ''}</p></div>`;
  // sort demo
  let sortDemo = '';
  if (both && r.sort_demo[a] && r.sort_demo[b]) {
    const A = r.sort_demo[a]; const B = r.sort_demo[b];
    sortDemo = `<div class="card"><div class="card-head"><h2>Same words, sorted by each server</h2><span class="faint small">SELECT … ORDER BY x under the database default collation. Highlighted rows sit at a different position.</span></div>
      <div class="card-body"><div class="words"><div class="faint">#</div><div class="overline">${L(a)}</div><div class="overline">${L(b)}</div>
      ${A.map((w, i) => `<div class="faint num">${i + 1}</div><div class="mono ${w !== B[i] ? 'moved' : ''}">${esc(JSON.stringify(w))}</div><div class="mono ${B[i] !== w ? 'moved' : ''}">${esc(JSON.stringify(B[i]))}</div>`).join('')}</div></div></div>`;
  }
  // case mapping
  let caseMap = '';
  if (r.case_mapping) {
    const rowsC = r.case_mapping[a].map((x, i) => {
      const o = both ? r.case_mapping[b][i] : null;
      const same = !o || (o.lower === x.lower && o.upper === x.upper);
      return `<tr><td class="mono">${esc(x.input)}</td><td class="mono">${esc(x.lower)}</td><td class="mono">${esc(x.upper)}</td>${both ? `<td class="mono">${esc(o.lower)}</td><td class="mono">${esc(o.upper)}</td><td>${verdict(same ? 'pass' : 'fail')}</td>` : ''}</tr>`;
    }).join('');
    caseMap = `<div class="card"><div class="card-head"><h2>Case mapping (LC_CTYPE)</h2><span class="faint small">lower() and upper() feed expression indexes such as users_email_lower_key and orders_coupon_idx</span></div>
      <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Input</th><th>${L(a)} lower</th><th>${L(a)} upper</th>${both ? `<th>${L(b)} lower</th><th>${L(b)} upper</th><th></th>` : ''}</tr></thead><tbody>${rowsC}</tbody></table></div></div>`;
  }
  // indexes
  const perDb = (ix, k) => {
    const d = ix.per_db[k] || {};
    if (d.error) return `<span class="err-text small">${esc(d.error)}</span>`;
    if (d.note) return `<span class="warn-text small">${esc(d.note)}</span>`;
    const w = d.windows || {}; const dv = d.distinct || {}; const rt = d.roundtrip || {};
    const ok = (x) => (x ? '<span class="ok-text">✓</span>' : '<span class="err-text">✕</span>');
    const uses = !rt.probes || ((d.plan || {}).uses || []).some((u) => u.includes(ix.index)) ? '' : ' <span class="warn-text" title="the planner chose another path for the equality lookup">plan?</span>';
    const found = rt.probes ? `found ${rt.found}/${rt.probes}` : '<span class="faint" title="every sampled value matches over 2,000 rows, too many to probe cheaply">common values</span>';
    return `<span class="small">order ${ok(w.ok && dv.ok !== false)} · ${found}${uses}</span>`;
  };
  const key = (x) => (Array.isArray(x) ? x.map((y) => (y == null ? 'NULL' : y)).join(' · ') : x == null ? 'NULL' : String(x));
  const vals = (list, other) => `<div class="vals">${(list || []).map((x, i) => `<code class="${other && key(other[i]) !== key(x) ? 'moved' : ''}">${esc(key(x))}</code>`).join('')}</div>`;
  const ixRows = r.indexes.map((ix, i) => {
    const eq = ix.cross.equality; const dc = ix.cross.distinct; const oc = ix.cross.order;
    const da = ((ix.per_db[a] || {}).distinct || {}).values; const db = both ? ((ix.per_db[b] || {}).distinct || {}).values : null;
    // Both sides' windows start from the same keys; show the first one both could read.
    const sa = ((ix.per_db[a] || {}).windows || {}).samples || []; const sb = both ? (((ix.per_db[b] || {}).windows || {}).samples || []) : [];
    const pick = sa.findIndex((x, i) => x.rows && (!both || (sb[i] && sb[i].rows)));
    const wa = pick >= 0 ? [sa[pick]] : null; const wb = pick >= 0 && both ? [sb[pick]] : null;
    const plans = names.map((k) => { const pl = (ix.per_db[k] || {}).plan; const wp = ((ix.per_db[k] || {}).windows || {}).plan; return `<div><b>${L(k)}</b>: lookup ${esc(((pl || {}).uses || []).join(', ') || '–')}; ordered read ${esc(((wp || {}).uses || []).join(', ') || '–')}${wp && wp.sorts ? ' <span class="err-text">+ Sort</span>' : ''}</div>`; }).join('');
    const ncols = 5 + names.length + (both ? 2 : 0);
    const isOpen = S.openIx.has(ix.index);
    const detail = `<div class="detail-grid">
        <div class="small"><div class="overline">Plans (steered to indexes, read-only)</div>${plans}${ix.note ? `<div class="muted" style="margin-top:6px">${esc(ix.note)}</div>` : ''}</div>
        <div>${da ? `<div class="overline">Distinct values in index order (loose index scan)${dc && dc.complete ? ', all of them' : ', first ' + da.length}</div>
          <div class="small faint">${L(a)}</div>${vals(da, db)}${both && db ? `<div class="small faint">${L(b)}</div>${vals(db, da)}` : ''}` : ''}</div>
        ${wa && wa[0] ? `<div style="grid-column:1/-1"><div class="overline">Rows in index order from ${esc(key(wa[0].start))}</div>
          <div class="small faint">${L(a)}</div>${vals(wa[0].keys.slice(0, 10), wb && wb[0] && wb[0].keys)}${both && wb && wb[0] ? `<div class="small faint">${L(b)}</div>${vals(wb[0].keys.slice(0, 10), wa[0].keys)}` : ''}</div>` : ''}
      </div>`;
    return `<tr><td><button class="linkish mono" type="button" data-ix="${esc(ix.index)}" aria-expanded="${isOpen}">${esc(ix.index)} <span class="faint">${isOpen ? '▾' : '▸'}</span></button></td>
      <td class="small">${esc(ix.table)}</td><td class="mono small">${ix.keys.map(esc).join(', ')}${ix.partial ? `<div class="faint">WHERE ${esc(ix.partial)}</div>` : ''}</td>
      <td class="small">${ix.kind === 'C' ? 'COLLATE "C"' : ix.kind === 'pattern' ? 'pattern_ops' : 'default'}</td>
      ${names.map((k) => `<td>${perDb(ix, k)}</td>`).join('')}
      ${both ? `<td class="small">${eq && eq.probes ? `${eq.matched}/${eq.probes} same rows` : '–'}${dc && dc.same_set != null ? `<div>${dc.same_set ? 'same distinct values' : '<span class="err-text">different values</span>'}</div>` : ''}</td>
      <td class="small">${oc || dc ? ((oc && oc.same) && (!dc || dc.same_order) ? 'same order' : '<span class="info-text">order differs</span>') : '–'}</td>` : ''}
      <td>${verdict(ix.verdict)}</td></tr>
      <tr class="detail ${isOpen ? '' : 'hidden'}" data-detail="${esc(ix.index)}"><td colspan="${ncols}">${detail}</td></tr>`;
  }).join('');
  const ixTable = `<div class="card"><div class="card-head"><h2>Text indexes</h2><span class="faint small">${sm.indexes.pass} pass · ${sm.indexes.expected} differ as expected · ${sm.indexes.fail} fail · ${sm.indexes.incomplete + sm.indexes.skipped} incomplete or skipped. Select an index for its plans and values.</span></div>
    <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Index</th><th>Table</th><th>Key</th><th>Collation</th>${names.map((k) => `<th>On ${L(k)}</th>`).join('')}${both ? '<th>Equality, across</th><th>Order, across</th>' : ''}<th>Verdict</th></tr></thead><tbody>${ixRows}</tbody></table></div></div>`;
  // queries
  const show = (x) => (x && x.error ? `<span class="err-text">${esc(x.error)}</span>` : `<span class="mono small">${esc(JSON.stringify(x))}</span>`);
  const qTable = `<div class="card"><div class="card-head"><h2>Collation-sensitive SQL</h2><span class="faint small">Same statement on both. Ranges, min/max and ORDER BY follow the collation; equality, GROUP BY, lower()/upper() and byte-order comparisons must not change.</span></div>
    <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Check</th>${names.map((k) => `<th>${L(k)}</th>`).join('')}<th>Verdict</th></tr></thead><tbody>
    ${r.queries.map((q) => `<tr><td title="${esc(q.sql)}">${esc(q.label)}<div class="faint small">${q.expect === 'match' ? 'must match' : 'may differ'}</div></td>${names.map((k) => `<td><div style="max-width:420px;overflow-wrap:anywhere">${show(q.results[k])}</div></td>`).join('')}<td>${verdict(q.verdict)}</td></tr>`).join('')}</tbody></table></div></div>`;
  // parity + inventory
  const par = r.parity ? `<div class="card"><div class="card-head"><h2>Data parity</h2><span class="faint small">md5 of every column for rows in random id windows from the seeded range. Tables the load test updates (users, couriers, inventory, cart_items, orders) can differ while writes flow or replication lags; with writes paused after cutover, all should match.</span></div>
    <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Table</th><th>Windows</th><th class="r">Matched</th><th>Verdict</th></tr></thead><tbody>
    ${r.parity.map((x) => `<tr><td>${esc(x.table)}</td><td class="small mono">${x.windows.map((w) => `<span class="${w.same ? '' : 'warn-text'}">${w.from}–${w.to}${w.same ? '' : ` (${names.map((k) => (w[k] && w[k].rows != null ? w[k].rows + ' rows ' + w[k].md5 : esc((w[k] || {}).error || '?'))).join(' vs ')})`}</span>`).join('<br>')}</td><td class="r">${x.matched}/${x.windows.length}</td><td>${verdict(x.verdict)}</td></tr>`).join('')}</tbody></table></div></div>` : '';
  const inv = r.inventory;
  const invCard = `<div class="card"><div class="card-head"><h2>Index inventory</h2><span class="faint small">The same check pg-migrate's cutover makes</span></div><div class="card-body"><dl class="kv">
    ${names.map((k) => `<dt>${L(k)}</dt><dd>${inv.counts[k]} indexes · ${inv.invalid[k].length ? `<span class="err-text">invalid: ${inv.invalid[k].map(esc).join(', ')}</span>` : 'all valid'}</dd>`).join('')}
    ${both ? `<dt>Missing on ${L(b)}</dt><dd>${inv.missing[b].length ? `<span class="warn-text">${inv.missing[b].map(esc).join(', ')}</span>` : 'none'}</dd>
    <dt>Missing on ${L(a)}</dt><dd>${inv.missing[a].length ? `<span class="warn-text">${inv.missing[a].map(esc).join(', ')}</span>` : 'none'}</dd>
    <dt>Different definitions</dt><dd>${inv.different.length ? `<span class="warn-text">${inv.different.map(esc).join(', ')}</span>` : 'none'}</dd>` : ''}</dl></div></div>`;
  p.innerHTML = head + headline + ixTable + `<div class="grid-2">${sortDemo}${caseMap}</div>` + qTable + par + invCard;
  $$('[data-ix]', p).forEach((btn) => btn.addEventListener('click', () => {
    const name = btn.dataset.ix;
    const row = $(`tr[data-detail="${CSS.escape(name)}"]`, p);
    const nowOpen = row.classList.contains('hidden');
    row.classList.toggle('hidden', !nowOpen);
    if (nowOpen) S.openIx.add(name); else S.openIx.delete(name);
    btn.setAttribute('aria-expanded', String(nowOpen));
    $('span', btn).textContent = nowOpen ? '▾' : '▸';
  }));
  bindVal();
}
function bindVal() { const b = $('#val-run'); if (b) b.addEventListener('click', runValidation); }

// --------------------------------------------------------------- timeline
/* With LOADTEST_HISTORY_URL set, the Timeline tab reads the saved history
   (/api/history): any range, back to the first rehearsal kept. Without it,
   it lists what this run of the app holds in memory. */
const HZ = { preset: '1h', from: null, to: null, data: null, loading: false, error: null, kinds: new Set(), search: '',
  openQuery: null, qdata: null, fetchedAt: 0, seq: 0, qseq: 0 };
const PRESETS = [['15m', 900, '15 min'], ['1h', 3600, '1 h'], ['6h', 21600, '6 h'], ['24h', 86400, '24 h'], ['all', null, 'All']];
const MARK_KINDS = ['target', 'writes', 'marker', 'pause', 'validation', 'engine', 'stats'];
const tlabel = (k) => (S.state.engine.targets[k] ? S.state.engine.targets[k].label : k === 'render' ? 'Render' : 'Heroku');

function renderTimeline() {
  const hs = S.state.history;
  if (!hs || !hs.enabled) { renderLiveTimeline(); return; }
  if (!$('#h-status')) buildHistory();
  renderHistoryStatus();
  if (HZ.preset && !HZ.loading && Date.now() - HZ.fetchedAt > 10000) loadHistory();
}

function historyRange() {
  if (HZ.preset === 'all') return [null, null];
  if (HZ.preset) { const now = Date.now() / 1000; return [now - PRESETS.find((p) => p[0] === HZ.preset)[1], now]; }
  return [HZ.from, HZ.to];
}
function showRange(from, to) {
  HZ.preset = null; HZ.from = from; HZ.to = to; HZ.data = HZ.data && { ...HZ.data, range: { from, to } };
  loadHistory();
}

async function loadHistory() {
  const [f, t] = historyRange(); const seq = ++HZ.seq; HZ.loading = true; renderHistoryStatus();
  const q = new URLSearchParams({ points: String(Math.max(200, Math.min(1200, Math.round(($('#panel-timeline').clientWidth || 1200) / 1.5)))) });
  if (f != null) q.set('from', f.toFixed(0));
  if (t != null) q.set('to', t.toFixed(0));
  try {
    const d = await api('/api/history?' + q);
    if (seq !== HZ.seq) return;
    HZ.data = d; HZ.error = null;
  } catch (e) {
    if (seq !== HZ.seq) return;
    HZ.error = e.message;
  }
  HZ.loading = false; HZ.fetchedAt = Date.now();
  renderHistory();
  if (HZ.openQuery) loadQuerySeries();
}

async function loadQuerySeries() {
  const d = HZ.data; if (!d || d.empty || !HZ.openQuery) return;
  const seq = ++HZ.qseq;
  try {
    const r = await api(`/api/history/query?name=${encodeURIComponent(HZ.openQuery)}&from=${d.range.from}&to=${d.range.to}`);
    if (seq === HZ.qseq) { HZ.qdata = r; drawQueryChart(); }
  } catch (e) { /* the table still shows the totals */ }
}

function buildHistory() {
  const thr = [
    { label: 'Target rate', color: '--axis', dashed: true, get: (x) => x.rps_target },
    { label: 'Completed', color: '--series-1', get: (x) => x.ok },
    { label: 'Errors', color: '--status-critical', get: (x) => x.err },
    { label: 'Shed', color: '--status-shed', get: (x) => x.shed },
  ];
  const lat = [
    { label: 'p50', color: '--seq-1', get: (x) => x.p50 },
    { label: 'p95', color: '--seq-2', get: (x) => x.p95 },
    { label: 'p99', color: '--seq-3', get: (x) => x.p99 },
  ];
  const both = (key, extra = {}) => [
    { label: tlabel('heroku'), color: '--series-1', get: (p) => (p.heroku ? p.heroku[key] : null), ...extra },
    { label: tlabel('render'), color: '--series-2', get: (p) => (p.render ? p.render[key] : null), ...extra },
  ];
  const conn = [...both('total'), ...both('pgload', { dashed: true }).map((s) => ({ ...s, label: s.label + ' pgload' }))];
  const lag = [{ label: 'Orders not on Render yet', color: '--series-2',
    get: (p) => (p.heroku && p.render && p.heroku.max_orders != null && p.render.max_orders != null ? Math.max(0, p.heroku.max_orders - p.render.max_orders) : null) }];
  const card = (title, note, id, series) => `<div class="card"><div class="card-head"><h2>${title}</h2><span class="faint small">${note}</span></div>
    <div class="card-body">${legend(series)}<div id="${id}"></div></div></div>`;
  $('#panel-timeline').innerHTML = `
    <div class="card"><div class="card-head"><h2>Timeline</h2>
      <div class="btn-row"><div class="seg" id="h-presets" role="group" aria-label="Range">${PRESETS.map(([k, , l]) => `<button type="button" data-p="${k}">${l}</button>`).join('')}</div>
        <input class="input" type="datetime-local" step="1" id="h-from" aria-label="From"><span class="faint small">to</span>
        <input class="input" type="datetime-local" step="1" id="h-to" aria-label="To">
        <button class="btn btn-ghost btn-sm" id="h-show" type="button">Show</button>
        <button class="btn btn-ghost btn-sm" id="h-out" type="button">Zoom out</button></div></div>
      <div class="card-body"><div class="btn-row" style="justify-content:space-between"><span class="small" id="h-status"></span>
        <span class="btn-row"><button class="btn btn-ghost btn-sm" id="h-json" type="button">Download JSON</button>
        <button class="btn btn-ghost btn-sm" id="h-csv-series" type="button">Series CSV</button>
        <button class="btn btn-ghost btn-sm" id="h-csv-events" type="button">Events CSV</button></span></div></div></div>
    <div class="grid-2">
      ${card('Throughput', 'req/s, average per point', 'hc-thr', thr)}
      ${card('Latency', 'ms, completed requests', 'hc-lat', lat)}
      ${card('Commits per second', 'all sessions, not just this app', 'hc-tps', both('commits'))}
      ${card('Connections', 'peak per point; dashed: this app', 'hc-conn', conn)}
      ${card('Sessions waiting on locks', 'peak per point', 'hc-locks', both('waiting_on_locks'))}
      ${card('Replication', 'newest order id on Heroku minus on Render; 0 once Render has caught up', 'hc-lag', lag)}
    </div>
    <div class="card"><div class="card-head"><h2>Events</h2><div class="btn-row"><div class="seg" id="h-kinds" role="group" aria-label="Event kinds"></div>
      <input class="input" id="h-search" placeholder="Search events" aria-label="Search events"></div></div>
      <div class="card-body flush"><div class="timeline wide" id="h-events"></div></div></div>
    <div class="card"><div class="card-head"><h2>Write pauses</h2><span class="faint small">From Pause writes to Resume writes, in this range</span></div>
      <div class="card-body flush table-wrap"><table class="t" id="h-pauses"></table></div></div>
    <div class="card"><div class="card-head"><h2>Queries</h2><span class="faint small" id="h-q-note"></span></div>
      <div class="card-body flush table-wrap scroll-y"><table class="t" id="h-queries"></table></div></div>
    <div class="card"><div class="card-head"><h2>Errors</h2><span class="faint small">By query, database and SQLSTATE, with the last message</span></div>
      <div class="card-body flush table-wrap"><table class="t" id="h-errors"></table></div></div>`;
  const range = () => (HZ.data && !HZ.data.empty ? [HZ.data.range.from, HZ.data.range.to] : [Date.now() / 1000 - 3600, Date.now() / 1000]);
  const bucket = () => (HZ.data && HZ.data.bucket) || 1;
  const pgBucket = () => (HZ.data && HZ.data.pg_bucket) || 5;
  const common = { range, height: 200, onBrush: showRange };
  charts.hthr = new LineChart($('#hc-thr'), { ...common, label: 'Throughput', series: thr, bands: true, bucket, gap: () => bucket() * 1.5 });
  charts.hlat = new LineChart($('#hc-lat'), { ...common, label: 'Latency', series: lat, bands: true, bucket, gap: () => bucket() * 1.5, yFormat: fmt.ms });
  const pgOpts = { ...common, height: 170, bucket: pgBucket, gap: () => Math.max(pgBucket() * 2.5, 30) };
  charts.htps = new LineChart($('#hc-tps'), { ...pgOpts, label: 'Commits per second', series: both('commits') });
  charts.hconn = new LineChart($('#hc-conn'), { ...pgOpts, label: 'Connections', series: conn, yFormat: (v) => fmt.n(v) });
  charts.hlocks = new LineChart($('#hc-locks'), { ...pgOpts, label: 'Sessions waiting on locks', series: both('waiting_on_locks'), yFormat: (v) => fmt.n(v) });
  charts.hlag = new LineChart($('#hc-lag'), { ...pgOpts, label: 'Replication', series: lag, yFormat: (v) => fmt.n(v) });

  $$('#h-presets button').forEach((b) => b.addEventListener('click', () => { HZ.preset = b.dataset.p; loadHistory(); }));
  $('#h-show').addEventListener('click', () => {
    const a = Date.parse($('#h-from').value) / 1000; const b = Date.parse($('#h-to').value) / 1000;
    if (Number.isFinite(a) && Number.isFinite(b) && b > a) showRange(a, b);
  });
  $('#h-out').addEventListener('click', () => {
    const d = HZ.data; if (!d || d.empty) return;
    const mid = (d.range.from + d.range.to) / 2; const half = (d.range.to - d.range.from);
    const lo = Math.max(d.extent.from, mid - half); const hi = Math.min(d.extent.to + 1, mid + half);
    showRange(lo, hi > lo ? hi : lo + half * 2);
  });
  $('#h-search').addEventListener('input', (e) => { HZ.search = e.target.value.trim().toLowerCase(); renderHistoryEvents(); });
  $('#h-json').addEventListener('click', () => HZ.data && download(`pgload-timeline-${stamp()}.json`, JSON.stringify(HZ.data, null, 1), 'application/json'));
  $('#h-csv-series').addEventListener('click', () => {
    const d = HZ.data; if (!d || d.empty) return;
    const rows = [['time', 'seconds', 'database', 'target_rps', 'started_per_s', 'completed_per_s', 'errors_per_s', 'shed_per_s', 'writes_per_s', 'p50_ms', 'p95_ms', 'p99_ms']]
      .concat(d.series.map((p) => [iso(p.t), d.bucket, p.target, p.rps_target, p.started, p.ok, p.err, p.shed, p.writes, p.p50, p.p95, p.p99]));
    download(`pgload-series-${stamp()}.csv`, csv(rows), 'text/csv');
  });
  $('#h-csv-events').addEventListener('click', () => {
    const d = HZ.data; if (!d || d.empty) return;
    download(`pgload-events-${stamp()}.csv`, csv([['time', 'kind', 'text']].concat(d.events.map((e) => [iso(e.t), e.kind, e.text]))), 'text/csv');
  });
}

const iso = (t) => new Date(t * 1000).toISOString();
const stamp = () => { const d = HZ.data && HZ.data.range; return d ? iso(d.from).slice(0, 19).replace(/:/g, '') : 'now'; };
const csv = (rows) => rows.map((r) => r.map((v) => (v == null ? '' : /[",\n]/.test(String(v)) ? `"${String(v).replace(/"/g, '""')}"` : String(v))).join(',')).join('\n') + '\n';
function download(name, text, type) {
  const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([text], { type })); a.download = name;
  document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}
function toLocalInput(t) {
  const d = new Date(t * 1000); const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function renderHistoryStatus() {
  const el = $('#h-status'); if (!el) return;
  const hs = S.state.history; const d = HZ.data;
  const parts = [];
  if (HZ.loading && !d) parts.push('Loading…');
  if (HZ.error) parts.push(`<span class="err-text">${esc(HZ.error)}</span>`);
  if (d && d.empty) parts.push('Nothing saved yet. The timeline fills as soon as the app runs.');
  if (d && !d.empty) {
    parts.push(`${fmt.when(d.range.from)} → ${fmt.when(d.range.to)} · ${fmt.dur(d.bucket)} per point · drag across a chart to zoom`);
  }
  if (hs.error) parts.push(`<span class="err-text">Can't save to the history database: ${esc(hs.error)}${hs.pending ? ` (${fmt.n(hs.pending)} rows waiting)` : ''}</span>`);
  else parts.push(`<span class="faint">Saved to ${esc(hs.display)}${hs.last_write ? ', last write ' + fmt.dur(Date.now() / 1000 - hs.last_write) + ' ago' : ''}${hs.retention_days ? `; kept ${hs.retention_days} days` : ''}</span>`);
  if (hs.dropped) parts.push(`<span class="warn-text">${fmt.n(hs.dropped)} rows dropped while the database was unreachable</span>`);
  const html = parts.join(' · ');
  if (el.dataset.html !== html) { el.innerHTML = html; el.dataset.html = html; }
  $$('#h-presets button').forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.p === HZ.preset)));
}

function renderHistory() {
  renderHistoryStatus();
  const d = HZ.data; if (!d) return;
  if (d.empty) {
    Object.keys(charts).filter((k) => k.startsWith('h')).forEach((k) => charts[k].set([], []));
    ['#h-events', '#h-pauses', '#h-queries', '#h-errors'].forEach((s) => { $(s).innerHTML = ''; });
    return;
  }
  for (const [id, t] of [['#h-from', d.range.from], ['#h-to', d.range.to]]) if (document.activeElement !== $(id)) $(id).value = toLocalInput(t);
  const marks = d.events.filter((e) => MARK_KINDS.includes(e.kind));
  charts.hthr.set(d.series, marks); charts.hlat.set(d.series, marks);
  const byT = new Map();
  for (const [k, list] of Object.entries(d.pg || {})) for (const p of list) { const x = byT.get(p.t) || { t: p.t }; x[k] = p; byT.set(p.t, x); }
  const pts = [...byT.values()].sort((a, b) => a.t - b.t);
  ['htps', 'hconn', 'hlocks', 'hlag'].forEach((k) => charts[k].set(pts, marks));
  renderHistoryEvents(); renderHistoryPauses(); renderHistoryQueries(); renderHistoryErrors();
}

function renderHistoryEvents() {
  const d = HZ.data; if (!d || d.empty) return;
  const kinds = [...new Set(d.events.map((e) => e.kind))].sort();
  const kh = kinds.map((k) => `<button type="button" data-k="${esc(k)}" aria-pressed="${HZ.kinds.has(k)}">${esc(k)}</button>`).join('');
  const seg = $('#h-kinds');
  if (seg.dataset.html !== kh) {
    seg.innerHTML = kh; seg.dataset.html = kh;
    $$('button', seg).forEach((b) => b.addEventListener('click', () => {
      if (HZ.kinds.has(b.dataset.k)) HZ.kinds.delete(b.dataset.k); else HZ.kinds.add(b.dataset.k);
      seg.dataset.html = ''; renderHistoryEvents();
    }));
  }
  const shown = d.events.filter((e) => (!HZ.kinds.size || HZ.kinds.has(e.kind)) && (!HZ.search || e.text.toLowerCase().includes(HZ.search) || e.kind.includes(HZ.search)));
  const more = d.events_total > d.events.length ? `<div class="faint small ev-note">Showing the first ${fmt.n(d.events.length)} of ${fmt.n(d.events_total)} events in this range: zoom in to see the rest.</div>` : '';
  $('#h-events').innerHTML = (shown.length ? shown.map((e) => `<button type="button" class="ev" data-t="${e.t}" title="Show the 10 minutes around this event"><span class="num">${fmt.when(e.t)}</span><span class="faint">${esc(e.kind)}</span><span>${esc(e.text)}</span></button>`).join('')
    : '<div class="faint small ev-note">No events match.</div>') + more;
  $$('#h-events [data-t]').forEach((b) => b.addEventListener('click', () => { const t = +b.dataset.t; showRange(t - 300, t + 300); }));
}

function renderHistoryPauses() {
  const d = HZ.data;
  const ps = d.events.filter((e) => e.kind === 'writes' && e.pause).map((e) => e.pause);
  $('#h-pauses').innerHTML = `<thead><tr><th>Paused</th><th>Resumed</th><th class="r">Duration</th><th>Resumed on</th></tr></thead><tbody>
    ${ps.length ? ps.map((p) => `<tr><td class="num">${fmt.when(p.from)}</td><td class="num">${fmt.when(p.to)}</td><td class="r">${fmt.dur(p.seconds)}</td><td>${esc(tlabel(p.target))}</td></tr>`).join('') : '<tr><td class="faint" colspan="4">None in this range.</td></tr>'}</tbody>`;
}

function renderHistoryQueries() {
  const d = HZ.data; const span = Math.max(60, d.query_range.to - d.query_range.from);
  const tg = ['heroku', 'render'].filter((k) => d.queries.some((r) => r.target === k));
  const both = tg.length === 2;
  const byQ = new Map();
  for (const r of d.queries) { const x = byQ.get(r.query) || { query: r.query, total: 0 }; x[r.target] = r; x.total += r.ok + r.err; byQ.set(r.query, x); }
  const rows = [...byQ.values()].sort((a, b) => b.total - a.total);
  $('#h-q-note').textContent = `${fmt.when(d.query_range.from)} → ${fmt.when(d.query_range.to)}, in whole minutes. Select a query for its latency over time${both ? '; the last column compares p95 on Render with Heroku' : ''}.`;
  const label = (n) => { const q = S.catalog.queries.find((x) => x.name === n); return q ? q.label : n; };
  const cells = (r) => (r ? `<td class="r">${fmt.rate((r.ok + r.err) / span)}</td><td class="r">${fmt.ms(r.p50)}</td><td class="r">${fmt.ms(r.p95)}</td><td class="r">${fmt.ms(r.p99)}</td><td class="r ${r.err ? 'err-text' : ''}">${fmt.n(r.err)}</td>`
    : '<td class="r faint">–</td><td></td><td></td><td></td><td></td>');
  const ratio = (x) => {
    if (!x.heroku || !x.render || !x.heroku.p95 || !x.render.p95) return '<td class="r faint">–</td>';
    const v = x.render.p95 / x.heroku.p95;
    return `<td class="r ${v >= 2 ? 'warn-text' : v <= 0.5 ? 'ok-text' : ''}">×${v < 10 ? v.toFixed(2) : fmt.n(v)}</td>`;
  };
  const ncols = 1 + tg.length * 5 + (both ? 1 : 0);
  $('#h-queries').innerHTML = `<thead>${tg.length > 1 ? `<tr><th></th>${tg.map((k) => `<th colspan="5">${esc(tlabel(k))}</th>`).join('')}${both ? '<th></th>' : ''}</tr>` : ''}
    <tr><th>Query</th>${tg.map(() => '<th class="r">req/s</th><th class="r">p50 ms</th><th class="r">p95 ms</th><th class="r">p99 ms</th><th class="r">Errors</th>').join('')}${both ? '<th class="r">p95 R÷H</th>' : ''}</tr></thead><tbody>
    ${rows.length ? rows.map((x) => `<tr><td><button class="linkish" type="button" data-q="${esc(x.query)}" aria-expanded="${HZ.openQuery === x.query}">${esc(label(x.query))} <span class="faint">${HZ.openQuery === x.query ? '▾' : '▸'}</span></button><div class="faint small mono">${esc(x.query)}</div></td>${tg.map((k) => cells(x[k])).join('')}${both ? ratio(x) : ''}</tr>
      ${HZ.openQuery === x.query ? `<tr class="detail"><td colspan="${ncols}"><div class="small faint">p95 and p50 (dashed) per database, ms</div><div id="hc-query"></div></td></tr>` : ''}`).join('')
      : `<tr><td class="faint" colspan="${ncols}">No queries ran in this range.</td></tr>`}</tbody>`;
  $$('#h-queries [data-q]').forEach((b) => b.addEventListener('click', () => {
    HZ.openQuery = HZ.openQuery === b.dataset.q ? null : b.dataset.q; HZ.qdata = null;
    renderHistoryQueries(); loadQuerySeries();
  }));
  drawQueryChart();
}

function drawQueryChart() {
  const host = $('#hc-query'); const q = HZ.qdata;
  if (!host || !q || q.query !== HZ.openQuery) return;
  const series = ['heroku', 'render'].flatMap((k, i) => [
    { label: `${tlabel(k)} p95`, color: i ? '--series-2' : '--series-1', get: (p) => (p[k] ? p[k].p95 : null) },
    { label: `${tlabel(k)} p50`, color: i ? '--series-2' : '--series-1', dashed: true, get: (p) => (p[k] ? p[k].p50 : null) },
  ]);
  if (charts.hquery) charts.hquery.destroy();
  const c = charts.hquery = new LineChart(host, { label: 'Query latency', series, height: 170, yFormat: fmt.ms, range: () => [q.range.from, q.range.to],
    bucket: () => q.bucket, gap: () => q.bucket * 1.5, onBrush: showRange });
  c.set(q.series, HZ.data.events.filter((e) => MARK_KINDS.includes(e.kind)));
}

function renderHistoryErrors() {
  const d = HZ.data;
  const errs = d.queries.flatMap((r) => r.errors.map((e) => ({ ...e, query: r.query, target: r.target }))).sort((a, b) => b.n - a.n);
  $('#h-errors').innerHTML = errs.length
    ? `<thead><tr><th>Query</th><th>Database</th><th>Code</th><th class="r">Count</th><th>Last message</th></tr></thead><tbody>${errs.slice(0, 100).map((e) => `<tr><td class="mono small">${esc(e.query)}</td><td>${esc(tlabel(e.target))}</td><td class="mono small">${esc(e.code)}</td><td class="r">${fmt.n(e.n)}</td><td class="err-text">${esc(e.message)}</td></tr>`).join('')}</tbody>`
    : '<tbody><tr><td class="faint">No errors in this range.</td></tr></tbody>';
}

function renderLiveTimeline() {
  const e = S.state.engine;
  if (S.eventsRendered === e.events.length + e.write_downtimes.length && $('#live-tl')) return;
  S.eventsRendered = e.events.length + e.write_downtimes.length;
  const dts = e.write_downtimes;
  $('#panel-timeline').innerHTML = `
    <div class="notice warn small" id="live-tl">The timeline is kept in memory only, so a restart or deploy clears it, and only the last 500 events are shown.
      Set <code>LOADTEST_HISTORY_URL</code> to keep it in a database and browse all of it afterwards (loadtest/README.md, "Timeline and history").</div>
    <div class="card"><div class="card-head"><h2>Write pauses</h2><span class="faint small">From Pause writes to Resume writes</span></div>
      <div class="card-body flush table-wrap"><table class="t"><thead><tr><th>Paused</th><th>Resumed</th><th class="r">Duration</th><th>Resumed on</th></tr></thead><tbody>
      ${dts.length ? dts.map((d) => `<tr><td class="num">${fmt.clock(d.from)}</td><td class="num">${fmt.clock(d.to)}</td><td class="r">${fmt.dur(d.seconds)}</td><td>${esc(e.targets[d.target] ? e.targets[d.target].label : d.target)}</td></tr>`).join('') : '<tr><td class="faint" colspan="4">None yet.</td></tr>'}</tbody></table></div></div>
    <div class="card"><div class="card-head"><h2>Timeline</h2><span class="faint small">Since the app started ${fmt.clock(e.started_at)}</span></div>
      <div class="card-body"><div class="timeline">${[...e.events].reverse().map((x) => `<div class="ev"><span class="num">${fmt.clock(x.t)}</span><span class="faint">${esc(x.kind)}</span><span>${esc(x.text)}</span></div>`).join('')}</div></div></div>`;
}

// ------------------------------------------------------------------- poll
async function poll() {
  try {
    S.state = await api(`/api/state?seconds=${S.window}`);
    $('#conn-chip').className = 'chip ok'; $('#conn-chip').textContent = 'live';
  } catch (e) {
    $('#conn-chip').className = 'chip bad'; $('#conn-chip').textContent = 'disconnected';
    return;
  }
  const v = S.state.validation;
  if (v && v.finished_at && v.finished_at !== S.valFetchedFor && !v.running) await loadValidation();
  render();
}

function render() {
  if (!S.state || !S.catalog) return;
  renderControls();
  if (S.tab === 'traffic') renderTraffic();
  if (S.tab === 'postgres') renderPostgres();
  if (S.tab === 'indexes') {
    const v = S.state.validation;
    if (!$('#val-run') || (v.running !== ($('#val-run').disabled))) renderIndexes();
    const pr = $('#val-progress'); if (pr && v.running) pr.textContent = 'Running: ' + (v.progress || 'starting');
  }
  if (S.tab === 'timeline') renderTimeline();
}

async function main() {
  initTheme(); initControls();
  S.catalog = await api('/api/queries');
  window.addEventListener('hashchange', showTab);
  await poll(); showTab();
  setInterval(poll, 1000);
}
main();
