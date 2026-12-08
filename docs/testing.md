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
| `ZEK` | path to the CLI under test | `/data/adb/zek/bin/zek` |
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

- **core**: version and help text, `doctor`, rejection of unknown commands and of options
  given to the wrong command.
- **backup**: a real backup plus its snapshot directory, metadata, `snapshots`, `inspect`,
  `verify`, `manifest`, `trace` and an over-the-top restore.
- **encryption**: encrypted backup, verify with the right and the wrong password, restore with
  the wrong password (clean failure) and with the right one.
- **compression**: zstd at level 19 and gzip at level 1, both verified; an out-of-range level
  rejected; zstd 19 not larger than the gzip default.
- **cache exclusion**: `--exclude-cache` drops `./cache` entries from the archive, and the same
  app without the flag keeps them.
- **batches**: a list containing one nonexistent package continues past the failure, reports it
  and exits 1; `--file` package lists; `--all-users` reaches every user and skips gracefully.
- **specials**: `special backup`, `list`, `verify`, `restore` and `delete`.
- **reports**: `housekeeping` inventory and `--keep` planning, `outdated`.
- **root fallback**: a configured root whose storage is unavailable falls back to the
  device-encrypted root and says so.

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
for f in bin/zek lib/*.sh tests/run-tests.sh zek.sh; do sh -n "$f" || echo "SYNTAX $f"; done
```

The device runs mksh (`/system/bin/sh`); `sh -n` from Git Bash or WSL catches the common
mistakes, and the suite itself catches the rest on real hardware.