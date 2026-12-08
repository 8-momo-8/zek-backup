# Install

`zek` is a shell command plus one bundled payload. Nothing is installed system-wide and no other backup
app is required.

## Requirements

See [DEPENDENCIES.md](DEPENDENCIES.md) for the short list. In one line: a rooted Android 8.0 or newer
device with a real root shell, and `adb` on the host if you install from a computer.

## Install on the device

Copy the `zek/` folder to the device and run it from a root shell:

```sh
su 0 './zek.sh install'
```

That puts the command at `/data/adb/zek/bin/zek`, the engine at `/data/adb/zek/.runtime/zek-headless.apk`
and creates the snapshot root `/sdcard/zek`. To install somewhere else, pass the target path:

```sh
su 0 './zek.sh install /data/local/tmp/zek/bin/zek'
```

If `/data/adb` is not writable, the installer falls back to `/data/local/tmp` and says so.

## Install from a host with adb

```sh
./zek.sh install          # install the payload that is already built
./zek.sh build-install    # build the engine from source first, then install
./zek.sh zip              # build the distributable package
```

`zek.sh` is a POSIX shell script: run it from a Unix shell, or from Git Bash or WSL on Windows.

## Check it worked

```sh
adb shell su 0 '/data/adb/zek/bin/zek doctor'
```

`zek doctor` reports the device, root access, the engine version and its own crypto and keystore
self-tests, the tools the CLI needs, whether the backup root is writable and how much space is free, and
the keystore service, layout and device instance - all in one pass.

On some devices the root shell does not carry `/data/adb/zek/bin` in `PATH`. If `zek: inaccessible or not
found` appears, use the absolute path, or widen the path for one command:

```sh
adb shell su 0 'PATH=$PATH:/data/adb/zek/bin zek help'
```

## First backup and restore

```sh
su 0 zek backup com.example.app
su 0 zek snapshots com.example.app
su 0 zek restore com.example.app
```

Snapshots live under `/sdcard/zek/<package>/<snapshot>/`, with the metadata in a sibling
`<snapshot>.properties` file.

## Moving between devices

Move the whole package, not just the payload APK:

1. Copy the `zek/` folder (or the built `zek-root.zip`) to the other device or host.
2. Install it with `zek.sh install`.
3. Copy or keep the snapshot data under `/sdcard/zek`.
4. Run `zek` from a root shell on the target device.

The payload APK alone is not an app: it has no launcher, and its permissions come from the root shell that
starts it.

## Removing it

Delete the install directory and, if you no longer need them, the snapshots:

```sh
su 0 rm -rf /data/adb/zek
su 0 rm -rf /sdcard/zek
```
