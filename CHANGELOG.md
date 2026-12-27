# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.5.1] - 2026-12-27

### Fixed

- Engine: Android 14 `SQLiteDatabase` crashed headless calls with `SecurityException` because
  `SQLiteCompatibilityWalFlags` tried to read `Settings.Global` through an unregistered
  `app_process` Application. The engine now initialises those flags through the framework's
  public `init("")` hook before any SQLite open, so keystore inspection, merge, special
  backups, `doctor` and `selftest` work on Android 14+ tablets and phones. Keystore inspection
  failures are also reported as `keystore_error` instead of breaking the whole `package-info`.
- Concurrent `zek` runs no longer race: root usability probes are per-process, package-info and
  keystore cache directories are per-PID and removed on exit, and stale caches are swept after
  a day. Parallel WebUI jobs can now query/backup simultaneously without false "root unavailable"
  failures.
- `zek backup` now aborts when tar fails in uncompressed or engine-codec paths instead of saving a
  partial archive as success; gzip/tar extraction failures are reported in the same way.
- `--skip-path` rejects a missing argument; `--exclude` validates relative paths; hidden and
  `*.zek-damaged` directories are hidden from snapshot listings and "newest" selection.
- `doctor` counts package roots as directories, not loose files.
- `zek list --system` is ~15x faster on devices where `/system/bin/printf` is external: the hot
  package loop uses the shell builtin `echo`.
- Android 8.0 (API 26) compatibility: removed every dependency on `awk` (not shipped on Android
  8; TSV rows are split with POSIX parameter expansion and reports/stats/dedupe run in pure
  shell), switched `gzip -dc` to `gzip -d -c` (Android 8's toybox gzip rejects combined flags),
  replaced `head -c` with `dd bs=1 count=N` for APK magic checks (Android 8's head has no `-c`),
  and call zstd-jni's `Native.assumeLoaded()` after loading the bundled `.so` so Android 8/9
  linkers do not fail with `UnsatisfiedLinkError`. `selftest` now prints the exception message
  when a codec cannot load.
- Restore now stages extraction inside the target directory, so moving files into place is a
  rename within one SELinux label and filesystem. Android 10 (API 29) rejected renaming a staging
  tree from `/data/adb` (`adb_data_file`) into app data (`app_data_file`) with `EPERM`, making
  restore fail and wiping the target directory; staging is also cleaned by an `EXIT` trap if
  extraction fails, leaving existing app data intact.

### Added

- `zek selftest` runs the engine's AES-GCM, zstd and keystore-merge round trips and reports
  `RESULT: ok` per ROM/framework.
- `zek snapshots <package> --long` prints a TSV table (date, version, size, compression, cipher,
  parts, state), newest first.
- `zek stats` summarises the backup root (package roots, snapshots, damaged/encrypted counts,
  bytes, largest snapshot, latest backup).
- `zek rename <package> <old> <new>` renames a snapshot directory and its metadata.
- `zek backup --exclude PATH` skips one extra path relative to the app data root (repeatable,
  shell globs allowed).
- Password resolution accepts the legacy `ZEK_UI_PASSWORD` environment variable (WebUI
  compatibility) alongside `ZK_PASSWORD`, `--password-file` and `--password-env`.
- WebUI v3 (see `webui/README.md`): validated REST API with JSON errors, advanced backup/restore/
  bulk/special forms covering every CLI option, secure per-job password temp files that never
  appear in logs, snapshot metadata cards, Snapshots view, dashboard stats, PC mirror metadata/
  push/delete/pull-all, per-job inspect/verify/rename, resumable SSE logs, job cancel/delete/log
  download, diagnostics, manifest download, raw runner and responsive layout.
- Cross-version test harness: `tests/testapp/` builds a tiny universal fixture APK (files,
  device-protected state and an AndroidKeyStore AES key) and `tests/emulator-matrix.sh` boots
  rootable AOSP x86_64 images for Android 8.0-16 (API 26-36, including API 29 and 31), deploys
  zek and runs the 60-check suite on each; `docs/testing.md` documents the matrix and
  banking-app backup verification.

## [0.5.0] - 2026-12-07

### Changed

- The CLI is no longer one 5,900-line script. `bin/zek` is now an entry point that resolves the
  library directory next to itself and sources twelve POSIX shell modules from `lib/`, one per
  job: `core`, `packages`, `metadata`, `keystore`, `archive`, `backup`, `restore`, `special`,
  `trace`, `maintenance`, `reports` and `cli`. The split is mechanical: every function kept its
  body and its comments, the function set is identical, and the module map is documented in
  [docs/architecture.md](docs/architecture.md).
- `zek.sh install` now installs `lib/` next to the CLI, and the `/data/local/tmp` fallback keeps
  the same `bin/` + `lib/` layout so the entry point resolves its modules either way.
- Relicensed from AGPL-3.0-or-later to the Apache License 2.0, and made fully original: the eight
  bundled third-party source files were rewritten from scratch - same metadata format and directory
  naming, so snapshots stay interchangeable - the synced source copies and `sync-upstream.sh` are gone,
  and the unused Room dependency was dropped from the engine. The NOTICE file records the
  attribution and the format compatibility.
- The engine code no longer carries any third-party naming: the package is now
  `com.zek.backup.engine`; `Engine`, `Snapshot`, `InstalledApp`, `DeviceFile`, `SnapshotPlanner`
  and `Constants` replace the old identifiers; the `plan-instance` engine command is
  now `plan-snapshot`; and temporary files use a `zek.` prefix instead of `nb.`. The snapshot
  layout and the metadata wire format on disk are unchanged, so existing snapshots still read.
  No file matches its former counterpart line for line any more: the metadata model was
  restructured - zek's own property names carry the wire keys through explicit `@SerialName`
  annotations, timestamps are stored as plain ISO strings, and the path wrapper uses factory
  methods - with the serializer, planner and constants files rewritten around it.

### Added

- `tests/run-tests.sh`: an on-device test suite that exercises every command end to end -
  backup, verify, inspect, manifest, trace, restore, encryption, compression levels, cache
  exclusion, batch resilience, package lists, all-users, specials, housekeeping, outdated, the
  locked-storage root fallback and option rejection - printing one PASS or FAIL per check.
- [docs/testing.md](docs/testing.md): how to run the suite, what it covers, and how to add a
  check.
- `tests/flag-matrix.sh`: a second on-device suite that exercises every CLI flag at least once
  and the combinations that matter - bucket exclusions, codec level boundaries, encryption via
  file and environment, `--force`, multi-user, `--system`,
  split-snapshot restores, the identity and permission flags, `--skip-path`, all three
  keystore import modes including one across a UID change, `--compat-datastore`, wrong-password
  failure, the special-backup flags and the retention flags for real.

### Performance

- Backups and restores are fast by design; the snapshot format is unchanged. The bucket
  archives (data, device-protected, external, OBB, media, keystore) are archived and
  extracted concurrently, so the wall time of a run is the slowest bucket instead of the
  sum of all buckets. The device-identity block is read from one `getprop` dump parsed
  with shell builtins instead of eleven `getprop` calls, and encrypted-prefs detection is
  one `grep` over the whole directory instead of one per file. The engine does more per
  start: `package-info --with-keystore` returns the keystore layout and row count with the
  package facts, and `keystore-prefs --files` unwraps or re-wraps a whole directory of
  encrypted prefs in one start - a bank-app backup starts the engine three times in total.
- Measured on a phone (Android 16): a bank-app backup (105 MB APK, two encrypted preference
  files) takes 7.7 s and a restore over an existing install 10.1 s; a small-app backup
  takes 5.8 s.

### Fixed

- Staged restore silently restored nothing: the extraction helper assigned its arguments into the
  caller's `target_dir`, so the wipe removed the freshly extracted tree and the merge loop ran
  inside the staging directory. Every restore since 0.4.0 reported success while leaving the app's
  data untouched. The helper's variables are now scoped to it, and the suite checks restored data
  on disk after a restore (43 checks).
- The post-restore permission check raced PackageManager: a grant made right after a fresh install
  can stay out of the engine's view for a while even though PackageManager already holds it, so a
  permission that did arrive was reported as "still not granted". The grant is now polled, then
  confirmed against PackageManager's own view, and only a permission still missing after both are
  reported.

## [0.4.1] - 2026-12-07

### Added

- The backup root now falls back to a device-encrypted location
  (`/data/local/tmp/zek`, overridable with `ZK_FALLBACK_ROOT_DEFAULT`) when the configured
  root's storage is unavailable: on many devices `/sdcard` is credential-encrypted and stays
  unavailable until the device is unlocked once after boot, which used to make every command
  fail while the screen was locked. When both roots are reachable but only one holds
  snapshots, the one with snapshots wins, so a restore never misses a snapshot that merely
  lives on the other root. Every fallback and every cross-root switch says so.
- While an install session is open, the engine wakes the screen when it is asleep, so the
  confirmation dialogs an install can wait on stay visible and confirmable.

### Fixed

- `zek doctor`, `zek manifest`, `zek housekeeping`, `zek outdated`, `zek snapshots`,
  `zek verify`, `zek inspect`, `zek delete`, `zek trace`, `zek special *` and `--root` now all
  run against the resolved root instead of dying on a locked `/sdcard`.

## [0.4.0] - 2026-12-07

### Added

- Special backups: `zek special backup|list|restore|verify|delete` captures device state that
  belongs to no single app - the SMS/MMS provider database, the call log database and the wifi
  networks - under `<backup root>/_special`, with the same compression and encryption as app
  snapshots. Provider databases are checkpointed before they are copied so the copy is complete;
  wifi is restored by injecting the `cmd wifi add-network` commands parsed from
  `WifiConfigStore.xml`, because copying the XML to another device does not carry the networks;
  and every restored database is read back to prove it is healthy.
- `zek outdated`: compares the newest snapshot of every backed-up package against the installed
  version and reports OUTDATED / CURRENT / SNAPSHOT-NEWER / UNINSTALLED, exiting 1 when anything
  is outdated so a script can act on it. `--all-installed` also lists installed packages that were
  never backed up.
- `zek housekeeping`: inventories every snapshot, applies a retention limit across the whole
  backup root (`--keep N`), and finds damaged snapshots (metadata missing or unparseable);
  `--clean-damaged` sets them aside as `*.zek-damaged` instead of deleting them, and `--dry-run`
  previews every action.
- `zek manifest`: every snapshot's metadata as one TSV stream - the audit record of the whole
  backup root, including snapshots of packages that are no longer installed.
- New backup options: `--level N` (gzip 1..9, zstd 1..22; recorded in the snapshot note),
  `--exclude-cache`, `--file LIST` (package list with blank lines and #-comments ignored) and
  `--all-users` (back up for every Android user, each user's own package list).
- Engine commands: `db-info` (WAL checkpoint plus table counts), `wifi-parse`
  (WifiConfigStore.xml to networks JSON plus a `cmd wifi add-network` script), `snapshots-scan`
  (one pass over every snapshot's metadata) and `versions` (installed versions of many packages
  in one engine start), so the new reports cost two engine starts instead of one per package.
- `zek doctor` reports the special-backup sources it finds and whether `cmd wifi` is available.

### Changed

- Batch backups run each package in its own subshell: a failing package is reported and the rest
  of the list continues, and one package's shell state can no longer leak into the next.
- Restore unpacks into a staging directory before the target is wiped: a wrong password or a
  corrupt archive now fails before the app's current data is replaced, so a failed restore no
  longer leaves the data directory wiped. Directories the restore preserves (lib, no_backup,
  cache, code_cache) are merged with tar, exactly as extracting in place did.
- An install session is waited for up to 90 seconds and, after 20, tells the operator that a Play
  Protect or vendor confirmation dialog may be holding a sideloaded install; a session left open
  by a timed-out run is abandoned automatically by the next install.

### Fixed

- `wifi-parse` closed its input stream before parsing it, and Android's KXmlParser rejected the
  closed stream.
- `cmd wifi add-network` failed with a binder DEAD_OBJECT when the calling process inherited a
  stdio file whose SELinux label the wifi service cannot translate; the injected commands now run
  with their own `/dev/null` stdin and stdout, and a failed command is rerun once with its output
  captured so the reason can be reported.
- The special-backup provider lookup fell back to `/data/data` for every user; that directory is
  user 0's, so a second user silently captured user 0's databases. The fallback is now user 0 only.
- `zek housekeeping` reported every valid `.properties` file as orphaned (it compared full paths
  instead of snapshot names) and did not count planned removals or set-asides in a `--dry-run`.
- An install session left open by a timed-out run held the package manager's install slot; the next
  install now abandons it. On devices where Play Protect holds a sideloaded install behind a
  confirmation dialog, the engine presses the dialog's own button while it waits, prefers the
  action that approves ("Install anyway") over the one that only dismisses ("Got it"), and says so
  when it can only find the dismissing one.
- The pinned third-party slice is re-synced against 8.4.0: `DateUtils.kt` picks up the new
  `currentTimestamp`, and `BackupBuilder.kt` joins `Backup.kt` as a reference-only
  file so the keystore-aware local override survives future syncs.

## [0.3.0] - 2026-12-03

First public release under the name **zek**.

### Added

- Single-command rooted Android backup and restore: `zek backup`, `zek restore`, `zek snapshots`,
  `zek inspect`, `zek verify`, `zek delete`, `zek list`, `zek doctor` and `zek trace`.
- Per-app snapshot model: one snapshot directory per backup with a sibling `.properties` metadata file,
  timestamped or manually named, in the stable JSON metadata format.
- Backup of APKs and split APKs, credential-encrypted app data, device-protected data, `Android/data`,
  `Android/obb`, `Android/media` and the app's Android Keystore entries.
- Compression `gz`, `zst` or none, and AES-256-GCM encryption with a PBKDF2-derived key, both handled
  inside the bundled engine so no device binary is required.
- Cross-device keystore handling: keys are imported under the installed UID, the device is identified by
  `sha256(android_id)`, and `EncryptedSharedPreferences` are re-wrapped under a key the target device can
  actually use, so an app opens on its sign-in screen instead of failing to decrypt a value.
- Support for both Android keystore layouts: keystore2 rows in `persistent.sqlite` (Android 10 and newer)
  and keystore1 per-key files under `user-N` (Android 9 and older, and builds still running the v1 daemon).
  The layout is detected from the database rather than assumed from the Android version.
- `--skip-path` sets state an app binds to its source device aside by renaming it (`*.zek-skipped`)
  instead of deleting it; unreadable encrypted preference files are set aside the same way
  (`*.zek-foreign-key`).
- Runtime permissions are captured during backup, re-granted on restore and then verified rather than
  trusted.
- Snapshot `verify` decodes every archive and checks the APKs against the device, reporting an APK that
  needs a newer Android or an ABI the device cannot run before a restore is attempted.
- `doctor` performs environment, crypto, zstd and keystore self-tests in one pass.
- Optional forensic trace written per run under `_traces/`, including file digests and an identity-replay
  breakdown of PackageManager-owned, keystore-owned, settings-owned and app-owned state.

### Performance

Measured end to end on a phone (Android 16) with an 80 MB APK and about 11 MB of internal data:

- backup 11.1 s; restore over an existing install 10.2 s
- engine process starts per command: 5 for a backup, 5 for a restore
- on an Android 13 container: backup 3.0-3.4 s, restore 2.6 s

Every speed change was verified to produce identical archive listings, identical extracted trees and
identical metadata apart from the timestamp. One change - keeping a single engine process alive per
command - was measured, found to be slower on the phone, and removed rather than kept on belief.

### Fixed

- A keystore1 device writes `<uid>_USRPKEY_<alias>` files, not the `*_<uid>.der` names the copy looked for;
  the earlier pattern silently moved nothing.
- The keystore key count used for reporting read only keystore2 rows, so a keystore1 backup claimed the app
  had no keys at all.
- A native-bridge ABI is now trusted only when the translation runtime actually provides system libraries.
- Installing an APK no longer blocks indefinitely behind a package-manager session held by another app.
