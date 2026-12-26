#!/usr/bin/env python3
"""zek WebUI v2 — modern, fast browser frontend for the on-device zek CLI.

Stack: Flask (threaded) + vanilla SPA. Icons/labels parsed from pulled APKs
(apkmeta.py, pure python) and cached on disk by fingerprint — no apktool.
Jobs stream over SSE and persist to cache/jobs/ so history survives restarts.

  ./webui.sh            # http://127.0.0.1:8765
"""
from __future__ import annotations
import glob, json, os, re, shlex, shutil, subprocess, threading, time, uuid
from concurrent.futures import ThreadPoolExecutor, wait
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from flask import Flask, Response, abort, jsonify, request, send_file, url_for
from PIL import Image, ImageDraw, ImageFont

import apkmeta

HERE = Path(__file__).resolve().parent
BASE_DIR = HERE.parent
CACHE = Path(os.environ.get('ZEKWEB_CACHE', HERE / 'cache'))
for d in (CACHE, CACHE/'apks', CACHE/'icons', CACHE/'packages', CACHE/'labels', CACHE/'jobs', CACHE/'pc_backups'):
    d.mkdir(parents=True, exist_ok=True)

PORT = int(os.environ.get('ZEKWEB_PORT', '8765'))
ZEK_REMOTE_CANDIDATES = ['/data/adb/zek/bin/zek', '/data/local/tmp/zek/bin/zek', '/data/local/tmp/zek']
ZEK_BACKUP_ROOT = os.environ.get('ZEK_BACKUP_ROOT', '/sdcard/zek')
ANDROID_USER = os.environ.get('ANDROID_USER', '0')

app = Flask(__name__, template_folder='templates', static_folder='static')
app.config.update(JSON_SORT_KEYS=False, SEND_FILE_MAX_AGE_DEFAULT=0)

# ---------------------------------------------------------------- adb / zek
def resolve_adb() -> str:
    for c in (os.environ.get('ADB', ''), shutil.which('adb') or '',
              str(Path.home() / 'Library/Android/sdk/platform-tools/adb'),
              '/usr/local/bin/adb', '/opt/homebrew/bin/adb'):
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            return c
    return 'adb'

ADB = resolve_adb()
_zek_bin: str | None = None
_zek_lock = threading.Lock()

def adb(*args, timeout=60, serial=None, check=False):
    cmd = [ADB]
    if serial: cmd += ['-s', serial]
    cmd += [str(a) for a in args]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError(f"adb {' '.join(cmd[1:])} failed: {r.stderr.strip()}")
    return r

def first_serial():
    r = adb('devices', timeout=3)
    for line in r.stdout.splitlines()[1:]:
        p = line.split()
        if len(p) >= 2 and p[1] == 'device':
            return p[0]
    return ''

def resolve_zek(serial):
    global _zek_bin
    with _zek_lock:
        if _zek_bin:
            return _zek_bin
        for cand in ZEK_REMOTE_CANDIDATES:
            r = adb('shell', 'su 0', f'test -x {cand} && echo yes', timeout=20, serial=serial)
            if 'yes' in r.stdout:
                _zek_bin = cand
                return cand
    return None

def sh_q(s):
    return shlex.quote(str(s))

def zek_sync(serial, args, timeout=300):
    b = resolve_zek(serial)
    if not b:
        return -1, 'zek not found on device — run zek.sh install first'
    cmd_str = 'su 0 ' + b + ' ' + ' '.join(sh_q(a) for a in args)
    r = adb('shell', cmd_str, timeout=timeout, serial=serial)
    return r.returncode, (r.stdout or '') + (r.stderr or '')

def zek_cmd(serial, args, password=None):
    """Return shell command string for a job (with optional password env)."""
    b = resolve_zek(serial) or ZEK_REMOTE_CANDIDATES[0]
    prefix = f'ZEK_UI_PASSWORD={sh_q(password)} ' if password else ''
    return prefix + 'su 0 ' + b + ' ' + ' '.join(sh_q(a) for a in args)

# ---------------------------------------------------------------- cache helpers
def sanitize(s):
    return re.sub(r'[^A-Za-z0-9._-]', '_', str(s))

def list_key(serial, user, system):
    return CACHE / 'packages' / f"{sanitize(serial)}_{sanitize(user)}_{'sys' if system else 'user'}.json"

def list_packages(serial, user='0', system=False, refresh=False, timeout=120):
    p = list_key(serial, user, system)
    if not refresh and p.exists() and time.time() - p.stat().st_mtime < 900:
        try: return json.loads(p.read_text())
        except Exception: pass
    args = ['list']
    if user != '0': args += ['--user', user]
    if system: args.append('--system')
    rc, out = zek_sync(serial, args, timeout=timeout)
    pkgs = []
    for line in out.splitlines():
        line = line.strip()
        if not line: continue
        parts = line.split('\t')
        if len(parts) >= 3:
            pkgs.append({'package': parts[0], 'apk': parts[1], 'system': parts[2] in ('1', 'true')})
        else:
            tok = line.split()
            pkgs.append({'package': tok[0], 'apk': '', 'system': tok[-1] == '[system]'})
    # a truncated `zek list` (device busy) must not poison the cache: keep the old list
    if len(pkgs) < 20 and p.exists():
        try:
            old = json.loads(p.read_text())
            if len(old) > len(pkgs):
                return old
        except Exception:
            pass
    p.write_text(json.dumps(pkgs))
    return pkgs

def base_apk(serial, pkg, user='0'):
    cached = CACHE / 'packages' / f"{sanitize(serial)}_{sanitize(pkg)}@{sanitize(user)}.txt"
    if cached.exists():
        t = cached.read_text().strip()
        if t: return t
    r = adb('shell', f"pm path --user {user} {sh_q(pkg)}", timeout=30, serial=serial)
    for line in r.stdout.splitlines():
        line = line.strip().replace('package:', '')
        if line.endswith('base.apk'):
            cached.write_text(line)
            return line
    return ''

def fingerprint(serial, remote):
    r = adb('shell', f"stat -c '%s:%Y' {sh_q(remote)}", timeout=20, serial=serial)
    return r.stdout.strip() or remote

def all_apk_paths(serial, pkg, user='0'):
    r = adb('shell', f"pm path --user {user} {sh_q(pkg)}", timeout=30, serial=serial)
    out = []
    for line in r.stdout.splitlines():
        line = line.strip().replace('package:', '')
        if line.endswith('.apk'):
            out.append(line)
    return out

def pull_cached_file(serial, remote):
    fp = fingerprint(serial, remote)
    dest = CACHE / 'apks' / sanitize(serial) / sanitize(remote.split('/')[-2] + '/' + remote.split('/')[-1]) / sanitize(fp) / 'base.apk'
    # simpler flat key: by directory hash name
    import hashlib
    key = hashlib.md5(remote.encode()).hexdigest()[:12] + '_' + sanitize(remote.split('/')[-1])
    dest = CACHE / 'apks' / sanitize(serial) / key / sanitize(fp) / 'base.apk'
    if not dest.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        r = adb('pull', remote, str(dest), timeout=600, serial=serial)
        if r.returncode != 0:
            raise RuntimeError(f'pull failed: {r.stderr.strip()[:200]}')
    return dest

def pull_cached_apk(serial, pkg, remote):
    fp = fingerprint(serial, remote)
    dest = CACHE / 'apks' / sanitize(serial) / sanitize(pkg) / sanitize(fp) / 'base.apk'
    if not dest.exists():
        dest.parent.mkdir(parents=True, exist_ok=True)
        r = adb('pull', remote, str(dest), timeout=600, serial=serial)
        if r.returncode != 0:
            raise RuntimeError(f'pull failed: {r.stderr.strip()[:200]}')
    return dest, fp

def icon_cache_path(serial, pkg, fp):
    return CACHE / 'icons' / f"{sanitize(serial)}__{sanitize(pkg)}__{sanitize(fp)}.png"

def placeholder_icon(pkg, label):
    import hashlib
    h = int(hashlib.md5(pkg.encode()).hexdigest()[:6], 16)
    rgb = (60 + h % 140, 80 + (h >> 8) % 140, 120 + (h >> 16) % 120)
    img = Image.new('RGB', (96, 96), rgb)
    d = ImageDraw.Draw(img)
    text = (label or pkg).strip()[:1].upper() or '?'
    try:
        font = ImageFont.load_default(size=52)
    except Exception:
        font = ImageFont.load_default()
    d.text((34, 20), text, fill='white', font=font)
    return img

def ensure_icon_label(serial, pkg, user='0'):
    """Return (icon_path, label). Cached by apk fingerprint."""
    remote = base_apk(serial, pkg, user)
    if not remote:
        return None, pkg
    fp_path = CACHE / 'labels' / f"{sanitize(serial)}__{sanitize(pkg)}.json"
    try:
        meta = json.loads(fp_path.read_text()) if fp_path.exists() else {}
    except Exception:
        meta = {}
    ln = CACHE / 'labels' / f"{sanitize(serial)}__{sanitize(pkg)}@{sanitize(user)}.json"
    try:
        cached = json.loads(ln.read_text()) if ln.exists() else {}
    except Exception:
        cached = {}
    fp = fingerprint(serial, remote)
    if cached.get('fp') == fp and cached.get('label') and cached.get('v', 0) >= 2:
        ic = icon_cache_path(serial, pkg, fp)
        if ic.exists():
            return str(ic), cached['label']
    try:
        local_apk, fp = pull_cached_apk(serial, pkg, remote)
        m = apkmeta.read_apk_meta(local_apk)
        label = m.get('label') or pkg
        ip = icon_cache_path(serial, pkg, fp)
        done = False
        if m.get('icon_path'):
            import zipfile
            try:
                with zipfile.ZipFile(local_apk) as zf:
                    data = zf.read(m['icon_path'])
                # normalize to PNG via PIL if needed
                from io import BytesIO
                im = Image.open(BytesIO(data)).convert('RGBA')
                im.thumbnail((144, 144))
                im.save(ip, 'PNG')
                done = True
            except Exception:
                done = False
        if not done:
            # icon may live in a split APK (Chrome etc.) or behind adaptive-icon refs — hunt all apks
            cands = []
            if m.get('icon_file_candidates'): cands += m['icon_file_candidates']
            if m.get('icon_candidate'): cands.append(m['icon_candidate'])
            if cands:
                import zipfile as _zf
                apks_to_try = [(local_apk, True)]
                others = [p for p in all_apk_paths(serial, pkg, user) if p != remote]
                def _sz(p):
                    try: return int(fingerprint(serial, p).split(':')[0])
                    except Exception: return 1 << 30
                for sp in sorted(others, key=_sz)[:4]:
                    try: apks_to_try.append((pull_cached_file(serial, sp), True))
                    except Exception: continue
                stems = {c.rsplit('.', 1)[0].split('/')[-1] for c in cands}
                for apk_local, _ in apks_to_try:
                    if done: break
                    try:
                        with _zf.ZipFile(apk_local) as z:
                            names = z.namelist()
                            hits = [c for c in cands if c in names and not c.lower().endswith('.xml')]
                            if not hits:
                                hits = [n for n in names if n.lower().endswith(('.png', '.webp'))
                                        and n.rsplit('.', 1)[0].split('/')[-1] in stems]
                            if hits:
                                from io import BytesIO
                                im = Image.open(BytesIO(z.read(sorted(hits)[0]))).convert('RGBA')
                                im.thumbnail((144, 144)); im.save(ip, 'PNG')
                                done = True
                    except Exception:
                        continue
        if not done:
            placeholder_icon(pkg, label).save(ip, 'PNG')
        ln.write_text(json.dumps({'fp': fp, 'label': label, 'v': 2}))
        return str(ip), label
    except Exception:
        return None, cached.get('label') or pkg

def placeholder_path(serial, pkg, label):
    p = CACHE / 'icons' / f"{sanitize(serial)}__{sanitize(pkg)}__placeholder.png"
    if not p.exists():
        p.parent.mkdir(parents=True, exist_ok=True)
        placeholder_icon(pkg, label).save(p, 'PNG')
    return str(p)

def cached_icon_label(serial, pkg, user='0'):
    """Filesystem-only lookup — never touches the device. Returns (icon|None, label|None)."""
    ln = CACHE / 'labels' / f"{sanitize(serial)}__{sanitize(pkg)}@{sanitize(user)}.json"
    label = None
    try:
        if ln.exists():
            cached = json.loads(ln.read_text())
            label = cached.get('label')
            fp = cached.get('fp')
            if fp:
                ic = icon_cache_path(serial, pkg, fp)
                if ic.exists():
                    return str(ic), label
    except Exception:
        pass
    return None, label

# Independent device reads use their own bounded pool so icon warm-up cannot
# starve package details. The UI never waits for these workers to finish.
_detail_pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix='detail')

# warm-up pool — parallel metadata work, bounded to avoid unbounded threads
_warm_pool = ThreadPoolExecutor(max_workers=8, thread_name_prefix='warm')
_warm_lock = threading.Lock()
_warming: set[str] = set()

def schedule_warm(serial, pkgs, user='0'):
    for p in pkgs:
        key = f'{serial}|{p}'
        with _warm_lock:
            if key in _warming: continue
            _warming.add(key)
        def job(pkg=p, key=key):
            try: ensure_icon_label(serial, pkg, user)
            finally:
                with _warm_lock: _warming.discard(key)
        _warm_pool.submit(job)

# ---------------------------------------------------------------- packages detail
def package_info(serial, pkg, user='0', timeout=30):
    info = {'package': pkg, 'label': pkg}
    r = adb('shell', f"dumpsys package --user {user} {sh_q(pkg)}", timeout=timeout, serial=serial)
    text = r.stdout
    def grab(pat):
        m = re.search(pat, text)
        return m.group(1).strip() if m else ''
    info['versionName'] = grab(r'versionName=(\S+)')
    info['versionCode'] = grab(r'\bversionCode=(\d+)')
    info['targetSdk'] = grab(r'targetSdk=(\d+)')
    info['minSdk'] = grab(r'minSdk=(\d+)')
    info['installer'] = grab(r'installerPackageName=(\S+)')
    info['uid'] = grab(r'\n\s*userId=(\d+)') or grab(r'uid=(\d+)')
    m = re.search(r'appId=(\d+)', text)
    if m: info['appId'] = m.group(1)
    paths = [l.strip().replace('package:', '') for l in r.stdout.splitlines() if 'base.apk' in l]
    return info

def list_snapshots(serial, pkg, timeout=60):
    rc, out = zek_sync(serial, ['snapshots', pkg], timeout=timeout)
    names = [l.strip() for l in out.splitlines() if l.strip() and ' ' not in l.strip()[:1]]
    # snapshots output: one name per line (verified) — filter junk lines containing spaces at start tokens
    cleaned = []
    for l in out.splitlines():
        t = l.strip()
        if t and not t.startswith(('snapshots', 'usage', 'error')) and '/' not in t:
            cleaned.append(t)
    return sorted(cleaned)

def pc_snapshots(serial, pkg):
    root = CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg)
    if not root.exists(): return []
    return sorted(p.name for p in root.iterdir() if p.is_dir() and not p.name.startswith('.'))

def pc_path(serial, pkg, snap):
    return CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg) / sanitize(snap)

# ---------------------------------------------------------------- jobs
class Job:
    def __init__(self, label, steps):
        self.id = uuid.uuid4().hex[:12]
        self.label = label
        self.steps = steps  # list of (shell_cmd_str, serial) or ('mirror', serial, pkg, snap)
        self.status = 'queued'
        self.returncode = None
        self.started_at = None
        self.finished_at = None
        self.created_at = datetime.now(timezone.utc).isoformat()
        self.lines: list[str] = []
        self.cond = threading.Condition()
        self.log_path = CACHE / 'jobs' / f'{self.id}.log'
        self.meta_path = CACHE / 'jobs' / f'{self.id}.json'

    def append(self, line):
        with self.cond:
            self.lines.append(line)
            with open(self.log_path, 'a') as f:
                f.write(line + '\n')
            self.cond.notify_all()

    def to_dict(self, with_lines=False):
        d = {'id': self.id, 'label': self.label, 'status': self.status,
             'exit': self.returncode, 'created': self.created_at,
             'started': self.started_at, 'finished': self.finished_at}
        if with_lines: d['lines'] = self.lines
        return d

    def save_meta(self):
        self.meta_path.write_text(json.dumps(self.to_dict()))

    def run(self):
        self.status = 'running'
        self.started_at = datetime.now(timezone.utc).isoformat()
        self.save_meta()
        overall = 0
        try:
            for step in self.steps:
                if overall != 0:
                    break
                if step[0] == 'push':
                    _, serial, pkg, snap = step
                    local = pc_path(serial, pkg, snap)
                    remote_root = f"{ZEK_BACKUP_ROOT.rstrip('/')}/{pkg}"
                    self.append(f'[push] {local} → {serial}:{remote_root}')
                    r = adb('push', str(local), remote_root, timeout=600, serial=serial)
                    self.append((r.stdout or r.stderr or '').strip()[:300])
                    if r.returncode != 0:
                        overall = r.returncode
                    continue
                if step[0] == 'mirror':
                    _, serial, pkg, snap = step
                    self.append(f'[mirror] pulling {pkg}@{snap} to PC …')
                    try:
                        pull_snapshot_to_pc(serial, pkg, snap, log=self.append)
                        self.append('[mirror] done')
                    except Exception as e:
                        self.append(f'[mirror] FAILED: {e}')
                        overall = 1
                    continue
                shell, serial = step
                self.append('$ ' + shell)
                cmd = [ADB] + (['-s', serial] if serial else []) + ['shell', shell]
                p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
                for line in p.stdout:
                    self.append(line.rstrip('\n'))
                p.wait()
                if p.returncode != 0:
                    overall = p.returncode
        except Exception as exc:
            # Always finish the job record; otherwise stale running jobs block
            # the UI forever after a timeout or adb failure.
            self.append(f'EXCEPTION: {exc}')
            overall = -2
        finally:
            self.returncode = overall
            self.status = 'succeeded' if overall == 0 else 'failed'
            self.finished_at = datetime.now(timezone.utc).isoformat()
            self.save_meta()

_jobs: dict[str, Job] = {}
_jobs_lock = threading.Lock()
_executor = ThreadPoolExecutor(max_workers=4, thread_name_prefix='job')

def load_jobs_from_disk(limit=100):
    interrupted_at = datetime.now(timezone.utc).isoformat()
    for mp in sorted(CACHE.glob('jobs/*.json'), key=lambda p: p.stat().st_mtime, reverse=True)[:limit]:
        try:
            d = json.loads(mp.read_text())
        except Exception:
            continue
        j = Job(d.get('label', ''), [])
        j.id = d['id']
        j.log_path = CACHE / 'jobs' / f"{j.id}.log"
        j.meta_path = CACHE / 'jobs' / f"{j.id}.json"
        j.status = d.get('status', 'failed'); j.returncode = d.get('exit')
        j.created_at = d.get('created', ''); j.started_at = d.get('started'); j.finished_at = d.get('finished')
        interrupted = j.status in ('running', 'queued')
        if interrupted:
            # A previous Python process cannot resume these worker threads.
            # Never leave the UI with a permanent spinner for an interrupted job.
            j.status = 'failed'
            j.returncode = -1
            j.finished_at = interrupted_at
        lp = CACHE / 'jobs' / f"{j.id}.log"
        if lp.exists():
            j.lines = lp.read_text().splitlines()[-2000:]
            if interrupted:
                j.lines.append('[webui] job interrupted by server restart')
        with _jobs_lock:
            _jobs[j.id] = j

def start_job(label, steps):
    j = Job(label, steps)
    with _jobs_lock:
        _jobs[j.id] = j
    j.save_meta()
    _executor.submit(j.run)
    return j

def pull_snapshot_to_pc(serial, pkg, snap='', log=None):
    remote_root = f"{ZEK_BACKUP_ROOT.rstrip('/')}/{pkg}"
    local_root = CACHE / 'pc_backups' / sanitize(serial)
    local_root.mkdir(parents=True, exist_ok=True)
    if snap:
        remote_snap_name = str(snap)
        snap_name = sanitize(remote_snap_name)
        remote = f"{remote_root}/{remote_snap_name}"
    else:
        snaps = list_snapshots(serial, pkg)
        if not snaps:
            raise RuntimeError('no snapshots on device')
        remote_snap_name = snaps[-1]
        snap_name = sanitize(remote_snap_name)
        remote = f"{remote_root}/{remote_snap_name}"
    package_dir = local_root / sanitize(pkg)
    snapshot_dir = package_dir / snap_name
    snapshot_dir.mkdir(parents=True, exist_ok=True)
    props_remote = f"{remote_root}/{remote_snap_name}.properties"
    if log:
        log(f'[pull] pulling snapshot and metadata in parallel → {snapshot_dir}')
    # The data directory and sibling properties are independent transfers.
    # Run them concurrently inside the background job, never in the UI thread.
    with ThreadPoolExecutor(max_workers=2, thread_name_prefix='pc-pull') as pool:
        data_future = pool.submit(adb, 'pull', remote, str(package_dir), timeout=600, serial=serial)
        props_future = pool.submit(adb, 'pull', props_remote, str(snapshot_dir / 'backup.properties'), timeout=60, serial=serial)
        r = data_future.result()
        pr = props_future.result()
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or f'adb pull exited {r.returncode}').strip()[:300])
    if not snapshot_dir.is_dir():
        snapshot_dir.mkdir(parents=True, exist_ok=True)
        for item in package_dir.iterdir():
            if item.is_file():
                shutil.move(str(item), str(snapshot_dir / item.name))
    if not snapshot_dir.is_dir():
        raise RuntimeError(f'pulled snapshot directory is missing: {snapshot_dir}')
    if pr.returncode != 0 and log:
        log('[pull] no sibling properties file (old-layout snapshot?)')

# ---------------------------------------------------------------- routes: shell
@app.get('/')
def index():
    return send_file(HERE / 'templates' / 'index.html')

@app.get('/api/devices')
def api_devices():
    devs = []
    for line in adb('devices', timeout=15).stdout.splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 2:
            d = {'serial': parts[0], 'state': parts[1]}
            m = re.search(r'model:(\S+)', line)
            if m: d['model'] = m.group(1)
            devs.append(d)
    serial = devs[0]['serial'] if devs else ''
    return jsonify({'devices': devs, 'serial': serial, 'zek': resolve_zek(serial) or ''})

@app.get('/api/dashboard')
def api_dashboard():
    serial = request.args.get('serial') or first_serial()
    out = {'serial': serial, 'zek': '', 'packages': 0, 'snapshots': 0, 'jobs': 0}
    if serial:
        futures = {
            'zek': _detail_pool.submit(zek_sync, serial, ['version'], 5),
            'packages': _detail_pool.submit(list_packages, serial, '0', False, False, 5),
            'manifest': _detail_pool.submit(zek_sync, serial, ['manifest'], 5),
        }
        done, pending = wait(futures.values(), timeout=6)
        for key, future in futures.items():
            if future not in done:
                future.cancel()
                continue
            try:
                value = future.result()
                if key == 'zek':
                    rc, txt = value
                    out['zek'] = txt.strip()
                elif key == 'packages':
                    out['packages'] = len(value)
                else:
                    rc, man = value
                    try:
                        m = json.loads(man)
                        out['snapshots'] = len(m) if isinstance(m, list) else len(m.get('snapshots', []))
                        out['manifest'] = m
                    except Exception:
                        out['manifest_out'] = man[:2000]
            except Exception:
                continue
        for future in pending:
            future.cancel()
    with _jobs_lock:
        out['jobs'] = len(_jobs)
    return jsonify(out)

@app.get('/api/packages')
def api_packages():
    serial = request.args.get('serial') or first_serial()
    user = request.args.get('user', '0')
    system = request.args.get('system') == '1'
    refresh = request.args.get('refresh') == '1'
    pkgs = list_packages(serial, user, system, refresh)
    names = [p['package'] for p in pkgs]
    # NOTE: do NOT warm all packages — icons/labels resolve lazily for visible rows only (POST /api/warm)
    # attach cached labels if present (fast path)
    for p in pkgs:
        ln = CACHE / 'labels' / f"{sanitize(serial)}__{sanitize(p['package'])}@{sanitize(user)}.json"
        if ln.exists():
            try: p['label'] = json.loads(ln.read_text()).get('label')
            except Exception: pass
        p.setdefault('label', None)
    return jsonify({'packages': pkgs, 'count': len(pkgs), 'warm': len(_warming)})

@app.get('/api/packages/meta')
def api_meta():
    serial = request.args.get('serial') or first_serial()
    user = request.args.get('user', '0')
    out = {}
    for lp in glob.glob(str(CACHE / 'labels' / f"{sanitize(serial)}__*@{sanitize(user)}.json")):
        try:
            name = Path(lp).stem.split('__')[1].split('@')[0]
            d = json.loads(Path(lp).read_text())
            if d.get('label'): out[name] = d['label']
        except Exception: pass
    return jsonify({'labels': out, 'warming': len(_warming)})

@app.post('/api/warm')
def api_warm():
    f = request.get_json(force=True) or {}
    serial = f.get('serial') or first_serial()
    pkgs = [p for p in f.get('packages', []) if p]
    schedule_warm(serial, pkgs[:60], f.get('user', '0'))
    return jsonify({'queued': len(pkgs), 'warming': len(_warming)})

@app.get('/icon/<serial>/<pkg>.png')
def api_icon(serial, pkg):
    user = request.args.get('user', '0')
    if request.args.get('placeholder') == '1':
        # Fast drawer rendering must not trigger an APK pull on the device.
        resp = send_file(placeholder_path(serial, pkg, pkg), mimetype='image/png')
        resp.headers['Cache-Control'] = 'no-store'
        return resp
    ic, label = cached_icon_label(serial, pkg, user)
    if ic:
        resp = send_file(ic, mimetype='image/png')
        resp.headers['Cache-Control'] = 'public, max-age=86400'
        return resp
    # not resolved yet: queue background resolve, serve placeholder IMMEDIATELY (no device pull in-request)
    schedule_warm(serial, [pkg], user)
    resp = send_file(placeholder_path(serial, pkg, label or pkg), mimetype='image/png')
    resp.headers['Cache-Control'] = 'no-store'
    return resp

@app.get('/api/device/<serial>/package/<pkg>')
def api_package(serial, pkg):
    if request.args.get('pc_only') == '1':
        # PC mirrors are filesystem data. Do not block the drawer on dumpsys,
        # snapshot enumeration, or the potentially large inspect operation.
        return jsonify({'info': {'package': pkg, 'label': pkg}, 'snapshots': [],
                        'pc_snapshots': pc_snapshots(serial, pkg), 'inspect': ''})
    user = request.args.get('user', '0')
    result = {'info': {'package': pkg, 'label': pkg}, 'snapshots': [],
              'pc_snapshots': pc_snapshots(serial, pkg), 'inspect': ''}
    # These calls are independent. Run them concurrently and return partial
    # details instead of serializing three slow device operations.
    futures = {
        'info': _detail_pool.submit(package_info, serial, pkg, user, 5),
        'snapshots': _detail_pool.submit(list_snapshots, serial, pkg, 5),
        'inspect': _detail_pool.submit(zek_sync, serial, ['inspect', pkg], 5),
    }
    done, pending = wait(futures.values(), timeout=6)
    for key, future in futures.items():
        if future not in done:
            future.cancel()
            continue
        try:
            value = future.result()
            if key == 'info':
                result['info'].update(value)
            elif key == 'snapshots':
                result['snapshots'] = value
            else:
                rc, out = value
                result['inspect'] = out if rc == 0 else out[:1000]
        except Exception as exc:
            if key == 'inspect':
                result['inspect'] = str(exc)[:1000]
    ic, label = cached_icon_label(serial, pkg, user)
    if label:
        result['info']['label'] = label
    return jsonify(result)

@app.post('/api/device/<serial>/package/<pkg>/backup')
def api_backup(serial, pkg):
    f = request.get_json(force=True) or {}
    args = ['backup', pkg]
    if f.get('compression'): args += ['--compression', f['compression']]
    if f.get('level'): args += ['--level', str(f['level'])]
    if f.get('encrypt') == 'password': args += ['--encrypt', 'password']
    if f.get('snapshot_name'): args += ['--snapshot-name', f['snapshot_name']]
    if f.get('apk_only'): args.append('--apk-only')
    if f.get('no_apk'): args.append('--no-apk')
    if f.get('no_data'): args.append('--no-data')
    if f.get('no_keystore') or f.get('keystore') is False: args.append('--no-keystore')
    if f.get('exclude_cache'): args.append('--exclude-cache')
    if f.get('all_users'): args.append('--all-users')
    if f.get('force'): args.append('--force')
    steps = [(zek_cmd(serial, args, f.get('password')), serial)]
    if f.get('mirror'):
        steps.append(('mirror', serial, pkg, f.get('snapshot_name', '')))
    j = start_job(f"backup {pkg}", steps)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/restore')
def api_restore(serial, pkg):
    f = request.get_json(force=True) or {}
    args = ['restore', pkg]
    if f.get('snapshot'): args.append(f['snapshot'])
    if f.get('snapshot_name'): args += ['--snapshot-name', f['snapshot_name']]
    if f.get('apk_only'): args.append('--apk-only')
    if f.get('data_only'): args.append('--data-only')
    if f.get('allow_downgrade'): args.append('--allow-downgrade')
    if f.get('no_keystore'): args.append('--no-keystore')
    if f.get('keystore_if_uid_match'): args.append('--keystore-if-uid-match')
    if f.get('keystore_if_same_instance'): args.append('--keystore-if-same-instance')
    if f.get('keep_encrypted_prefs'): args.append('--keep-encrypted-prefs')
    if f.get('no_permissions'): args.append('--no-permissions')
    if f.get('restore_ssaid'): args.append('--restore-ssaid')
    if f.get('spoof_playstore'): args.append('--spoof-playstore')
    steps = []
    if f.get('from_pc'):
        snap = f.get('snapshot') or (pc_snapshots(serial, pkg) or [''])[-1]
        local = pc_path(serial, pkg, snap)
        if not local.exists():
            return jsonify({'error': f'PC snapshot not found: {snap}'}), 400
        steps.append((f"su 0 /system/bin/mkdir -p {sh_q(ZEK_BACKUP_ROOT)}/{sh_q(pkg)}", serial))
        steps.append(('push', serial, pkg, snap))
        args2 = args[:]
        if snap and not f.get('snapshot'):
            args2.insert(2, snap)
        steps.append((zek_cmd(serial, args2, f.get('password')), serial))
        job = start_job(f"push+restore {pkg}@{snap} (PC)", steps)
        return jsonify({'job': job.id})
    steps.append((zek_cmd(serial, args, f.get('password')), serial))
    j = start_job(f"restore {pkg}", steps)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/delete')
def api_delete(serial, pkg):
    f = request.get_json(force=True) or {}
    args = ['delete', pkg]
    if f.get('all'): args.append('--all')
    elif f.get('keep'): args += ['--keep', str(f['keep'])]
    elif f.get('snapshot'): args.append(f['snapshot'])
    j = start_job(f"delete {pkg}", [(zek_cmd(serial, args), serial)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/pull')
def api_pull(serial, pkg):
    f = request.get_json(force=True) or {}
    j = start_job(f"pull {pkg} → PC", [('mirror', serial, pkg, f.get('snapshot', ''))])
    return jsonify({'job': j.id})

@app.post('/api/bulk/backup')
def api_bulk_backup():
    f = request.get_json(force=True) or {}
    serial = f.get('serial') or first_serial()
    pkgs = f.get('packages', [])
    if not pkgs: return jsonify({'error': 'packages required'}), 400
    args = ['backup'] + pkgs
    if f.get('compression'): args += ['--compression', f['compression']]
    if f.get('level'): args += ['--level', str(f['level'])]
    if f.get('encrypt') == 'password': args += ['--encrypt', 'password']
    if f.get('no_keystore'): args.append('--no-keystore')
    if f.get('apk_only'): args.append('--apk-only')
    if f.get('exclude_cache'): args.append('--exclude-cache')
    steps = [(zek_cmd(serial, args, f.get('password')), serial)]
    j = start_job(f"bulk backup {len(pkgs)} pkgs", steps)
    return jsonify({'job': j.id})

@app.post('/api/bulk/restore')
def api_bulk_restore():
    f = request.get_json(force=True) or {}
    serial = f.get('serial') or first_serial()
    pkgs = f.get('packages', [])
    steps = []
    for pkg in pkgs:
        args = ['restore', pkg]
        if f.get('snapshot'): args.append(f['snapshot'])
        if f.get('apk_only'): args.append('--apk-only')
        if f.get('data_only'): args.append('--data-only')
        if f.get('allow_downgrade'): args.append('--allow-downgrade')
        steps.append((zek_cmd(serial, args, f.get('password')), serial))
    j = start_job(f"bulk restore {len(pkgs)} pkgs", steps)
    return jsonify({'job': j.id})

@app.get('/api/jobs')
def api_jobs():
    with _jobs_lock:
        items = sorted(_jobs.values(), key=lambda j: j.created_at, reverse=True)
    return jsonify({'jobs': [j.to_dict() for j in items[:100]]})

@app.get('/api/jobs/<job_id>')
def api_job(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
    if not j: abort(404)
    return jsonify(j.to_dict(with_lines=True))

@app.get('/api/jobs/<job_id>/stream')
def api_job_stream(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
    if not j: abort(404)
    def gen():
        sent = 0
        while True:
            with j.cond:
                while sent < len(j.lines):
                    yield f"data: {json.dumps({'line': j.lines[sent]})}\n\n"
                    sent += 1
                if j.status in ('succeeded', 'failed'):
                    yield f"data: {json.dumps({'done': True, 'exit': j.returncode})}\n\n"
                    return
                j.cond.wait(timeout=2)
                if sent >= len(j.lines) and j.status not in ('succeeded', 'failed'):
                    yield ": ping\n\n"
    return Response(gen(), mimetype='text/event-stream', headers={'Cache-Control': 'no-cache', 'X-Accel-Buffering': 'no'})

@app.get('/api/device/<serial>/doctor')
def api_doctor(serial):
    rc, out = zek_sync(serial, ['doctor'], timeout=120)
    return jsonify({'exit': rc, 'out': out})

@app.post('/api/device/<serial>/run')
def api_run(serial):
    f = request.get_json(force=True) or {}
    args = f.get('args', [])
    if f.get('async'):
        j = start_job(' '.join(args), [(zek_cmd(serial, args, f.get('password')), serial)])
        return jsonify({'job': j.id})
    rc, out = zek_sync(serial, args, timeout=int(f.get('timeout', 300)))
    return jsonify({'exit': rc, 'out': out})

@app.get('/api/device/<serial>/special')
def api_special_list(serial):
    rc, out = zek_sync(serial, ['special', 'list'], timeout=120)
    return jsonify({'exit': rc, 'out': out})

@app.post('/api/device/<serial>/special/backup')
def api_special_backup(serial):
    f = request.get_json(force=True) or {}
    args = ['special', 'backup']
    if f.get('what'): args += ['--what', f['what']]
    if f.get('snapshot_name'): args += ['--snapshot-name', f['snapshot_name']]
    if f.get('compression'): args += ['--compression', f['compression']]
    if f.get('encrypt') == 'password': args += ['--encrypt', 'password']
    j = start_job('special backup', [(zek_cmd(serial, args, f.get('password')), serial)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/special/<action>')
def api_special_action(serial, action):
    f = request.get_json(force=True) or {}
    if action not in ('restore', 'verify', 'delete'):
        abort(400)
    args = ['special', action]
    if f.get('snapshot'): args.append(f['snapshot'])
    if f.get('no_sms'): args.append('--no-sms')
    if f.get('no_calllogs'): args.append('--no-calllogs')
    if f.get('no_wifi'): args.append('--no-wifi')
    if f.get('async', True):
        j = start_job(f'special {action}', [(zek_cmd(serial, args), serial)])
        return jsonify({'job': j.id})
    rc, out = zek_sync(serial, args, timeout=300)
    return jsonify({'exit': rc, 'out': out})

if __name__ == '__main__':
    load_jobs_from_disk()
    print(f'zek WebUI v2 on http://127.0.0.1:{PORT}  (adb: {ADB})')
    app.run(host='127.0.0.1', port=PORT, threaded=True)
