# zek WebUI v3

Small, simple local browser frontend included with `zek` (see `../README.md`). Flask + vanilla SPA.
Drives `/data/adb/zek/bin/zek` over adb — nothing runs on the device beyond zek itself.

## Run

```sh
./webui.sh                  # http://127.0.0.1:8765
PORT=9000 ./webui.sh        # custom port
ADB=/path/to/adb ./webui.sh # custom adb
ZEKWEB_CACHE=/path ./webui.sh   # custom host cache directory
```

Deps: Python 3 + Flask + Pillow (`pacman -S python-flask python-pillow`, or pip).

Root commands auto-detect the working style: direct when `adb shell` is already root (emulator
`adb root` / eng builds), `su -c` on Magisk devices where `su 0` drops PATH, and `su 0` as the fallback.

## Pages

| Tab | What |
|---|---|
| Dashboard | stat cards (installed apps, snapshots, backup size, jobs, zek version), quick doctor/selftest/stats/outdated/housekeeping, recent snapshots table, recent jobs, manifest download |
| Packages | full package grid with app icons + human labels (parsed from APKs, cached by fingerprint), filter chips with counts (all/user/system/labeled), sorting, multi-select bulk backup/restore |
| Snapshots | manifest-based table of every snapshot (package, snapshot, state, version, date, size, parts), search + state filter, manifest TSV download, click any row to open the package drawer |
| Package drawer | dumpsys facts (version, SDKs, uid, installer, enabled, install/update time, paths), device snapshots with metadata cards, PC mirror cards, backup (+PC mirror), pull all → PC, per-snapshot restore/verify/inspect/rename/pull/delete, PC restore/push/delete |
| Jobs | persisted history, live resumable SSE log (event ids + Last-Event-ID), cancel running/queued jobs, delete finished jobs, log download; job view shows status and exit code |
| Special | SMS/call-log/Wi-Fi backup with `--what` selection, compression, encryption, user, force; snapshot list with counts; restore toggles (`--no-sms`/`--no-calllogs`/`--no-wifi`), verify, delete one/keep N/all |
| Tools | doctor, selftest, stats, manifest, outdated (`--all-installed`), housekeeping (`--keep`, `--dry-run`, `--clean-damaged`), Install zek (pushes `bin/zek`, `lib/*.sh`, `runtime/zek-headless.apk` and runs selftest), raw zek command runner (sync or background job, optional password temp file), About/payload info |

### Advanced option coverage

- **Backup**: compression (`gz`/`zst`/`none`), level validation, encrypted backups with password
  confirmation, snapshot name, user, mirror to PC, force, all users, APK/data/device-protected/
  external/OBB/media/keystore bucket toggles, apk-only, exclude cache, exclude paths (one per line,
  relative + globs), package-data-states note, forensic trace toggle.
- **Restore**: full/apk-only/data-only mode, bucket toggles, keystore mode
  (default/force/uid-match/same-instance/none), keep encrypted prefs, APK/data snapshot mixing,
  APK directory, compat datastore snapshot, skip paths, allow downgrade, permissions, SSAID/UID
  identity replay, Play Store installer spoofing, trace toggle, encryption password.
- **Bulk backup/restore**: the same option sets apply to all selected packages; bulk restore can
  push from the PC mirror (latest PC snapshot per package or one named snapshot).
- **Special**: full source selection, compression, encryption, user, force; restore/verify/delete
  only send flags each command actually accepts.

### Security & reliability

- Passwords are never placed in shell command lines, job metadata or logs. The WebUI writes the
  password to a private temp file on the device, passes `--password-file`, removes the device
  directory and host file when the job finishes or is cancelled, and sweeps stale host secrets.
- All package/snapshot/user/path inputs are validated server-side; invalid input returns JSON
  `400` errors instead of reaching the shell. API errors are JSON `{error: ...}`.
- Dashboard/package reads run concurrently in bounded per-request pools; the package detail
  endpoint returns metadata and snapshot cards without blocking on the large `inspect` listing
  (inspect is fetched on demand per snapshot).
- PC snapshot pulls stage into a temporary directory, pull the sibling metadata when present, and
  atomically replace the local snapshot; PC pushes clean the remote snapshot directory and metadata
  first so stale files never mix into a restore.
- Job logs stream with SSE event ids so reconnects resume from the last line; interrupted jobs are
  marked failed with a persisted log note after a server restart.

## API

```
GET  /api/about                                  host payload versions, size, sha256, paths
GET  /api/devices                                {devices, serial, zek}
GET  /api/dashboard?serial=                      stat cards + snapshot rows + jobs count
GET  /api/device/<serial>/snapshots              manifest rows (TSV parsed to JSON)
GET  /api/device/<serial>/manifest.tsv           manifest TSV download
GET  /api/packages?serial=&system=1&user=0&refresh=1
GET  /api/packages/meta?serial=                  {labels:{pkg:label}, warming}
POST /api/warm                                   {serial, packages[], user?}
GET  /icon/<serial>/<pkg>.png
GET  /api/device/<serial>/package/<pkg>          detail: info + snapshot metadata + PC snapshots
                                                 (`?pc_only=1` returns PC data without device calls)
POST /api/device/<serial>/package/<pkg>/backup   full backup options (see app.py build_backup_args)
POST /api/device/<serial>/package/<pkg>/restore  full restore options (see build_restore_args)
POST /api/device/<serial>/package/<pkg>/delete   {snapshot | all | keep}
POST /api/device/<serial>/package/<pkg>/pull     {snapshot?} → PC mirror (newest if empty)
POST /api/device/<serial>/package/<pkg>/pull-all mirror every device snapshot to PC
POST /api/device/<serial>/package/<pkg>/pc-delete {snapshot} delete a PC mirror snapshot
GET  /api/device/<serial>/package/<pkg>/snapshot/<snap>/inspect
POST /api/device/<serial>/package/<pkg>/snapshot/<snap>/verify   {password?} → job
POST /api/device/<serial>/package/<pkg>/snapshot/<snap>/rename   {new} → job
POST /api/bulk/backup  {serial, packages[], ...opts}
POST /api/bulk/restore {serial, packages[], ...opts}
GET  /api/jobs                           recent jobs
GET  /api/jobs/<id>                      one job + lines
GET  /api/jobs/<id>/stream?after=N       SSE: id/data events {line} … {done, exit, status};
                                         resumable with Last-Event-ID
POST /api/jobs/<id>/cancel               cancel running/queued job
DELETE /api/jobs/<id>                    delete finished job + log
GET  /api/jobs/<id>/log                  download job log
GET  /api/device/<serial>/doctor
POST /api/device/<serial>/install-zek    install/update zek + run selftest (job) → {job}
POST /api/device/<serial>/run            {args, async?, password?, timeout?}
GET  /api/device/<serial>/special        special snapshots + counts
POST /api/device/<serial>/special/backup {what, snapshot_name, compression, encrypt, password, user, force}
POST /api/device/<serial>/special/(restore|verify|delete)
```

## Storage

All state under `cache/`: `packages/` (list cache), `labels/`, `icons/`, `apks/` (pulled base.apks
for metadata), `jobs/` (history + logs), `secrets/` (short-lived password files, 0600),
`pc_backups/<serial>/<pkg>/<snapshot>/` (PC mirror), `manifest/` (reserved). `cache/`, `webui.log`
and `__pycache__/` are ignored by git and stay local; delete `cache/` to reset.
