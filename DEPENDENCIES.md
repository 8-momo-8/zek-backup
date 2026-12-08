# Dependencies

## On the device

| Requirement | Note |
| --- | --- |
| Android 8.0 or newer (API 26) | the minimum the bundled engine is built for; behaviour is verified up to Android 16 |
| A real root shell | `su` from Magisk, KernelSU, SuperUser or equivalent |
| System `toybox` | `tar`, `stat`, `sed`, `awk`, `grep`, `sha256sum`, `find`, `sort`, `xargs`, `cut`, `tr` |
| `app_process64` (or `app_process` on a 32-bit-only system) | how the engine is started; no app install is needed |
| `restorecon` | present on every stock build; used to re-apply SELinux labels after a restore |
| about 4.6 MB free for the payload | plus the space your snapshots need |

Not required on the device: BusyBox, `openssl`, `zstd`, `sqlite3`. Compression, encryption and the keystore
database are done inside the engine, which carries its own `libzstd-jni` for `arm64-v8a`, `armeabi-v7a`,
`x86` and `x86_64` and loads the copy matching the device ABIs.

## On the host: using the tool

Only `adb` (Android platform-tools) is needed, and the folder itself, which you run `zek.sh` from.

## On the host: building the engine

| Requirement | Version used |
| --- | --- |
| JDK | 21 (Temurin) |
| Gradle | supplied by the wrapper in `engine-source/gradle/wrapper` (Gradle 9.3.1), downloaded automatically |
| Android Gradle plugin | 9.0.1 |
| Kotlin | 2.3.10, with the serialization plugin |
| Android SDK | platform 36 (`compileSdk` and `targetSdk`), build-tools 36.0.0 for `zipalign` and `apksigner` |
| A shell | `zek.sh` and the scripts under `engine-source/` are POSIX shell |
| `zip` | only for `zek.sh zip` |

Set `ANDROID_HOME` (or `ANDROID_SDK_ROOT`) so the build can find `zipalign` and `apksigner`, and have a
signing keystore available: the scripts sign with `$HOME/.android/debug.keystore` unless `DEBUG_KEYSTORE`
says otherwise.

### Linux

```sh
sudo apt-get install -y openjdk-21-jdk unzip zip adb
export ANDROID_HOME="$HOME/Android/Sdk"
cd engine-source && ./build-runtime.sh
```

`adb`, the SDK platform and build-tools can be installed with `sdkmanager`; the Gradle wrapper fetches the
Gradle distribution itself.

### Windows

PowerShell cannot run the shell scripts on its own, so use Git Bash or WSL for `zek.sh` and
`build-runtime.sh`:

```sh
# Git Bash or WSL
cd engine-source
ANDROID_HOME="/c/Users/<name>/AppData/Local/Android/Sdk" ./build-runtime.sh
cd ..
./zek.sh install
```

`adb` comes from the SDK platform-tools and works from PowerShell as well. From PowerShell the same build
runs through the Gradle wrapper directly, followed by `zipalign` and `apksigner` from
`build-tools\36.0.0`, which is what `build-runtime.sh` does in one step.
