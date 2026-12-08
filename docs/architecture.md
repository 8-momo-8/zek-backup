# Architecture

Two halves, and each job has exactly one implementation.

## The engine

`runtime/zek-headless.apk` is a Kotlin payload started through `app_process64` (`app_process` on a
32-bit-only system) with the APK on `CLASSPATH`. It is not an app you launch: it has no launcher activity,
and it runs as the root shell's user unless a command deliberately drops to an app's UID.

| Engine command | Purpose |
| --- | --- |
| `package-info` | label, versions, UID, source and split paths, requested and granted permissions, installer package - read straight from `PackageManager`; with `--with-keystore` the same answer also carries the keystore layout and the entries belonging to that UID |
| `versions` | installed version facts for many packages in one start, one TSV line per package |
| `apk-info` | package facts read directly out of an APK file |
| `plan-snapshot` | picks the snapshot directory and metadata file names |
| `write-props` / `read-props` | writes and reads the snapshot metadata format |
| `snapshots-scan` | one pass over every snapshot's metadata under a backup root, one TSV line per snapshot |
| `codec` | gzip and zstd compression plus AES-256-GCM encryption, in a single call; `--level` picks the gzip or zstd compression level |
| `db-info` | opens a SQLite file, folds its write-ahead log in with `wal_checkpoint(TRUNCATE)` and reports the tables and row counts the special backups care about |
| `wifi-parse` | parses `WifiConfigStore.xml` into networks JSON plus ready-to-run `cmd wifi add-network` commands |
| `keystore-merge` | merges one app's keystore rows into the shared `persistent.sqlite` |
| `keystore-remap` | rewrites keystore namespaces after a UID change |
| `keystore-inspect` | lists the keystore entries belonging to one UID |
| `keystore-prefs` | unwraps and re-wraps `EncryptedSharedPreferences` key sets - one file (`--file`) or a whole batch (`--files`, one engine start for every file) |
| `install-apks` | installs base and split APKs through `PackageInstaller` |
| `selftest` | keystore, codec and crypto assertions used by `zek doctor` |

## The shell

`bin/zek` is the entry point: it resolves `lib/` next to itself, sources every module and
dispatches. The CLI is split into one POSIX shell module per job, all sourced by the entry point
and never executed on their own:

| Module | Job |
| --- | --- |
| `lib/core.sh` | globals, backup-root resolution (including the locked-storage fallback), engine launch, temp and snapshot plumbing |
| `lib/packages.sh` | PackageManager facts, data paths, permissions, device facts |
| `lib/metadata.sh` | snapshot notes: identity, device identity, licence and volatile-state hints |
| `lib/keystore.sh` | keystore database work and `EncryptedSharedPreferences` sidecars |
| `lib/archive.sh` | compression, encryption, tar creation and extraction, APK compatibility |
| `lib/backup.sh` | one-package backup, batch and all-users backups, APK installs |
| `lib/restore.sh` | restore tree, ownership and SELinux repair, permissions, identity replay |
| `lib/special.sh` | special backups: SMS, call log and wifi device state |
| `lib/trace.sh` | forensic trace of what a run saw |
| `lib/maintenance.sh` | snapshots, inspect, delete and verify of snapshots |
| `lib/reports.sh` | outdated, housekeeping, manifest and doctor |
| `lib/cli.sh` | option parser, help text and command dispatch |

The shell decides what to do, tars and untars the data, moves archives into place, repairs
ownership and relabels with `restorecon`. It never interprets Android framework state itself.

## What that buys on the device

No `openssl`, no `zstd`, no `sqlite3`, no BusyBox, and no `pm install-create` / `write` / `commit`
fallback: the engine performs the install through a `PackageInstaller` session. Compression and encryption
happen inside the engine, so a device without `zstd` still gets zstd archives.

## Encryption header

An encrypted archive starts with a self-describing header: the magic `NBENC1`, a 16-byte salt and a
12-byte IV, followed by the compressed stream. The magic is a format constant, not the tool's name - it is
kept so archives written by earlier builds still decrypt.

## Data buckets

| Bucket | Path |
| --- | --- |
| credential-encrypted app data | `/data/user/<n>/<package>` |
| device-protected data | `/data/user_de/<n>/<package>` |
| external files | `/data/media/<n>/Android/data/<package>` |
| OBB | `/data/media/<n>/Android/obb/<package>` |
| media | `/data/media/<n>/Android/media/<package>` |
| shared Android keystore | `/data/misc/keystore` |

APKs stay as raw `.apk` files inside the snapshot.

## Snapshot

```text
/sdcard/zek/<package>/<snapshot>/         data archives, APK files, keystore archive, recorded key material
/sdcard/zek/<package>/<snapshot>.properties
/sdcard/zek/_traces/<package>/<timestamp>-<stage>/state.txt
```

The metadata is a fixed JSON format, written and read only by the engine; the field names are
stable, so any version of zek can open older snapshots. Alongside the standard fields the snapshot records:

- `device_identity` - build fingerprint, product and model, build ID, Android release, SDK and security
  patch level, so a restore can tell whether the snapshot came from this device and build.
- `identity_state` - the captured app UID, whether the app was a system app, the installer package name,
  runtime permissions and the SSAID when available.
- `identity_replay` - which of those pieces are PackageManager-owned, keystore-owned, settings-owned or
  app-owned, so restore can reason about them automatically.
- optional `package_data_states` and a best-effort licence-state note.

## Restore order

1. Read the metadata through the engine.
2. Install the base APK and any split APKs through the engine's `PackageInstaller` session, waiting for the
   session to finish and the installed version to match. An install is skipped when the installed files are
   byte for byte what the snapshot holds. On devices where Play Protect or the vendor holds a sideloaded
   install behind a confirmation dialog, the session is waited for up to 90 seconds and the operator is
   told what to confirm; a session left open by a timed-out run is abandoned by the next install.
3. Clear the target directories.
4. Decrypt, decompress and extract the selected archives back into place.
5. Repair file ownership and run `restorecon`.
6. Re-grant the captured runtime permissions unless `--no-permissions` is used, then verify the grant.
7. Merge the app's keystore rows back into the shared keystore database and restart the service.
8. Set aside `EncryptedSharedPreferences` files whose keystore key did not survive the move.

The order is not incidental: the APK has to be installed before most data can be restored, because
`PackageManager` decides the UID the restored files belong to. If that UID differs from the snapshot's, the
keystore namespace is remapped and volatile session blobs are preserved.

Every data tree is unpacked into a staging directory before its target is wiped, so a wrong password or a
corrupt archive fails before the app's current data is replaced. The move from staging into place is a
rename within the same filesystem; the directories the restore preserves (lib, no_backup, cache,
code_cache) are merged with tar, which is what extracting in place did.

## Special backups

`zek special` snapshots the device state that belongs to no single app, under
`<backup root>/_special/<snapshot>/` with a sibling `<snapshot>.properties`:

- **sms**: the SMS/MMS provider database (`mmssms.db`). The provider is stopped, the database's
  write-ahead log is folded in by the engine's `db-info`, and only then is the file copied, so the copy
  is complete and consistent.
- **calllogs**: the call log database - `telephony.db` or `calllog.db`, whichever exists and carries a
  `calls` table, because devices keep these in different provider packages.
- **wifi**: `WifiConfigStore.xml` plus the `cmd wifi add-network` commands parsed from it. Copying the
  XML to another device does not carry the networks - the wifi module re-keys them per device - so the
  restore injects them with `cmd wifi` and keeps the XML as the record.

The tree is archived with the same compression and encryption code path as app data. The metadata is a
plain key=value file of its own: what was captured, the row counts at capture time, the owners the files
had, and the device identity. `zek special verify` decodes the archive and then opens every database and
re-parses the wifi configuration inside it, so a snapshot is proven readable and not merely present.
`zek special restore` reads every restored database back afterwards and reports the counts it finds.

## Reports

`zek outdated`, `zek housekeeping` and `zek manifest` answer from files, not from per-package engine
starts: one `snapshots-scan` reads every snapshot's metadata in a single engine pass, and `zek outdated`
adds one `versions` call for the installed side. `zek housekeeping --keep N` applies a retention limit
across the whole backup root; damaged snapshots (metadata missing or unparseable) are reported and, with
`--clean-damaged`, renamed to `*.zek-damaged` rather than deleted.

## Trace

`zek trace <package>` writes the same record a backup or restore produces: the header of package facts, the
keystore namespace state, a hashed listing of every data root, and the identity-replay breakdown. It is the
fastest way to see what a run actually looked at.
