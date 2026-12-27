const $ = s => document.querySelector(s), $$ = s => [...document.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const pkgUrl = p => encodeURIComponent(p);
const serialEnc = () => encodeURIComponent(SERIAL);

function fmtBytes(n) {
  n = Number(n || 0);
  if (!isFinite(n) || n <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let i = 0;
  while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
  return (i === 0 ? n : (n >= 10 ? n.toFixed(1) : n.toFixed(2))) + ' ' + units[i];
}
function fmtDate(s) {
  if (!s) return '—';
  return String(s).replace('T', ' ').replace(/\.\d+.*$/, '').replace(/([+-]\d{2}:?\d{2}|Z)$/, '').slice(0, 19);
}

async function api(p, o = {}) {
  let r;
  try { r = await fetch(p, o); }
  catch (e) { if (e.name === 'AbortError') throw e; throw new Error('network error: ' + e.message); }
  const text = await r.text();
  let data = {};
  if (text) { try { data = JSON.parse(text); } catch (_) { data = {error: text}; } }
  if (!r.ok) throw new Error((data && data.error) || (r.status + ' ' + (r.statusText || 'request failed')));
  return data || {};
}
const post = (p, b) => api(p, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(b || {})});
const del = p => api(p, {method: 'DELETE'});

let SERIAL = '', VIEW = 'dashboard', PKGS = [], LABELS = {}, SEL = new Set(),
    FILTER = 'all', SORT = 'label', PACKAGES_LOADING = false, PACKAGES_ERROR = '',
    MODAL = null, JOB_ES = {}, DRAWER_TOKEN = 0, DRAWER = {pkg: null},
    SNAP_ROWS = [], SNAP_LOADED = false, SNAP_LOADING = false, SNAP_ERROR = '', SNAP_FILTER = 'all',
    SPECIAL_SNAPS = [], META_POLL = null, JOB_POLL = null, DASH_CTRL = null, WARM_BATCH = new Set(), WARM_DEBOUNCE = null;

function toast(msg, kind = '', jobId = null) {
  const t = document.createElement('div');
  t.className = 'toast ' + kind;
  t.innerHTML = esc(msg);
  t.onclick = () => { if (jobId) openJob(jobId); t.remove(); };
  $('#toasts').appendChild(t);
  setTimeout(() => t.remove(), kind ? 8500 : 4200);
}

// ---------- jobs ----------
function updateNav(v) {
  $$('#nav a').forEach(a => a.classList.toggle('on', a.dataset.v === v));
}
function attachJobStream(id, label, cb = {}) {
  const old = JOB_ES[id];
  if (old) { try { old.close(); } catch (_) {} delete JOB_ES[id]; }
  const after = cb.after || 0;
  const es = new EventSource(`/api/jobs/${encodeURIComponent(id)}/stream?after=${after}`);
  JOB_ES[id] = es;
  es.onopen = () => { if (cb.onOpen) cb.onOpen(); };
  es.onerror = () => { if (cb.onError) cb.onError(); };
  es.onmessage = e => {
    let d;
    try { d = JSON.parse(e.data); } catch (_) { return; }
    if (d.line !== undefined) {
      if (cb.onLine) cb.onLine(d.line);
    } else if (d.done) {
      es.close(); delete JOB_ES[id];
      if (cb.onDone) cb.onDone(d);
      onJobDone(id, label, d);
    }
  };
}
function watchJob(id, label) {
  if (JOB_ES[id]) return;
  attachJobStream(id, label);
}
function onJobDone(id, label, d) {
  const ok = d.exit === 0 && d.status !== 'cancelled';
  const msg = d.status === 'cancelled' ? `${label || 'job'} — cancelled` : `${label || 'job'} — ${ok ? 'succeeded' : 'failed (exit ' + d.exit + ')'}`;
  toast(msg, ok ? 'ok' : 'bad', id);
  refreshJobsBadge();
  if (VIEW === 'jobs' && !$('#log')) renderJobs();
  if (VIEW === 'dashboard') renderDashboard();
  if ((label || '').includes('install')) loadDevices().catch(() => {});
  if (VIEW === 'snapshots') { SNAP_LOADED = false; loadSnapshots(); }
  if (VIEW === 'special' && /special/.test(label || '')) loadSpecialList(true);
  if (DRAWER.pkg && !$('#drawer').classList.contains('hidden') && /backup|restore|delete|rename|pull|push|mirror/.test(label || '')) {
    setTimeout(() => { if (DRAWER.pkg && !$('#drawer').classList.contains('hidden')) openPkg(DRAWER.pkg); }, 350);
  }
}
function refreshJobsBadge() {
  return api('/api/jobs').then(d => {
    const run = d.jobs.filter(j => j.status === 'running' || j.status === 'queued');
    $('#nav-job-count').textContent = run.length ? run.length : '';
    const el = $('#globaljob');
    if (el) el.innerHTML = run.length ? `<span class="spin"></span> ${esc(run[0].label)}` : '';
  }).catch(() => {});
}

// ---------- device ----------
async function loadDevices() {
  const d = await api('/api/devices');
  const online = d.devices.filter(x => x.state === 'device');
  const sel = $('#devsel');
  sel.innerHTML = online.map(x => `<option value="${esc(x.serial)}">${esc(x.serial)}${x.model ? ' · ' + esc(x.model) : ''}</option>`).join('')
    || '<option value="">no device</option>';
  if (!online.some(x => x.serial === SERIAL)) SERIAL = online.length ? online[0].serial : '';
  sel.value = SERIAL || '';
  $('#zekpath').textContent = d.zek ? 'zek: ' + d.zek : 'zek: NOT FOUND';
  const dev = online.find(x => x.serial === SERIAL);
  const di = $('#devinfo');
  if (di) di.textContent = dev ? (dev.model || 'android') + ' · online' : (d.devices.length ? 'device offline' : 'no devices');
  const iz = $('#install-zek');
  if (iz) { iz.disabled = !online.length; iz.textContent = d.zek ? 'Reinstall zek' : 'Install zek'; }
  refreshJobsBadge();
  return d;
}
$('#devsel').onchange = e => {
  SERIAL = e.target.value;
  PKGS = []; SEL.clear(); LABELS = {}; SNAP_ROWS = []; SNAP_LOADED = false; SPECIAL_SNAPS = [];
  clearInterval(META_POLL); closeDrawer(); updateNav(VIEW); render();
  loadDevices().catch(() => {});
};
$('#refresh').onclick = () => {
  PKGS = []; SNAP_ROWS = []; SNAP_LOADED = false; SPECIAL_SNAPS = [];
  loadDevices().then(() => { if (VIEW === 'dashboard') renderDashboard(); else render(); })
    .catch(e => toast(e.message, 'bad'));
};
$('#q').addEventListener('input', () => {
  if (VIEW === 'packages') drawPackages(true);
  else if (VIEW === 'snapshots') drawSnapshots();
});
document.addEventListener('keydown', e => {
  if (e.key === '/' && !/INPUT|TEXTAREA|SELECT/.test((document.activeElement || {}).tagName || '')) {
    e.preventDefault(); $('#q').focus();
  }
  if (e.key === 'Escape') {
    if (!$('#modal').classList.contains('hidden')) closeModal();
    else if (!$('#drawer').classList.contains('hidden')) closeDrawer();
  }
});
$('#modal').addEventListener('click', e => { if (e.target === $('#modal')) closeModal(); });

async function installZek() {
  if (!SERIAL) return toast('no device selected', 'bad');
  if (!confirm(`Install/update zek on ${SERIAL}?`)) return;
  try {
    const d = await post(`/api/device/${serialEnc()}/install-zek`, {});
    followJob(d.job, 'install zek');
  } catch (e) { toast('install failed: ' + e.message, 'bad'); }
}

function closeDrawer() {
  const d = $('#drawer');
  if (d) d.classList.add('hidden');
  const s = $('#scrim');
  if (s) s.classList.add('hidden');
  DRAWER_TOKEN++;
  DRAWER.pkg = null;
}

$$('#nav a').forEach(a => a.onclick = () => goto(a.dataset.v || a.dataset.p));
function goto(v) { VIEW = v; closeDrawer(); updateNav(v); render(); }
function render() {
  clearTimeout(JOB_POLL); JOB_POLL = null;
  if (VIEW !== 'packages') clearInterval(META_POLL);
  updateNav(VIEW);
  const placeholders = {
    packages: 'Search packages, labels, APK names…  ( / )',
    snapshots: 'Search snapshots, packages, versions…  ( / )',
  };
  const q = $('#q'); if (q) q.placeholder = placeholders[VIEW] || 'Search packages, labels, snapshots…  ( / )';
  ({dashboard: renderDashboard, packages: renderPackages, snapshots: renderSnapshots,
    jobs: renderJobs, special: renderSpecial, tools: renderTools}[VIEW] || renderDashboard)();
}

// ---------- dashboard ----------
function renderDashboard() {
  const v = $('#view');
  if (!SERIAL) {
    v.innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device with USB debugging or wireless ADB, then press Refresh.</p></div>';
    return;
  }
  v.innerHTML = `
  <div class="stats">
    <div class="stat"><div class="n" id="dash-packages">—</div><div class="l">installed apps</div><div class="s" id="dash-packages-sub"></div></div>
    <div class="stat"><div class="n" id="dash-snapshots">—</div><div class="l">snapshots</div><div class="s" id="dash-snapshots-sub"></div></div>
    <div class="stat"><div class="n" id="dash-size">—</div><div class="l">backup size</div><div class="s" id="dash-size-sub"></div></div>
    <div class="stat"><div class="n" id="dash-jobs">—</div><div class="l">jobs</div><div class="s">history retained</div></div>
    <div class="stat"><div class="n" id="dash-zek">—</div><div class="l">zek version</div><div class="s" id="dash-device"></div></div>
  </div>
  <div class="card"><div class="card-head"><h3>Quick actions</h3><span class="spacer"></span><span class="mut small" id="dash-serial"></span></div>
    <div class="actions">
      <button onclick="quickRun(['doctor'])">doctor</button>
      <button class="ghost" onclick="quickRun(['selftest'])">selftest</button>
      <button class="ghost" onclick="quickRun(['stats'])">stats</button>
      <button class="ghost" onclick="quickRun(['outdated'])">outdated</button>
      <button class="ghost" onclick="quickRun(['housekeeping','--dry-run'])">housekeeping (dry-run)</button>
      <button class="ghost" onclick="installZek()">install zek</button>
      <button class="ghost" onclick="goto('packages')">browse packages →</button>
    </div>
    <pre id="qout" class="mono out" hidden></pre>
  </div>
  <div class="card"><div class="card-head"><h3>Recent snapshots</h3><span class="spacer"></span>
      <a class="btn ghost btn-sm" href="/api/device/${serialEnc()}/manifest.tsv">download manifest</a>
      <button class="ghost btn-sm" onclick="goto('snapshots')">all snapshots →</button></div>
    <div id="dash-snaps" class="table-wrap"><p class="mut">loading in background…</p></div></div>
  <div class="card"><div class="card-head"><h3>Recent jobs</h3><span class="spacer"></span><button class="ghost btn-sm" onclick="goto('jobs')">all jobs →</button></div>
    <div id="djobs" class="mono mut">loading in background…</div></div>`;
  $('#dash-serial').textContent = SERIAL;
  if (DASH_CTRL) DASH_CTRL.abort();
  DASH_CTRL = new AbortController();
  const opts = {signal: DASH_CTRL.signal};
  const setText = (sel, value) => { const el = $(sel); if (el) el.textContent = value; };
  api(`/api/dashboard?serial=${serialEnc()}`, opts).then(d => {
    setText('#dash-packages', d.packages ?? '—');
    setText('#dash-packages-sub', `${d.backup_packages ?? 0} with snapshots`);
    setText('#dash-snapshots', d.snapshots ?? '—');
    setText('#dash-snapshots-sub', `${d.damaged ?? 0} damaged · ${d.encrypted ?? 0} encrypted`);
    setText('#dash-size', fmtBytes(d.total_bytes || 0));
    setText('#dash-size-sub', d.latest_backup ? 'latest ' + fmtDate(d.latest_backup) : 'no snapshots');
    setText('#dash-jobs', d.jobs ?? 0);
    setText('#dash-zek', d.zek || '—');
    setText('#dash-device', d.serial || '');
    const snapEl = $('#dash-snaps');
    if (snapEl) {
      const rows = d.snapshots_list || [];
      snapEl.innerHTML = rows.length ? snapshotTableHtml(rows.slice(0, 10)) : '<p class="mut">no snapshots yet — open a package to create one</p>';
    }
  }).catch(e => {
    if (e.name === 'AbortError') return;
    const snapEl = $('#dash-snaps'); if (snapEl) snapEl.innerHTML = `<p class="err-text">${esc(e.message)}</p>`;
  });
  api('/api/jobs', opts).then(j => {
    const el = $('#djobs');
    if (!el) return;
    el.innerHTML = j.jobs.slice(0, 8).map(x => `<div class="jobline"><a href="#" onclick="openJob('${x.id}');return false">${x.id}</a> ${esc(x.label)} ${stateTag(x.status === 'succeeded' ? 'ok' : x.status === 'running' || x.status === 'queued' ? 'warn' : 'danger', x.status)} <span class="mut">${x.exit != null ? '· exit ' + x.exit : ''}</span></div>`).join('') || '<span class="mut">none yet</span>';
  }).catch(e => { const el = $('#djobs'); if (el && e.name !== 'AbortError') el.textContent = e.message; });
}

async function quickRun(args) {
  const o = $('#qout');
  if (!o) return;
  o.hidden = false; o.textContent = 'running…';
  try {
    const d = await post(`/api/device/${serialEnc()}/run`, {args, timeout: 180});
    o.textContent = 'exit ' + d.exit + '\n' + d.out;
  } catch (e) { o.textContent = 'ERROR ' + e.message; }
}

// ---------- snapshot helpers ----------
function stateTag(st, label) {
  const cls = st === 'ok' || st === 'succeeded' ? 'ok' : (st === 'damaged' || st === 'danger' || st === 'failed' || st === 'cancelled' ? 'danger' : 'warn');
  return `<span class="tag ${cls}">${esc(label || st || 'unknown')}</span>`;
}
function partsTags(s) {
  const tags = [];
  if (s.has_apk) tags.push('<span class="tag ok">APK</span>');
  if (s.has_data) tags.push('<span class="tag ok">data</span>');
  if (s.has_keystore) tags.push('<span class="tag info">keystore</span>');
  if (s.cipher) tags.push(`<span class="tag warn">${esc(s.cipher)}</span>`);
  if (s.compression) tags.push(`<span class="tag">${esc(s.compression)}</span>`);
  return tags.join(' ') || '<span class="mut small">no parts</span>';
}
function metaLine(s) {
  const bits = [];
  if (s.backup_date) bits.push(fmtDate(s.backup_date));
  if (s.version_name) bits.push('v' + s.version_name + (s.version_code ? ' (' + s.version_code + ')' : ''));
  else if (s.version_code) bits.push('vc ' + s.version_code);
  if (s.size) bits.push(fmtBytes(s.size));
  return bits.join(' · ');
}
function snapshotTableHtml(rows) {
  if (!rows.length) return '<p class="mut">no snapshots</p>';
  return `<table><thead><tr><th>package</th><th>snapshot</th><th>state</th><th>version</th><th>backed up</th><th>size</th><th>parts</th></tr></thead><tbody>${
    rows.map(r => `<tr class="rowlink" onclick="openPkg('${esc(r.package)}')">
      <td class="mono">${esc(r.package)}</td>
      <td class="mono">${esc(r.snapshot)}</td>
      <td>${stateTag(r.state)}</td>
      <td>${esc(r.version_name || '')} <span class="mut small">${esc(r.version_code || '')}</span></td>
      <td class="mut">${esc(fmtDate(r.backup_date))}</td>
      <td>${fmtBytes(r.size)}</td>
      <td>${partsTags(r)}</td>
    </tr>`).join('')
  }</tbody></table>`;
}

// ---------- snapshots view ----------
function renderSnapshots() {
  drawSnapshots();
  if (!SNAP_LOADED && !SNAP_LOADING) loadSnapshots();
}
async function loadSnapshots() {
  if (!SERIAL) return;
  SNAP_LOADING = true; SNAP_ERROR = '';
  if (VIEW === 'snapshots') drawSnapshots();
  try {
    const d = await api(`/api/device/${serialEnc()}/snapshots`);
    SNAP_ROWS = d.rows || [];
    SNAP_LOADED = true;
  } catch (e) { SNAP_ERROR = e.message; }
  finally { SNAP_LOADING = false; if (VIEW === 'snapshots') drawSnapshots(); }
}
function filteredSnapRows() {
  const q = (($('#q') || {}).value || '').trim().toLowerCase();
  return SNAP_ROWS.filter(r => {
    if (SNAP_FILTER === 'ok' && r.state !== 'ok') return false;
    if (SNAP_FILTER === 'damaged' && r.state === 'ok') return false;
    if (q && !(`${r.package} ${r.snapshot} ${r.version_name || ''} ${r.version_code || ''} ${r.state || ''}`.toLowerCase().includes(q))) return false;
    return true;
  });
}
function drawSnapshots() {
  if (VIEW !== 'snapshots') return;
  const v = $('#view');
  if (!SERIAL) { v.innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device first.</p></div>'; return; }
  const rows = filteredSnapRows();
  const totalBytes = SNAP_ROWS.reduce((a, r) => a + Number(r.size || 0), 0);
  const pkgs = new Set(SNAP_ROWS.map(r => r.package)).size;
  const damaged = SNAP_ROWS.filter(r => r.state !== 'ok').length;
  v.innerHTML = `
  <div class="stats">
    <div class="stat"><div class="n">${SNAP_ROWS.length}</div><div class="l">snapshots</div></div>
    <div class="stat"><div class="n">${pkgs}</div><div class="l">packages</div></div>
    <div class="stat"><div class="n">${fmtBytes(totalBytes)}</div><div class="l">total size</div></div>
    <div class="stat"><div class="n">${damaged}</div><div class="l">damaged</div></div>
  </div>
  <div class="card">
    <div class="card-head"><h3>Snapshots <span class="mut">(${rows.length})</span></h3><span class="spacer"></span>
      <a class="btn ghost btn-sm" href="/api/device/${serialEnc()}/manifest.tsv">download manifest TSV</a>
      <button class="ghost btn-sm" onclick="SNAP_LOADED=false;loadSnapshots()">${SNAP_LOADING ? 'loading…' : 'reload'}</button>
    </div>
    <div class="chips">
      ${['all', 'ok', 'damaged'].map(f => `<button class="chip ${SNAP_FILTER === f ? 'on' : ''}" onclick="SNAP_FILTER='${f}';drawSnapshots()">${f}</button>`).join('')}
    </div>
    <div class="table-wrap">
      ${SNAP_ERROR ? `<p class="err-text">${esc(SNAP_ERROR)}</p>` : (SNAP_LOADING && !SNAP_LOADED ? '<p class="mut"><span class="spin"></span> loading manifest…</p>' : (SNAP_ROWS.length ? snapshotTableHtml(rows) : '<p class="mut">no snapshots match</p>'))}
    </div>
  </div>`;
}

// ---------- packages ----------
function renderPackages(keep) {
  if (!SERIAL) { $('#view').innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device first.</p></div>'; return; }
  if (PKGS.length) { drawPackages(keep); return; }
  $('#view').innerHTML = '<div class="card"><h3>Packages</h3><p class="mut"><span class="spin"></span> loading package list in background…</p></div>';
  loadPackages();
}
async function loadPackages() {
  if (PACKAGES_LOADING) return;
  PACKAGES_LOADING = true; PACKAGES_ERROR = '';
  try {
    const d = await api(`/api/packages?serial=${serialEnc()}&system=1`);
    PKGS = d.packages || [];
    PKGS.forEach(p => { if (!p.label && LABELS[p.package]) p.label = LABELS[p.package]; });
    $('#nav-pkg-count').textContent = PKGS.length;
  } catch (e) { PACKAGES_ERROR = e.message; }
  finally {
    PACKAGES_LOADING = false;
    if (VIEW === 'packages') {
      if (PACKAGES_ERROR) $('#view').innerHTML = `<div class="card err"><p>${esc(PACKAGES_ERROR)}</p><button class="ghost btn-sm" onclick="loadPackages()">retry</button></div>`;
      else { drawPackages(); pollMeta(); }
    }
  }
}

function queueWarm(pkgs) {
  pkgs.forEach(p => WARM_BATCH.add(p));
  clearTimeout(WARM_DEBOUNCE);
  WARM_DEBOUNCE = setTimeout(async () => {
    const list = [...WARM_BATCH].filter(p => !LABELS[p]); WARM_BATCH.clear();
    if (!list.length) return;
    try { await post('/api/warm', {serial: SERIAL, packages: list}); } catch (_) {}
    pollMeta();
  }, 250);
}
function observeIcons() {
  if (window._ICON_OBS) window._ICON_OBS.disconnect();
  window._ICON_OBS = new IntersectionObserver(entries => {
    const need = [];
    for (const en of entries) {
      if (!en.isIntersecting) continue;
      const card = en.target, img = card.querySelector('img.picon'), pkg = card.dataset.pkg;
      if (img && !img.dataset.loaded) { img.dataset.loaded = '1'; img.src = `/icon/${SERIAL}/${encodeURIComponent(pkg)}.png`; }
      if (!LABELS[pkg]) need.push(pkg);
    }
    if (need.length) queueWarm(need);
  }, {rootMargin: '240px'});
  $$('.pcard[data-pkg]').forEach(c => window._ICON_OBS.observe(c));
}
function pollMeta() {
  clearInterval(META_POLL);
  let quiet = 0;
  META_POLL = setInterval(async () => {
    try {
      const d = await api(`/api/packages/meta?serial=${serialEnc()}`);
      const fresh = Object.entries(d.labels || {}).filter(([k, v]) => LABELS[k] !== v);
      Object.assign(LABELS, d.labels || {});
      for (const [pkg, lbl] of fresh) {
        const card = document.querySelector(`.pcard[data-pkg="${CSS.escape(pkg)}"]`);
        if (card) {
          const nm = card.querySelector('.nm');
          if (nm) nm.childNodes[0].textContent = lbl;
          const img = card.querySelector('img.picon');
          if (img) { img.dataset.loaded = '1'; img.src = `/icon/${SERIAL}/${encodeURIComponent(pkg)}.png?r=${Date.now()}`; }
          const p = PKGS.find(x => x.package === pkg); if (p) p.label = lbl;
        }
      }
      if (!d.warming) { quiet++; if (quiet >= 2) clearInterval(META_POLL); } else quiet = 0;
    } catch (_) {}
  }, 2000);
}
function filteredPkgs() {
  const q = (($('#q') || {}).value || '').toLowerCase();
  let list = PKGS.filter(p => {
    const lbl = (LABELS[p.package] || p.label || '').toLowerCase();
    if (q && !p.package.toLowerCase().includes(q) && !lbl.includes(q) && !(p.apk || '').toLowerCase().includes(q)) return false;
    if (FILTER === 'user' && p.system) return false;
    if (FILTER === 'system' && !p.system) return false;
    if (FILTER === 'labeled' && !(LABELS[p.package] || p.label)) return false;
    return true;
  });
  list = list.slice().sort((a, b) => {
    const la = (LABELS[a.package] || a.label || a.package).toLowerCase();
    const lb = (LABELS[b.package] || b.label || b.package).toLowerCase();
    if (SORT === 'package') return a.package.localeCompare(b.package);
    if (SORT === 'system') return (Number(b.system) - Number(a.system)) || la.localeCompare(lb) || a.package.localeCompare(b.package);
    return la.localeCompare(lb) || a.package.localeCompare(b.package);
  });
  return list;
}
function drawPackages(keepScroll) {
  if (VIEW !== 'packages' || !SERIAL) return;
  const rows = filteredPkgs();
  const y = window.scrollY;
  const counts = {
    all: PKGS.length, user: PKGS.filter(p => !p.system).length, system: PKGS.filter(p => p.system).length,
    labeled: PKGS.filter(p => LABELS[p.package] || p.label).length,
  };
  $('#view').innerHTML = `
  <div class="card">
    <div class="card-head">
      <h3>Packages <span class="mut">(${rows.length} shown / ${PKGS.length})</span></h3><span class="spacer"></span>
      <select id="p-sort" onchange="SORT=this.value;drawPackages(true)" title="sort">
        <option value="label" ${SORT === 'label' ? 'selected' : ''}>sort: label</option>
        <option value="package" ${SORT === 'package' ? 'selected' : ''}>sort: package</option>
        <option value="system" ${SORT === 'system' ? 'selected' : ''}>sort: system first</option>
      </select>
      <button class="ghost btn-sm" onclick="toggleAllSel()">select visible</button>
      <button class="ghost btn-sm" onclick="clearSel()">clear</button>
      <button class="btn-sm" onclick="gotoBackupBulk()">backup selected (${SEL.size})</button>
    </div>
    <div class="chips">
      ${['all', 'user', 'system', 'labeled'].map(f => `<button class="chip ${FILTER === f ? 'on' : ''}" onclick="FILTER='${f}';drawPackages(true)">${f} <span class="chip-n">${counts[f]}</span></button>`).join('')}
    </div>
    <div class="grid">
      ${rows.map(p => `
      <div class="pcard" data-pkg="${esc(p.package)}" onclick="openPkg('${esc(p.package)}')">
        <input type="checkbox" ${SEL.has(p.package) ? 'checked' : ''} onclick="event.stopPropagation();toggleSel('${esc(p.package)}',this.checked)">
        <img class="picon" loading="lazy" alt="" onerror="this.style.visibility='hidden'">
        <div style="min-width:0">
          <div class="nm">${esc(LABELS[p.package] || p.label || p.package)}${p.system ? '<span class="tag">system</span>' : ''}</div>
          <div class="pk">${esc(p.package)}</div>
          <div class="vr">${esc((p.apk || '').split('/').pop() || '')}</div>
        </div>
      </div>`).join('')}
    </div>
    ${rows.length ? '' : '<p class="mut">no packages match</p>'}
  </div>
  <div class="bulkbar ${SEL.size ? 'show' : ''}" id="bulkbar">
    <b>${SEL.size} selected</b>
    <button class="btn-sm" onclick="gotoBackupBulk()">Backup</button>
    <button class="ghost btn-sm" onclick="bulkRestoreDialog()">Restore</button>
    <button class="ghost btn-sm" onclick="clearSel()">clear</button>
  </div>`;
  if (keepScroll) window.scrollTo(0, y);
  observeIcons();
}
function updateBulkbar() {
  const b = $('#bulkbar'); if (!b) return;
  b.classList.toggle('show', !!SEL.size);
  const cb = b.querySelector('b'); if (cb) cb.textContent = SEL.size + ' selected';
  const btn = b.parentElement && b.parentElement.querySelector('.card-head button:last-child');
  if (btn) btn.textContent = `backup selected (${SEL.size})`;
}
function toggleSel(p, on) {
  on ? SEL.add(p) : SEL.delete(p);
  updateBulkbar();
}
function clearSel() { SEL.clear(); drawPackages(true); }
function toggleAllSel() { filteredPkgs().forEach(p => SEL.add(p.package)); drawPackages(true); }

// ---------- package detail drawer ----------
async function openPkg(pkg) {
  const token = ++DRAWER_TOKEN;
  Object.assign(DRAWER, {pkg, info: {package: pkg, label: LABELS[pkg] || pkg}, snapshots: [],
    pc_snapshots: [], loading: true, error: '', partial: false, warnings: []});
  $('#drawer').classList.remove('hidden'); $('#scrim').classList.remove('hidden');
  $('#d-label').textContent = LABELS[pkg] || pkg; $('#d-pkg').textContent = pkg;
  $('#d-icon').src = `/icon/${SERIAL}/${encodeURIComponent(pkg)}.png?placeholder=1`;
  drawDrawer();
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), 35000);
  api(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}?pc_only=1`).then(d => {
    if (token !== DRAWER_TOKEN) return;
    DRAWER.pc_snapshots = d.pc_snapshots || [];
    drawDrawer();
  }).catch(() => {});
  try {
    const d = await api(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}`, {signal: ctrl.signal});
    if (token !== DRAWER_TOKEN) return;
    DRAWER.info = d.info || {package: pkg, label: pkg};
    DRAWER.snapshots = d.snapshots || [];
    DRAWER.pc_snapshots = d.pc_snapshots || DRAWER.pc_snapshots;
    DRAWER.loading = false; DRAWER.error = ''; DRAWER.partial = !!d.partial; DRAWER.warnings = d.warnings || [];
    const lbl = DRAWER.info.label || LABELS[pkg] || pkg;
    $('#d-label').textContent = lbl;
    $('#d-icon').src = `/icon/${SERIAL}/${encodeURIComponent(pkg)}.png`;
    drawDrawer();
  } catch (e) {
    if (token !== DRAWER_TOKEN) return;
    DRAWER.loading = false;
    DRAWER.error = e.name === 'AbortError' ? 'device details timed out — press Retry' : e.message;
    drawDrawer();
  } finally { clearTimeout(timer); }
}

function drawDrawer() {
  const pkg = DRAWER.pkg;
  if (!pkg) return;
  const i = DRAWER.info || {};
  const body = $('#d-body');
  const infoRow = (k, v, cls = '') => `<dt>${esc(k)}</dt><dd class="${cls}">${esc(v === undefined || v === null || v === '' ? '—' : v)}</dd>`;
  const s = DRAWER.snapshots || [];
  const pc = DRAWER.pc_snapshots || [];
  const deviceSnapRow = sn => `
    <div class="snap-card">
      <div class="snap-top">
        <div><b class="mono">${esc(sn.name)}</b> ${stateTag(sn.state)}</div>
        <div class="snap-meta">${esc(metaLine(sn) || 'metadata unavailable')}</div>
      </div>
      <div class="snap-tags">${partsTags(sn)}</div>
      <div class="snap-actions">
        <button class="btn-sm" onclick="restoreDialog('${pkg}','${sn.name}','device')">restore</button>
        <button class="ghost btn-sm" onclick="inspectSnap('${pkg}','${sn.name}')">inspect</button>
        <button class="ghost btn-sm" onclick="verifySnap('${pkg}','${sn.name}',${sn.cipher ? 'true' : 'false'})">verify</button>
        <button class="ghost btn-sm" onclick="pullPkg('${pkg}','${sn.name}')">pull→PC</button>
        <button class="ghost btn-sm" onclick="renameSnap('${pkg}','${sn.name}')">rename</button>
        <button class="danger btn-sm" onclick="deletePkg('${pkg}','${sn.name}')">delete</button>
      </div>
    </div>`;
  const pcSnapRow = sn => `
    <div class="snap-card pc">
      <div class="snap-top">
        <div><b class="mono">${esc(sn.name)}</b> ${stateTag(sn.state)}</div>
        <div class="snap-meta">${esc(metaLine(sn) || 'no metadata')}</div>
      </div>
      <div class="snap-tags">${partsTags(sn)}</div>
      <div class="snap-actions">
        <button class="btn-sm" onclick="restoreDialog('${pkg}','${sn.name}','pc')">restore / push</button>
        <button class="danger btn-sm" onclick="pcDeletePkg('${pkg}','${sn.name}')">delete PC</button>
      </div>
    </div>`;
  body.innerHTML = `
    ${DRAWER.loading ? '<p class="mut"><span class="spin"></span> loading device details…</p>' : ''}
    ${DRAWER.error ? `<div class="err-box"><span class="err-text">${esc(DRAWER.error)}</span> <button class="ghost btn-sm" onclick="openPkg('${pkg}')">retry</button></div>` : ''}
    ${DRAWER.warnings && DRAWER.warnings.length ? `<p class="warn small">partial data: ${esc(DRAWER.warnings.join('; '))}</p>` : ''}
    <dl class="kv">
      ${infoRow('label', i.label || LABELS[pkg] || pkg)}
      ${infoRow('package', i.package || pkg, 'mono')}
      ${infoRow('version', (i.versionName || '—') + (i.versionCode ? ' (' + i.versionCode + ')' : ''))}
      ${infoRow('min / target SDK', (i.minSdk || '—') + ' / ' + (i.targetSdk || '—'))}
      ${infoRow('uid', i.uid !== undefined && i.uid !== '' ? i.uid : (i.appId || '—'))}
      ${infoRow('installer', i.installer)}
      ${infoRow('enabled', i.enabled === '' || i.enabled === undefined ? '' : i.enabled)}
      ${infoRow('system app', i.system === undefined ? '' : (i.system ? 'yes' : 'no'))}
      ${infoRow('first install', i.firstInstallTime)}
      ${infoRow('last update', i.lastUpdateTime)}
    </dl>
    ${i.codePath || i.dataDir ? `<details class="mini"><summary>paths</summary><dl class="kv">${i.codePath ? infoRow('code path', i.codePath, 'mono') : ''}${i.dataDir ? infoRow('data dir', i.dataDir, 'mono') : ''}</dl></details>` : ''}
    <div class="actions">
      <button onclick="backupPkg('${pkg}')">Backup</button>
      <button class="ghost" onclick="backupPkg('${pkg}',true)">Backup + PC mirror</button>
      <button class="ghost" onclick="pullAllPkg('${pkg}')">Pull all → PC</button>
      <button class="ghost" onclick="openPkg('${pkg}')">Refresh</button>
    </div>
    <h4>Device snapshots <span class="mut">(${s.length})</span></h4>
    ${s.length ? s.map(deviceSnapRow).join('') : (DRAWER.loading ? '<p class="mut">…</p>' : '<p class="mut">none — use Backup to create one</p>')}
    <h4>PC mirror <span class="mut">(${pc.length})</span></h4>
    ${pc.length ? pc.map(pcSnapRow).join('') : '<p class="mut">none — use pull→PC or Backup + PC mirror</p>'}`;
}

// ---------- actions ----------
function openModal(title, bodyHtml, onGo, opts = {}) {
  const card = $('#modal .modal-card');
  card.classList.toggle('wide', !!opts.wide);
  $('#m-title').textContent = title;
  $('#m-body').innerHTML = bodyHtml;
  const go = $('#m-go');
  const cancel = $('#m-cancel');
  if (cancel) cancel.textContent = opts.cancelLabel || (onGo && !opts.hideGo ? 'Cancel' : 'Close');
  if (onGo && !opts.hideGo) {
    go.style.display = '';
    go.textContent = opts.goLabel || 'Run';
    go.disabled = false;
    go.dataset.busy = '0';
    go.onclick = async () => {
      if (go.dataset.busy === '1') return;
      go.dataset.busy = '1'; go.disabled = true;
      const old = go.textContent; go.textContent = 'Working…';
      try {
        const res = await onGo();
        if (res === false) return;
        closeModal();
      } catch (e) {
        toast(e.message || String(e), 'bad');
      } finally {
        go.disabled = false; go.dataset.busy = '0'; go.textContent = old;
      }
    };
  } else {
    go.style.display = 'none'; go.onclick = null; go.dataset.busy = '0';
  }
  $('#modal').classList.remove('hidden');
  MODAL = onGo || null;
}
function closeModal() {
  $('#modal').classList.add('hidden');
  $('#m-body').innerHTML = '';
  MODAL = null;
}

function followJob(id, label) {
  toast('started: ' + (label || 'job'), '', id);
  openJob(id, label);
}

function backupForm(opts = {}) {
  const bulk = !!opts.bulk;
  return `
  <p class="mut small">${bulk ? `Backup options for ${opts.count || 0} selected packages.` : 'Backup options for this package. Defaults keep APK, data, buckets and keystore.'}</p>
  <div class="preset-row"><span class="mut small">presets:</span>
    <button type="button" class="ghost btn-sm" onclick="backupPreset('full')">full</button>
    <button type="button" class="ghost btn-sm" onclick="backupPreset('apk')">APK only</button>
    <button type="button" class="ghost btn-sm" onclick="backupPreset('data')">data only (no APK)</button>
    <button type="button" class="ghost btn-sm" onclick="backupPreset('fast')">fast (zstd + no cache)</button>
    <button type="button" class="ghost btn-sm" onclick="backupPreset('encrypted')">encrypted</button>
  </div>
  <details open><summary>Output &amp; compression</summary>
  <div class="formgrid">
    ${bulk ? '' : '<div class="frow"><label>snapshot name (optional)</label><input id="f-snap" placeholder="auto timestamp" pattern="[A-Za-z0-9][A-Za-z0-9._-]*"></div>'}
    <div class="frow"><label>compression</label><select id="f-comp"><option value="gz">gz</option><option value="zst">zst</option><option value="none">none</option></select></div>
    <div class="frow"><label>compression level (blank = codec default)</label><input id="f-level" type="number" min="1" max="22" placeholder="e.g. 6 gz / 19 zst"></div>
    <div class="frow"><label>Android user</label><input id="f-user" type="number" min="0" value="0"></div>
  </div>
  <div class="chk">
    <label><input type="checkbox" id="f-enc"> encrypt (password)</label>
    <label><input type="checkbox" id="f-mirror" ${opts.mirror ? 'checked' : ''}> mirror to PC after backup</label>
    <label><input type="checkbox" id="f-force"> force overwrite snapshot</label>
    <label><input type="checkbox" id="f-allusers"> all Android users</label>
  </div>
  <div id="f-pwdrow" class="formgrid" style="display:none">
    <div class="frow"><label>password</label><input id="f-pwd" type="password" autocomplete="new-password"></div>
    <div class="frow"><label>confirm password</label><input id="f-pwd2" type="password" autocomplete="new-password"></div>
  </div>
  </details>
  <details><summary>What to include</summary>
  <div class="chk">
    <label><input type="checkbox" id="f-apk" checked> APK + splits</label>
    <label><input type="checkbox" id="f-data" checked> app data</label>
    <label><input type="checkbox" id="f-de" checked> device-protected data</label>
    <label><input type="checkbox" id="f-ext" checked> external data</label>
    <label><input type="checkbox" id="f-obb" checked> OBB</label>
    <label><input type="checkbox" id="f-media" checked> media</label>
    <label><input type="checkbox" id="f-key" checked> keystore</label>
  </div>
  <div class="chk">
    <label><input type="checkbox" id="f-apkonly"> apk-only shortcut</label>
    <label><input type="checkbox" id="f-cache"> exclude cache &amp; code_cache</label>
    <label><input type="checkbox" id="f-pkgstate"> package-data-states note</label>
    <label><input type="checkbox" id="f-trace" checked> write forensic trace</label>
  </div>
  <div class="frow"><label>exclude paths (one per line, relative to app data; shell globs allowed)</label><textarea id="f-exclude" rows="2" class="mono" placeholder="files/big.bin&#10;cache*"></textarea></div>
  </details>`;
}
function bindBackupForm() {
  const enc = $('#f-enc');
  if (enc) enc.onchange = () => { $('#f-pwdrow').style.display = enc.checked ? 'grid' : 'none'; };
  const ao = $('#f-apkonly');
  if (ao) ao.onchange = () => {
    if (ao.checked) ['f-data', 'f-de', 'f-ext', 'f-obb', 'f-media', 'f-key'].forEach(id => { const el = $('#' + id); if (el) el.checked = false; });
  };
  const comp = $('#f-comp');
  if (comp) comp.onchange = () => {
    const lvl = $('#f-level'); if (!lvl) return;
    lvl.max = comp.value === 'gz' ? '9' : '22';
    if (comp.value === 'none') lvl.value = '';
  };
}
function readBackupOpts(bulk = false) {
  const enc = $('#f-enc').checked;
  const pwd = enc ? $('#f-pwd').value : '';
  const pwd2 = enc ? $('#f-pwd2').value : '';
  if (enc && !pwd) throw new Error('password is required for an encrypted backup');
  if (enc && pwd !== pwd2) throw new Error('passwords do not match');
  const comp = $('#f-comp').value;
  const level = $('#f-level').value.trim();
  if (level && !/^\d+$/.test(level)) throw new Error('compression level must be a number');
  const apkOnly = $('#f-apkonly').checked;
  const o = {
    compression: comp, level: level || null, user: $('#f-user').value || '0',
    encrypt: enc ? 'password' : 'none', password: enc ? pwd : null,
    mirror: $('#f-mirror').checked, force: $('#f-force').checked, all_users: $('#f-allusers').checked,
    apk_only: apkOnly, no_apk: apkOnly ? false : !$('#f-apk').checked,
    no_data: !$('#f-data').checked, no_device_protected: !$('#f-de').checked,
    no_external: !$('#f-ext').checked, no_obb: !$('#f-obb').checked, no_media: !$('#f-media').checked,
    no_keystore: !$('#f-key').checked, exclude_cache: $('#f-cache').checked,
    package_data_states: $('#f-pkgstate').checked, trace_state: $('#f-trace').checked,
    exclude_paths: $('#f-exclude').value,
  };
  if (!bulk) o.snapshot_name = $('#f-snap').value.trim() || null;
  return o;
}
function backupPreset(name) {
  const set = (id, v) => { const el = $('#' + id); if (el) el.checked = v; };
  const setVal = (id, v) => { const el = $('#' + id); if (el) el.value = v; };
  if (name === 'full') {
    set('f-apk', true); ['f-data', 'f-de', 'f-ext', 'f-obb', 'f-media', 'f-key', 'f-trace'].forEach(i => set(i, true));
    ['f-apkonly', 'f-cache', 'f-enc', 'f-force'].forEach(i => set(i, false));
    setVal('f-comp', 'gz'); const lv = $('#f-level'); if (lv) lv.value = '';
  } else if (name === 'apk') {
    set('f-apk', true); set('f-apkonly', true);
    ['f-data', 'f-de', 'f-ext', 'f-obb', 'f-media', 'f-key'].forEach(i => set(i, false));
  } else if (name === 'data') {
    set('f-apk', false); set('f-apkonly', false);
    ['f-data', 'f-de', 'f-ext', 'f-obb', 'f-media', 'f-key'].forEach(i => set(i, true));
  } else if (name === 'fast') {
    setVal('f-comp', 'zst'); const lv = $('#f-level'); if (lv) { lv.value = '12'; lv.max = '22'; }
    set('f-cache', true);
  } else if (name === 'encrypted') {
    set('f-enc', true);
  }
  const enc = $('#f-enc'); if (enc && enc.onchange) enc.onchange();
}
function restorePreset(name) {
  const set = (id, v) => { const el = $('#' + id); if (el) el.checked = v; };
  const setVal = (id, v) => { const el = $('#' + id); if (el) el.value = v; };
  const parts = ['r-apk', 'r-data', 'r-de', 'r-ext', 'r-obb', 'r-media'];
  if (name === 'full') {
    setVal('r-mode', 'full'); parts.forEach(i => set(i, true)); setVal('r-ks', 'default');
    set('r-keepenc', false); ['r-downgrade', 'r-noperm', 'r-ssaid', 'r-uid', 'r-spoof', 'r-trace'].forEach(i => set(i, false));
  } else if (name === 'data') {
    setVal('r-mode', 'data_only'); parts.forEach(i => set(i, true)); set('r-apk', false);
    setVal('r-ks', 'default'); set('r-keepenc', false); set('r-downgrade', false);
  } else if (name === 'apk') {
    setVal('r-mode', 'apk_only'); parts.forEach(i => set(i, true));
    ['r-data', 'r-de', 'r-ext', 'r-obb', 'r-media'].forEach(i => set(i, false)); setVal('r-ks', 'none');
  } else if (name === 'banking') {
    setVal('r-mode', 'full'); parts.forEach(i => set(i, true)); setVal('r-ks', 'default');
    set('r-keepenc', false); set('r-downgrade', false); set('r-noperm', false);
  }
}
function backupPkg(pkg, mirror = false) {
  openModal(`Backup ${pkg}`, backupForm({mirror}), async () => {
    const o = readBackupOpts(false);
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/backup`, o);
    followJob(d.job, 'backup ' + pkg);
  }, {wide: true, goLabel: 'Start backup'});
  bindBackupForm();
}
function gotoBackupBulk() {
  if (!SEL.size) return toast('nothing selected');
  const list = [...SEL];
  openModal(`Bulk backup (${list.length})`, backupForm({bulk: true, count: list.length}) +
    `<details class="mini"><summary>selected packages</summary><p class="mut mono small">${list.map(esc).join('<br>')}</p></details>`,
    async () => {
      const o = readBackupOpts(true);
      const d = await post('/api/bulk/backup', {serial: SERIAL, packages: list, ...o});
      followJob(d.job, 'bulk backup');
    }, {wide: true, goLabel: 'Start bulk backup'});
  bindBackupForm();
}

function restoreForm(opts = {}) {
  const bulk = !!opts.bulk;
  return `
  <p class="mut small">${opts.source === 'pc' ? 'Source: PC mirror' : 'Source: device snapshot'}${opts.snapshot ? ` · <span class="mono">${esc(opts.snapshot)}</span>` : ''}. Defaults restore everything from the snapshot.</p>
  <div class="preset-row"><span class="mut small">presets:</span>
    <button type="button" class="ghost btn-sm" onclick="restorePreset('full')">full</button>
    <button type="button" class="ghost btn-sm" onclick="restorePreset('data')">data only (keep installed app)</button>
    <button type="button" class="ghost btn-sm" onclick="restorePreset('apk')">APK only</button>
    <button type="button" class="ghost btn-sm" onclick="restorePreset('banking')">banking (full + default keystore)</button>
  </div>
  ${bulk ? '<div class="chk"><label><input type="checkbox" id="r-frompc"> restore from PC mirror (latest PC snapshot per package unless a snapshot name is given above)</label></div>' : ''}
  <details open><summary>Scope</summary>
  <div class="formgrid">
    <div class="frow"><label>restore mode</label><select id="r-mode"><option value="full">full (APK + data)</option><option value="apk_only">APK only</option><option value="data_only">data only</option></select></div>
    <div class="frow"><label>Android user</label><input id="r-user" type="number" min="0" value="0"></div>
  </div>
  <div class="chk">
    <label><input type="checkbox" id="r-apk" checked> APK + splits</label>
    <label><input type="checkbox" id="r-data" checked> app data</label>
    <label><input type="checkbox" id="r-de" checked> device-protected data</label>
    <label><input type="checkbox" id="r-ext" checked> external data</label>
    <label><input type="checkbox" id="r-obb" checked> OBB</label>
    <label><input type="checkbox" id="r-media" checked> media</label>
  </div>
  </details>
  <details><summary>Keystore &amp; encrypted preferences</summary>
  <div class="formgrid">
    <div class="frow"><label>keystore mode</label><select id="r-ks">
      <option value="default">default (import snapshot keys)</option>
      <option value="force">force import keys</option>
      <option value="uid_match">only if UID matches</option>
      <option value="same_instance">only if sealed by this device</option>
      <option value="none">skip keystore</option>
    </select></div>
  </div>
  <div class="chk"><label><input type="checkbox" id="r-keepenc"> keep encrypted prefs untouched</label></div>
  </details>
  <details><summary>Snapshot mixing &amp; identity</summary>
  <div class="formgrid">
    ${bulk ? '' : `<div class="frow"><label>APK snapshot (optional)</label><input id="r-apksnap" placeholder="different snapshot for APKs"></div>
    <div class="frow"><label>data snapshot (optional)</label><input id="r-datasnap" placeholder="different snapshot for data"></div>`}
    <div class="frow"><label>APK directory (optional device path)</label><input id="r-apkdir" class="mono" placeholder="/sdcard/apks-dir"></div>
    <div class="frow"><label>compat datastore snapshot (optional)</label><input id="r-compat" placeholder="replay files/datastore from…"></div>
  </div>
  <div class="chk">
    <label><input type="checkbox" id="r-downgrade"> allow downgrade</label>
    <label><input type="checkbox" id="r-noperm"> skip permissions</label>
    <label><input type="checkbox" id="r-ssaid"> restore SSAID / Android ID</label>
    <label><input type="checkbox" id="r-uid"> restore UID-sensitive state</label>
    <label><input type="checkbox" id="r-spoof"> spoof Play Store installer</label>
    <label><input type="checkbox" id="r-trace"> write forensic trace</label>
  </div>
  <div class="frow"><label>skip paths after restore (one per line, set aside as *.zek-skipped)</label><textarea id="r-skip" rows="2" class="mono" placeholder="files/app.keystore"></textarea></div>
  </details>
  <details><summary>Encryption password</summary>
  <div class="frow"><label>password (only for encrypted snapshots)</label><input id="r-pwd" type="password" autocomplete="off"></div>
  </details>`;
}
function bindRestoreForm() {
  const mode = $('#r-mode');
  if (mode) mode.onchange = () => {
    if (mode.value === 'apk_only') { const d = $('#r-data'); if (d) d.checked = false; }
    if (mode.value === 'data_only') { const a = $('#r-apk'); if (a) a.checked = false; }
  };
}
function readRestoreOpts(bulk = false) {
  const mode = $('#r-mode').value;
  const o = {
    mode, user: $('#r-user').value || '0',
    no_apk: !$('#r-apk').checked, no_data: !$('#r-data').checked,
    no_device_protected: !$('#r-de').checked, no_external: !$('#r-ext').checked,
    no_obb: !$('#r-obb').checked, no_media: !$('#r-media').checked,
    keystore_mode: $('#r-ks').value, keep_encrypted_prefs: $('#r-keepenc').checked,
    allow_downgrade: $('#r-downgrade').checked, no_permissions: $('#r-noperm').checked,
    restore_ssaid: $('#r-ssaid').checked, restore_uid: $('#r-uid').checked,
    spoof_playstore: $('#r-spoof').checked, trace_state: $('#r-trace').checked,
    skip_paths: $('#r-skip').value, password: $('#r-pwd').value || null,
  };
  if (!bulk) {
    const a = $('#r-apksnap'), d = $('#r-datasnap');
    o.apk_snapshot = a ? (a.value.trim() || null) : null;
    o.data_snapshot = d ? (d.value.trim() || null) : null;
  }
  const dir = $('#r-apkdir'), compat = $('#r-compat');
  o.apk_dir = dir ? (dir.value.trim() || null) : null;
  o.compat_datastore_snapshot = compat ? (compat.value.trim() || null) : null;
  if (bulk) o.from_pc = !!($('#r-frompc') && $('#r-frompc').checked);
  return o;
}
function restoreDialog(pkg, snap, src) {
  openModal(`Restore ${pkg} @ ${snap}`, restoreForm({snapshot: snap, source: src}), async () => {
    const o = readRestoreOpts(false);
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/restore`,
      {...o, snapshot: snap, from_pc: src === 'pc'});
    followJob(d.job, `restore ${pkg}`);
  }, {wide: true, goLabel: 'Restore'});
  bindRestoreForm();
}
function bulkRestoreDialog() {
  if (!SEL.size) return toast('nothing selected');
  const list = [...SEL];
  openModal(`Restore ${list.length} packages`, restoreForm({bulk: true, source: 'device'}) +
    `<details class="mini"><summary>selected packages</summary><p class="mut mono small">${list.map(esc).join('<br>')}</p></details>`,
    async () => {
      const o = readRestoreOpts(true);
      const d = await post('/api/bulk/restore', {serial: SERIAL, packages: list, ...o});
      followJob(d.job, 'bulk restore');
    }, {wide: true, goLabel: 'Restore selected'});
  bindRestoreForm();
}
async function deletePkg(pkg, snap) {
  if (!confirm(`Delete device snapshot ${snap} of ${pkg}?`)) return;
  try {
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/delete`, {snapshot: snap});
    followJob(d.job, 'delete ' + pkg);
  } catch (e) { toast(e.message, 'bad'); }
}
async function pcDeletePkg(pkg, snap) {
  if (!confirm(`Delete PC mirror snapshot ${snap} of ${pkg}?`)) return;
  try {
    await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/pc-delete`, {snapshot: snap});
    toast('deleted PC snapshot ' + snap, 'ok');
    if (DRAWER.pkg === pkg) openPkg(pkg);
  } catch (e) { toast(e.message, 'bad'); }
}
function renameSnap(pkg, snap) {
  openModal(`Rename ${pkg}@${snap}`,
    `<div class="frow"><label>new snapshot name</label><input id="rn-new" value="${esc(snap)}" pattern="[A-Za-z0-9][A-Za-z0-9._-]*"></div>`,
    async () => {
      const v = $('#rn-new').value.trim();
      if (!v) throw new Error('new snapshot name is required');
      if (v === snap) throw new Error('new name must differ from the current name');
      const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/snapshot/${encodeURIComponent(snap)}/rename`, {new: v});
      followJob(d.job, `rename ${pkg}`);
    }, {goLabel: 'Rename'});
}
async function pullPkg(pkg, snap) {
  try {
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/pull`, {snapshot: snap});
    followJob(d.job, 'pull ' + pkg);
  } catch (e) { toast(e.message, 'bad'); }
}
async function pullAllPkg(pkg) {
  try {
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/pull-all`, {});
    followJob(d.job, 'pull all ' + pkg);
  } catch (e) { toast(e.message, 'bad'); }
}
async function inspectSnap(pkg, snap) {
  openModal(`Inspect ${pkg}@${snap}`, '<p class="mut"><span class="spin"></span> decoding snapshot metadata and listing…</p>', null, {wide: true});
  try {
    const d = await api(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/snapshot/${encodeURIComponent(snap)}/inspect`);
    openModal(`Inspect ${pkg}@${snap}`, `<pre class="mono out">${esc(d.out || '')}</pre>`, null, {wide: true});
  } catch (e) {
    openModal('Inspect failed', `<p class="err-text">${esc(e.message)}</p>`, null, {wide: true});
  }
}
function verifySnap(pkg, snap, encrypted) {
  if (!encrypted) { startVerifySnap(pkg, snap, null); return; }
  openModal(`Verify ${pkg}@${snap}`,
    '<p class="mut small">This snapshot is encrypted. Enter its password for verification.</p><div class="frow"><label>password</label><input id="v-pwd" type="password" autocomplete="off"></div>',
    async () => {
      const pwd = $('#v-pwd').value;
      if (!pwd) throw new Error('password is required for an encrypted snapshot');
      await startVerifySnap(pkg, snap, pwd);
    }, {goLabel: 'Verify'});
}
async function startVerifySnap(pkg, snap, pwd) {
  try {
    const d = await post(`/api/device/${serialEnc()}/package/${pkgUrl(pkg)}/snapshot/${encodeURIComponent(snap)}/verify`, {password: pwd});
    followJob(d.job, `verify ${pkg}@${snap}`);
  } catch (e) { toast(e.message, 'bad'); }
}

// ---------- jobs ----------
function renderJobs() {
  clearTimeout(JOB_POLL);
  const v = $('#view');
  v.innerHTML = `<div class="card"><div class="card-head"><h3>Jobs</h3><span class="spacer"></span>
    <button class="ghost btn-sm" onclick="renderJobs()">refresh</button></div>
    <div class="table-wrap"><table><thead><tr><th>id</th><th>label</th><th>status</th><th>exit</th><th>created</th><th></th></tr></thead>
    <tbody id="jobs-body"><tr><td colspan="6" class="mut">loading jobs…</td></tr></tbody></table></div></div>`;
  api('/api/jobs').then(d => {
    const body = $('#jobs-body');
    if (!body || VIEW !== 'jobs' || $('#log')) return;
    body.innerHTML = d.jobs.map(j => {
      const active = j.status === 'running' || j.status === 'queued';
      const status = active ? `<span class="spin"></span> ${esc(j.status)}` : stateTag(j.status === 'succeeded' ? 'ok' : j.status === 'cancelled' ? 'warn' : 'danger', j.status);
      return `<tr>
        <td class="mono">${esc(j.id)}</td>
        <td>${esc(j.label)}</td>
        <td>${status}</td>
        <td>${j.exit ?? ''}</td>
        <td class="mut">${esc(fmtDate(j.created))}</td>
        <td class="actions">
          <button class="ghost btn-sm" onclick="openJob('${j.id}')">log</button>
          <a class="btn ghost btn-sm" href="/api/jobs/${j.id}/log">download</a>
          ${active ? `<button class="ghost btn-sm" onclick="cancelJob('${j.id}')">cancel</button>` : `<button class="ghost btn-sm" onclick="deleteJob('${j.id}')">delete</button>`}
        </td></tr>`;
    }).join('') || '<tr><td colspan="6" class="mut">no jobs yet</td></tr>';
    if (d.jobs.some(j => j.status === 'running' || j.status === 'queued')) {
      JOB_POLL = setTimeout(() => { if (VIEW === 'jobs' && !$('#log')) renderJobs(); }, 3000);
    }
  }).catch(e => {
    const body = $('#jobs-body');
    if (body) body.innerHTML = `<tr><td colspan="6" class="err-text">${esc(e.message)}</td></tr>`;
  });
  refreshJobsBadge();
}
function updateJobHeader(job) {
  const st = $('#jstat'), cancelBtn = $('#jcancel'), delBtn = $('#jdelete');
  if (!st) return;
  const active = job.status === 'running' || job.status === 'queued';
  st.innerHTML = active ? `<span class="spin"></span> ${esc(job.status)}`
    : (job.status === 'succeeded' ? '<span class="ok">succeeded</span>'
      : job.status === 'cancelled' ? '<span class="warn">cancelled</span>'
      : `<span class="err">failed (exit ${esc(job.exit)})</span>`);
  if (cancelBtn) cancelBtn.style.display = active ? '' : 'none';
  if (delBtn) delBtn.style.display = active ? 'none' : '';
}
async function openJob(id, label) {
  clearTimeout(JOB_POLL);
  if (VIEW === 'jobs' && $('#log')) { const old = JOB_ES[id]; /* switching jobs */ }
  closeDrawer();
  VIEW = 'jobs'; updateNav('jobs');
  const v = $('#view');
  v.innerHTML = `<div class="card"><div class="card-head"><h3>Job <span class="mono">${esc(id)}</span> <span id="jlabel" class="mut small"></span> <span id="jstat" class="mut small"></span></h3><span class="spacer"></span>
    <button class="ghost btn-sm" onclick="renderJobs()">← all jobs</button>
    <a class="btn ghost btn-sm" href="/api/jobs/${encodeURIComponent(id)}/log">download log</a>
    <button class="ghost btn-sm" id="jcancel" onclick="cancelJob('${esc(id)}')" style="display:none">cancel</button>
    <button class="ghost btn-sm danger-ghost" id="jdelete" onclick="deleteJob('${esc(id)}')" style="display:none">delete</button></div>
    <pre class="log mono" id="log">connecting…</pre></div>`;
  const pre = $('#log'), st = $('#jstat');
  let job;
  try { job = await api(`/api/jobs/${encodeURIComponent(id)}`); }
  catch (e) { pre.textContent = 'ERROR ' + e.message; return; }
  const lbl = label || job.label || 'job';
  const jl = $('#jlabel'); if (jl) jl.textContent = '· ' + lbl;
  const lines = job.lines || [];
  pre.textContent = lines.length ? lines.join('\n') : '';
  pre.scrollTop = pre.scrollHeight;
  updateJobHeader(job);
  const appendLine = line => {
    if (!pre) return;
    pre.textContent += (pre.textContent && !pre.textContent.endsWith('\n') ? '\n' : '') + line;
    pre.scrollTop = pre.scrollHeight;
  };
  attachJobStream(id, lbl, {
    after: lines.length,
    onLine: appendLine,
    onDone: d => {
      if (pre && pre.textContent === 'connecting…') pre.textContent = '';
      updateJobHeader({...job, status: d.status, exit: d.exit});
    },
    onOpen: () => {
      if (job.status === 'queued' || job.status === 'running') updateJobHeader(job);
    },
    onError: () => {
      if (st && (job.status === 'running' || job.status === 'queued')) st.innerHTML = '<span class="warn">stream reconnecting…</span>';
    }
  });
}
async function cancelJob(id) {
  if (!confirm('Cancel this job? The remote zek process may finish its current step.')) return;
  try { await post(`/api/jobs/${encodeURIComponent(id)}/cancel`, {}); toast('cancel requested', 'ok', id); }
  catch (e) { toast(e.message, 'bad'); }
}
async function deleteJob(id) {
  if (!confirm('Delete this job and its log?')) return;
  try {
    await del(`/api/jobs/${encodeURIComponent(id)}`);
    toast('job deleted', 'ok');
    if ($('#log')) { VIEW = 'jobs'; renderJobs(); } else renderJobs();
  } catch (e) { toast(e.message, 'bad'); }
}

// ---------- special ----------
function renderSpecial() {
  const v = $('#view');
  if (!SERIAL) { v.innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device first.</p></div>'; return; }
  v.innerHTML = `
  <div class="card"><div class="card-head"><h3>Special backups — SMS / call log / Wi-Fi</h3></div>
    <p class="mut small">Checkpointed databases and Wi-Fi networks, archived under <span class="mono">_special</span> like app snapshots.</p>
    <div class="chk">
      <label><input type="checkbox" id="sb-sms" checked> SMS/MMS</label>
      <label><input type="checkbox" id="sb-calls" checked> call log</label>
      <label><input type="checkbox" id="sb-wifi" checked> Wi-Fi networks</label>
    </div>
    <div class="formgrid">
      <div class="frow"><label>snapshot name (optional)</label><input id="sb-name" placeholder="auto timestamp"></div>
      <div class="frow"><label>compression</label><select id="sb-comp"><option value="gz">gz</option><option value="zst">zst</option><option value="none">none</option></select></div>
      <div class="frow"><label>Android user</label><input id="sb-user" type="number" min="0" value="0"></div>
    </div>
    <div class="chk">
      <label><input type="checkbox" id="sb-enc"> encrypt (password)</label>
      <label><input type="checkbox" id="sb-force"> force overwrite</label>
    </div>
    <div id="sb-pwdrow" class="formgrid" style="display:none">
      <div class="frow"><label>password</label><input id="sb-pwd" type="password" autocomplete="new-password"></div>
      <div class="frow"><label>confirm password</label><input id="sb-pwd2" type="password" autocomplete="new-password"></div>
    </div>
    <div class="actions"><button onclick="specialBackup()">Backup special</button></div>
  </div>
  <div class="card"><div class="card-head"><h3>Special snapshots</h3><span class="spacer"></span><button class="ghost btn-sm" onclick="loadSpecialList(true)">reload</button></div>
    <div id="special-list" class="mut">loading…</div></div>
  <div class="card"><h3>Restore / verify / delete special snapshot</h3>
    <div class="formgrid">
      <div class="frow"><label>snapshot</label><input id="s-snap" list="special-names" placeholder="snapshot name"><datalist id="special-names"></datalist></div>
      <div class="frow"><label>delete keep N (optional)</label><input id="s-keep" type="number" min="0" placeholder="keep newest N"></div>
      <div class="frow"><label>Android user (restore)</label><input id="s-user" type="number" min="0" value="0"></div>
    </div>
    <div class="chk">
      <label><input type="checkbox" id="s-nosms"> no SMS</label>
      <label><input type="checkbox" id="s-nolog"> no call log</label>
      <label><input type="checkbox" id="s-nowifi"> no Wi-Fi</label>
      <label><input type="checkbox" id="s-all"> delete all</label>
    </div>
    <div class="frow"><label>password (encrypted snapshot, restore/verify)</label><input id="s-pwd" type="password" autocomplete="off"></div>
    <div class="actions">
      <button class="ghost" onclick="specialAction('verify')">verify</button>
      <button onclick="specialAction('restore')">restore</button>
      <button class="danger" onclick="specialAction('delete')">delete</button>
    </div>
    <p class="mut small">Restore overwrites live SMS/call-log databases and re-injects Wi-Fi networks. Use the toggles to limit what is restored.</p>
  </div>`;
  const enc = $('#sb-enc'); if (enc) enc.onchange = () => { $('#sb-pwdrow').style.display = enc.checked ? 'grid' : 'none'; };
  loadSpecialList();
}
async function loadSpecialList(force = false) {
  const box = $('#special-list');
  if (!box) return;
  if (force) box.innerHTML = '<p class="mut"><span class="spin"></span> loading…</p>';
  try {
    const d = await api(`/api/device/${serialEnc()}/special`);
    SPECIAL_SNAPS = d.snapshots || [];
    const dl = $('#special-names'); if (dl) dl.innerHTML = SPECIAL_SNAPS.map(s => `<option value="${esc(s.name)}">`).join('');
    const box2 = $('#special-list'); if (!box2) return;
    if (!SPECIAL_SNAPS.length) {
      box2.innerHTML = `<p class="mut">${d.exit === 0 ? 'none yet' : esc(d.out || 'error loading special snapshots')}</p>`;
      return;
    }
    box2.innerHTML = `<div class="table-wrap"><table><thead><tr><th>snapshot</th><th>created</th><th>included</th><th>SMS</th><th>calls</th><th>Wi-Fi</th><th></th></tr></thead><tbody>${
      SPECIAL_SNAPS.map(sn => `<tr>
        <td class="mono">${esc(sn.name)}</td><td class="mut">${esc(fmtDate(sn.created || ''))}</td>
        <td>${esc(sn.included || '?')}</td><td>${esc(sn.sms || '')}</td><td>${esc(sn.calls || '')}</td><td>${esc(sn.wifi || '')}</td>
        <td class="actions">
          <button class="ghost btn-sm" onclick="specialSelect('${esc(sn.name)}')">select</button>
          <button class="ghost btn-sm" onclick="specialAction('restore','${esc(sn.name)}')">restore</button>
          <button class="ghost btn-sm" onclick="specialAction('verify','${esc(sn.name)}')">verify</button>
          <button class="danger btn-sm" onclick="specialAction('delete','${esc(sn.name)}')">delete</button>
        </td></tr>`).join('')
    }</tbody></table></div>`;
  } catch (e) {
    const box2 = $('#special-list'); if (box2) box2.innerHTML = `<p class="err-text">${esc(e.message)}</p>`;
  }
}
function specialSelect(name) {
  const el = $('#s-snap');
  if (el) { el.value = name; el.scrollIntoView({behavior: 'smooth', block: 'center'}); }
}
function specialBackup() {
  const what = [];
  if ($('#sb-sms').checked) what.push('sms');
  if ($('#sb-calls').checked) what.push('calllogs');
  if ($('#sb-wifi').checked) what.push('wifi');
  if (!what.length) return toast('select at least one source', 'bad');
  const enc = $('#sb-enc').checked;
  const pwd = enc ? $('#sb-pwd').value : '';
  const pwd2 = enc ? $('#sb-pwd2').value : '';
  if (enc && !pwd) return toast('password required for encrypted backup', 'bad');
  if (enc && pwd !== pwd2) return toast('passwords do not match', 'bad');
  const body = {
    what: what.join(','), snapshot_name: $('#sb-name').value.trim() || null,
    compression: $('#sb-comp').value, encrypt: enc ? 'password' : 'none',
    password: enc ? pwd : null, user: $('#sb-user').value || '0', force: $('#sb-force').checked,
  };
  post(`/api/device/${serialEnc()}/special/backup`, body)
    .then(d => followJob(d.job, 'special backup'))
    .catch(e => toast(e.message, 'bad'));
}
async function specialAction(action, snapOverride) {
  const snap = (snapOverride !== undefined ? snapOverride : $('#s-snap').value).trim();
  const keep = ($('#s-keep') || {}).value ? $('#s-keep').value.trim() : '';
  const all = !!($('#s-all') && $('#s-all').checked);
  const payload = {
    no_sms: $('#s-nosms').checked, no_calllogs: $('#s-nolog').checked, no_wifi: $('#s-nowifi').checked,
    user: $('#s-user').value || '0', password: $('#s-pwd').value || null, async: true,
  };
  if (action === 'delete') {
    if (all) payload.all = true;
    else if (keep) payload.keep = keep;
    else if (snap) payload.snapshot = snap;
    else return toast('enter a snapshot, keep N, or check delete all', 'bad');
    if (!confirm(`Delete special snapshots (${all ? 'ALL' : keep ? 'keep ' + keep : snap})?`)) return;
  } else {
    if (snap) payload.snapshot = snap;
    if (action === 'restore' && snap && !confirm(`Restore special snapshot ${snap}? This overwrites live databases/networks.`)) return;
  }
  try {
    const d = await post(`/api/device/${serialEnc()}/special/${action}`, payload);
    if (d.job) followJob(d.job, 'special ' + action);
    else toast(d.out || 'done');
  } catch (e) { toast(e.message, 'bad'); }
}

// ---------- tools ----------
function renderTools() {
  const v = $('#view');
  if (!SERIAL) { v.innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device first.</p></div>'; return; }
  v.innerHTML = `
  <div class="card"><h3>Diagnostics</h3>
    <div class="actions">
      <button class="ghost" onclick="toolRun(['doctor'])">doctor</button>
      <button class="ghost" onclick="toolRun(['selftest'])">selftest</button>
      <button class="ghost" onclick="toolRun(['stats'])">stats</button>
      <button class="ghost" onclick="toolRun(['manifest'])">manifest</button>
    </div>
    <div class="formgrid" style="margin-top:12px">
      <div class="frow"><label>outdated user</label><input id="t-user" type="number" min="0" value="0"></div>
      <div class="chk" style="align-items:center"><label><input type="checkbox" id="t-allinst"> include installed apps never backed up</label></div>
    </div>
    <div class="actions"><button class="ghost" onclick="runOutdated()">outdated</button></div>
    <div class="formgrid" style="margin-top:12px">
      <div class="frow"><label>housekeeping keep N (blank = inventory only)</label><input id="t-keep" type="number" min="0" placeholder="e.g. 5"></div>
      <div class="chk" style="align-items:center">
        <label><input type="checkbox" id="t-dry" checked> dry-run</label>
        <label><input type="checkbox" id="t-damaged"> clean damaged</label>
      </div>
    </div>
    <div class="actions"><button class="ghost" onclick="runHousekeeping()">housekeeping</button></div>
    <pre id="tout" class="mono out" hidden></pre>
  </div>
  <div class="card"><div class="card-head"><h3>Snapshots &amp; manifest</h3><span class="spacer"></span>
    <a class="btn ghost btn-sm" href="/api/device/${serialEnc()}/manifest.tsv">download manifest TSV</a></div>
    <p class="mut small">Manifest is the audit record of every snapshot on this device. The Snapshots page lets you browse, filter and open packages.</p>
    <div class="actions"><button class="ghost btn-sm" onclick="goto('snapshots')">open snapshots →</button></div>
  </div>
  <div class="card"><div class="card-head"><h3>Install zek on device</h3><span class="spacer"></span><span class="mut small" id="about-device-zek"></span></div>
    <p class="mut small" id="about-payload" style="margin-top:0">loading payload info…</p>
    <div class="actions"><button onclick="installZek()">install / update zek</button></div>
  </div>
  <div class="card"><h3>Run zek command</h3>
    <div class="formgrid">
      <div class="frow"><label>arguments (appended to zek)</label><input id="raw" class="mono" placeholder="snapshots com.example.app --long"></div>
      <div class="frow"><label>timeout seconds</label><input id="raw-timeout" type="number" min="5" max="600" value="300"></div>
    </div>
    <div class="chk"><label><input type="checkbox" id="raw-async"> run as background job</label></div>
    <div class="frow"><label>password (optional, passed via private temp file)</label><input id="raw-pwd" type="password" autocomplete="off"></div>
    <div class="actions"><button onclick="rawRun()">run</button></div>
    <pre id="rawout" class="mono out" hidden></pre>
  </div>
  <div class="card"><h3>About</h3><div id="about-box" class="mono small mut">loading…</div></div>`;
  api('/api/about').then(a => {
    const p = $('#about-payload');
    if (p) p.textContent = `bundled zek ${a.cli || '?'} · engine ${a.engine || '?'} · ${fmtBytes(a.payload_bytes)} · sha256 ${a.payload_sha256}`;
    const box = $('#about-box');
    if (box) box.innerHTML = [
      `WebUI ${esc(a.webui)} · Python ${esc(a.python)} · Flask ${esc(a.flask)}`,
      `adb: ${esc(a.adb)}`,
      `device backup root: ${esc(a.backup_root)}`,
      `PC cache: ${esc(a.cache)}`,
      `payload files: ${esc(a.files)}${a.missing && a.missing.length ? ' · missing: ' + esc(a.missing.join(', ')) : ''}`,
    ].join('<br>');
  }).catch(e => { const box = $('#about-box'); if (box) box.textContent = e.message; });
  api('/api/devices').then(d => {
    const el = $('#about-device-zek'); if (el) el.textContent = `device: ${d.zek || 'zek not installed'}`;
  }).catch(() => {});
}
async function toolRun(args) {
  const o = $('#tout'); if (!o) return;
  o.hidden = false; o.textContent = 'running…';
  try {
    const d = await post(`/api/device/${serialEnc()}/run`, {args, timeout: 240});
    o.textContent = 'exit ' + d.exit + '\n' + d.out;
  } catch (e) { o.textContent = 'ERROR ' + e.message; }
}
function runOutdated() {
  const args = ['outdated'];
  const user = $('#t-user').value.trim();
  if (user && user !== '0') args.push('--user', user);
  if ($('#t-allinst').checked) args.push('--all-installed');
  toolRun(args);
}
function runHousekeeping() {
  const args = ['housekeeping'];
  const keep = $('#t-keep').value.trim();
  if (keep) args.push('--keep', keep);
  if ($('#t-dry').checked) args.push('--dry-run');
  if ($('#t-damaged').checked) args.push('--clean-damaged');
  toolRun(args);
}
async function rawRun() {
  const r = $('#raw').value.trim();
  if (!r) return toast('command required', 'bad');
  const o = $('#rawout'); o.hidden = false; o.textContent = 'running…';
  const body = {
    args: r, async: $('#raw-async').checked,
    timeout: Number($('#raw-timeout').value) || 300,
    password: $('#raw-pwd').value || null,
  };
  try {
    const d = await post(`/api/device/${serialEnc()}/run`, body);
    if (d.job) followJob(d.job, 'raw: ' + r.slice(0, 36));
    else o.textContent = 'exit ' + d.exit + '\n' + d.out;
  } catch (e) { o.textContent = 'ERROR ' + e.message; }
}

// ---------- boot ----------
render();
loadDevices().then(() => render()).catch(e => { toast(e.message, 'bad'); render(); });
setInterval(refreshJobsBadge, 8000);
