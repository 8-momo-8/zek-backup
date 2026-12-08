# Contributing

## Layout

- `bin/zek` - the CLI entry point: it resolves the library directory next to itself, sources every
  module and dispatches. The CLI is split into `lib/*.sh`, one module per job (see below).
- `lib/` - the CLI modules: `core` (globals, roots, engine launch), `packages`, `metadata`,
  `keystore`, `archive`, `backup`, `restore`, `special`, `trace`, `maintenance`, `reports` and
  `cli` (parser, help, dispatch). Each is a POSIX shell file sourced by `bin/zek`, never executed
  on its own.
- `tests/run-tests.sh` - the on-device test suite; see [docs/testing.md](docs/testing.md).
- `zek.sh` - host and on-device helper: `build`, `install`, `build-install`, `zip`.
- `engine-source/` - the Kotlin/Android source project for the bundled headless engine.
- `runtime/` - the built engine payload, tracked so the package is usable without a build.
- `docs/` - architecture, keystore rules, the testing guide and the measured speed log.

## Building

```sh
cd engine-source
./build-runtime.sh      # writes runtime/zek-headless.apk
cd ..
./zek.sh zip
```

Requirements are listed in [DEPENDENCIES.md](DEPENDENCIES.md).

## Testing

The suite lives in `tests/run-tests.sh` and runs on the device against the installed CLI; it
covers every command end to end and prints one PASS or FAIL line per check. See
[docs/testing.md](docs/testing.md) for running it and adding checks.

```sh
# host: syntax-check every shell file before a commit
for f in bin/zek lib/*.sh tests/run-tests.sh zek.sh; do sh -n "$f" || echo "SYNTAX $f"; done

# device: run the suite (as root)
adb push bin lib tests /data/local/tmp/zek-src
adb shell su 0 sh -c 'sh /data/local/tmp/zek-src/tests/run-tests.sh'
```

There is also a manual expectation that predates the suite and still holds: for a change that
touches backup or restore behaviour, a previous build and the new one, run back to back over the
same app, produce the same archive entry lists, the same extracted trees and metadata that
differs only in its timestamp. Speed changes are not accepted on their own: they have to come
with that same-output comparison.

## Style rules the codebase follows

- **POSIX shell**, no bashisms: the CLI runs under the device shell, not bash.
- **One code path per job.** No fallback chains. If a step cannot be done, the command fails with an error
  instead of quietly trying a second method.
- **The engine owns Android, the shell owns files.** Anything that talks to a framework or a codec lives in
  the engine; the shell tars, moves, repairs ownership and relabels.
- **Never delete device data.** State that cannot be carried is set aside by renaming, not removed.
- **Generic across Android versions and vendors.** Behaviour is chosen from what the device reports (the
  keystore database, the ABI list, the service state) rather than from a version comparison or a
  vendor-specific guess.
- **Measure before optimising, and say what was measured.** Timings in the docs are results, not estimates.

## Commit messages

Imperative subject, and a body that explains the reason when the change is not obvious. For example:

```
answer every keystore question once per run

The engine was started six times per backup to ask the same question about the same database.
```

## License

By contributing, you agree that your contributions are licensed under the Apache License 2.0, the same
terms as the project - see [LICENSE](LICENSE) and [NOTICE](NOTICE).
