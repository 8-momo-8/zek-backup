# Zek Engine Source

A standalone Kotlin/Android project that builds the headless engine bundled with the CLI.

The engine is not an app you launch. `bin/zek` starts it through `app_process64` (`app_process` on a
32-bit-only system) with the APK placed on `CLASSPATH`, runs one or more commands, and exits. It owns
everything that touches an Android framework or a codec, so the shell side needs no `openssl`, `zstd`,
`sqlite3` or BusyBox.

## Entry point

```text
com.zek.backup.engine.cli.HeadlessMain
```

| Command | What it does |
| --- | --- |
| `version` | engine version, and its own crypto/zstd/keystore capability report |
| `selftest` | asserts the keystore round-trips in both layouts, plus codec and crypto checks |
| `package-info` | label, versions, UID, source and split paths, requested and granted permissions, installer package; with `--with-keystore`, the keystore layout and entries for that UID in the same answer |
| `plan-snapshot` | picks the snapshot directory and metadata file names |
| `write-props` / `read-props` | writes and reads the snapshot metadata format |
| `apk-info` | reads package facts straight out of an APK file |
| `codec` | gzip or zstd compression plus AES-256-GCM encryption, in one call |
| `keystore-merge` | merges one app's keystore rows into the shared `persistent.sqlite` |
| `keystore-remap` | rewrites keystore namespaces after a UID change |
| `keystore-inspect` | lists the keystore entries belonging to one UID |
| `keystore-prefs` | unwraps and re-wraps `EncryptedSharedPreferences` key sets, one file or a whole batch (`--files`) in one start |
| `install-apks` | installs base and split APKs through a `PackageInstaller` session |

## Origin

Every source file here is original zek work under the Apache License 2.0 (see
[../LICENSE](../LICENSE) and [../NOTICE](../NOTICE)). The snapshot metadata is a stable data
contract of its own: field names and order, ISO-8601 timestamps, the `<timestamp>-user_<id>`
directory naming and the `.properties` placement - so snapshots written by any version of zek
keep reading.

## Building

Requirements are listed in [../DEPENDENCIES.md](../DEPENDENCIES.md).

```sh
./gradlew assembleRelease     # Gradle wrapper, JDK 21, Android SDK platform 36
./build-runtime.sh            # build, zipalign, sign, then copy to ../runtime/zek-headless.apk
```

`build-runtime.sh` signs with `$HOME/.android/debug.keystore` unless `DEBUG_KEYSTORE` points somewhere
else, and needs `ANDROID_HOME` (or `ANDROID_SDK_ROOT`) set so it can find `zipalign` and `apksigner`.
