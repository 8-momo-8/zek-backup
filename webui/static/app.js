const $ = s => document.querySelector(s), $$ = s => [...document.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
async function api(p, o={}) { const r = await fetch(p, o); if (!r.ok) throw new Error(await r.text()); return r.json(); }
const post = (p, b) => api(p, {method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(b||{})});

let SERIAL = '', VIEW = 'dashboard', PKGS = [], LABELS = {}, SEL = new Set(), FILTER = 'all',
    MODAL = null, JOB_ES = {};

function toast(msg, kind='', jobId=null) {
  const t = document.createElement('div');
  t.className = 'toast ' + kind;
  t.innerHTML = esc(msg);
  t.onclick = () => { if (jobId) openJob(jobId); t.remove(); };
  $('#toasts').appendChild(t);
  setTimeout(() => t.remove(), kind ? 9000 : 4000);
}

function watchJob(id, label) {
  if (JOB_ES[id]) return;
  const es = new EventSource(`/api/jobs/${id}/stream`);
  JOB_ES[id] = es;
  es.onmessage = e => {
    const d = JSON.parse(e.data);
    if (d.done) {
      es.close(); delete JOB_ES[id];
      toast(`${label||'job'} — ${d.exit===0?'succeeded':'failed (exit '+d.exit+')'}`, d.exit===0?'ok':'bad', id);
      refreshJobsBadge(); if (VIEW==='jobs') renderJobs();
      if (VIEW==='dashboard') renderDashboard();
    }
  };
  es.onerror = () => {};
}

async function refreshJobsBadge() {
  try { const d = await api('/api/jobs'); const run = d.jobs.filter(j=>j.status==='running'||j.status==='queued');
    $('#nav-job-count').textContent = run.length ? run.length : '';
    const el = $('#globaljob');
    el.innerHTML = run.length ? `<span class="spin"></span> ${esc(run[0].label)}` : '';
  } catch(e) {}
}

// ---------- device ----------
async function loadDevices() {
  const d = await api('/api/devices');
  const sel = $('#devsel');
  sel.innerHTML = d.devices.filter(x=>x.state==='device').map(x=>`<option value="${esc(x.serial)}">${esc(x.serial)}${x.model?' · '+esc(x.model):''}</option>`).join('')
    || '<option value="">no device</option>';
  if (!SERIAL && d.serial) { SERIAL = d.serial; sel.value = d.serial; }
  $('#zekpath').textContent = d.zek ? 'zek: '+d.zek : 'zek: NOT FOUND';
  $('#nav-pkg-count').textContent = '';
  refreshJobsBadge();
  return d;
}
$('#devsel').onchange = e => { SERIAL = e.target.value; SEL.clear(); LABELS={}; render(); };
$('#refresh').onclick = () => { PKGS=[]; render(); };
$('#q').addEventListener('input', () => { if (VIEW==='packages') renderPackages(true); });
document.addEventListener('keydown', e => { if (e.key==='/' && !/INPUT|TEXTAREA|SELECT/.test(document.activeElement.tagName)) { e.preventDefault(); $('#q').focus(); }});
$$('#nav a').forEach(a => a.onclick = () => { VIEW=a.dataset.v || a.dataset.p; $$('#nav a').forEach(x=>x.classList.toggle('on',x===a)); render(); });
function goto(v){ VIEW=v; $$('#nav a').forEach(x=>x.classList.toggle('on',x.dataset.v===v)); render(); }

function render() {
  ({dashboard:renderDashboard, packages:renderPackages, jobs:renderJobs, special:renderSpecial, tools:renderTools}[VIEW]||renderDashboard)();
}

// ---------- dashboard ----------
let dashboardController = null;
function renderDashboard() {
  const v = $('#view');
  // Paint the complete shell synchronously. Device data fills these placeholders
  // independently instead of holding the whole page behind one request.
  v.innerHTML = `
  <div class="stats">
    <div class="stat"><div class="n" id="dash-packages">—</div><div class="l">packages</div></div>
    <div class="stat"><div class="n" id="dash-snapshots">—</div><div class="l">snapshots</div></div>
    <div class="stat"><div class="n" id="dash-jobs">—</div><div class="l">jobs</div></div>
    <div class="stat"><div class="n" id="dash-zek">—</div><div class="l">zek version</div></div>
  </div>
  <div class="card"><h3>Quick actions</h3>
    <button onclick="quickRun(['doctor'])" class="ghost">doctor</button>
    <button onclick="quickRun(['outdated'])" class="ghost">outdated</button>
    <button onclick="quickRun(['housekeeping','--dry-run'])" class="ghost">housekeeping (dry-run)</button>
    <button onclick="goto('packages')" class="ghost">browse packages →</button>
    <pre id="qout" class="mono" style="white-space:pre-wrap;margin-top:12px"></pre>
  </div>
  <div class="card"><h3>Manifest</h3><pre id="dash-manifest" class="mono" style="white-space:pre-wrap;max-height:340px;overflow:auto">loading in background…</pre></div>
  <div class="card"><h3>Recent jobs</h3><div id="djobs" class="mono mut">loading in background…</div></div>`;
  if (!SERIAL) {
    v.innerHTML = '<div class="card"><h3>No device</h3><p class="mut">Connect a device with USB debugging, then Refresh.</p></div>';
    return;
  }
  if (dashboardController) dashboardController.abort();
  dashboardController = new AbortController();
  const opts = {signal: dashboardController.signal};
  const setText = (selector, value) => { const el = $(selector); if (el) el.textContent = value; };
  api(`/api/dashboard?serial=${SERIAL}`, opts).then(d => {
    setText('#dash-packages', d.packages || '—');
    setText('#dash-snapshots', d.snapshots || '—');
    setText('#dash-jobs', d.jobs || 0);
    setText('#dash-zek', d.zek || '—');
    const manifest = d.manifest_out || JSON.stringify(d.manifest || {}, null, 1).slice(0, 4000);
    const el = $('#dash-manifest'); if (el) el.textContent = manifest;
  }).catch(e => { if (e.name !== 'AbortError') setText('#dash-manifest', e.message); });
  api('/api/jobs').then(j => {
    const el = $('#djobs');
    if (el) el.innerHTML = j.jobs.slice(0, 8).map(x => `<div><a href="#" onclick="openJob('${x.id}');return false" style="color:var(--acc)">${x.id}</a> ${esc(x.label)} <span class="mut">${x.status}${x.exit != null ? ' · exit ' + x.exit : ''}</span></div>`).join('') || '<span class="mut">none yet</span>';
  }).catch(e => { const el = $('#djobs'); if (el) el.textContent = e.message; });
}

async function quickRun(args, outSel='#qout') {
  const o = $(outSel); if (o) o.textContent = 'running…';
  try { const d = await post(`/api/device/${SERIAL}/run`, {args});
    if (o) o.textContent = 'exit '+d.exit+'\n'+d.out;
  } catch(e) { if (o) o.textContent = 'ERROR '+e.message; }
}

// ---------- packages ----------
let packagesController = null, packagesLoading = false;
function renderPackages(keep) {
  if (PKGS.length) {
    drawPackages(keep);
    return;
  }
  // Render the package shell immediately; the request fills it in background.
  $('#view').innerHTML = '<div class="card"><h3>Packages</h3><p class="mut">Loading packages in background…</p><div class="grid"></div></div>';
  if (packagesLoading) return;
  packagesLoading = true;
  if (packagesController) packagesController.abort();
  packagesController = new AbortController();
  api(`/api/packages?serial=${SERIAL}`, {signal: packagesController.signal}).then(d => {
    PKGS = d.packages || [];
    $('#nav-pkg-count').textContent = PKGS.length;
    packagesLoading = false;
    if (VIEW === 'packages') {
      drawPackages();
      pollMeta();
    }
  }).catch(e => {
    packagesLoading = false;
    if (e.name !== 'AbortError' && VIEW === 'packages') {
      $('#view').innerHTML = `<div class="card err"><p>${esc(e.message)}</p></div>`;
    }
  });
}

let metaTimer = null, ICON_OBS = null, warmBatch = new Set(), warmDebounce = null;
function queueWarm(pkgs) {
  pkgs.forEach(p => warmBatch.add(p));
  clearTimeout(warmDebounce);
  warmDebounce = setTimeout(async () => {
    const list = [...warmBatch].filter(p => !LABELS[p]); warmBatch.clear();
    if (!list.length) return;
    try { await post('/api/warm', {serial: SERIAL, packages: list}); } catch(e) {}
    pollMeta();
  }, 250);
}
function observeIcons() {
  if (ICON_OBS) ICON_OBS.disconnect();
  ICON_OBS = new IntersectionObserver(entries => {
    const need = [];
    for (const en of entries) {
      if (!en.isIntersecting) continue;
      const card = en.target, img = card.querySelector('img.picon'), pkg = card.dataset.pkg;
      if (img && !img.dataset.loaded) { img.dataset.loaded = '1'; img.src = `/icon/${SERIAL}/${pkg}.png`; }
      if (!LABELS[pkg]) need.push(pkg);
    }
    if (need.length) queueWarm(need);
  }, {rootMargin: '240px'});
  $$('.pcard[data-pkg]').forEach(c => ICON_OBS.observe(c));
}
async function pollMeta() {
  clearInterval(metaTimer);
  metaTimer = setInterval(async () => {
    try {
      const d = await api(`/api/packages/meta?serial=${SERIAL}`);
      const fresh = Object.entries(d.labels).filter(([k,v]) => LABELS[k] !== v);
      Object.assign(LABELS, d.labels);
      // patch visible cards in place (no full re-render flicker)
      for (const [pkg, lbl] of fresh) {
        const card = document.querySelector(`.pcard[data-pkg="${CSS.escape(pkg)}"]`);
        if (card) {
          const nm = card.querySelector('.nm');
          if (nm) nm.childNodes[0].textContent = lbl;
          const img = card.querySelector('img.picon');
          if (img) img.src = `/icon/${SERIAL}/${pkg}.png?r=${Date.now()}`;
        }
      }
      if (!d.warming) clearInterval(metaTimer);
    } catch(e) {}
  }, 2000);
}

function filteredPkgs() {
  const q = ($('#q').value||'').toLowerCase();
  return PKGS.filter(p => {
    const lbl = (LABELS[p.package]||'').toLowerCase();
    if (q && !p.package.toLowerCase().includes(q) && !lbl.includes(q)) return false;
    if (FILTER==='user' && p.system) return false;
    if (FILTER==='system' && !p.system) return false;
    if (FILTER==='labeled' && !LABELS[p.package]) return false;
    return true;
  });
}

function drawPackages(keepScroll) {
  const rows = filteredPkgs();
  const y = window.scrollY;
  $('#view').innerHTML = `
  <div class="card">
    <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
      <h3 style="margin:0">Packages <span class="mut">(${rows.length})</span></h3><span class="spacer"></span>
      <button class="ghost" onclick="toggleAllSel()">select visible</button>
      <button class="ghost" onclick="clearSel()">clear</button>
      <button onclick="gotoBackupBulk()">backup selected (${SEL.size})</button>
    </div>
    <div class="chips">
      ${['all','user','system','labeled'].map(f=>`<button class="chip ${FILTER===f?'on':''}" onclick="FILTER='${f}';drawPackages()">${f}</button>`).join('')}
    </div>
    <div class="grid">
      ${rows.map(p=>`
      <div class="pcard" data-pkg="${esc(p.package)}" onclick="openPkg('${esc(p.package)}')">
        <input type="checkbox" ${SEL.has(p.package)?'checked':''} onclick="event.stopPropagation();toggleSel('${esc(p.package)}',this.checked)">
        <img class="picon" loading="lazy" alt="" onerror="this.style.visibility='hidden'">
        <div style="min-width:0">
          <div class="nm">${esc(LABELS[p.package]||p.package)}${p.system?'<span class="tag">system</span>':''}</div>
          <div class="pk">${esc(p.package)}</div>
          <div class="vr">${esc(p.apk.split('/').pop()||'')}</div>
        </div>
      </div>`).join('')}
    </div>
    ${rows.length? '' : '<p class="mut">no packages match</p>'}
  </div>
  <div class="bulkbar ${SEL.size?'show':''}" id="bulkbar">
    <b>${SEL.size} selected</b>
    <button onclick="gotoBackupBulk()">Backup</button>
    <button class="ghost" onclick="bulkRestore()">Restore latest</button>
    <button class="ghost" onclick="clearSel()">clear</button>
  </div>`;
  if (keepScroll) window.scrollTo(0, y);
  observeIcons();
}
function toggleSel(p, on) { on ? SEL.add(p) : SEL.delete(p); const b=$('#bulkbar'); if(b){b.classList.toggle('show',!!SEL.size); b.querySelector('b').textContent = SEL.size+' selected';} }
function clearSel(){ SEL.clear(); drawPackages(true); }
function toggleAllSel(){ filteredPkgs().forEach(p=>SEL.add(p.package)); drawPackages(true); }

// ---------- detail drawer ----------
function openPkg(pkg) {
  $('#drawer').classList.remove('hidden'); $('#scrim').classList.remove('hidden');
  $('#d-body').innerHTML = '<p class="mut">loading…</p>';
  $('#d-label').textContent = LABELS[pkg] || pkg; $('#d-pkg').textContent = pkg;
  $('#d-icon').src = `/icon/${SERIAL}/${pkg}.png?placeholder=1`;
  const snapRow = (name, src) => `<div class="snap"><span class="mono">${esc(name)} <span class="tag ${src==='pc'?'has':''}">${src}</span></span>
    <span>
      <button class="ghost" onclick="restorePkg('${esc(pkg)}','${esc(name)}','${src}')">restore</button>
      <button class="ghost" onclick="pullPkg('${esc(pkg)}','${esc(name)}')">pull→PC</button>
      ${src==='device'?`<button class="danger" onclick="deletePkg('${esc(pkg)}','${esc(name)}')">delete</button>`:''}
    </span></div>`;
  const renderDetails = d => {
    const i = d.info || {};
    $('#d-body').innerHTML = `
      <dl class="kv">
        <dt>label</dt><dd>${esc(i.label||'')}</dd>
        <dt>versionName</dt><dd>${esc(i.versionName||'—')}</dd>
        <dt>versionCode</dt><dd>${esc(i.versionCode||'—')}</dd>
        <dt>targetSdk</dt><dd>${esc(i.targetSdk||'—')}</dd>
        <dt>minSdk</dt><dd>${esc(i.minSdk||'—')}</dd>
        <dt>installer</dt><dd>${esc(i.installer||'—')}</dd>
        <dt>uid</dt><dd>${esc(i.uid||i.appId||'—')}</dd>
      </dl>
      <div style="display:flex;gap:8px;flex-wrap:wrap;margin:12px 0">
        <button onclick="backupPkg('${esc(pkg)}')">backup</button>
        <button class="ghost" onclick="backupPkg('${esc(pkg)}',true)">backup + mirror PC</button>
        <button class="ghost" onclick="verifyPkg('${esc(pkg)}')">verify</button>
      </div>
      <h4>Device snapshots</h4>
      ${(d.snapshots||[]).map(s=>snapRow(s,'device')).join('') || '<p class="mut">none</p>'}
      <h4>PC mirror</h4>
      ${(d.pc_snapshots||[]).map(s=>snapRow(s,'pc')).join('') || '<p class="mut">none — use “pull→PC”</p>'}
      <h4>Inspect</h4><pre class="mono" style="white-space:pre-wrap">${esc(d.inspect||'')}</pre>`;
  };
  // Paint a useful shell before either request finishes.
  renderDetails({info: {package: pkg, label: LABELS[pkg] || pkg}, snapshots: [],
    pc_snapshots: [], inspect: 'Loading PC mirror and device details in parallel…'});
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 12000);
  let fullRendered = false;
  api(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}?pc_only=1`).then(d => {
    if (!fullRendered) renderDetails(d);
  }).catch(e => {
    if (!fullRendered) $('#d-body').innerHTML = `<p class="err-text">${esc(e.message)}</p>`;
  });
  api(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}`, {signal: controller.signal}).then(d => {
    fullRendered = true;
    $('#d-icon').src = `/icon/${SERIAL}/${pkg}.png`;
    renderDetails(d);
  }).catch(e => {
    if (e.name !== 'AbortError' && !fullRendered) {
      $('#d-body').insertAdjacentHTML('beforeend', `<p class="err-text">${esc(e.message)}</p>`);
    }
  }).finally(() => clearTimeout(timer));
}
function closeDrawer(){ $('#drawer').classList.add('hidden'); $('#scrim').classList.add('hidden'); }

// ---------- actions ----------
function openModal(title, bodyHtml, onGo) {
  $('#m-title').textContent = title; $('#m-body').innerHTML = bodyHtml;
  $('#modal').classList.remove('hidden');
  MODAL = onGo;
}
function closeModal(){ $('#modal').classList.add('hidden'); MODAL=null; }
$('#m-go').onclick = () => { if (MODAL) MODAL(); closeModal(); };

const OPTS = (o={}) => `
  <div class="frow"><label>compression</label><select id="f-comp"><option value="gz" ${o.comp==='gz'?'selected':''}>gz</option><option value="zst">zst</option><option value="none">none</option></select></div>
  <div class="frow"><label>level (blank = codec default)</label><input id="f-level" type="number" min="1" max="22"></div>
  <div class="chk">
    <label><input type="checkbox" id="f-enc"> encrypt (password)</label>
    <label><input type="checkbox" id="f-key" checked> keystore</label>
    <label><input type="checkbox" id="f-apkonly"> apk-only</label>
    <label><input type="checkbox" id="f-cache"> exclude cache</label>
    <label><input type="checkbox" id="f-mirror" ${o.mirror?'checked':''}> mirror to PC</label>
  </div>
  <div class="frow" id="f-pwdrow" style="display:none"><label>password</label><input id="f-pwd" type="password"></div>
  <div class="frow"><label>snapshot name (optional)</label><input id="f-snap"></div>`;
function bindOpts(){
  const e = $('#f-enc'); if (e) e.onchange = () => $('#f-pwdrow').style.display = e.checked ? 'block' : 'none';
}
function readOpts(){
  return {compression: $('#f-comp').value, level: $('#f-level').value||null,
    encrypt: $('#f-enc').checked ? 'password' : 'none', password: $('#f-enc').checked ? $('#f-pwd').value : null,
    keystore: $('#f-key').checked, apk_only: $('#f-apkonly').checked, exclude_cache: $('#f-cache').checked,
    mirror: $('#f-mirror').checked, snapshot_name: $('#f-snap').value||null};
}

async function backupPkg(pkg, mirror=false) {
  openModal(`Backup ${pkg}`, OPTS({mirror}), async () => {
    const o = readOpts();
    const d = await post(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}/backup`, {...o, no_keystore: !o.keystore});
    watchJob(d.job, 'backup '+pkg); toast('backup started: '+pkg, '', d.job); goto('jobs');
  });
  bindOpts();
}
function gotoBackupBulk() {
  if (!SEL.size) return toast('nothing selected');
  const list = [...SEL];
  openModal(`Bulk backup (${list.length})`, OPTS({}) + `<p class="mut mono">${list.slice(0,8).map(esc).join('<br>')}${list.length>8?'<br>…':''}</p>`, async () => {
    const o = readOpts();
    const d = await post('/api/bulk/backup', {serial: SERIAL, packages: list, ...o, no_keystore: !o.keystore});
    watchJob(d.job, 'bulk backup'); toast('bulk backup started', '', d.job); goto('jobs');
  });
  bindOpts();
}
async function bulkRestore() {
  if (!SEL.size) return;
  if (!confirm(`Restore latest snapshot for ${SEL.size} packages?`)) return;
  const d = await post('/api/bulk/restore', {serial: SERIAL, packages: [...SEL]});
  watchJob(d.job, 'bulk restore'); toast('bulk restore started', '', d.job); goto('jobs');
}
async function restorePkg(pkg, snap, src) {
  if (!confirm(`Restore ${pkg} @ ${snap} (${src})?`)) return;
  const body = src==='pc' ? {snapshot: snap, from_pc: true, allow_downgrade: true, no_keystore: true} : {snapshot: snap};
  const d = await post(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}/restore`, body);
  watchJob(d.job, 'restore '+pkg); toast('restore started', '', d.job); goto('jobs');
}
async function deletePkg(pkg, snap) {
  if (!confirm(`Delete snapshot ${snap} of ${pkg}?`)) return;
  const d = await post(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}/delete`, {snapshot: snap});
  watchJob(d.job, 'delete'); toast('delete started', '', d.job);
  setTimeout(()=>openPkg(pkg), 1200);
}
async function pullPkg(pkg, snap) {
  const d = await post(`/api/device/${SERIAL}/package/${encodeURIComponent(pkg)}/pull`, {snapshot: snap});
  watchJob(d.job, 'pull '+pkg); toast('pull to PC started', '', d.job);
}
async function verifyPkg(pkg) {
  const o = $('#d-body'); if (o) o.insertAdjacentHTML('beforeend', '<p class="mut">verifying…</p>');
  const d = await post(`/api/device/${SERIAL}/run`, {args: ['verify', pkg]});
  alert(d.out.slice(0, 3000));
}

// ---------- jobs ----------
function renderJobs() {
  const v = $('#view');
  v.innerHTML = `<div class="card"><h3>Jobs</h3>
    <table><tr><th>id</th><th>label</th><th>status</th><th>exit</th><th>created</th><th></th></tr>
    <tbody id="jobs-body"><tr><td colspan="6" class="mut">Loading jobs in background…</td></tr></tbody></table></div>`;
  api('/api/jobs').then(d => {
    const body = $('#jobs-body');
    if (!body || VIEW !== 'jobs') return;
    body.innerHTML = d.jobs.map(j=>`<tr><td class="mono">${j.id}</td><td>${esc(j.label)}</td>
      <td>${j.status==='running'||j.status==='queued' ? '<span class="spin"></span> '+j.status : `<span class="${j.status==='succeeded'?'ok':'err'}">${j.status}</span>`}</td>
      <td>${j.exit??''}</td><td class="mut">${esc((j.created||'').slice(0,19).replace('T',' '))}</td>
      <td><button class="ghost" onclick="openJob('${j.id}')">log</button></td></tr>`).join('') || '<tr><td colspan="6" class="mut">no jobs yet</td></tr>';
  }).catch(e => {
    const body = $('#jobs-body'); if (body) body.innerHTML = `<tr><td colspan="6" class="err-text">${esc(e.message)}</td></tr>`;
  });
  refreshJobsBadge();
}
function openJob(id) {
  goto('jobs');
  const v = $('#view');
  v.innerHTML = `<div class="card"><h3>Job <span class="mono">${id}</span> <span id="jstat"></span></h3>
    <pre class="log mono" id="log">connecting…</pre>
    <div style="margin-top:10px"><button class="ghost" onclick="renderJobs()">← all jobs</button></div></div>`;
  const pre = $('#log'), st = $('#jstat');
  const es = new EventSource(`/api/jobs/${id}/stream`);
  JOB_ES[id] = es;
  es.onmessage = e => {
    const d = JSON.parse(e.data);
    if (d.line !== undefined) { pre.textContent += d.line + '\n'; pre.scrollTop = 1e9; }
    if (d.done) {
      es.close(); delete JOB_ES[id];
      st.innerHTML = d.exit===0 ? '<span class="ok">succeeded</span>' : `<span class="err">failed (exit ${d.exit})</span>`;
      refreshJobsBadge();
    }
  };
  es.onerror = () => { st.innerHTML = '<span class="mut">stream disconnected — reopen</span>'; };
}

// ---------- special ----------
async function renderSpecial() {
  const v = $('#view');
  v.innerHTML = `<div class="card"><h3>Special — device state (SMS / call log / wifi)</h3>
    <div style="display:flex;gap:8px;flex-wrap:wrap">
      <button onclick="specialBackup()">backup all</button>
      <button class="ghost" onclick="specialList()">list</button>
      <button class="ghost" onclick="specialRun('verify')">verify</button>
    </div>
    <div class="frow" style="margin-top:12px"><label>snapshot (restore / delete)</label><input id="s-snap"></div>
    <div class="chk">
      <label><input type="checkbox" id="s-nosms"> no-sms</label>
      <label><input type="checkbox" id="s-nolog"> no-calllogs</label>
      <label><input type="checkbox" id="s-nowifi"> no-wifi</label>
    </div>
    <button onclick="specialRun('restore')">restore</button>
    <button class="danger" onclick="specialRun('delete')">delete</button>
    <pre id="sout" class="mono" style="white-space:pre-wrap;margin-top:12px"></pre></div>`;
}
async function specialList(){ const o=$('#sout'); o.textContent='…'; const d=await api(`/api/device/${SERIAL}/special`); o.textContent=d.out; }
async function specialBackup(){
  const d = await post(`/api/device/${SERIAL}/special/backup`, {what:'all'});
  watchJob(d.job,'special backup'); toast('special backup started','',d.job); goto('jobs');
}
async function specialRun(act){
  const snap = $('#s-snap').value.trim();
  if (act==='delete' && !confirm('Delete special snapshot '+snap+'?')) return;
  const d = await post(`/api/device/${SERIAL}/special/${act}`, {snapshot: snap||undefined,
    no_sms: $('#s-nosms').checked, no_calllogs: $('#s-nolog').checked, no_wifi: $('#s-nowifi').checked});
  if (d.job) { watchJob(d.job,'special '+act); toast('special '+act+' started','',d.job); goto('jobs'); }
  else { const o=$('#sout'); if(o) o.textContent = d.out||''; }
}

// ---------- tools ----------
async function renderTools() {
  const v = $('#view');
  v.innerHTML = `
  <div class="card"><h3>Tools</h3>
    <button class="ghost" onclick="toolRun(['doctor'])">doctor</button>
    <button class="ghost" onclick="toolRun(['manifest'])">manifest</button>
    <button class="ghost" onclick="toolRun(['outdated'])">outdated</button>
    <button class="ghost" onclick="toolRun(['housekeeping','--dry-run'])">housekeeping (dry-run)</button>
    <pre id="tout" class="mono" style="white-space:pre-wrap;margin-top:10px"></pre></div>
  <div class="card"><h3>Run zek command</h3>
    <div style="display:flex;gap:8px"><input id="raw" class="mono" style="flex:1" placeholder="list --system">
    <button onclick="rawRun()">run</button></div>
    <pre id="rawout" class="mono" style="white-space:pre-wrap;margin-top:10px"></pre></div>`;
  const j = await api('/api/jobs');
  v.insertAdjacentHTML('beforeend', `<div class="card"><h3>Recent jobs</h3><div class="mono" style="font-size:12px">${
    j.jobs.slice(0,10).map(x=>`<div><a href="#" onclick="openJob('${x.id}');return false" style="color:var(--acc)">${x.id}</a> ${esc(x.label)} <span class="mut">${x.status}</span></div>`).join('')||'<span class="mut">none</span>'}</div></div>`);
}
async function toolRun(args){ const o=$('#tout'); o.textContent='…'; const d=await post(`/api/device/${SERIAL}/run`,{args}); o.textContent='exit '+d.exit+'\n'+d.out; }
async function rawRun(){ const r=$('#raw').value.trim(); if(!r)return; const o=$('#rawout'); o.textContent='…';
  const d=await post(`/api/device/${SERIAL}/run`,{args:r.split(/\s+/)}); o.textContent='exit '+d.exit+'\n'+d.out; }

// ---------- boot ----------
render();
loadDevices().then(() => render()).catch(e => toast(e.message, 'bad'));
setInterval(refreshJobsBadge, 8000);
