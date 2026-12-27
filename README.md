<p align="center">
  <img src="docs/assets/banner.png" alt="zek — rooted Android backup and restore" width="100%">
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="docs/assets/badge-version.png" alt="version 0.5.1" height="24"></a>
  <a href="docs/testing.md"><img src="docs/assets/badge-android.png" alt="Android 8.0–16" height="24"></a>
  <a href="webui/README.md"><img src="docs/assets/badge-webui.png" alt="WebUI included" height="24"></a>
  <a href="INSTALL.md"><img src="docs/assets/badge-root.png" alt="root required" height="24"></a>
  <a href="LICENSE"><img src="docs/assets/badge-license.png" alt="Apache-2.0" height="24"></a>
</p>

**Rooted Android backup & restore — fast CLI + small, simple WebUI.**

```sh
su 0 ./zek.sh install          # install on rooted device
./webui/webui.sh               # open http://127.0.0.1:8765
```

<details>
<summary><strong>🚀 Quick start &amp; install</strong></summary>

**Requirements:** rooted Android 8.0–16 (API 26–36), root shell (`su`), system `toybox`.
Host install/WebUI needs `adb`; WebUI needs Python 3 + Flask + Pillow.
More: [INSTALL.md](INSTALL.md) · [DEPENDENCIES.md](DEPENDENCIES.md)

| Where | Command |
| --- | --- |
| On device (root shell) | `su 0 ./zek.sh install` |
| From host with adb | `./zek.sh install` |
| Rebuild engine + install | `./zek.sh build-install` |
| Check install | `adb shell su 0 '/data/adb/zek/bin/zek doctor'` |
| Engine self-test | `adb shell su 0 '/data/adb/zek/bin/zek selftest'` |
| Small WebUI (host) | `./webui/webui.sh` → `http://127.0.0.1:8765` |

The CLI installs to `/data/adb/zek/` (fallback `/data/local/tmp/zek/`). Snapshots default to
`/sdcard/zek`; if that storage is locked, zek falls back to `/data/local/tmp/zek` and says so.

```sh
zek backup com.example.app
zek snapshots com.example.app --long
zek verify com.example.app
zek restore com.example.app
```

</details>

<details>
<summary><strong>🎯 What zek does</strong></summary>

| | |
| --- | --- |
| 📦 **Complete app snapshots** | Base + split APKs, internal data, device-protected data, `Android/data`, `Android/obb`, `Android/media`, Android Keystore, permissions, installer attribution and SSAID replay. |
| 🔑 **Cross-device restore** | Keystore1/keystore2 migration, `EncryptedSharedPreferences` re-wrapping, `*.zek-foreign-key` preservation, conservative keystore modes and `--skip-path` for device-bound state. |
| 🧊 **No extra device binaries** | Bundled headless engine handles gzip, zstd, AES-256-GCM and keystore SQLite; no `openssl`, `zstd`, `sqlite3` or BusyBox needed. |
| 📱 **Device state** | `zek special` backs up SMS/MMS, call log and Wi-Fi networks under `_special/`. |
| 🧹 **Root maintenance** | `outdated`, `housekeeping`, `manifest`, `stats`, `rename`, `verify`, `selftest`. |
| 🖥️ **Small, simple WebUI** | Local browser UI over adb: packages, snapshots, PC mirrors, jobs, live logs, special backups and every advanced option. |
| 🤖 **Root-manager neutral** | Magisk, KernelSU or Superuser; POSIX shell only. |
| 📱 **Android 8.0–16** | 60-check suite passes on API 26, 28, 29, 30, 31, 33, 35 and 36, plus real arm64 devices. |

</details>

<details>
<summary><strong>🖥️ Small, simple WebUI</strong></summary>

<p align="center">
  <img src="docs/assets/webui-preview.png" alt="zek WebUI preview" width="100%">
</p>

```sh
./webui/webui.sh                    # http://127.0.0.1:8765
PORT=9000 ./webui/webui.sh          # custom port
ADB=/usr/bin/adb ./webui/webui.sh   # custom adb binary
ZEKWEB_CACHE=/path ./webui/webui.sh # custom host cache directory
```

| Page | Highlights |
| --- | --- |
| **Dashboard** | Stats, quick doctor/selftest/stats/outdated/housekeeping, recent snapshots and jobs, manifest download. |
| **Packages** | Icon/label grid, filters, sorting, multi-select bulk backup/restore. |
| **Snapshots** | Manifest browser with search/state filter; open any row to inspect a package. |
| **Package drawer** | Device facts, snapshot metadata cards, PC mirror cards, backup/restore/verify/inspect/rename/pull/delete. |
| **Jobs** | Persisted history, resumable SSE log, cancel, delete, log download. |
| **Special** | SMS/call log/Wi-Fi backup, counts, restore toggles, verify/delete. |
| **Tools** | Diagnostics, install/update zek on device, raw zek runner, payload info. |

**Advanced options:** backup/restore/special modals cover the full CLI option set with presets
(full, APK only, data only, fast zstd + no cache, encrypted, banking-friendly restore). Bulk
backup/restore applies the same options across selected packages and can push from PC mirrors.

**Security & reliability:** passwords go through a private 0600 temp file and `--password-file`,
never command lines/logs/metadata; server-side input validation returns JSON errors; PC pulls stage
and atomically replace snapshots; job logs resume from `Last-Event-ID`.

Details, API and security notes: [webui/README.md](webui/README.md)

</details>

<details>
<summary><strong>🧰 CLI commands</strong></summary>

| Command | What it does |
| --- | --- |
| `zek list [--user N] [--system]` | List packages. |
| `zek snapshots <package> [--long]` | Snapshots newest first; `--long` adds TSV metadata. |
| `zek inspect <package> [snapshot]` | Metadata and archive listing. |
| `zek verify <package> [snapshot]` | Decode archives, check APK zips and SDK/ABI compatibility. |
| `zek backup <package>... [options]` | Create snapshots; `--all` backs up every visible package. |
| `zek restore <package> [snapshot] [options]` | Install APK, restore data buckets, permissions, identity and keystore. |
| `zek delete <package> [snapshot] [--keep N \| --all]` | Remove snapshots. |
| `zek rename <package> <old> <new>` | Atomically rename snapshot + metadata. |
| `zek special backup\|list\|restore\|verify\|delete` | SMS/MMS, call log and Wi-Fi device state. |
| `zek outdated [--all-installed]` | Compare newest snapshots with installed versions; exits 1 when outdated. |
| `zek housekeeping [--keep N] [--dry-run] [--clean-damaged]` | Inventory, retention and damaged-snapshot quarantine. |
| `zek manifest` | Every snapshot's metadata as one TSV stream. |
| `zek stats` | Backup-root summary. |
| `zek doctor` / `zek selftest` | Environment check / engine crypto-zstd-keystore self-test. |
| `zek trace <package> [options]` | Forensic trace of a run. |

Options are validated per command: an option given to the wrong command fails instead of being
ignored.

</details>

<details>
<summary><strong>⚙️ Options reference</strong></summary>

<details>
<summary><b>Common</b></summary>

| Option | Meaning |
| --- | --- |
| `--root DIR` | Backup root (default `/sdcard/zek`); falls back to `/data/local/tmp/zek` if locked. |
| `--user N` | Android user/profile id, default `0`. |
| `--password-file FILE` / `--password-env NAME` | Encryption password source (`ZK_PASSWORD` and legacy `ZEK_UI_PASSWORD` also work). |
| `--trace-state` / `--no-trace-state` | Write or skip forensic trace. |

</details>

<details>
<summary><b>Backup</b></summary>

| Option | Meaning |
| --- | --- |
| `--all`, `--system`, `--file LIST`, `--all-users` | Batch selection: all packages, include system apps, package list file, every Android user. |
| `--snapshot-name NAME` | Manual snapshot directory name. |
| `--compression gz\|zst\|none`, `--level N` | Compression and level (`1..9` gz, `1..22` zstd). |
| `--encrypt none\|password` | AES-256-GCM for data archives (APKs stay raw). |
| `--exclude-cache`, `--exclude PATH` | Drop cache/code_cache or a relative path/glob (repeatable). |
| `--apk-only`, `--no-apk` | Only APKs, or skip APKs. |
| `--no-data`, `--no-device-protected`, `--no-external`, `--no-obb`, `--no-media` | Skip a bucket. |
| `--keystore`, `--no-keystore` | Include (default) or skip keystore data. |
| `--package-data-states`, `--force` | Package-state note, overwrite existing snapshot. |

</details>

<details>
<summary><b>Restore</b></summary>

| Option | Meaning |
| --- | --- |
| `--snapshot-name NAME`, `--apk-snapshot`, `--data-snapshot`, `--apk-dir DIR` | Choose snapshot(s) or local APK directory. |
| `--apk-only`, `--data-only`, `--no-apk`, `--no-data` | Restore only one side or skip a side. |
| `--no-device-protected`, `--no-external`, `--no-obb`, `--no-media` | Skip a bucket. |
| `--keystore`, `--keystore-force`, `--no-keystore` | Keystore restore mode. |
| `--keystore-if-uid-match`, `--keystore-if-same-instance` | Conservative keystore imports. |
| `--keep-encrypted-prefs` | Leave encrypted prefs untouched (no re-wrap). |
| `--skip-path PATH` | Rename matching restored paths to `*.zek-skipped` (repeatable, globs). |
| `--allow-downgrade`, `--no-permissions` | Allow lower versionCode; skip permission grants. |
| `--restore-ssaid`, `--restore-uid`, `--spoof-playstore` | Best-effort identity/installer replay. |
| `--compat-datastore-snapshot NAME` | Replay `files/datastore` from another snapshot. |

</details>

<details>
<summary><b>Special &amp; maintenance</b></summary>

| Command / option | Meaning |
| --- | --- |
| `special backup [--what sms,calllogs,wifi\|all] [--snapshot-name] [--compression] [--encrypt] [--force]` | Archive selected device state under `_special/`. |
| `special restore [snapshot] [--no-sms] [--no-calllogs] [--no-wifi] [--user N]` | Copy databases back, inject Wi-Fi and verify readback. |
| `special verify [snapshot]` / `special delete <snapshot> \| --keep N \| --all` | Verify or remove special snapshots. |
| `outdated [--user N] [--all-installed]` | Version drift report; `--all-installed` adds never-backed-up packages. |
| `housekeeping [--keep N] [--dry-run] [--clean-damaged]` | Retention and damaged snapshot quarantine (`*.zek-damaged`). |
| `snapshots --long`, `rename`, `manifest`, `stats`, `doctor`, `selftest` | Listing, maintenance and diagnostics. |

</details>

</details>

<details>
<summary><strong>🔐 Keystore &amp; banking apps</strong></summary>

- Both keystore layouts travel: keystore1 files and keystore2 SQLite rows, with namespace remap
  across UID changes and `EncryptedSharedPreferences` re-wrapping.
- Files no imported key can reach are kept as `*.zek-foreign-key`; `--skip-path` sets aside
  device-bound state as `*.zek-skipped`.
- Restore options: `--keystore-if-uid-match`, `--keystore-if-same-instance`,
  `--keep-encrypted-prefs`, `--skip-path`.
- **Server-side limits remain:** banking apps can still enforce device registration limits,
  Play Integrity/attestation, root detection and hardware-backed key attestation. Restore is
  data/APK migration, not a bypass.
- Tested: five real banking apps passed APK-only and full backup, `inspect` and `verify` in a
  scratch root (backup/verify only, never a live restore).

Details: [docs/keystore.md](docs/keystore.md)

</details>

<details>
<summary><strong>📱 Compatibility &amp; testing</strong></summary>

Current release: **0.5.1** · Android **8.0–16 (API 26–36)** · `tests/run-tests.sh`: **60/60**

| Android | API | Target | Result |
| --- | --- | --- | --- |
| 8.0 | 26 | AOSP x86_64 emulator (KVM) | 60/60 |
| 9 | 28 | AOSP x86_64 emulator (KVM) | 60/60 |
| 10 | 29 | AOSP x86_64 emulator (KVM) | 60/60 |
| 11 | 30 | AOSP x86_64 emulator (KVM) | 60/60 |
| 12 | 31 | AOSP x86_64 emulator (KVM) | 60/60 |
| 13 | 33 | AOSP x86_64 emulator (KVM) | 60/60 |
| 14 | 34 | Rooted arm64-v8a tablet | 60/60 |
| 15 | 35 | AOSP x86_64 emulator (KVM) | 60/60 |
| 16 | 36 | AOSP x86_64 emulator (KVM) + rooted arm64-v8a phone | 60/60 |

- **WebUI v3:** 39/39 browser checks (views, modals/presets, special lifecycle, jobs
  cancel/delete/log, SSE replay/resume, mobile layout, zero JS errors).
- **Banking apps:** five real apps (min SDK 27–32, target 36; four arm64-only, one multi-ABI)
  passed APK-only + full backup, `inspect` and `verify` in a scratch root.
- **Compatibility work in 0.5.1:** no `awk` requirement, `gzip -d -c`, `dd` magic checks,
  zstd-jni `assumeLoaded` for Android 8/9, and inside-target restore staging for Android 10
  SELinux.

Full matrix and notes: [docs/testing.md](docs/testing.md)

</details>

<details>
<summary><strong>🏗️ How it works</strong></summary>

```mermaid
flowchart LR
  UI["Small WebUI<br/>host browser"] --> ADB["adb"]
  ADB --> CLI["zek CLI<br/>bin/zek + lib/*.sh"]
  CLI --> ENG["Headless engine<br/>zek-headless.apk"]
  CLI --> SNAP["Snapshots<br/>/sdcard/zek"]
  ENG --> AND["Android APIs<br/>PackageManager · Keystore"]
  ENG --> CODEC["gzip · zstd · AES-256-GCM"]
  CLI --> DEV["App APKs + data buckets"]
```

- **Shell CLI** orchestrates tar/extract, restore staging, ownership/SELinux repair,
  permissions, identity replay and diagnostics.
- **Headless engine** (Kotlin, started via `app_process`) owns PackageManager/Keystore facts,
  snapshot metadata, APK installation, codecs and encryption.
- **Restore order:** read metadata → install APKs → stage/extract data inside target → repair
  ownership/SELinux → permissions → keystore merge. Failed extraction leaves old data intact.
- **Snapshot format:** stable JSON metadata, `<timestamp>-user_<id>` directories and
  `.properties` files remain readable across versions.

Architecture details: [docs/architecture.md](docs/architecture.md)

</details>

<details>
<summary><strong>⚡ Performance</strong></summary>

| Workload | Time |
| --- | --- |
| 105 MB APK banking-app backup (all data + keystore), Android 16 | **7.7 s** |
| Restore over existing install, Android 16 | **10.1 s** |
| Small-app backup, Android 16 | **5.8 s** |
| Same class of app backup / restore, Android 13 container | **3.0–3.4 s / 2.6 s** |

Engine calls are batched, system `tar`/`gzip`/`zstd` move bytes, buckets run concurrently, and
restore skips APK reinstall when files are byte-identical. Full log:
[docs/speed.md](docs/speed.md)

</details>

<details>
<summary><strong>🧪 Build, test &amp; repo layout</strong></summary>

```sh
cd engine-source && ./build-runtime.sh    # rebuild runtime/zek-headless.apk (SDK + JDK 17)
cd .. && ./zek.sh zip                     # distributable archive at ../zek-root.zip

# On-device 60-check suite
adb shell 'mkdir -p /data/local/tmp/zek-src/tests'
adb push tests/run-tests.sh /data/local/tmp/zek-src/tests/run-tests.sh
adb shell 'su 0 sh /data/local/tmp/zek-src/tests/run-tests.sh com.example.app'

# Every-flag matrix (set ZK_BIG_APP to an installed app with real data)
adb shell 'su 0 ZK_BIG_APP=com.example.app sh /data/local/tmp/zek-src/tests/flag-matrix.sh'

# Host Android 8–16 emulator matrix (API 26/28/29/30/31/33/35/36)
tests/emulator-matrix.sh
```

<details>
<summary><b>Repository layout</b></summary>

```text
bin/zek                CLI entry point
lib/                   12 POSIX shell modules (backup, restore, special, reports, ...)
runtime/               built headless engine payload (tracked)
engine-source/         Kotlin/Android engine source
webui/                 Flask WebUI v3: app.py, SPA static/, templates/, README.md
tests/                 60-check suite, flag matrix, emulator matrix, fixture app builder
docs/                  architecture, keystore, testing, speed + README images
zek.sh                 build / install / build-install / zip helper
INSTALL.md · DEPENDENCIES.md · CONTRIBUTING.md · CHANGELOG.md · LICENSE · NOTICE
```

</details>

</details>

<details>
<summary><strong>🛡️ Privacy &amp; local data</strong></summary>

- Device snapshots stay on the device; PC mirrors, pulled APKs, labels/icons, job history/logs
  and temporary secrets stay under `webui/cache/` on the host.
- `.gitignore` excludes `webui/cache/`, `webui/*.log`, `__pycache__/`, generated test APK/idsig,
  and local backup/credential directories; `zek.sh zip` excludes them from release archives too.
- Never commit device snapshots, app data, account JSON, passwords, tokens or device identifiers.

</details>

<details>
<summary><strong>📚 Docs &amp; license</strong></summary>

- [INSTALL.md](INSTALL.md) — device/host install, first backup, moving devices
- [DEPENDENCIES.md](DEPENDENCIES.md) — requirements
- [CONTRIBUTING.md](CONTRIBUTING.md) — build/test/style rules
- [docs/architecture.md](docs/architecture.md) · [docs/keystore.md](docs/keystore.md) ·
  [docs/testing.md](docs/testing.md) · [docs/speed.md](docs/speed.md)
- [webui/README.md](webui/README.md) — WebUI pages, options, security, REST API
- [CHANGELOG.md](CHANGELOG.md) — release notes (current: **0.5.1**)

**License:** Apache-2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE). Every source file is
original work; the snapshot metadata layout is a stable data contract across versions.

</details>

<p align="center"><sub>zek 0.5.1 · rooted Android backup &amp; restore · CLI + small, simple WebUI</sub></p>
