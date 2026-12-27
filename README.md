# zek

Rooted Android backup & restore toolkit — fast CLI + small, simple local WebUI.

![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)
![Android 8.0–16](https://img.shields.io/badge/Android-8.0%E2%80%9316-green.svg)
![Root required](https://img.shields.io/badge/root-required-orange.svg)
![Version 0.5.1](https://img.shields.io/badge/version-0.5.1-blue.svg)
![WebUI included](https://img.shields.io/badge/WebUI-included-purple.svg)

`zek` backs up and restores apps on a rooted Android device: base and split APKs, internal data,
device-protected data, `Android/data`, `Android/obb`, `Android/media` and Android Keystore state.
The device side is a lightweight root-shell tool — no background service, no extra daemon and no
third-party binaries on the device. On the host, a **small, simple WebUI** is included: launch one
command, open the local browser page, and drive the CLI over adb without remembering flags.

- **Root-manager neutral.** Any real `su` root shell works: Magisk, KernelSU or Superuser.
  BusyBox is not required; system `toybox` is enough.
- **Complete app snapshots.** APKs, all data buckets, keystore rows/files, encrypted-preference
  sidecars, permissions, installer attribution and SSAID replay.
- **Cross-device aware.** Keystore layouts and `EncryptedSharedPreferences` are carried across
  devices; conservative restore modes are available when an app is bound to specific hardware.
- **No extra device binaries.** gzip, zstd, AES-256-GCM and keystore SQLite work are handled by the
  bundled headless engine (`runtime/zek-headless.apk`).
- **Device-state backups.** `zek special` archives SMS/MMS, call log and Wi-Fi configuration.
- **Backup-root maintenance.** `outdated`, `housekeeping`, `manifest`, `stats`, `rename` and
  `selftest` keep large snapshot collections manageable and auditable.
- **Small, simple WebUI included.** Local Flask SPA with live jobs, resumable logs, PC mirrors
  and full access to advanced backup/restore/special options — no app to install on the device.
- **Android 8.0–16 tested.** The 60-check suite passes on emulators from API 26 through API 36 and
  on real arm64 devices running Android 14 and Android 16.
- **Stable snapshot format.** Fixed metadata field names, `<timestamp>-user_<id>` directories and
  `.properties` placement keep snapshots readable across versions.

**Contents:** [Quick start](#quick-start) · [Install](#install) · [Usage](#usage) ·
[Options](#options) · [WebUI](#webui) · [How it works](#how-it-works) ·
[Compatibility & testing](#compatibility--testing) · [Privacy & local data](#privacy--local-data) ·
[Repository layout](#repository-layout) · [Building](#building) · [Tests](#tests) ·
[Documentation](#documentation) · [License](#license)

## Quick start

Requirements: a rooted Android 8.0+ device (API 26–36) and root shell access. For host installs
and the WebUI, `adb` is also needed on the host. Full details: [INSTALL.md](INSTALL.md) and
[DEPENDENCIES.md](DEPENDENCIES.md).

```sh
# On the device, as root
su 0 ./zek.sh install
su 0 /data/adb/zek/bin/zek doctor
su 0 /data/adb/zek/bin/zek selftest

# Or from a host with adb
./zek.sh install
adb shell su 0 '/data/adb/zek/bin/zek version'

# Small, simple WebUI (local browser UI on the host)
./webui/webui.sh                    # open http://127.0.0.1:8765
```

Typical CLI backup flow:

```sh
zek backup com.example.app
zek snapshots com.example.app --long
zek verify com.example.app
zek restore com.example.app
```

Or do the same from the WebUI: pick a package → **Backup** or **Restore** → choose options or a
preset → follow the live job log.

## Install

### On the device

From a root shell in the unpacked source directory:

```sh
su 0 ./zek.sh install [TARGET_PATH]
```

The CLI and its 12 shell modules install to `/data/adb/zek/` and the engine payload to
`/data/adb/zek/.runtime/zek-headless.apk`. If `/data/adb` is unavailable, the installer falls back
to `/data/local/tmp/zek/bin/zek`. Snapshots default to `/sdcard/zek`.

### From a host with adb

```sh
./zek.sh install          # install the prebuilt payload
./zek.sh build-install    # rebuild the engine, then install
```

Some root shells do not include `/data/adb/zek/bin` in `PATH`; use the absolute path:

```sh
adb shell su 0 '/data/adb/zek/bin/zek help'
```

### WebUI (included, small and simple)

The WebUI is part of zek, not a separate app; it runs locally on the host and talks to the device
over adb.

```sh
./webui/webui.sh                    # http://127.0.0.1:8765
PORT=9000 ./webui/webui.sh          # custom port
ADB=/usr/bin/adb ./webui/webui.sh   # custom adb binary
ZEKWEB_CACHE=/path ./webui/webui.sh # custom host cache directory
```

The WebUI requires Python 3 with Flask and Pillow. See [webui/README.md](webui/README.md) for
pages, advanced option coverage, security notes and the REST API.

## Usage

```text
zek help
zek version
zek list [--user N] [--system]
zek snapshots <package> [--long]
zek inspect <package> [snapshot]
zek verify <package> [snapshot]
zek backup <package>... [options]
zek restore <package> [snapshot] [options]
zek delete <package> [snapshot] [--keep N | --all]
zek rename <package> <old> <new>
zek special backup|list|restore|verify|delete [options]
zek outdated [--user N] [--all-installed]
zek housekeeping [--keep N] [--dry-run] [--clean-damaged]
zek manifest
zek stats
zek doctor
zek selftest
zek trace <package> [options]
```

| Command | What it does |
| --- | --- |
| `list` | List installed packages for a user; `--system` includes system apps. |
| `snapshots` | List a package's snapshots newest first; `--long` adds a TSV table (date, version, size, compression, cipher, parts, state). |
| `inspect` | Show snapshot metadata and archive file listing. |
| `verify` | Decode every archive through the engine, check APK validity and compare APK SDK/ABI requirements with the device. |
| `backup` | Snapshot one or more packages, or every package with `--all`. |
| `restore` | Install the APK, restore data buckets, repair ownership/SELinux, permissions, identity state and keystore. |
| `delete` | Delete one snapshot, keep the newest N, or delete all snapshots of a package. |
| `rename` | Atomically rename a snapshot directory and its metadata file. |
| `special` | Back up, verify, restore or delete SMS/MMS, call-log and Wi-Fi device state under `_special/`. |
| `outdated` | Compare each package's newest snapshot with the installed version; exits 1 when anything is outdated. `--all-installed` also reports never-backed-up packages. |
| `housekeeping` | Inventory the whole root, apply a retention limit and set damaged snapshots aside as `*.zek-damaged`. |
| `manifest` | Emit every snapshot's metadata as one TSV stream (audit record). |
| `stats` | Summarize the backup root: package roots, snapshots, damaged/encrypted counts, bytes, largest snapshot, latest backup. |
| `doctor` | One-pass environment check: root, engine, crypto, zstd, keystore, tools, backup root, SDK/ABI and special sources. |
| `selftest` | Run engine AES-GCM, zstd and keystore-merge round trips; prints `RESULT: ok` on the current ROM. |
| `trace` | Write a forensic record of what a backup/restore saw. |

Options are validated per command: giving a backup-only option to `restore`, or an unknown command,
fails instead of being silently ignored.

## Options

### Common options

| Option | Meaning |
| --- | --- |
| `--root DIR` | Backup root, default `/sdcard/zek`. If that storage is locked after boot, zek falls back to device-encrypted `/data/local/tmp/zek` and reports it; restore prefers whichever root holds the snapshots. |
| `--user N` | Android user/profile id, default `0`. |
| `--password-file FILE` | Read the encryption password from a file. |
| `--password-env NAME` | Read the encryption password from an environment variable. |
| `--trace-state`, `--no-trace-state` | Write or skip the forensic trace for a backup/restore. |

Passwords can also be supplied through `ZK_PASSWORD`; legacy `ZEK_UI_PASSWORD` is accepted as a
fallback. APK files are never encrypted by `--encrypt`; data archives use AES-256-GCM.

### Backup options

| Option | Meaning |
| --- | --- |
| `--all`, `--system` | Back up every visible package, optionally including system apps. |
| `--file LIST` | Read additional package names from a file, one per line; blank lines and `#` comments are ignored. |
| `--all-users` | Back up across every Android user: with `--all`, each user's package list; otherwise the named packages for every user that has them. |
| `--snapshot-name NAME` | Manually name the snapshot directory (single-package backups). |
| `--compression gz\|zst\|none` | Archive compression, default `gz`. |
| `--level N` | Compression level: `1..9` for gz, `1..22` for zstd. |
| `--encrypt none\|password` | Encrypt data archives with AES-256-GCM, default `none`. |
| `--exclude-cache` | Skip the app's `cache` and `code_cache` directories. |
| `--exclude PATH` | Skip one more path relative to the app data root; repeatable, shell globs allowed (for example `files/big.bin` or `files/cache*`). |
| `--apk-only` | Back up only APKs; skip app data, OBB, media and other app files. |
| `--no-apk` | Skip APKs and split APKs. |
| `--no-data`, `--no-device-protected`, `--no-external`, `--no-obb`, `--no-media` | Skip one data bucket. |
| `--keystore`, `--no-keystore` | Include (default) or skip `/data/misc/keystore` data. |
| `--package-data-states` | Add an optional package-data-states note with package identity and selected parts. |
| `--force` | Replace an existing snapshot directory when names collide. |

### Restore options

| Option | Meaning |
| --- | --- |
| `--snapshot-name NAME` | Restore a specific snapshot directory (also accepted as positional `[snapshot]`). |
| `--apk-only`, `--data-only` | Restore only APKs, or only app data without reinstalling APKs. |
| `--apk-snapshot NAME`, `--data-snapshot NAME` | Take APKs and data from different snapshots. |
| `--apk-dir DIR` | Restore APKs from a local device directory instead of a snapshot. |
| `--no-apk`, `--no-data` | Skip APK install or data restore. |
| `--no-device-protected`, `--no-external`, `--no-obb`, `--no-media` | Skip a data bucket during restore. |
| `--keystore` | Include the snapshot's keystore (default); keys are imported even onto another device. |
| `--keystore-force` | Explicitly import foreign-time keystore rows/files; cancels conservative modes. |
| `--keystore-if-uid-match` | Conservative: restore keystore only when the snapshot UID still matches the installed app UID. |
| `--keystore-if-same-instance` | Conservative: import keystore only when this device's key hardware sealed it. |
| `--no-keystore` | Skip keystore restore. |
| `--keep-encrypted-prefs` | Leave keystore-encrypted preference files untouched instead of re-wrapping or setting them aside. |
| `--skip-path PATH` | After restore, rename matching paths to `*.zek-skipped` (repeatable, shell globs); useful for device-bound app state. |
| `--allow-downgrade` | Allow installing a lower `versionCode` over the current one. |
| `--no-permissions` | Do not re-grant captured runtime permissions. |
| `--restore-ssaid`, `--restore-uid` | Best-effort SSAID/Android ID replay, and force UID-sensitive replay with keystore namespace remap when UID changed. |
| `--spoof-playstore` | Best-effort installer attribution to `com.android.vending`. |
| `--compat-datastore-snapshot NAME` | Replay the `files/datastore` subtree from another snapshot after restore. |

### Special backups

| Command | Meaning |
| --- | --- |
| `zek special backup [--what sms,calllogs,wifi\|all] [--snapshot-name NAME] [--user N] [--compression gz\|zst\|none] [--encrypt none\|password] [--force]` | Checkpoint and archive SMS/MMS database, call-log database and Wi-Fi networks under `<backup root>/_special`. |
| `zek special list` | List special snapshots with recorded counts. |
| `zek special restore [snapshot] [--no-sms] [--no-calllogs] [--no-wifi] [--user N] [--password-file FILE] [--password-env NAME]` | Copy databases back, re-inject Wi-Fi networks with `cmd wifi`, and read databases back to verify. |
| `zek special verify [snapshot]` | Decode archives, open databases and re-parse Wi-Fi configuration. |
| `zek special delete <snapshot> \| --keep N \| --all` | Remove one, keep the newest N, or remove all special snapshots. |

### Maintenance and reports

| Command | Meaning |
| --- | --- |
| `zek verify <package> [snapshot]` | Decode every archive, check gzip/zstd streams, AES-GCM tags and tar headers; verify APK zips and compare min/target SDK and ABIs with the device. |
| `zek snapshots <package> --long` | TSV table of date, version, size, compression, cipher, parts and state, newest first. |
| `zek rename <package> <old> <new>` | Rename snapshot directory and metadata file. |
| `zek outdated [--user N] [--all-installed]` | Compare newest snapshots with installed versions; exits 1 if anything is outdated. |
| `zek housekeeping [--keep N] [--dry-run] [--clean-damaged]` | Inventory, retention planning across all packages, and damaged-snapshot cleanup (`*.zek-damaged`, never deleted). |
| `zek manifest` | Every snapshot's metadata as one TSV stream. |
| `zek stats` | Root summary: packages, snapshots, damaged/encrypted counts, bytes, largest snapshot, latest backup. |
| `zek doctor` | Check root, engine, crypto, zstd, keystore merge, tools, backup root, device SDK/ABI, keystore service and special sources. |
| `zek selftest` | Engine AES-GCM, zstd and keystore-merge self-tests; `RESULT: ok` means this ROM/framework passed. |

## WebUI

The bundled Flask WebUI v3 drives the installed CLI over adb; nothing extra runs on the device.

| Page | Highlights |
| --- | --- |
| Dashboard | Stat cards (apps, snapshots, size, jobs, zek version), quick doctor/selftest/stats/outdated/housekeeping, recent snapshots and jobs, manifest download. |
| Packages | Icon/label grid, filter chips, sorting, multi-select bulk backup/restore. |
| Snapshots | Manifest-based browser with search/state filter and manifest TSV download; click a row to open its package drawer. |
| Package drawer | Device facts, device snapshots with metadata cards, PC mirror cards, backup (+ mirror to PC), pull all to PC, per-snapshot inspect/verify/rename/pull/restore/delete, PC restore/push/delete. |
| Jobs | Persisted history, live resumable SSE logs, cancel queued/running jobs, delete finished jobs, download logs. |
| Special | SMS/call-log/Wi-Fi backups, encryption/compression options, snapshot list with counts, restore toggles, verify and targeted delete. |
| Tools | Doctor, selftest, stats, manifest, outdated, housekeeping, Install/update zek on device, raw zek command runner (sync or background job with optional password), About/payload info. |

**Advanced options.** The backup/restore/special modals expose the same option set as the CLI
with presets (full, APK only, data only, fast zstd + no cache, encrypted, and banking-friendly
restore defaults). Bulk backup/restore applies the same options across selected packages and can
push from the PC mirror.

**Security and reliability.** Passwords are written to a private 0600 host file, copied to a
private device temp directory and passed with `--password-file`; they never appear in command
lines, logs or job metadata, and are cleaned on completion, cancellation or startup. All API
inputs are validated server-side and return JSON errors. Dashboard/package reads use bounded
parallelism; package details load on demand. PC pulls stage and atomically replace snapshots;
pushes clean stale remote metadata first. Job logs stream with SSE event IDs and resume from
`Last-Event-ID`.

## How it works

- **Engine** (`runtime/zek-headless.apk`): a Kotlin/Android payload started through `app_process`
  that owns Android-framework and codec work: `PackageManager` facts, snapshot naming and metadata,
  APK installation through `PackageInstaller`, gzip/zstd compression, AES-256-GCM encryption and
  the keystore SQLite database.
- **Shell CLI** (`bin/zek` + `lib/*.sh`): POSIX shell modules that tar files, stage restores,
  repair ownership and SELinux labels with `restorecon`, re-grant/verify permissions, replay
  identity state and orchestrate the engine.

Restore order is fixed: read metadata, install base/split APKs first (so `PackageManager` assigns
the UID), restore data into a staging directory inside the target (so the final move is a rename
within one SELinux label and filesystem), repair ownership/labels, re-grant and verify runtime
permissions, then merge keystore rows and restart the keystore service. Failed extraction cleans
its staging directory and leaves the app's previous data intact. Details:
[docs/architecture.md](docs/architecture.md).

### Keystore and cross-device restore

State an app binds to its hardware does not travel: keys in a TEE or StrongBox, Play Integrity
verdicts and biometric enrolment. `zek` still migrates keystore rows/files, compares device
identity by `sha256(android_id)`, and re-wraps `EncryptedSharedPreferences` under a key the target
device can use so apps open on their sign-in screen instead of crashing on an unreadable value.
Nothing is silently deleted: files no imported key can reach are set aside as `*.zek-foreign-key`,
and `--skip-path` handles state an app binds to the source device itself. Rules and the two
keystore layouts: [docs/keystore.md](docs/keystore.md).

### Banking apps and server-side limits

Snapshots preserve base/split APKs, credential- and device-protected data, external/OBB/media
buckets, both keystore layouts, encrypted-preference re-wrapping, runtime permissions, installer
attribution and SSAID replay. Banking apps still enforce their own server-side policy: device
registration limits, Play Integrity/attestation verdicts, root detection and hardware-backed key
attestation cannot be recreated by copying local data. A restored banking app may stop at its
sign-in screen or require a new device enrolment; use restore presets and options
(`--keystore-if-uid-match`, `--keystore-if-same-instance`, `--keep-encrypted-prefs`, `--skip-path`)
to match what the app expects, and treat restore as data/APK migration rather than a way around
server-side policy.

## Compatibility & testing

Current release: **0.5.1**. Supported Android range: **8.0–16 (API 26–36)**. The suite covers
backup/restore/verify/inspect, every compression and encryption combination, wrong-password
rejection, uninstall-then-restore across a UID change, ownership and SELinux repair, keystore merge
and re-wrap in both layouts, `--exclude`/`--skip-path`, special backups, rename/stats/housekeeping/
outdated, locked-root fallback and concurrent runs.

`tests/run-tests.sh` result: **60/60** checks on every target below.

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
| 16 | 36 | AOSP x86_64 emulator (KVM) and rooted arm64-v8a phone | 60/60 |

Additional coverage:

- **Earlier cross-device work:** Android 11, 12, 13, 15 and 16 containers (x86_64 and arm64,
  including ABI-translated) and the same snapshot restored onto a second device with a banking app
  carrying keystore-bound login state.
- **Banking-app backups:** five real banking apps (min SDK 27–32, target 36; four arm64-only, one
  multi-ABI) passed APK-only and full backup, `inspect` and `verify` in a scratch root on the
  Android 16 phone; only backup/verify were run, never a live restore.
- **WebUI v3:** browser smoke test passes **39/39** checks (views, modals/presets, special
  backup/verify/delete, jobs cancel/delete/log, SSE replay and resume, mobile layout, zero JS
  errors).

Android-specific compatibility fixes included in 0.5.1: no `awk` dependency (Android 8), `gzip -d
-c` and `dd` instead of `gzip -dc`/`head -c`, zstd-jni `Native.assumeLoaded()` for old linkers, and
inside-target restore staging for Android 10 SELinux. See [docs/testing.md](docs/testing.md) for
the full matrix, banking-app notes and failure-handling details.

### Performance

A run is dominated by engine process starts, not data volume. The engine batches `package-info` +
keystore facts, unwraps/rewraps encrypted prefs in one call, and streams system-tool `tar`/`gzip`/
`zstd` when encryption is off. Buckets are archived and extracted concurrently, and restore skips
APK reinstall when files are byte-identical.

Measured on Android 16: a 105 MB APK banking-app backup (all data buckets + keystore) takes
**7.7 s**, restore over an existing install **10.1 s**, and a small-app backup **5.8 s**. On an
Android 13 container the same class of app backs up in **3.0–3.4 s** and restores in **2.6 s**.
Full measurement log and rejected optimization: [docs/speed.md](docs/speed.md).

## Privacy & local data

Device backups and personal metadata stay local and are never part of the repository or release
archive:

- Snapshots live on the device backup root (default `/sdcard/zek`). PC mirrors, pulled APKs,
  icons/labels, job history/logs and temporary secrets live under `webui/cache/` on the host.
- `.gitignore` excludes `webui/cache/`, `webui/*.log`, `__pycache__/`, the generated test APK, and
  local backup/test directories, `credentials/`, `keys/` and `.env` paths. `zek.sh zip` also
  excludes these local artifacts.
- Do not commit device snapshots, app data, account JSON, passwords, tokens or device identifiers.
  Keep credentials outside the repository and never paste them into issues or logs.

## Repository layout

```text
zek/
  bin/zek                CLI entry point; resolves lib/ next to itself and dispatches
  lib/                   POSIX shell modules, one per job:
    core.sh              globals, root resolution, engine launch, temp and snapshot plumbing
    packages.sh          PackageManager facts, data paths, permissions, device facts
    metadata.sh          snapshot notes: identity, device identity, licence and session hints
    keystore.sh          keystore database work and EncryptedSharedPreferences sidecars
    archive.sh           compression, encryption, tar creation/extraction, APK compatibility
    backup.sh            one-package backup, batch and all-users backups, APK installs
    restore.sh           restore tree, ownership and SELinux repair, permissions, identity replay
    special.sh           special backups: SMS, call log and Wi-Fi device state
    trace.sh             forensic trace of what a run saw
    maintenance.sh       snapshots, inspect, delete and verify of snapshots
    reports.sh           outdated, housekeeping, manifest, doctor and selftest support
    cli.sh               option parser, help text and command dispatch
  tests/run-tests.sh     on-device 60-check end-to-end suite
  tests/flag-matrix.sh   flag-combination matrix (every flag, once each)
  tests/emulator-matrix.sh  host matrix: boots AOSP API 26-36 images and runs the suite
  tests/testapp/         pure-Java fixture APK builder used by the emulator matrix
  webui/                 bundled Flask WebUI v3: app.py, SPA static/, templates/, README.md
  zek.sh                 device/host helper: build, install, build-install, zip
  runtime/               built engine payload (tracked so the package works without a build)
  engine-source/         Kotlin/Android source for the headless engine
  docs/                  architecture, keystore rules, testing guide, measured speed log
  INSTALL.md             install, first backup, moving between devices
  DEPENDENCIES.md        device and host requirements
  CONTRIBUTING.md        build, test and style rules
  CHANGELOG.md           release notes
  LICENSE                Apache-2.0
  NOTICE                 third-party library attributions
```

## Building

```sh
cd engine-source
./build-runtime.sh          # rebuilds runtime/zek-headless.apk (needs Android SDK + JDK 17)
cd ..
./zek.sh zip                # distributable archive at ../zek-root.zip
```

`./zek.sh build` and `./zek.sh build-install` wrap the same engine build and device installation.
The engine payload is tracked in `runtime/` so end users can install without a build toolchain.

## Tests

```sh
# On-device 60-check suite (against the installed CLI)
adb shell 'mkdir -p /data/local/tmp/zek-src/tests'
adb push tests/run-tests.sh /data/local/tmp/zek-src/tests/run-tests.sh
adb shell 'chmod 755 /data/local/tmp/zek-src/tests/run-tests.sh'
adb shell 'su 0 sh /data/local/tmp/zek-src/tests/run-tests.sh com.example.app'

# Every-flag matrix (choose an installed app with real data)
adb shell 'su 0 ZK_BIG_APP=com.example.app sh /data/local/tmp/zek-src/tests/flag-matrix.sh'

# Host cross-version matrix: boots AOSP x86_64 images (API 26/28/29/30/31/33/35/36) under KVM
tests/emulator-matrix.sh
ZK_EMU_APIS="26 36" ZK_EMU_PORT=5556 tests/emulator-matrix.sh

# Rebuild the universal fixture APK used by the emulator matrix
tests/testapp/build.sh
```

`tests/run-tests.sh` takes the package to exercise as its first argument (default
`com.laert.rootchecker`), wipes `ZK_TEST_ROOT` (`/data/local/tmp/zek-tests`) and seeds a
`com.zek.seed` directory so cross-root fallback checks stay deterministic. See
[docs/testing.md](docs/testing.md) for suite coverage, environment overrides, adding checks and
the host-side syntax lint.

## Documentation

- [INSTALL.md](INSTALL.md) — device/host installation, first backup, moving devices
- [DEPENDENCIES.md](DEPENDENCIES.md) — device and host requirements
- [CONTRIBUTING.md](CONTRIBUTING.md) — build/test workflow and code style
- [docs/architecture.md](docs/architecture.md) — engine/shell split, snapshot layout, restore order
- [docs/keystore.md](docs/keystore.md) — keystore1/keystore2 rules and cross-device behavior
- [docs/testing.md](docs/testing.md) — 60-check suite, Android 8–16 matrix, banking notes, lint
- [docs/speed.md](docs/speed.md) — performance model, measurements, rejected optimization
- [webui/README.md](webui/README.md) — WebUI pages, advanced options, security and REST API
- [CHANGELOG.md](CHANGELOG.md) — release notes (current: 0.5.1)

## License

Apache License 2.0 — see [LICENSE](LICENSE). Every source file in the package is original work;
[NOTICE](NOTICE) records the third-party library attributions. The snapshot metadata layout is a
stable data contract: field names, `<timestamp>-user_<id>` directory naming and `.properties`
placement remain readable across versions. See [CONTRIBUTING.md](CONTRIBUTING.md) for build and
test rules.
