#!/usr/bin/env python3
"""zek WebUI v3 — fast browser frontend for the on-device zek CLI.

Stack: Flask (threaded) + vanilla SPA. Icons/labels are parsed from pulled
APKs (apkmeta.py, pure python) and cached on disk by fingerprint — no apktool.
Jobs stream over SSE with resumable event ids and persist to cache/jobs/.
Encryption passwords never enter job logs or command lines: they are copied
into a private temp directory on the device and removed when the job ends.

  ./webui.sh            # http://127.0.0.1:8765
"""
from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import secrets as pysecrets
import shlex
import shutil
import subprocess
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor, wait
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import flask
from flask import Flask, Response, abort, jsonify, request, send_file
from werkzeug.exceptions import HTTPException
from PIL import Image, ImageDraw, ImageFont

import apkmeta

HERE = Path(__file__).resolve().parent
BASE_DIR = HERE.parent
CACHE = Path(os.environ.get('ZEKWEB_CACHE', HERE / 'cache'))
for d in (CACHE, CACHE/'apks', CACHE/'icons', CACHE/'packages', CACHE/'labels',
          CACHE/'jobs', CACHE/'pc_backups', CACHE/'secrets', CACHE/'manifest'):
    d.mkdir(parents=True, exist_ok=True)

PORT = int(os.environ.get('ZEKWEB_PORT', '8765'))
ZEK_REMOTE_CANDIDATES = ['/data/adb/zek/bin/zek', '/data/local/tmp/zek/bin/zek', '/data/local/tmp/zek']
ZEK_BACKUP_ROOT = os.environ.get('ZEK_BACKUP_ROOT', '/sdcard/zek')
ANDROID_USER = os.environ.get('ANDROID_USER', '0')

app = Flask(__name__, template_folder='templates', static_folder='static')
app.config.update(SEND_FILE_MAX_AGE_DEFAULT=0)
try:
    app.json.sort_keys = False
except Exception:
    pass

# ---------------------------------------------------------------- validation
PKG_RE = re.compile(r'^[A-Za-z0-9_][A-Za-z0-9._-]*$')
SNAP_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
REL_PATH_RE = re.compile(r'^[A-Za-z0-9._*?/-]+$')
SERIAL_RE = re.compile(r'^[A-Za-z0-9._:-]+$')

def _package_version(name: str) -> str:
    try:
        from importlib.metadata import version
        return version(name)
    except Exception:
        return ''


def clean_pkg(name):
    s = str(name or '').strip()
    if not s or '..' in s or not PKG_RE.fullmatch(s):
        raise ValueError(f'invalid package name: {name!r}')
    return s

def clean_snap(name, allow_empty=False):
    s = str(name or '').strip()
    if not s:
        if allow_empty:
            return ''
        raise ValueError('snapshot name is required')
    if '..' in s or not SNAP_RE.fullmatch(s):
        raise ValueError(f'invalid snapshot name: {name!r}')
    return s

def clean_serial(serial):
    s = str(serial or '').strip()
    if not s or not SERIAL_RE.fullmatch(s):
        raise ValueError(f'invalid device serial: {serial!r}')
    return s

def clean_user(value):
    if value in (None, ''):
        return '0'
    s = str(value).strip()
    if not re.fullmatch(r'\d+', s):
        raise ValueError('user must be a non-negative integer')
    return s

def as_bool(value):
    if isinstance(value, bool):
        return value
    if value is None:
        return False
    return str(value).strip().lower() in ('1', 'true', 'on', 'yes', 'y')

def clean_compression(value):
    s = str(value or 'gz').strip().lower()
    if s not in ('gz', 'zst', 'none'):
        raise ValueError('compression must be gz, zst or none')
    return s

def clean_level(value, compression):
    if value in (None, ''):
        return None
    s = str(value).strip()
    if not re.fullmatch(r'\d+', s):
        raise ValueError('level must be an integer')
    n = int(s)
    if compression == 'none':
        raise ValueError('level is only valid for gz or zst compression')
    if compression == 'gz' and not 1 <= n <= 9:
        raise ValueError('gz level must be 1..9')
    if compression == 'zst' and not 1 <= n <= 22:
        raise ValueError('zstd level must be 1..22')
    return s

def clean_paths(value, label, max_items=60):
    if value in (None, ''):
        return []
    if isinstance(value, str):
        items = [x.strip() for x in re.split(r'[\n\r,]+', value) if x.strip()]
    elif isinstance(value, (list, tuple)):
        items = []
        for v in value:
            if v is None:
                continue
            items.extend(x.strip() for x in re.split(r'[\n\r,]+', str(v)) if x.strip())
    else:
        raise ValueError(f'{label} must be a list or text')
    if len(items) > max_items:
        raise ValueError(f'too many {label} entries (max {max_items})')
    out = []
    for p in items:
        if len(p) > 240:
            raise ValueError(f'{label} entry is too long')
        if p.startswith('/') or '..' in p or ' ' in p or not REL_PATH_RE.fullmatch(p):
            raise ValueError(f'invalid {label} {p!r}: use a relative path without spaces or ..')
        if p not in out:
            out.append(p)
    return out

def clean_what(value):
    s = str(value or 'all').strip().lower()
    if s in ('', 'all'):
        return 'all'
    parts = [p.strip() for p in s.split(',') if p.strip()]
    if not parts or any(p not in ('sms', 'calllogs', 'wifi') for p in parts):
        raise ValueError('what must be all or a comma list of sms, calllogs, wifi')
    return ','.join(dict.fromkeys(parts))

# ---------------------------------------------------------------- adb / zek
def resolve_adb() -> str:
    for c in (os.environ.get('ADB', ''), shutil.which('adb') or '',
              str(Path.home() / 'Library/Android/sdk/platform-tools/adb'),
              '/usr/local/bin/adb', '/opt/homebrew/bin/adb'):
        if c and Path(c).is_file() and os.access(c, os.X_OK):
            return c
    return 'adb'

ADB = resolve_adb()
ROOT_DIR = BASE_DIR
INSTALL_TMP = '/data/local/tmp/zek-installer'
_zek_bins: dict[str, str] = {}
_su_styles: dict[str, str] = {}
_zek_lock = threading.Lock()

def adb(*args, timeout=60, serial=None, check=False):
    cmd = [ADB]
    if serial:
        cmd += ['-s', str(serial)]
    cmd += [str(a) for a in args]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except FileNotFoundError as exc:
        raise RuntimeError(f'adb not found: {ADB}') from exc
    except subprocess.TimeoutExpired as exc:
        brief = ' '.join(str(a) for a in args[:3])
        raise RuntimeError(f'adb timed out after {timeout}s: {brief}') from exc
    if check and r.returncode != 0:
        detail = (r.stderr or r.stdout or '').strip()[:400]
        raise RuntimeError(f"adb {' '.join(str(a) for a in args[:3])} failed: {detail}")
    return r

def first_serial():
    r = adb('devices', timeout=10)
    for line in r.stdout.splitlines()[1:]:
        p = line.split()
        if len(p) >= 2 and p[1] == 'device':
            return p[0]
    return ''

def sh_q(s):
    return shlex.quote(str(s))

def root_style(serial):
    """Detect how to run a root command on this device.

    - direct: adb shell is already root (emulator `adb root`, eng builds)
    - dashc:  `su -c '<cmd>'` works (Magisk)
    - zero:   `su 0 <cmd>` fallback (some devices drop PATH with `su -c`)
    """
    with _zek_lock:
        cached = _su_styles.get(serial)
    if cached:
        return cached
    style = 'zero'
    try:
        r = adb('shell', 'id -u', timeout=10, serial=serial)
        if (r.stdout or '').strip() == '0':
            style = 'direct'
        else:
            r = adb('shell', "su -c 'echo su-dashc-ok'", timeout=15, serial=serial)
            if 'su-dashc-ok' in (r.stdout or ''):
                style = 'dashc'
    except Exception:
        pass
    with _zek_lock:
        _su_styles[serial] = style
    return style

def root_cmd(serial, command):
    style = root_style(serial)
    if style == 'direct':
        return command
    if style == 'dashc':
        return 'su -c ' + sh_q(command)
    return 'su 0 ' + command

def resolve_zek(serial, refresh=False):
    with _zek_lock:
        if not refresh and serial in _zek_bins:
            return _zek_bins[serial]
    found = None
    for cand in ZEK_REMOTE_CANDIDATES:
        try:
            r = adb('shell', root_cmd(serial, f'test -x {cand} && echo yes'), timeout=20, serial=serial)
        except Exception:
            continue
        if 'yes' in (r.stdout or ''):
            found = cand
            break
    with _zek_lock:
        if found:
            _zek_bins[serial] = found
        else:
            _zek_bins.pop(serial, None)
    return found

def zek_sync(serial, args, timeout=300):
    b = resolve_zek(serial)
    if not b:
        return -1, 'zek not found on device — use the Install zek button (or zek.sh install first)'
    cmd_str = root_cmd(serial, b + ' ' + ' '.join(sh_q(a) for a in args))
    try:
        r = adb('shell', cmd_str, timeout=timeout, serial=serial)
    except RuntimeError as exc:
        return -1, str(exc)
    return r.returncode, (r.stdout or '') + (r.stderr or '')

def zek_cmd(serial, args, password_file=None):
    """Shell command for a job. Secrets are passed as a private file path, never inline."""
    b = resolve_zek(serial) or ZEK_REMOTE_CANDIDATES[0]
    call_args = list(args)
    if password_file:
        call_args += ['--password-file', password_file]
    inner = b + ' ' + ' '.join(sh_q(a) for a in call_args)
    return root_cmd(serial, inner)

def install_zek(serial, log=None):
    """Push the bundled zek CLI + libs + runtime APK to the device and install it."""
    def emit(msg):
        if log:
            log(msg)
    bin_src = ROOT_DIR / 'bin' / 'zek'
    lib_dir = ROOT_DIR / 'lib'
    runtime_src = ROOT_DIR / 'runtime' / 'zek-headless.apk'
    libs = sorted(lib_dir.glob('*.sh'))
    for p in (bin_src, runtime_src):
        if not p.is_file():
            raise RuntimeError(f'missing host zek payload: {p}')
    if not libs:
        raise RuntimeError(f'missing host zek libs in {lib_dir}')
    emit(f'[install] payload: bin/zek, {len(libs)} libs, {runtime_src.name} → {serial}')
    r = adb('shell', f'rm -rf {INSTALL_TMP} && mkdir -p {INSTALL_TMP}/bin {INSTALL_TMP}/lib {INSTALL_TMP}/runtime', timeout=30, serial=serial)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or 'could not create installer dir').strip()[:300])
    pushes = [(str(bin_src), f'{INSTALL_TMP}/bin/zek'),
              (str(runtime_src), f'{INSTALL_TMP}/runtime/zek-headless.apk')]
    pushes += [(str(p), f'{INSTALL_TMP}/lib/{p.name}') for p in libs]
    for local, remote in pushes:
        r = adb('push', local, remote, timeout=300, serial=serial)
        if r.returncode != 0:
            raise RuntimeError(f'push failed {local}: {(r.stderr or r.stdout).strip()[:200]}')
    emit(f'[install] pushed {len(pushes)} files to {INSTALL_TMP}')
    script = f'''#!/system/bin/sh
set -eu
SRC={INSTALL_TMP}
BASE=/data/adb/zek
mkdir -p "$BASE/bin" "$BASE/lib" "$BASE/.runtime" "$BASE/.tmp"
cp "$SRC/bin/zek" "$BASE/bin/zek"
chmod 0755 "$BASE/bin/zek"
rm -rf "$BASE/lib"
mkdir -p "$BASE/lib"
cp "$SRC"/lib/*.sh "$BASE/lib/"
chmod 0644 "$BASE/lib"/*.sh
cp "$SRC/runtime/zek-headless.apk" "$BASE/.runtime/zek-headless.apk"
chmod 0644 "$BASE/.runtime/zek-headless.apk"
mkdir -p {sh_q(ZEK_BACKUP_ROOT)}
chmod 0700 "$BASE" "$BASE/.tmp" "$BASE/.runtime" 2>/dev/null || true
echo "Installed: $BASE/bin/zek"
echo "Data root: $BASE"
echo "Library files: $(ls "$BASE/lib" | wc -l)"
echo "Runtime: $BASE/.runtime/zek-headless.apk"
'''
    local_script = CACHE / 'zek_install.sh'
    local_script.write_text(script)
    r = adb('push', str(local_script), f'{INSTALL_TMP}/install.sh', timeout=60, serial=serial)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or 'push install.sh failed').strip()[:200])
    emit('[install] running installer as root …')
    r = adb('shell', root_cmd(serial, f'/system/bin/sh {INSTALL_TMP}/install.sh'), timeout=180, serial=serial)
    out = ((r.stdout or '') + (r.stderr or '')).strip()
    for line in out.splitlines():
        emit(line)
    if r.returncode != 0:
        raise RuntimeError(f'installer exited {r.returncode}: {out[-300:]}')
    try:
        adb('shell', f'rm -rf {INSTALL_TMP}', timeout=30, serial=serial)
    except Exception:
        pass
    b = resolve_zek(serial, refresh=True)
    if not b:
        raise RuntimeError('installer succeeded but zek was not found on the device')
    rc, ver = zek_sync(serial, ['version'], timeout=60)
    emit(f'[install] {b} → {ver.strip() or "(no version output)"}')
    rc, selfout = zek_sync(serial, ['selftest'], timeout=90)
    if rc == 0 and 'RESULT: ok' in selfout:
        emit('[install] engine selftest: ok')
    else:
        tail = ' | '.join(l.strip() for l in selfout.splitlines()[-3:] if l.strip())
        emit(f'[install] engine selftest: FAILED — {tail[:240]}')
    return f'zek installed at {b}'

# ---------------------------------------------------------------- secrets
def prepare_secret(serial, password):
    """Copy a password to a private temp file on the device; never log the value."""
    if password in (None, ''):
        raise ValueError('password is required')
    sid = pysecrets.token_hex(8)
    host_file = CACHE / 'secrets' / sid
    host_file.write_text(str(password))
    try:
        os.chmod(host_file, 0o600)
    except Exception:
        pass
    remote_dir = f'/data/local/tmp/zek-secret-{sid}'
    secret = {'serial': serial, 'host': str(host_file),
              'remote_dir': remote_dir, 'remote_file': remote_dir + '/pw'}
    try:
        r = adb('shell', f'umask 077; mkdir -p {sh_q(remote_dir)}', timeout=15, serial=serial)
        if r.returncode != 0:
            raise RuntimeError((r.stderr or r.stdout or 'could not create secret dir').strip()[:200])
        r = adb('push', str(host_file), secret['remote_file'], timeout=30, serial=serial)
        if r.returncode != 0:
            raise RuntimeError((r.stderr or r.stdout or 'could not copy secret').strip()[:200])
        adb('shell', f'chmod 600 {sh_q(secret["remote_file"])}', timeout=10, serial=serial)
    except Exception:
        cleanup_secret(secret)
        raise
    return secret

def cleanup_secret(secret):
    if not secret:
        return
    host = secret.get('host')
    if host:
        try:
            Path(host).unlink(missing_ok=True)
        except Exception:
            pass
    remote_dir = secret.get('remote_dir')
    serial = secret.get('serial')
    if remote_dir and serial:
        try:
            adb('shell', f'rm -rf {sh_q(remote_dir)}', timeout=15, serial=serial)
        except Exception:
            pass

def cleanup_stale_secrets():
    cutoff = time.time() - 86400
    try:
        for f in (CACHE / 'secrets').glob('*'):
            try:
                if f.stat().st_mtime < cutoff:
                    f.unlink()
            except Exception:
                pass
    except Exception:
        pass

# ---------------------------------------------------------------- cache helpers
def sanitize(s):
    return re.sub(r'[^A-Za-z0-9._-]', '_', str(s))

def list_key(serial, user, system):
    return CACHE / 'packages' / f"{sanitize(serial)}_{sanitize(user)}_{'sys' if system else 'user'}.json"

def installed_package_count(serial, user='0'):
    """Fast count for the dashboard; the full package list is loaded on demand."""
    r = adb('shell', f'pm list packages --user {sh_q(user)} 2>/dev/null | wc -l', timeout=10, serial=serial)
    txt = (r.stdout or '').strip()
    return int(txt) if txt.isdigit() else 0

def list_packages(serial, user='0', system=False, refresh=False, timeout=120):
    serial = clean_serial(serial)
    user = clean_user(user)
    p = list_key(serial, user, system)
    if not refresh and p.exists() and time.time() - p.stat().st_mtime < 900:
        try:
            return json.loads(p.read_text())
        except Exception:
            pass
    args = ['list']
    if user != '0':
        args += ['--user', user]
    if system:
        args.append('--system')
    rc, out = zek_sync(serial, args, timeout=timeout)
    pkgs = []
    if rc == 0:
        for line in out.splitlines():
            line = line.strip()
            if not line:
                continue
            parts = line.split('\t')
            if len(parts) >= 3 and PKG_RE.fullmatch(parts[0]):
                pkgs.append({'package': parts[0], 'apk': parts[1], 'system': parts[2] in ('1', 'true')})
            else:
                tok = line.split()
                if tok and PKG_RE.fullmatch(tok[0]):
                    pkgs.append({'package': tok[0], 'apk': '', 'system': tok[-1] == '[system]'})
    # a truncated/failed listing must not poison the cache: keep the old list
    if rc != 0 or (len(pkgs) < 20 and p.exists()):
        if p.exists():
            try:
                old = json.loads(p.read_text())
                if rc != 0 or len(old) > len(pkgs):
                    return old
            except Exception:
                pass
        if rc != 0:
            raise RuntimeError(out.strip() or f'zek list failed (exit {rc})')
    p.write_text(json.dumps(pkgs))
    return pkgs

def base_apk(serial, pkg, user='0'):
    cached = CACHE / 'packages' / f"{sanitize(serial)}_{sanitize(pkg)}@{sanitize(user)}.txt"
    if cached.exists():
        t = cached.read_text().strip()
        if t:
            return t
    r = adb('shell', f"pm path --user {sh_q(user)} {sh_q(pkg)}", timeout=30, serial=serial)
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
    r = adb('shell', f"pm path --user {sh_q(user)} {sh_q(pkg)}", timeout=30, serial=serial)
    out = []
    for line in r.stdout.splitlines():
        line = line.strip().replace('package:', '')
        if line.endswith('.apk'):
            out.append(line)
    return out

def pull_cached_file(serial, remote):
    fp = fingerprint(serial, remote)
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
                from io import BytesIO
                im = Image.open(BytesIO(data)).convert('RGBA')
                im.thumbnail((144, 144))
                im.save(ip, 'PNG')
                done = True
            except Exception:
                done = False
        if not done:
            cands = []
            if m.get('icon_file_candidates'):
                cands += m['icon_file_candidates']
            if m.get('icon_candidate'):
                cands.append(m['icon_candidate'])
            if cands:
                import zipfile as _zf
                apks_to_try = [(local_apk, True)]
                others = [p for p in all_apk_paths(serial, pkg, user) if p != remote]
                def _sz(p):
                    try:
                        return int(fingerprint(serial, p).split(':')[0])
                    except Exception:
                        return 1 << 30
                for sp in sorted(others, key=_sz)[:4]:
                    try:
                        apks_to_try.append((pull_cached_file(serial, sp), True))
                    except Exception:
                        continue
                stems = {c.rsplit('.', 1)[0].split('/')[-1] for c in cands}
                for apk_local, _ in apks_to_try:
                    if done:
                        break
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
                                im.thumbnail((144, 144))
                                im.save(ip, 'PNG')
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

def cached_label(serial, pkg, user='0'):
    _, label = cached_icon_label(serial, pkg, user)
    return label

# warm-up pool — parallel metadata work, bounded to avoid unbounded threads
_warm_pool = ThreadPoolExecutor(max_workers=8, thread_name_prefix='warm')
_warm_lock = threading.Lock()
_warming: set[str] = set()

def schedule_warm(serial, pkgs, user='0'):
    for p in pkgs:
        key = f'{serial}|{p}'
        with _warm_lock:
            if key in _warming:
                continue
            _warming.add(key)
        def job(pkg=p, key=key):
            try:
                ensure_icon_label(serial, pkg, user)
            finally:
                with _warm_lock:
                    _warming.discard(key)
        _warm_pool.submit(job)

def parallel_collect(tasks: dict[str, Any], timeout: float) -> dict[str, tuple[str, Any]]:
    """Run independent device calls concurrently without sharing a global pool."""
    if not tasks:
        return {}
    pool = ThreadPoolExecutor(max_workers=max(1, min(6, len(tasks))), thread_name_prefix='req')
    futures = {k: pool.submit(fn) for k, fn in tasks.items()}
    done, pending = wait(futures.values(), timeout=timeout)
    results: dict[str, tuple[str, Any]] = {}
    for k, fut in futures.items():
        if fut in done:
            try:
                results[k] = ('ok', fut.result())
            except Exception as exc:
                results[k] = ('err', exc)
        else:
            fut.cancel()
            results[k] = ('pending', None)
    pool.shutdown(wait=False, cancel_futures=True)
    return results

# ---------------------------------------------------------------- package info
def package_info(serial, pkg, user='0', timeout=30):
    info = {'package': pkg, 'label': pkg}
    cmd = (f"dumpsys package {sh_q(pkg)}; echo '@@ZEK-UID@@'; "
           f"cmd package list packages -U --user {sh_q(user)} {sh_q(pkg)}")
    r = adb('shell', cmd, timeout=timeout, serial=serial)
    text = r.stdout or ''
    main_text, _, uid_text = text.partition('@@ZEK-UID@@')
    def grab(pat, src=main_text):
        m = re.search(pat, src, re.M)
        return m.group(1).strip() if m else ''
    info['versionName'] = grab(r'^\s*versionName=(\S+)')
    info['versionCode'] = grab(r'^\s*versionCode=(\d+)') or grab(r'\bversionCode=(\d+)')
    info['targetSdk'] = grab(r'targetSdk=(\d+)')
    info['minSdk'] = grab(r'minSdk=(\d+)')
    info['installer'] = grab(r'installerPackageName=(\S+)')
    info['codePath'] = grab(r'codePath=(\S+)')
    info['dataDir'] = grab(r'dataDir=(\S+)')
    info['appId'] = grab(r'\bappId=(\d+)')
    info['uid'] = grab(r'uid:(\d+)', uid_text) or info['appId']
    user_section = ''
    m = re.search(rf'^\s*User {re.escape(str(user))}:.*$', main_text, re.M)
    if m:
        chunk = main_text[m.end():m.end() + 1400]
        user_section = re.split(r'\n\s*User \d+:', chunk, maxsplit=1)[0]
    info['enabled'] = grab(r'enabled=(\d+)', user_section) or grab(r'enabled=(\d+)')
    info['firstInstallTime'] = grab(r'firstInstallTime=([^\n]+)')
    info['lastUpdateTime'] = grab(r'lastUpdateTime=([^\n]+)')
    info['stopped'] = grab(r'stopped=(true|false)', user_section)
    info['hidden'] = grab(r'hidden=(true|false)', user_section)
    info['suspended'] = grab(r'suspended=(true|false)', user_section)
    info['system'] = bool(re.search(r'pkgFlags=\[[^\]]*\bSYSTEM\b', main_text))
    return info

# ---------------------------------------------------------------- snapshots
SNAP_LONG_FIELDS = ['snapshot', 'backup_date', 'version_name', 'version_code', 'size',
                    'compression', 'cipher', 'has_apk', 'has_data', 'has_keystore', 'state']
MANIFEST_FIELDS = ['package', 'snapshot', 'state', 'version_code', 'version_name', 'backup_date',
                   'size', 'compression', 'cipher', 'has_apk', 'has_data', 'has_keystore', 'profile_id']

def _int_or_zero(v):
    try:
        if str(v).strip() == '':
            return 0
        return int(float(v))
    except Exception:
        return 0

def parse_manifest_tsv(text):
    rows = []
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) < 2:
            continue
        if len(parts) < len(MANIFEST_FIELDS):
            parts += [''] * (len(MANIFEST_FIELDS) - len(parts))
        d: dict[str, Any] = {}
        for key, val in zip(MANIFEST_FIELDS, parts):
            if key in ('version_code', 'size', 'has_apk', 'has_data', 'has_keystore', 'profile_id'):
                d[key] = _int_or_zero(val)
            else:
                d[key] = val.strip()
        d['has_apk'] = bool(d.get('has_apk'))
        d['has_data'] = bool(d.get('has_data'))
        d['has_keystore'] = bool(d.get('has_keystore'))
        if d.get('package') and d.get('snapshot'):
            rows.append(d)
    return rows

def list_snapshots(serial, pkg, timeout=30, with_meta=False):
    pkg = clean_pkg(pkg)
    if with_meta:
        rc, out = zek_sync(serial, ['snapshots', pkg, '--long'], timeout=timeout)
        if rc == 0:
            rows = []
            for line in out.splitlines():
                if not line.strip() or line.lstrip().startswith('#'):
                    continue
                parts = line.split('\t')
                if len(parts) < len(SNAP_LONG_FIELDS):
                    continue
                name = parts[0].strip()
                if not SNAP_RE.fullmatch(name):
                    continue
                d: dict[str, Any] = {'name': name}
                for key, val in zip(SNAP_LONG_FIELDS[1:], parts[1:]):
                    if key in ('version_code', 'size', 'has_apk', 'has_data', 'has_keystore'):
                        d[key] = _int_or_zero(val)
                    else:
                        d[key] = val.strip()
                for key in ('has_apk', 'has_data', 'has_keystore'):
                    d[key] = bool(d.get(key, 0))
                d['state'] = d.get('state') or 'unknown'
                rows.append(d)
            if rows:
                if any(r.get('backup_date') for r in rows):
                    rows.sort(key=lambda r: (r.get('backup_date') or '', r['name']), reverse=True)
                return rows
    rc, out = zek_sync(serial, ['snapshots', pkg], timeout=timeout)
    names = []
    if rc == 0:
        for line in out.splitlines():
            t = line.strip()
            if not t or t.startswith(('#', 'error:', 'usage')):
                continue
            if SNAP_RE.fullmatch(t) and t not in names:
                names.append(t)
    if with_meta:
        return [{'name': n, 'backup_date': '', 'version_name': '', 'version_code': 0,
                 'size': 0, 'compression': '', 'cipher': '', 'has_apk': False,
                 'has_data': False, 'has_keystore': False, 'state': 'unknown'} for n in names]
    return names

def pc_path(serial, pkg, snap):
    return CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg) / sanitize(snap)

def pc_snapshot_info(serial, pkg, snap_name):
    sdir = pc_path(serial, pkg, snap_name)
    info: dict[str, Any] = {
        'name': snap_name, 'backup_date': '', 'version_name': '', 'version_code': 0,
        'size': 0, 'compression': '', 'cipher': '', 'has_apk': False, 'has_data': False,
        'has_keystore': False, 'state': 'unknown', 'app_uid': None, 'installer': '',
    }
    props_path = sdir / 'backup.properties'
    parsed = None
    if props_path.is_file():
        try:
            parsed = json.loads(props_path.read_text(errors='replace'))
        except Exception:
            parsed = None
    if isinstance(parsed, dict):
        info['state'] = 'ok'
        info['backup_date'] = str(parsed.get('backupDate') or '')
        info['version_name'] = str(parsed.get('versionName') or '')
        info['version_code'] = _int_or_zero(parsed.get('versionCode'))
        info['size'] = _int_or_zero(parsed.get('size'))
        info['compression'] = str(parsed.get('compressionType') or '')
        info['cipher'] = str(parsed.get('cipherType') or parsed.get('cipher') or '')
        if not info['cipher'] and parsed.get('iv'):
            info['cipher'] = 'aes-gcm'
        info['has_apk'] = bool(parsed.get('hasApk'))
        info['has_data'] = bool(parsed.get('hasAppData'))
        info['has_keystore'] = bool(parsed.get('hasKeystoreData'))
        info['app_uid'] = parsed.get('appUid')
        info['installer'] = str(parsed.get('installerPackageName') or '')
    else:
        info['state'] = 'missing-metadata' if not props_path.exists() else 'invalid-metadata'
    if not info['size']:
        total = 0
        try:
            for root, _, files in os.walk(sdir):
                for fn in files:
                    try:
                        total += os.path.getsize(os.path.join(root, fn))
                    except OSError:
                        pass
        except Exception:
            pass
        info['size'] = total
    return info

def pc_snapshots(serial, pkg):
    root = CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg)
    if not root.is_dir():
        return []
    infos = []
    for p in root.iterdir():
        if not p.is_dir() or p.name.startswith('.'):
            continue
        if not SNAP_RE.fullmatch(p.name):
            continue
        infos.append(pc_snapshot_info(serial, pkg, p.name))
    infos.sort(key=lambda x: (x.get('backup_date') or '', x['name']), reverse=True)
    return infos

def pull_snapshot_to_pc(serial, pkg, snap='', log=None):
    pkg = clean_pkg(pkg)
    snap = clean_snap(snap) if snap else ''
    package_dir = CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg)
    if not snap:
        snaps = list_snapshots(serial, pkg, timeout=60, with_meta=True)
        if not snaps:
            raise RuntimeError('no snapshots on device')
        snap = snaps[0]['name']
    remote_root = f"{ZEK_BACKUP_ROOT.rstrip('/')}/{pkg}"
    remote = f"{remote_root}/{snap}"
    package_dir.mkdir(parents=True, exist_ok=True)
    staging = package_dir / f'.pull-{uuid.uuid4().hex[:8]}'
    if log:
        log(f'[pull] pulling {pkg}@{snap} → {package_dir / snap}')
    try:
        r = adb('pull', remote, str(staging), timeout=900, serial=serial)
        if r.returncode != 0:
            raise RuntimeError((r.stderr or r.stdout or f'adb pull exited {r.returncode}').strip()[:300])
        if not staging.is_dir():
            raise RuntimeError(f'pulled snapshot directory is missing: {staging}')
        props_remote = f'{remote_root}/{snap}.properties'
        probe = adb('shell', f'test -f {sh_q(props_remote)} && echo yes', timeout=15, serial=serial)
        if 'yes' in (probe.stdout or ''):
            pr = adb('pull', props_remote, str(staging / 'backup.properties'), timeout=60, serial=serial)
            if pr.returncode != 0 and log:
                log('[pull] could not pull sibling properties')
        elif log and not (staging / 'backup.properties').is_file():
            log('[pull] no metadata file (old-layout snapshot?)')
        final = package_dir / snap
        if final.exists():
            shutil.rmtree(final)
        os.replace(str(staging), str(final))
        return snap
    except Exception:
        shutil.rmtree(staging, ignore_errors=True)
        raise

# ---------------------------------------------------------------- jobs
class Job:
    def __init__(self, label, steps, cleanup=None):
        self.id = uuid.uuid4().hex[:12]
        self.label = label
        self.steps = steps  # list of shell tuples or special step tuples
        self.status = 'queued'
        self.returncode = None
        self.cancelled = False
        self.created_at = datetime.now(timezone.utc).isoformat()
        self.started_at = None
        self.finished_at = None
        self.lines: list[str] = []
        self.cond = threading.Condition()
        self.proc = None
        self.cleanup = [c for c in (cleanup or []) if c]
        self._cleanup_lock = threading.Lock()
        self._cleaned = False
        self.log_path = CACHE / 'jobs' / f'{self.id}.log'
        self.meta_path = CACHE / 'jobs' / f'{self.id}.json'

    def append(self, line):
        with self.cond:
            self.lines.append(line)
            try:
                with open(self.log_path, 'a') as f:
                    f.write(line + '\n')
            except Exception:
                pass
            self.cond.notify_all()

    def to_dict(self, with_lines=False):
        with self.cond:
            d = {
                'id': self.id, 'label': self.label, 'status': self.status,
                'exit': self.returncode, 'created': self.created_at,
                'started': self.started_at, 'finished': self.finished_at,
                'cancelled': self.cancelled, 'lines_count': len(self.lines),
            }
            if with_lines:
                d['lines'] = list(self.lines)
        return d

    def save_meta(self):
        d = self.to_dict()
        if self.cleanup:
            d['cleanup'] = self.cleanup
        try:
            self.meta_path.parent.mkdir(parents=True, exist_ok=True)
            self.meta_path.write_text(json.dumps(d))
        except Exception:
            pass

    def _finish_cleanup(self):
        with self._cleanup_lock:
            if self._cleaned:
                return
            self._cleaned = True
            items = list(self.cleanup)
            self.cleanup = []
        for secret in items:
            cleanup_secret(secret)
        self.save_meta()

    def cancel(self):
        p = None
        with self.cond:
            if self.status in ('succeeded', 'failed', 'cancelled'):
                return False
            self.cancelled = True
            if self.status == 'queued':
                self.status = 'cancelled'
                self.returncode = -15
                self.finished_at = datetime.now(timezone.utc).isoformat()
                self.cond.notify_all()
                queued = True
            else:
                queued = False
                p = self.proc
        if queued:
            self._finish_cleanup()
            return True
        if p is not None:
            try:
                p.terminate()
            except Exception:
                pass
        return True

    def _run_shell_step(self, shell, serial):
        self.append('$ ' + shell)
        cmd = [ADB] + (['-s', serial] if serial else []) + ['shell', shell]
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
        with self.cond:
            self.proc = p
        try:
            for line in p.stdout:
                self.append(line.rstrip('\n'))
                if self.cancelled:
                    try:
                        p.terminate()
                    except Exception:
                        pass
                    break
            p.wait()
        finally:
            with self.cond:
                self.proc = None
        return p.returncode

    def run(self):
        with self.cond:
            if self.cancelled:
                self.status = 'cancelled'
                self.returncode = -15
                if not self.finished_at:
                    self.finished_at = datetime.now(timezone.utc).isoformat()
                self.cond.notify_all()
                early = True
            else:
                early = False
                self.status = 'running'
                self.started_at = datetime.now(timezone.utc).isoformat()
        if early:
            self._finish_cleanup()
            return
        self.save_meta()
        overall = 0
        try:
            for step in self.steps:
                if overall != 0 or self.cancelled:
                    if self.cancelled and overall == 0:
                        overall = -15
                    break
                kind = step[0]
                if kind == 'install-zek':
                    _, serial = step
                    self.append(f'[install] installing zek on {serial} …')
                    try:
                        self.append('[install] ' + install_zek(serial, log=self.append))
                    except Exception as e:
                        self.append(f'[install] FAILED: {e}')
                        overall = 1
                    continue
                if kind == 'push':
                    _, serial, pkg, snap = step
                    pkg = clean_pkg(pkg)
                    snap = clean_snap(snap)
                    local = pc_path(serial, pkg, snap)
                    if not local.is_dir():
                        self.append(f'[push] FAILED: PC snapshot not found: {pkg}/{snap}')
                        overall = 1
                        continue
                    remote_root = f"{ZEK_BACKUP_ROOT.rstrip('/')}/{pkg}"
                    remote_snap = f"{remote_root}/{snap}"
                    self.append(f'[push] {local} → {serial}:{remote_snap}')
                    try:
                        r = adb('shell', root_cmd(serial,
                            f"rm -rf {sh_q(remote_snap)} {sh_q(remote_snap + '.properties')} && "
                            f"mkdir -p {sh_q(remote_root)}"), timeout=60, serial=serial)
                        if r.returncode != 0:
                            self.append((r.stderr or r.stdout or 'could not clean remote snapshot').strip()[:300])
                            overall = r.returncode or 1
                            continue
                        r = adb('push', str(local), remote_snap, timeout=900, serial=serial)
                        self.append((r.stdout or r.stderr or '').strip()[:300])
                        if r.returncode != 0:
                            overall = r.returncode or 1
                            continue
                        adb('shell', root_cmd(serial,
                            f"if [ -f {sh_q(remote_snap + '/backup.properties')} ]; then "
                            f"cp {sh_q(remote_snap + '/backup.properties')} {sh_q(remote_snap + '.properties')}; fi"),
                            timeout=60, serial=serial)
                    except Exception as e:
                        self.append(f'[push] FAILED: {e}')
                        overall = 1
                    continue
                if kind == 'mirror':
                    _, serial, pkg, snap = step
                    self.append(f'[mirror] pulling {pkg}@{snap or "latest"} to PC …')
                    try:
                        name = pull_snapshot_to_pc(serial, pkg, snap, log=self.append)
                        self.append(f'[mirror] pulled {pkg}@{name} → PC')
                    except Exception as e:
                        self.append(f'[mirror] FAILED: {e}')
                        overall = 1
                    continue
                if kind == 'mirror-all':
                    _, serial, pkg = step
                    self.append(f'[mirror] pulling all snapshots of {pkg} to PC …')
                    try:
                        snaps = list_snapshots(serial, pkg, timeout=60, with_meta=True)
                        if not snaps:
                            raise RuntimeError('no snapshots on device')
                        names = [s['name'] for s in snaps]
                        for name in names:
                            if self.cancelled:
                                overall = -15
                                break
                            self.append(f'[mirror] {pkg}@{name} …')
                            try:
                                pull_snapshot_to_pc(serial, pkg, name, log=self.append)
                            except Exception as e:
                                self.append(f'[mirror] {pkg}@{name} FAILED: {e}')
                                overall = 1
                        if overall == 0:
                            self.append(f'[mirror] done ({len(names)} snapshots)')
                    except Exception as e:
                        self.append(f'[mirror] FAILED: {e}')
                        overall = 1
                    continue
                shell, serial = step
                rc = self._run_shell_step(shell, serial)
                if self.cancelled:
                    overall = -15
                    break
                if rc != 0:
                    overall = rc
        except Exception as exc:
            self.append(f'EXCEPTION: {exc}')
            overall = -2
        finally:
            with self.cond:
                if self.cancelled:
                    overall = -15
                self.returncode = overall
                self.status = 'cancelled' if self.cancelled else ('succeeded' if overall == 0 else 'failed')
                self.finished_at = datetime.now(timezone.utc).isoformat()
                self.proc = None
                self.cond.notify_all()
            self._finish_cleanup()

_jobs: dict[str, Job] = {}
_jobs_lock = threading.Lock()
_executor = ThreadPoolExecutor(max_workers=4, thread_name_prefix='job')

def load_jobs_from_disk(limit=100):
    interrupted_at = datetime.now(timezone.utc).isoformat()
    cleanup_stale_secrets()
    for mp in sorted(CACHE.glob('jobs/*.json'), key=lambda p: p.stat().st_mtime, reverse=True)[:limit]:
        try:
            d = json.loads(mp.read_text())
        except Exception:
            continue
        if not d.get('id'):
            continue
        j = Job(d.get('label', ''), [])
        j.id = d['id']
        j.log_path = CACHE / 'jobs' / f"{j.id}.log"
        j.meta_path = CACHE / 'jobs' / f"{j.id}.json"
        j.status = d.get('status', 'failed')
        j.returncode = d.get('exit')
        j.cancelled = bool(d.get('cancelled'))
        j.created_at = d.get('created', '')
        j.started_at = d.get('started')
        j.finished_at = d.get('finished')
        j.cleanup = d.get('cleanup') or []
        lp = CACHE / 'jobs' / f"{j.id}.log"
        if lp.exists():
            j.lines = lp.read_text().splitlines()[-2000:]
        interrupted = j.status in ('running', 'queued')
        if interrupted:
            j.status = 'failed'
            j.returncode = -1
            j.finished_at = interrupted_at
            j.append('[webui] job interrupted by server restart')
            j.save_meta()
        with _jobs_lock:
            _jobs[j.id] = j
        if interrupted and j.cleanup:
            for secret in j.cleanup:
                cleanup_secret(secret)
            j.cleanup = []
            j.save_meta()

def start_job(label, steps, cleanup=None):
    j = Job(label, steps, cleanup=cleanup)
    with _jobs_lock:
        _jobs[j.id] = j
    j.save_meta()
    _executor.submit(j.run)
    return j

# ---------------------------------------------------------------- option builders
def build_backup_args(pkgs, f, single=False):
    args = ['backup'] + list(pkgs)
    comp = clean_compression(f.get('compression'))
    args += ['--compression', comp]
    level = clean_level(f.get('level'), comp)
    if level:
        args += ['--level', level]
    enc = 'password' if (f.get('encrypt') == 'password' or as_bool(f.get('encrypted'))) else 'none'
    if enc == 'password':
        args += ['--encrypt', 'password']
    user = clean_user(f.get('user'))
    if user != '0':
        args += ['--user', user]
    snap = clean_snap(f.get('snapshot_name'), allow_empty=True)
    if snap:
        if not single and len(pkgs) > 1:
            raise ValueError('snapshot name can only be used for a single package')
        args += ['--snapshot-name', snap]
    if as_bool(f.get('apk_only')):
        args.append('--apk-only')
    if as_bool(f.get('no_apk')):
        args.append('--no-apk')
    if as_bool(f.get('no_data')):
        args.append('--no-data')
    if as_bool(f.get('no_device_protected')):
        args.append('--no-device-protected')
    if as_bool(f.get('no_external')):
        args.append('--no-external')
    if as_bool(f.get('no_obb')):
        args.append('--no-obb')
    if as_bool(f.get('no_media')):
        args.append('--no-media')
    if as_bool(f.get('no_keystore')) or f.get('keystore') is False:
        args.append('--no-keystore')
    if as_bool(f.get('exclude_cache')):
        args.append('--exclude-cache')
    for p in clean_paths(f.get('exclude_paths') or f.get('exclude'), 'exclude path'):
        args += ['--exclude', p]
    if as_bool(f.get('all_users')):
        args.append('--all-users')
    if as_bool(f.get('force')):
        args.append('--force')
    if as_bool(f.get('package_data_states')):
        args.append('--package-data-states')
    if f.get('trace_state') is not None:
        args.append('--trace-state' if as_bool(f.get('trace_state')) else '--no-trace-state')
    return args, enc, snap

def build_restore_args(pkg, f):
    args = ['restore', pkg]
    snap = clean_snap(f.get('snapshot'), allow_empty=True)
    if snap:
        args.append(snap)
    user = clean_user(f.get('user'))
    if user != '0':
        args += ['--user', user]
    apk_snapshot = clean_snap(f.get('apk_snapshot') or f.get('apk_snapshot_name'), allow_empty=True)
    if apk_snapshot:
        args += ['--apk-snapshot', apk_snapshot]
    data_snapshot = clean_snap(f.get('data_snapshot') or f.get('data_snapshot_name'), allow_empty=True)
    if data_snapshot:
        args += ['--data-snapshot', data_snapshot]
    apk_dir = str(f.get('apk_dir') or '').strip()
    if apk_dir:
        if not apk_dir.startswith('/') or '..' in apk_dir or any(c in apk_dir for c in '\n\r\0'):
            raise ValueError('apk_dir must be an absolute device path without ..')
        args += ['--apk-dir', apk_dir]
    compat = clean_snap(f.get('compat_datastore_snapshot') or f.get('compat_datastore'), allow_empty=True)
    if compat:
        args += ['--compat-datastore-snapshot', compat]
    mode = str(f.get('mode') or '').strip().lower()
    if as_bool(f.get('apk_only')) or mode == 'apk_only':
        args.append('--apk-only')
    if as_bool(f.get('data_only')) or mode == 'data_only':
        args.append('--data-only')
    if as_bool(f.get('no_apk')):
        args.append('--no-apk')
    if as_bool(f.get('no_data')):
        args.append('--no-data')
    if as_bool(f.get('no_device_protected')):
        args.append('--no-device-protected')
    if as_bool(f.get('no_external')):
        args.append('--no-external')
    if as_bool(f.get('no_obb')):
        args.append('--no-obb')
    if as_bool(f.get('no_media')):
        args.append('--no-media')
    ks = str(f.get('keystore_mode') or '').strip().lower()
    if as_bool(f.get('no_keystore')) or ks in ('none', 'no', 'skip'):
        args.append('--no-keystore')
    elif as_bool(f.get('keystore_force')) or ks in ('force', 'import-force'):
        args.append('--keystore-force')
    elif as_bool(f.get('keystore_if_same_instance')) or ks == 'same_instance':
        args.append('--keystore-if-same-instance')
    elif as_bool(f.get('keystore_if_uid_match')) or ks == 'uid_match':
        args.append('--keystore-if-uid-match')
    if as_bool(f.get('keep_encrypted_prefs')):
        args.append('--keep-encrypted-prefs')
    for p in clean_paths(f.get('skip_paths') or f.get('skip_path'), 'skip path'):
        args += ['--skip-path', p]
    if as_bool(f.get('allow_downgrade')):
        args.append('--allow-downgrade')
    if as_bool(f.get('no_permissions')):
        args.append('--no-permissions')
    if as_bool(f.get('restore_ssaid')):
        args.append('--restore-ssaid')
    if as_bool(f.get('restore_uid')):
        args.append('--restore-uid')
    if as_bool(f.get('spoof_playstore')):
        args.append('--spoof-playstore')
    if f.get('trace_state') is not None:
        args.append('--trace-state' if as_bool(f.get('trace_state')) else '--no-trace-state')
    return args

def build_special_backup_args(f):
    args = ['special', 'backup']
    args += ['--what', clean_what(f.get('what'))]
    snap = clean_snap(f.get('snapshot_name'), allow_empty=True)
    if snap:
        args += ['--snapshot-name', snap]
    comp = clean_compression(f.get('compression'))
    args += ['--compression', comp]
    enc = 'password' if f.get('encrypt') == 'password' else 'none'
    if enc == 'password':
        args += ['--encrypt', 'password']
    user = clean_user(f.get('user'))
    if user != '0':
        args += ['--user', user]
    if as_bool(f.get('force')):
        args.append('--force')
    return args, enc

def build_special_action_args(action, f):
    if action not in ('restore', 'verify', 'delete'):
        raise ValueError('unknown special action')
    args = ['special', action]
    snap = clean_snap(f.get('snapshot'), allow_empty=True)
    if action == 'delete':
        if as_bool(f.get('all')):
            args.append('--all')
        elif f.get('keep') not in (None, ''):
            keep = str(f.get('keep')).strip()
            if not re.fullmatch(r'\d+', keep):
                raise ValueError('keep must be a non-negative integer')
            args += ['--keep', keep]
        elif snap:
            args.append(snap)
        else:
            raise ValueError('delete needs a snapshot, keep N, or all')
        return args
    if snap:
        args.append(snap)
    if action == 'restore':
        if as_bool(f.get('no_sms')):
            args.append('--no-sms')
        if as_bool(f.get('no_calllogs')):
            args.append('--no-calllogs')
        if as_bool(f.get('no_wifi')):
            args.append('--no-wifi')
        user = clean_user(f.get('user'))
        if user != '0':
            args += ['--user', user]
    return args

def payload_info():
    cli_version = ''
    try:
        m = re.search(r'ZK_VERSION=(\S+)', (ROOT_DIR / 'lib' / 'core.sh').read_text())
        cli_version = m.group(1) if m else ''
    except Exception:
        pass
    engine_version = ''
    try:
        m = re.search(r'versionName = "([^"]+)"',
                      (ROOT_DIR / 'engine-source' / 'build.gradle.kts').read_text())
        engine_version = m.group(1) if m else ''
    except Exception:
        pass
    files = [ROOT_DIR / 'bin' / 'zek', ROOT_DIR / 'runtime' / 'zek-headless.apk']
    files += sorted((ROOT_DIR / 'lib').glob('*.sh'))
    h = hashlib.sha256()
    total = 0
    missing = []
    for p in files:
        if not p.is_file():
            missing.append(str(p))
            continue
        try:
            data = p.read_bytes()
        except Exception:
            missing.append(str(p))
            continue
        total += len(data)
        h.update(p.name.encode())
        h.update(data)
    return {
        'webui': '3.0', 'cli': cli_version, 'engine': engine_version,
        'payload_bytes': total, 'payload_sha256': h.hexdigest()[:16],
        'files': len(files), 'missing': missing,
        'python': sys.version.split()[0],
        'flask': _package_version('flask') or '?',
        'adb': ADB, 'cache': str(CACHE), 'backup_root': ZEK_BACKUP_ROOT,
    }

# ---------------------------------------------------------------- error handlers
@app.errorhandler(HTTPException)
def handle_http_error(exc):
    if request.path.startswith(('/api/', '/icon/')):
        return jsonify({'error': exc.description or exc.name}), exc.code or 500
    return exc

@app.errorhandler(Exception)
def handle_unexpected_error(exc):
    if isinstance(exc, HTTPException):
        return handle_http_error(exc)
    if isinstance(exc, ValueError):
        return jsonify({'error': str(exc)}), 400
    app.logger.exception('request failed')
    return jsonify({'error': str(exc) or exc.__class__.__name__}), 500

# ---------------------------------------------------------------- routes: shell
@app.get('/')
def index():
    return send_file(HERE / 'templates' / 'index.html')

@app.get('/api/about')
def api_about():
    return jsonify(payload_info())

@app.get('/api/devices')
def api_devices():
    devs = []
    for line in adb('devices', '-l', timeout=15).stdout.splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 2:
            d: dict[str, Any] = {'serial': parts[0], 'state': parts[1]}
            m = re.search(r'model:(\S+)', line)
            if m:
                d['model'] = m.group(1)
            m = re.search(r'product:(\S+)', line)
            if m:
                d['product'] = m.group(1)
            devs.append(d)
    online = [d for d in devs if d.get('state') == 'device']
    serial = online[0]['serial'] if online else (devs[0]['serial'] if devs else '')
    zek = (resolve_zek(serial) or '') if serial else ''
    return jsonify({'devices': devs, 'serial': serial, 'zek': zek})

@app.get('/api/dashboard')
def api_dashboard():
    serial = request.args.get('serial') or first_serial()
    out: dict[str, Any] = {
        'serial': serial, 'zek': '', 'packages': 0, 'backup_packages': 0,
        'snapshots': 0, 'damaged': 0, 'encrypted': 0, 'total_bytes': 0,
        'latest_backup': '', 'jobs': 0, 'snapshots_list': [], 'manifest_count': 0,
    }
    if serial:
        serial = clean_serial(serial)
        def get_packages():
            cached = list_key(serial, '0', True)
            if cached.exists():
                try:
                    return len(json.loads(cached.read_text()))
                except Exception:
                    pass
            return installed_package_count(serial, '0')
        res = parallel_collect({
            'version': lambda: zek_sync(serial, ['version'], timeout=10),
            'stats': lambda: zek_sync(serial, ['stats'], timeout=20),
            'packages': get_packages,
            'manifest': lambda: zek_sync(serial, ['manifest'], timeout=25),
        }, timeout=28)
        stats: dict[str, str] = {}
        if res.get('version', ('', None))[0] == 'ok':
            rc, txt = res['version'][1]
            if rc == 0 and txt.strip():
                out['zek'] = txt.strip().splitlines()[-1].strip()
        if res.get('packages', ('', None))[0] == 'ok':
            out['packages'] = res['packages'][1]
        if res.get('stats', ('', None))[0] == 'ok':
            rc, txt = res['stats'][1]
            if rc == 0:
                for line in txt.splitlines():
                    if '=' in line:
                        k, v = line.split('=', 1)
                        stats[k.strip()] = v.strip()
        rows = []
        if res.get('manifest', ('', None))[0] == 'ok':
            rc, txt = res['manifest'][1]
            if rc == 0:
                rows = parse_manifest_tsv(txt)
        rows.sort(key=lambda r: (r.get('backup_date') or '', r.get('package') or '', r.get('snapshot') or ''), reverse=True)
        out['manifest_count'] = len(rows)
        out['snapshots_list'] = rows[:500]
        def stat_int(key, fallback):
            if key in stats:
                try:
                    return int(float(stats[key]))
                except Exception:
                    pass
            return fallback
        out['backup_packages'] = stat_int('packages', len({r['package'] for r in rows}))
        out['snapshots'] = stat_int('snapshots', len(rows))
        out['damaged'] = stat_int('damaged', sum(1 for r in rows if r.get('state') != 'ok'))
        out['encrypted'] = stat_int('encrypted', sum(1 for r in rows if r.get('cipher')))
        out['total_bytes'] = stat_int('total_bytes', sum(int(r.get('size') or 0) for r in rows))
        out['latest_backup'] = stats.get('latest_backup') or max((r.get('backup_date') or '' for r in rows), default='')
        out['stats'] = stats
    with _jobs_lock:
        out['jobs'] = len(_jobs)
    return jsonify(out)

@app.get('/api/device/<serial>/snapshots')
def api_snapshots(serial):
    serial = clean_serial(serial)
    rc, out = zek_sync(serial, ['manifest'], timeout=30)
    if rc != 0:
        raise RuntimeError(out.strip() or f'zek manifest failed (exit {rc})')
    rows = parse_manifest_tsv(out)
    rows.sort(key=lambda r: (r.get('backup_date') or '', r.get('package') or '', r.get('snapshot') or ''), reverse=True)
    return jsonify({'rows': rows, 'count': len(rows), 'exit': rc})

@app.get('/api/device/<serial>/manifest.tsv')
def api_manifest_download(serial):
    serial = clean_serial(serial)
    rc, out = zek_sync(serial, ['manifest'], timeout=30)
    if rc != 0:
        abort(502, description=out.strip() or 'zek manifest failed')
    filename = f'zek-manifest-{sanitize(serial)}.tsv'
    return Response(out, mimetype='text/tab-separated-values',
                    headers={'Content-Disposition': f'attachment; filename="{filename}"'})

@app.get('/api/packages')
def api_packages():
    serial = clean_serial(request.args.get('serial') or first_serial())
    user = clean_user(request.args.get('user', '0'))
    system = request.args.get('system') == '1'
    refresh = request.args.get('refresh') == '1'
    pkgs = list_packages(serial, user, system, refresh)
    for p in pkgs:
        label = cached_label(serial, p['package'], user)
        p['label'] = label
        p.setdefault('label', None)
    return jsonify({'packages': pkgs, 'count': len(pkgs), 'system': system,
                    'warm': len(_warming)})

@app.get('/api/packages/meta')
def api_meta():
    serial = clean_serial(request.args.get('serial') or first_serial())
    user = clean_user(request.args.get('user', '0'))
    out = {}
    for lp in glob.glob(str(CACHE / 'labels' / f"{sanitize(serial)}__*@{sanitize(user)}.json")):
        try:
            name = Path(lp).stem.split('__', 1)[1].rsplit('@', 1)[0]
            d = json.loads(Path(lp).read_text())
            if d.get('label'):
                out[name] = d['label']
        except Exception:
            pass
    return jsonify({'labels': out, 'warming': len(_warming)})

@app.post('/api/warm')
def api_warm():
    f = request.get_json(silent=True) or {}
    serial = clean_serial(f.get('serial') or first_serial())
    user = clean_user(f.get('user', '0'))
    warm = []
    for p in (f.get('packages') or [])[:60]:
        try:
            warm.append(clean_pkg(p))
        except ValueError:
            continue
    schedule_warm(serial, warm, user)
    return jsonify({'queued': len(warm), 'warming': len(_warming)})

@app.get('/icon/<serial>/<pkg>.png')
def api_icon(serial, pkg):
    user = request.args.get('user', '0')
    if request.args.get('placeholder') == '1' or not PKG_RE.fullmatch(pkg or ''):
        resp = send_file(placeholder_path(serial, pkg, pkg), mimetype='image/png')
        resp.headers['Cache-Control'] = 'no-store'
        return resp
    ic, label = cached_icon_label(serial, pkg, user)
    if ic:
        resp = send_file(ic, mimetype='image/png')
        resp.headers['Cache-Control'] = 'public, max-age=86400'
        return resp
    schedule_warm(serial, [pkg], user)
    resp = send_file(placeholder_path(serial, pkg, label or pkg), mimetype='image/png')
    resp.headers['Cache-Control'] = 'no-store'
    return resp

@app.get('/api/device/<serial>/package/<pkg>')
def api_package(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    user = clean_user(request.args.get('user', '0'))
    pc = pc_snapshots(serial, pkg)
    if request.args.get('pc_only') == '1':
        return jsonify({'info': {'package': pkg, 'label': cached_label(serial, pkg, user) or pkg},
                        'snapshots': [], 'pc_snapshots': pc, 'inspect': '', 'partial': True})
    res = parallel_collect({
        'info': lambda: package_info(serial, pkg, user, timeout=20),
        'snapshots': lambda: list_snapshots(serial, pkg, timeout=25, with_meta=True),
    }, timeout=27)
    result: dict[str, Any] = {
        'info': {'package': pkg, 'label': cached_label(serial, pkg, user) or pkg},
        'snapshots': [], 'pc_snapshots': pc, 'inspect': '', 'partial': False,
    }
    warnings = []
    for key, (state, value) in res.items():
        if state == 'ok':
            if key == 'info':
                result['info'].update(value)
            else:
                result[key] = value
        elif state == 'err':
            warnings.append(f'{key}: {value}')
        else:
            warnings.append(f'{key}: timed out')
    _, label = cached_icon_label(serial, pkg, user)
    if label:
        result['info']['label'] = label
    if warnings:
        result['warnings'] = warnings
        result['partial'] = True
    return jsonify(result)

@app.get('/api/device/<serial>/package/<pkg>/snapshot/<snap>/inspect')
def api_snapshot_inspect(serial, pkg, snap):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    snap = clean_snap(snap)
    rc, out = zek_sync(serial, ['inspect', pkg, snap], timeout=90)
    return jsonify({'exit': rc, 'out': out})

@app.post('/api/device/<serial>/package/<pkg>/snapshot/<snap>/verify')
def api_snapshot_verify(serial, pkg, snap):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    snap = clean_snap(snap)
    f = request.get_json(silent=True) or {}
    secret = None
    if f.get('password') not in (None, ''):
        secret = prepare_secret(serial, f.get('password'))
    args = ['verify', pkg, snap]
    step = (zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial)
    j = start_job(f'verify {pkg}@{snap}', [step], cleanup=[secret] if secret else None)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/snapshot/<snap>/rename')
def api_snapshot_rename(serial, pkg, snap):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    snap = clean_snap(snap)
    f = request.get_json(silent=True) or {}
    new = clean_snap(f.get('new') or f.get('new_name'))
    if new == snap:
        raise ValueError('new name must differ from the current name')
    j = start_job(f'rename {pkg} {snap} → {new}',
                  [(zek_cmd(serial, ['rename', pkg, snap, new]), serial)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/backup')
def api_backup(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    f = request.get_json(silent=True) or {}
    args, enc, snap = build_backup_args([pkg], f, single=True)
    secret = None
    if enc == 'password':
        if not f.get('password'):
            raise ValueError('password is required for an encrypted backup')
        secret = prepare_secret(serial, f.get('password'))
    steps = [(zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial)]
    if as_bool(f.get('mirror')):
        steps.append(('mirror', serial, pkg, snap))
    j = start_job(f'backup {pkg}', steps, cleanup=[secret] if secret else None)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/restore')
def api_restore(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    f = request.get_json(silent=True) or {}
    from_pc = as_bool(f.get('from_pc'))
    if from_pc and not clean_snap(f.get('snapshot'), allow_empty=True):
        pcs = pc_snapshots(serial, pkg)
        if not pcs:
            raise ValueError('no PC snapshots for this package')
        f['snapshot'] = pcs[0]['name']
    args = build_restore_args(pkg, f)
    secret = None
    if f.get('password') not in (None, ''):
        secret = prepare_secret(serial, f.get('password'))
    steps = []
    if from_pc:
        snap = clean_snap(f.get('snapshot'))
        if not pc_path(serial, pkg, snap).is_dir():
            raise ValueError(f'PC snapshot not found: {pkg}/{snap}')
        steps.append(('push', serial, pkg, snap))
    steps.append((zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial))
    label = f'push+restore {pkg}@{f.get("snapshot")} (PC)' if from_pc else f'restore {pkg}'
    j = start_job(label, steps, cleanup=[secret] if secret else None)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/delete')
def api_delete(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    f = request.get_json(silent=True) or {}
    if as_bool(f.get('all')):
        args = ['delete', pkg, '--all']
    elif f.get('keep') not in (None, ''):
        keep = str(f.get('keep')).strip()
        if not re.fullmatch(r'\d+', keep):
            raise ValueError('keep must be a non-negative integer')
        args = ['delete', pkg, '--keep', keep]
    else:
        snap = clean_snap(f.get('snapshot'))
        args = ['delete', pkg, snap]
    j = start_job(f'delete {pkg}', [(zek_cmd(serial, args), serial)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/pull')
def api_pull(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    f = request.get_json(silent=True) or {}
    snap = clean_snap(f.get('snapshot'), allow_empty=True)
    j = start_job(f'pull {pkg}@{snap or "latest"} → PC',
                  [('mirror', serial, pkg, snap)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/pull-all')
def api_pull_all(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    j = start_job(f'pull all {pkg} → PC', [('mirror-all', serial, pkg)])
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/package/<pkg>/pc-delete')
def api_pc_delete(serial, pkg):
    serial = clean_serial(serial)
    pkg = clean_pkg(pkg)
    f = request.get_json(silent=True) or {}
    snap = clean_snap(f.get('snapshot'))
    base = (CACHE / 'pc_backups' / sanitize(serial) / sanitize(pkg)).resolve()
    p = pc_path(serial, pkg, snap)
    try:
        p.resolve().relative_to(base)
    except Exception:
        raise ValueError('invalid PC snapshot path')
    if not p.is_dir():
        raise ValueError(f'PC snapshot not found: {snap}')
    shutil.rmtree(p)
    return jsonify({'ok': True, 'deleted': snap})

@app.post('/api/bulk/backup')
def api_bulk_backup():
    f = request.get_json(silent=True) or {}
    serial = clean_serial(f.get('serial') or first_serial())
    raw = f.get('packages') or []
    if not isinstance(raw, list) or not raw:
        raise ValueError('packages required')
    pkgs = [clean_pkg(p) for p in raw]
    if len(set(pkgs)) != len(pkgs):
        raise ValueError('duplicate package in selection')
    args, enc, _ = build_backup_args(pkgs, f, single=len(pkgs) == 1)
    secret = None
    if enc == 'password':
        if not f.get('password'):
            raise ValueError('password is required for an encrypted backup')
        secret = prepare_secret(serial, f.get('password'))
    steps = [(zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial)]
    if as_bool(f.get('mirror')):
        for pkg in pkgs:
            steps.append(('mirror', serial, pkg, ''))
    j = start_job(f'bulk backup {len(pkgs)} packages', steps, cleanup=[secret] if secret else None)
    return jsonify({'job': j.id})

@app.post('/api/bulk/restore')
def api_bulk_restore():
    f = request.get_json(silent=True) or {}
    serial = clean_serial(f.get('serial') or first_serial())
    raw = f.get('packages') or []
    if not isinstance(raw, list) or not raw:
        raise ValueError('packages required')
    pkgs = [clean_pkg(p) for p in raw]
    from_pc = as_bool(f.get('from_pc'))
    secret = None
    if f.get('password') not in (None, ''):
        secret = prepare_secret(serial, f.get('password'))
    steps = []
    try:
        for pkg in pkgs:
            ff = dict(f)
            if from_pc:
                snap = clean_snap(ff.get('snapshot'), allow_empty=True)
                if not snap:
                    pcs = pc_snapshots(serial, pkg)
                    if not pcs:
                        raise ValueError(f'no PC snapshots for {pkg}')
                    snap = pcs[0]['name']
                    ff['snapshot'] = snap
                if not pc_path(serial, pkg, snap).is_dir():
                    raise ValueError(f'PC snapshot not found: {pkg}/{snap}')
                steps.append(('push', serial, pkg, snap))
            args = build_restore_args(pkg, ff)
            steps.append((zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial))
    except Exception:
        cleanup_secret(secret)
        raise
    j = start_job(f'bulk restore {len(pkgs)} packages', steps, cleanup=[secret] if secret else None)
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
    if not j:
        abort(404)
    return jsonify(j.to_dict(with_lines=True))

@app.delete('/api/jobs/<job_id>')
def api_job_delete(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
        if not j:
            abort(404)
        d = j.to_dict()
        if d['status'] in ('running', 'queued'):
            abort(409, description='stop the job before deleting it')
        _jobs.pop(job_id, None)
    try:
        j.meta_path.unlink(missing_ok=True)
    except Exception:
        pass
    try:
        j.log_path.unlink(missing_ok=True)
    except Exception:
        pass
    return jsonify({'ok': True})

@app.post('/api/jobs/<job_id>/cancel')
def api_job_cancel(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
    if not j:
        abort(404)
    ok = j.cancel()
    if ok:
        j.append('[webui] cancel requested')
    return jsonify({'ok': ok, 'job': j.to_dict()})

@app.get('/api/jobs/<job_id>/log')
def api_job_log(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
    if not j:
        abort(404)
    text = '\n'.join(j.to_dict(with_lines=True)['lines'])
    headers = {'Content-Disposition': f'attachment; filename="zek-job-{sanitize(job_id)}.log"'}
    return Response(text + ('\n' if text else ''), mimetype='text/plain', headers=headers)

@app.get('/api/jobs/<job_id>/stream')
def api_job_stream(job_id):
    with _jobs_lock:
        j = _jobs.get(job_id)
    if not j:
        abort(404)
    raw_start = request.headers.get('Last-Event-ID') or request.args.get('after') or '0'
    try:
        start = max(0, int(str(raw_start).strip()))
    except Exception:
        start = 0
    def gen():
        sent = start
        while True:
            with j.cond:
                while sent >= len(j.lines) and j.status not in ('succeeded', 'failed', 'cancelled'):
                    if not j.cond.wait(timeout=2.0):
                        break
                new_lines = j.lines[sent:]
                status = j.status
                exitcode = j.returncode
            for line in new_lines:
                sent += 1
                yield f"id: {sent}\ndata: {json.dumps({'line': line})}\n\n"
            if status in ('succeeded', 'failed', 'cancelled'):
                done = {'done': True, 'exit': exitcode, 'status': status}
                yield f"id: {sent}\ndata: {json.dumps(done)}\n\n"
                return
            if not new_lines:
                yield ': ping\n\n'
    return Response(gen(), mimetype='text/event-stream',
                    headers={'Cache-Control': 'no-cache', 'X-Accel-Buffering': 'no'})

@app.post('/api/device/<serial>/install-zek')
def api_install_zek(serial):
    serial = clean_serial(serial)
    j = start_job('install zek', [('install-zek', serial)])
    return jsonify({'job': j.id})

@app.get('/api/device/<serial>/doctor')
def api_doctor(serial):
    serial = clean_serial(serial)
    rc, out = zek_sync(serial, ['doctor'], timeout=120)
    return jsonify({'exit': rc, 'out': out})

@app.post('/api/device/<serial>/run')
def api_run(serial):
    serial = clean_serial(serial)
    f = request.get_json(silent=True) or {}
    raw_args = f.get('args')
    if isinstance(raw_args, str):
        args = shlex.split(raw_args)
    elif isinstance(raw_args, list):
        args = [str(a) for a in raw_args if str(a) != '']
    else:
        args = []
    if not args:
        raise ValueError('args required')
    if len(args) > 100 or any(len(a) > 500 for a in args):
        raise ValueError('command is too long')
    password = f.get('password')
    secret = None
    if password not in (None, '') and '--password-file' not in args and '--password-env' not in args:
        secret = prepare_secret(serial, password)
    cmd_args = args + (['--password-file', secret['remote_file']] if secret else [])
    if as_bool(f.get('async', False)):
        label = ' '.join(args[:6]) + (' …' if len(args) > 6 else '')
        j = start_job(label, [(zek_cmd(serial, cmd_args), serial)], cleanup=[secret] if secret else None)
        return jsonify({'job': j.id})
    try:
        timeout = int(f.get('timeout') or 300)
    except Exception:
        timeout = 300
    timeout = max(5, min(600, timeout))
    try:
        rc, out = zek_sync(serial, cmd_args, timeout=timeout)
    finally:
        cleanup_secret(secret)
    return jsonify({'exit': rc, 'out': out})

@app.get('/api/device/<serial>/special')
def api_special_list(serial):
    serial = clean_serial(serial)
    rc, out = zek_sync(serial, ['special', 'list'], timeout=120)
    snaps = []
    if rc == 0:
        for line in out.splitlines():
            if not line.strip():
                continue
            parts = line.split('\t')
            name = parts[0].strip()
            if not SNAP_RE.fullmatch(name):
                continue
            d: dict[str, Any] = {'name': name}
            if len(parts) >= 2:
                d['created'] = parts[1].strip()
            if len(parts) >= 3:
                d['included'] = parts[2].strip()
            if len(parts) >= 4:
                d['counts'] = parts[3].strip()
                for tok in parts[3].split():
                    if '=' in tok:
                        k, v = tok.split('=', 1)
                        d[k] = v
            snaps.append(d)
    return jsonify({'exit': rc, 'out': out, 'snapshots': snaps})

@app.post('/api/device/<serial>/special/backup')
def api_special_backup(serial):
    serial = clean_serial(serial)
    f = request.get_json(silent=True) or {}
    args, enc = build_special_backup_args(f)
    secret = None
    if enc == 'password':
        if not f.get('password'):
            raise ValueError('password is required for an encrypted special backup')
        secret = prepare_secret(serial, f.get('password'))
    j = start_job('special backup',
                  [(zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial)],
                  cleanup=[secret] if secret else None)
    return jsonify({'job': j.id})

@app.post('/api/device/<serial>/special/<action>')
def api_special_action(serial, action):
    serial = clean_serial(serial)
    if action not in ('restore', 'verify', 'delete'):
        abort(404)
    f = request.get_json(silent=True) or {}
    args = build_special_action_args(action, f)
    secret = None
    if action in ('restore', 'verify') and f.get('password') not in (None, ''):
        secret = prepare_secret(serial, f.get('password'))
    async_mode = as_bool(f.get('async', True))
    if async_mode:
        j = start_job(f'special {action}',
                      [(zek_cmd(serial, args, password_file=secret['remote_file'] if secret else None), serial)],
                      cleanup=[secret] if secret else None)
        return jsonify({'job': j.id})
    try:
        sync_args = args + (['--password-file', secret['remote_file']] if secret else [])
        rc, out = zek_sync(serial, sync_args, timeout=300)
    finally:
        cleanup_secret(secret)
    return jsonify({'exit': rc, 'out': out})

if __name__ == '__main__':
    load_jobs_from_disk()
    print(f'zek WebUI v3 on http://127.0.0.1:{PORT}  (adb: {ADB})')
    app.run(host='127.0.0.1', port=PORT, threaded=True)
