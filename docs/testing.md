# Testing

## The suite

`tests/run-tests.sh` is the whole test surface: it runs on the device, against the installed
CLI, and exercises every command end to end. It is plain POSIX shell so it runs under
`/system/bin/sh` next to everything else, and it prints one `PASS` or `FAIL` line per check
with the reason for a failure, then a `RESULT: N passed, M failed` line and a non-zero exit
when anything failed.

```sh
# from a host, with the device attached
adb push bin lib tests /data/local/tmp/zek-src
adb shell su 0 sh -c 'sh /data/local/tmp/zek-src/tests/run-tests.sh'

# or on the device, as root
sh /data/local/tmp/zek-tests/run-tests.sh [package]
```

Environment overrides:

| Variable | Meaning | Default |
| --- | --- | --- |
| `ZEK` (or legacy `ZK`) | path to the CLI under test | `/data/adb/zek/bin/zek` |
| `ZK_TEST_ROOT` | scratch backup root; wiped at start | `/data/local/tmp/zek-tests` |
| first argument | package to exercise | `com.laert.rootchecker` |

The scratch root is device-encrypted by default so the suite also passes on a device that is
locked and has never been unlocked since boot, where `/sdcard` is not available yet.

The suite seeds one package directory (`com.zek.seed`) into the scratch root before running. The
cross-root preference in `lib/core.sh` redirects a snapshot-less root to another root that already
holds snapshots; the seed keeps the scratch root authoritative so the literal path checks are
valid on any device, whatever else its roots contain.

Push the suite to a directory *outside* the scratch root (`/data/local/tmp/zek-src` above): the
suite wipes `ZK_TEST_ROOT` at start and would delete a script living inside it.

## What it covers

- **core**: version and help text, `doctor`, `selftest`, rejection of unknown commands and of
  options given to the wrong command, invalid `--exclude`/`--skip-path` arguments.
- **backup**: a real backup plus its snapshot directory, metadata, `snapshots`, `snapshots --long`,
  `inspect`, `verify`, `manifest`, `trace` and an over-the-top restore.
- **encryption**: encrypted backup, verify with the right and the wrong password, restore with
  the wrong password (clean failure) and with the right one, plus the `ZEK_UI_PASSWORD` fallback.
- **compression**: zstd at level 19 and gzip at level 1, both verified; an out-of-range level
  rejected; zstd 19 not larger than the gzip default.
- **cache exclusion**: `--exclude-cache` drops `./cache` entries from the archive, and the same
  app without the flag keeps them.
- **exclude paths**: `--exclude files/<name>` drops exactly that file from an uncompressed archive
  while keeping the rest.
- **batches**: a list containing one nonexistent package continues past the failure, reports it
  and exits 1; `--file` package lists; `--all-users` reaches every user and skips gracefully.
- **specials**: `special backup`, `list`, `verify`, `restore` and `delete`.
- **reports**: `rename` (directory + metadata + verify), `stats`, `housekeeping` inventory and
  `--keep` planning, `outdated`.
- **root fallback**: a configured root whose storage is unavailable falls back to the
  device-encrypted root and says so; both-unusable is reported; parallel CLI invocations do not
  fight over the root probe.

## Cross-version emulator matrix

`tests/emulator-matrix.sh` boots rootable AOSP x86_64 images under KVM for API 26, 28, 29, 30, 31,
33, 35 and 36, installs the tiny universal fixture APK from `tests/testapp/` (pure Java, minSdk 26,
creates files, device-protected state and an AndroidKeyStore AES key), deploys the working tree's
zek payload and runs `run-tests.sh` on each image. Results are written per API to the log directory.

```sh
tests/emulator-matrix.sh
ZK_EMU_APIS="26 36" ZK_EMU_PORT=5556 tests/emulator-matrix.sh
```

`tests/testapp/build.sh` rebuilds the fixture APK with aapt2/d8/apksigner from the local SDK.
The script expects `emulator`, `avdmanager`, `sdkmanager`, the requested system images, Java and
`~/.android/debug.keystore` (the Android SDK defaults at `$ANDROID_HOME` or `~/.local/android-sdk`).

Current matrix (rootable AOSP `default;x86_64` images, KVM):

| Android | API | Result |
| --- | --- | --- |
| 8.0 | 26 | 60/60 |
| 9 | 28 | 60/60 |
| 10 | 29 | 60/60 |
| 11 | 30 | 60/60 |
| 12 | 31 | 60/60 |
| 13 | 33 | 60/60 |
| 14 | 34 | 60/60 (rooted arm64-v8a tablet) |
| 15 | 35 | 60/60 |
| 16 | 36 | 60/60 (emulator and rooted arm64-v8a phone) |

The same 60-check suite also passes on two real arm64 devices: a rooted Android 14 tablet
(API 34) and a rooted Android 16 phone (API 36). Earlier cross-device work covered Android 11,
12, 13, 15 and 16 containers (x86_64 and arm64, including an ABI-translated container) plus a
real banking app with keystore-bound login state.

## WebUI checks

The WebUI v3 was exercised both through its REST API and with a host Playwright browser smoke
test against a real rooted device: dashboard, package grid/drawer, backup and restore modal presets,
inspect/rename/PC restore modals, snapshots filter/empty state, special Wi-Fi backup/verify/delete
through the UI, raw selftest/doctor, jobs log view, job log download, SSE replay and
`Last-Event-ID` resume, async job cancel + delete, mobile viewport overflow and zero JS console
errors. A separate integration pass verified that encrypted backups never leak passwords into
logs or remote temp directories, that metadata/inspect/verify with right and wrong passwords work,
that PC mirror pull/push/restore preserves options, and that invalid API inputs return JSON 400
errors. Current UI smoke result: 39 passed, 0 failed.

## Banking-app backup tests

Banking APKs copied from a phone for testing are kept outside this repository and are never
committed. Tests used a scratch root (`/data/local/tmp/zek-bank-tests`) on a rooted Android 16
phone and performed only backup, inspect, verify and cleanup; live app data and sign-in state
were never restored over.

Five banking apps (min SDK 27-32, target 36; four arm64-v8a-only and one multi-ABI) all passed
APK-only and full backup (`--exclude-cache`, zstd level 3), `inspect`, and `verify` (5-8 parts
checked per full snapshot). APK-only verify took 1.5-1.7 s and full verify 3.5-3.9 s; full
backups took 6.3-14.4 s. Because four of the five APKs are arm64-v8a-only, they cannot be
installed on the AOSP x86_64 emulator images without ARM translation; the emulator matrix uses
the universal fixture APK while banking-app coverage runs on a real rooted arm64 phone.

**Limits that backups cannot change:** a snapshot preserves local APKs/splits, data buckets,
keystore rows/files and permissions, but bank servers still enforce device-registration limits,
Play Integrity/attestation verdicts, root detection and hardware-backed key attestation. Restoring
a bank snapshot on another device or ROM can land on the sign-in screen or require a new device
enrolment. Use the restore options and presets (`--keystore-if-uid-match`,
`--keystore-if-same-instance`, `--keep-encrypted-prefs`, `--skip-path`) to match what the app
expects, and treat this as data/APK migration rather than a way around server-side policy.

## The flag matrix

`tests/flag-matrix.sh` is the second suite: it exercises every CLI flag at least once and
the combinations that matter - bucket exclusions, every codec level boundary, encryption via
file and environment, `--force`, `--user 999`, `--system`, split-snapshot restores
(`--apk-snapshot` / `--data-snapshot` / `--apk-dir`), the identity and permission flags,
`--skip-path`, all three keystore import modes including one across a UID change,
`--compat-datastore`, wrong-password failure, the special-backup flags, and `housekeeping
--clean-damaged` / `--keep` / `delete --keep` / `--all` for real. It is slower than the core
suite by design (it runs every flag against the real-data app) and ends with the same
`RESULT: N passed, M failed` line.

Run it the same way:

```sh
adb shell su 0 sh -c 'sh /data/local/tmp/zek-src/tests/flag-matrix.sh'
```

## Adding a check

Checks are three helpers at the top of the suite:

- `expect_exit <name> <wanted status> <command...>`
- `expect_grep <name> <pattern> <command...>`
- `check <name> <command...>` (any zero exit)

Name every check by what it proves, not by the command that produces it, and group new checks
under the existing section headers. Keep the suite independent of the lock state: prefer the
scratch root and the device-encrypted fallback over `/sdcard` paths.

## Host-side lint

Before a commit, syntax-check every shell file:

```sh
for f in bin/zek lib/*.sh tests/run-tests.sh tests/emulator-matrix.sh tests/testapp/build.sh zek.sh; do sh -n "$f" || echo "SYNTAX $f"; done
```

The device runs mksh (`/system/bin/sh`); `sh -n` from Git Bash or WSL catches the common
mistakes, and the suite itself catches the rest on real hardware.