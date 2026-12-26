# zek WebUI v2

Modern browser frontend for the on-device `zek` CLI (see `../README.md`). Flask + vanilla
SPA. Drives `/data/adb/zek/bin/zek` over adb — nothing runs on the device beyond zek itself.

## Run
```sh
./webui.sh                  # http://127.0.0.1:8765
PORT=9000 ./webui.sh        # custom port
ADB=/path/to/adb ./webui.sh # custom adb
```
Deps: Python 3 + Flask + Pillow (`pacman -S python-flask python-pillow`, or pip).

## Pages
| Tab | What |
|---|---|
| Dashboard | stat cards (packages / snapshots / jobs / zek version), quick doctor/outdated/housekeeping, manifest, recent jobs |
| Packages | searchable grid with **app icons + human labels** (parsed from APKs, cached by fingerprint), version in drawer, filter chips (all/user/system/labeled), multi-select + bulk bar |
| Package drawer | dumpsys info (versionName/Code, SDKs, installer, uid), device snapshots + PC mirror, backup (+mirror), restore (device or PC), delete, pull→PC, inspect, verify |
| Jobs | persisted job history (survives restarts), **live log streaming over SSE**, click into any job |
| Special | SMS/call-log/wifi: backup / list / restore / verify / delete with `--no-*` toggles |
| Tools | doctor/manifest/outdated/housekeeping + raw `zek` command runner |

## Speed design (vs naive polling)
- Package list cached on disk; labels/icons cached by APK fingerprint (`size:mtime`)
- Label + icon warm-up uses a bounded 8-thread pool; UI polls `/api/packages/meta` and swaps labels in live
- Package drawer renders PC data immediately; device info, snapshots, and inspection run concurrently with bounded waits
- PC snapshot data and sibling properties are pulled concurrently into the snapshot directory
- APK metadata parsed in pure Python (`apkmeta.py`: binary manifest + resources.arsc) — no apktool/Java
- Icons served from cache with `Cache-Control: max-age=86400`; placeholder avatars generated on miss
- Job logs stream via Server-Sent Events (`/api/jobs/<id>/stream`) instead of polling; interrupted jobs are marked failed after restart instead of remaining permanently `running`

## API
```
GET  /api/devices                      {devices, serial, zek}
GET  /api/dashboard?serial=
GET  /api/packages?serial=&system=1&user=0&refresh=1
GET  /api/packages/meta?serial=        {labels:{pkg:label}, warming}
GET  /icon/<serial>/<pkg>.png
GET  /api/device/<serial>/package/<pkg>           detail: info + snapshots + pc + inspect
                                                 (`?pc_only=1` renders PC data without device calls)
POST /api/device/<serial>/package/<pkg>/backup    {compression, level, encrypt, password, no_keystore, apk_only, exclude_cache, mirror, snapshot_name}
POST /api/device/<serial>/package/<pkg>/restore   {snapshot, from_pc, apk_only, data_only, allow_downgrade, no_keystore, ...}
POST /api/device/<serial>/package/<pkg>/delete    {snapshot | all | keep}
POST /api/device/<serial>/package/<pkg>/pull      {snapshot} → PC mirror
POST /api/bulk/backup  {serial, packages[], ...opts}
POST /api/bulk/restore {serial, packages[], snapshot?}
GET  /api/jobs                         recent jobs
GET  /api/jobs/<id>                    one job + lines
GET  /api/jobs/<id>/stream             SSE: {line} … {done, exit}
GET  /api/device/<serial>/doctor
POST /api/device/<serial>/run          {args, async?, password?}
GET  /api/device/<serial>/special
POST /api/device/<serial>/special/backup   {what, snapshot_name, compression, encrypt}
POST /api/device/<serial>/special/(restore|verify|delete)
```

## Storage
All state under `cache/`: `packages/` (list cache), `labels/`, `icons/`, `apks/` (pulled base.apks for metadata), `jobs/` (history), `pc_backups/<serial>/<pkg>/<snapshot>/` (PC mirror). Delete `cache/` to reset.
