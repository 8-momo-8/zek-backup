# zek

Rooted Android backup CLI: one app in, one snapshot out, one code path per job.

![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)
![Android 8.0+](https://img.shields.io/badge/Android-8.0%2B-green.svg)
![Root required](https://img.shields.io/badge/root-required-orange.svg)

`zek` backs up and restores a single app on a rooted Android device: its APK and split APKs, internal
data, device-protected data, `Android/data`, `Android/obb`, `Android/media` and its Android Keystore
entries. It is a root-shell command, not an app: no GUI, no background service, and no other backup app
has to be installed.

- **Root-manager neutral.** Anything that gives you a real `su` root shell works: Magisk, KernelSU,
  SuperUser. BusyBox is not required; system `toybox` is enough.
- **No extra binaries on the device.** No `openssl`, no `zstd`, no `sqlite3`. Compression, encryption and
  the keystore database are handled by the bundled engine.
- **One code path per job.** No "try A else B" fallback chains. If the engine cannot do something, the
  command stops with an error rather than quietly retrying a second method.
- **Cross-device restore keeps app data**, including the keystore state that other tools drop.
- **Device state beyond apps.** `zek special` snapshots the SMS/MMS database, the call log and the wifi
  networks; `zek outdated` says which backups moved on; `zek housekeeping` keeps the backup root tidy;
  `zek manifest` exports every snapshot's metadata.
- **Stable snapshot format.** The metadata is a fixed, documented JSON layout, so snapshots stay
  readable across versions and by any tool that reads them.

Contents: [Install](#install) · [Usage](#usage) · [Options](#options) · [How it works](#how-it-works) ·
[Keystore across devices](#keystore-across-devices) · [Tested on](#tested-on) · [Speed](#speed) ·
[Repository layout](#repository-layout) · [Building](#building) · [License](#license)

## Install

On the device, from a root shell:

```sh
su 0 './zek.sh install'
```

From a host machine with `adb`:

```sh
./zek.sh install          # install the payload that is already built
./zek.sh build-install    # build the engine first, then install
```

The command lands at `/data/adb/zek/bin/zek` and snapshots default to `/sdcard/zek`. On some devices the
root shell does not include that directory in `PATH`, so the absolute path is the safe form:

```sh
adb shell su 0 '/data/adb/zek/bin/zek help'
```

Full instructions, including the fallback install path: [INSTALL.md](INSTALL.md).
What has to be present on the device and on a Linux or Windows host: [DEPENDENCIES.md](DEPENDENCIES.md).

## Usage

```sh
zek help                            # usage and every option
zek list [--user N] [--system]      # packages
zek snapshots <package>             # snapshots for one package
zek inspect <package> [snapshot]    # metadata and file listing
zek verify <package> [snapshot]     # decode every archive, check the APKs, compare against the device
zek backup <package>... [options]   # create a snapshot
zek restore <package> [snapshot] [options]
zek delete <package> [snapshot] [--keep N | --all]
zek special backup|list|restore|verify|delete [options]   # SMS, call log and wifi
zek outdated [--all-installed]      # which backups moved on since they were taken
zek housekeeping [--keep N] [--dry-run] [--clean-damaged]
zek manifest                        # every snapshot's metadata as one TSV stream
zek doctor                          # environment check in one pass
zek trace <package> [options]       # forensic record of what a run saw
```

Typical flow:

```sh
zek backup com.example.app
zek snapshots com.example.app
zek restore com.example.app
```

An option given to the wrong command is rejected rather than ignored: `zek restore com.example.app
--force` reports `--force is a backup option`.

## Options

Accepted by both `backup` and `restore`:

| Option | Meaning |
| --- | --- |
| `--root DIR` | backup root, default `/sdcard/zek`; when that root's storage is locked (credential-encrypted storage stays unavailable until the device is unlocked once after boot) zek falls back to `/data/local/tmp/zek` and says so, and a restore prefers whichever root holds the snapshots |
| `--user N` | Android user, default `0` |
| `--snapshot-name NAME` | snapshot to create, or snapshot to restore |
| `--password-file FILE`, `--password-env NAME` | where the encryption password comes from |
| `--apk-only`, `--no-apk` | include or skip APKs |
| `--no-data`, `--no-device-protected`, `--no-external`, `--no-obb`, `--no-media` | skip one data bucket |
| `--keystore`, `--no-keystore` | include or skip the Android keystore |
| `--trace-state`, `--no-trace-state` | write or skip the forensic trace |

`backup` only:

| Option | Meaning |
| --- | --- |
| `--all`, `--system` | back up every package, optionally including system apps |
| `--file LIST` | read additional package names from a file, one per line; blank lines and #-comments are ignored |
| `--all-users` | back up for every Android user: with `--all` each user's package list, otherwise the named packages for every user that has them |
| `--compression gz\|zst\|none` | archive compression, default `gz` |
| `--level N` | compression level: 1..9 for gz, 1..22 for zstd |
| `--encrypt none\|password` | archive encryption, default `none` |
| `--exclude-cache` | skip the app's cache and code_cache directories |
| `--force` | replace an existing snapshot instead of refusing |
| `--package-data-states` | record per-app state in the snapshot note |

`restore` only:

| Option | Meaning |
| --- | --- |
| `--apk-snapshot A`, `--data-snapshot B` | take APKs and data from different snapshots |
| `--apk-dir DIR` | install APKs from a directory instead of a snapshot |
| `--data-only` | skip the APK, restore everything else |
| `--keystore-if-uid-match` | conservative: restore keystore rows only while the UID still matches |
| `--keystore-if-same-instance` | conservative: import keys only when this device's key hardware sealed them |
| `--keystore-force` | name a foreign import explicitly |
| `--keep-encrypted-prefs` | leave `EncryptedSharedPreferences` exactly as restored, no re-wrap |
| `--skip-path PATH` | after restore, set a path aside as `*.zek-skipped` (repeatable, shell globs) |
| `--allow-downgrade` | install an older version over a newer one |
| `--no-permissions` | do not re-grant the captured runtime permissions |
| `--restore-ssaid`, `--restore-uid`, `--spoof-playstore` | best-effort identity replay |
| `--compat-datastore NAME` | replay a datastore subtree from another snapshot |

Special backups (`zek special`) capture device state that belongs to no single app:

| Command | Meaning |
| --- | --- |
| `zek special backup [--what sms,calllogs,wifi\|all]` | checkpoint and archive the SMS/MMS database, the call log database and the wifi configuration under `<backup root>/_special` |
| `zek special list` | special snapshots with their recorded counts |
| `zek special restore [snapshot]` | copy the databases back, re-inject the wifi networks with `cmd wifi`, and read every database back to prove it |
| `zek special verify [snapshot]` | decode the archive, open every database and re-parse the wifi configuration |
| `zek special delete <snapshot> \| --keep N \| --all` | remove special snapshots |

Keeping the backup root tidy:

| Command | Meaning |
| --- | --- |
| `zek outdated [--all-installed]` | compare the newest snapshot of every package with the installed version; exits 1 when anything is outdated |
| `zek housekeeping [--keep N] [--dry-run] [--clean-damaged]` | retention across the whole root; find damaged snapshots and set them aside as `*.zek-damaged` |
| `zek manifest` | every snapshot's metadata as one TSV stream |

## How it works

The split is deliberate:

- The **engine** (`zek-headless.apk`, a bundled Kotlin payload started through `app_process`) owns
  everything that touches an Android framework or a codec: package facts from `PackageManager`, snapshot
  naming, the metadata format, APK installation through `PackageInstaller`, gzip/zstd compression,
  AES-256-GCM encryption and the keystore database.
- The **shell** tars files, moves them, repairs ownership and relabels with `restorecon`.

Restore order matters, and it is fixed: read the metadata, install the base and split APKs first (because
`PackageManager` decides the UID the restored files belong to), clear the target directories, decrypt and
extract the archives back into place, repair ownership and labels, re-grant and verify runtime
permissions, then merge the keystore rows and restart the service. Details:
[docs/architecture.md](docs/architecture.md).

## Keystore across devices

State an app binds to its hardware does not travel: keys in a TEE or StrongBox, Play Integrity verdicts
and biometric enrolment. `zek` carries the keystore across anyway - the rows or files move, the device
identity is compared by `sha256(android_id)`, and `EncryptedSharedPreferences` are re-wrapped under a key
this device can actually use, so the app opens on its sign-in screen instead of crashing on a value it
cannot decrypt. Nothing is deleted on the way: a file no imported key can reach is set aside as
`*.zek-foreign-key`, and `--skip-path` handles state an app binds to the source device by itself.
Rules, the two keystore layouts and what each direction does: [docs/keystore.md](docs/keystore.md).

## Tested on

Android 11, 12, 13, 15 and 16 on containers (x86_64 and arm64, including an ABI-translated container)
and Android 16 on a phone. Covered: backup and restore for every compression and encryption combination,
a wrong password rejected instead of a half restore, uninstall-then-restore across a UID change with
ownership and SELinux labels re-applied, keystore merge and re-wrap in both keystore layouts, `--skip-path`
globs, and the same snapshot restored onto a second device. A real-world banking app with a keystore-bound
login state was used for the cross-device cases.

## Speed

A run is dominated by how many times the engine process is started, not by how much data moves. Measured
on a phone (Android 16): a bank-app backup (105 MB APK, all data buckets, keystore) takes 7.7 s, a
restore over an existing install 10.1 s, a small-app backup 5.8 s, and a backup costs three engine
starts in total. On an Android 13 container the same class of app backs up in 3.0-3.4 s and restores in
2.6 s.

Every speed change was verified to produce identical output, not just faster runs. The full measurement
log, including one optimisation that was measured and then dropped:
[docs/speed.md](docs/speed.md).

## Repository layout

```text
zek/
  bin/zek                the CLI entry point: resolves lib/ next to itself and dispatches
  lib/                   the CLI, one POSIX shell module per job:
    core.sh              globals, backup-root resolution, engine launch, temp, snapshot plumbing
    packages.sh          PackageManager facts, data paths, permissions, device facts
    metadata.sh          snapshot notes: identity, device identity, licence and session hints
    keystore.sh          keystore database work and EncryptedSharedPreferences sidecars
    archive.sh           compression, encryption, tar creation and extraction, APK compatibility
    backup.sh            one-package backup, batch and all-users backups, APK installs
    restore.sh           restore tree, ownership and SELinux repair, permissions, identity replay
    special.sh           special backups: SMS, call log and wifi device state
    trace.sh             forensic trace of what a run saw
    maintenance.sh       snapshots, inspect, delete and verify of snapshots
    reports.sh           outdated, housekeeping, manifest and doctor
    cli.sh               option parser, help text and command dispatch
  tests/run-tests.sh     the on-device test suite: every command, end to end
  tests/flag-matrix.sh   the flag-combination matrix: every flag, once each
  zek.sh                 device and host helper: build, install, build-install, zip
  runtime/               the built engine payload (tracked, so the package works without a build)
  engine-source/         Kotlin/Android source for the engine; every file original
  docs/                  architecture, keystore rules, testing guide, measured speed log
  INSTALL.md             install, first backup, moving between devices
  DEPENDENCIES.md        what is needed on the device, and on a Linux or Windows host
  CONTRIBUTING.md        how to build, how to test, the style rules
  CHANGELOG.md           release notes
  LICENSE                Apache-2.0
  NOTICE                 third-party library attributions
```

## Building

```sh
cd engine-source
./build-runtime.sh          # rebuilds runtime/zek-headless.apk
cd ..
./zek.sh zip                # distributable package, written as ../zek-root.zip
```

The engine is written from scratch; its snapshot metadata is a stable, documented
JSON layout, so snapshots stay readable across versions and by other tools.

## Tests

`tests/run-tests.sh` runs the whole CLI end to end on the device and prints one PASS or FAIL
per check; `tests/flag-matrix.sh` exercises every flag and the combinations that matter on
the real-data app. [docs/testing.md](docs/testing.md) explains running them,
what they cover and how to add a check.

```sh
adb push bin lib tests /data/local/tmp/zek-src
adb shell su 0 sh -c 'sh /data/local/tmp/zek-src/tests/run-tests.sh'
adb shell su 0 sh -c 'sh /data/local/tmp/zek-src/tests/flag-matrix.sh'
```

## License

Apache License 2.0 - see [LICENSE](LICENSE). Every source file in the package is original work;
[NOTICE](NOTICE) records the third-party libraries.

The snapshot metadata format is a stable data contract: the metadata field names, the
`<timestamp>-user_<id>` directory naming and the `.properties` placement are part of that format,
so snapshots written by any version of zek keep reading. See [CONTRIBUTING.md](CONTRIBUTING.md) for
how to build and test.
