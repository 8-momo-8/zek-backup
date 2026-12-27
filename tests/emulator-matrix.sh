#!/bin/sh
# Host-side cross-version emulator matrix for zek.
#
# Boots rootable AOSP x86_64 images (default tag) under KVM, installs the tiny
# universal tests/testapp fixture, deploys the working tree's zek (bin + lib +
# runtime APK), runs tests/run-tests.sh on each image and reports one line per
# Android version. Images/AVDs are created on demand with sdkmanager/avdmanager.
#
#   tests/emulator-matrix.sh
#   ZK_EMU_APIS="26 28 30 33 35 36" tests/emulator-matrix.sh
#   ZK_EMU_PORT=5554 ZK_EMU_LOGDIR=/tmp/zek-matrix tests/emulator-matrix.sh
#
# Requirements: KVM, Android SDK emulator + system-images;android-<api>;default;x86_64,
# Java (javac) and the debug keystore at ~/.android/debug.keystore.
set -u

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/.local/android-sdk}}
export ANDROID_HOME="$SDK"
export ANDROID_SDK_ROOT="$SDK"
if [ -d "$SDK/emulator" ]; then PATH="$SDK/emulator:$SDK/platform-tools:$SDK/cmdline-tools/latest/bin:$PATH"; fi
export PATH
APIS=${ZK_EMU_APIS:-"26 28 29 30 31 33 35 36"}
PORT=${ZK_EMU_PORT:-5554}
SERIAL=emulator-$PORT
LOGDIR=${ZK_EMU_LOGDIR:-/tmp/zek-emulator-matrix}
mkdir -p "$LOGDIR"
TESTAPP_APK=${ZK_TESTAPP_APK:-$ROOT/tests/testapp/zek-testapp.apk}
if [ ! -f "$TESTAPP_APK" ]; then
  "$ROOT/tests/testapp/build.sh" || exit 1
fi

command -v adb >/dev/null 2>&1 || { echo "error: adb not found" >&2; exit 1; }
command -v emulator >/dev/null 2>&1 || { echo "error: emulator not found; sdkmanager emulator" >&2; exit 1; }
command -v avdmanager >/dev/null 2>&1 || { echo "error: avdmanager not found" >&2; exit 1; }

failed=0
summary=
for api in $APIS; do
  avd=zek$api
  log="$LOGDIR/api-$api.log"
  echo "===== Android API $api ($avd) ====="
  if ! avdmanager list avd 2>/dev/null | grep -q "Name: $avd"; then
    image="system-images;android-$api;default;x86_64"
    yes | sdkmanager "$image" >/dev/null 2>&1 || { echo "FAIL API $api: could not install $image"; failed=1; continue; }
    echo no | avdmanager create avd -n "$avd" -k "$image" --force >/dev/null 2>&1 || { echo "FAIL API $api: could not create $avd"; failed=1; continue; }
  fi
  emulator -avd "$avd" -port "$PORT" -no-window -no-audio -no-boot-anim \
    -gpu swiftshader_indirect -no-snapshot -no-metrics -memory 2048 -cores 2 \
    >"$LOGDIR/emulator-$api.log" 2>&1 &
  emu_pid=$!
  booted=0
  i=0
  while [ "$i" -lt 120 ]; do
    if [ "$(adb -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
      booted=1
      break
    fi
    i=$((i + 1))
    sleep 2
  done
  if [ "$booted" != 1 ]; then
    echo "FAIL API $api: emulator did not boot"
    adb -s "$SERIAL" emu kill >/dev/null 2>&1 || true
    kill "$emu_pid" 2>/dev/null || true
    wait "$emu_pid" 2>/dev/null || true
    failed=1
    continue
  fi
  sleep 2
  adb -s "$SERIAL" root >/dev/null 2>&1 || true
  i=0
  while [ "$i" -lt 30 ]; do
    [ "$(adb -s "$SERIAL" shell id -u 2>/dev/null | tr -d '\r')" = 0 ] && break
    i=$((i + 1))
    sleep 1
  done
  # Wait until ActivityManager and PackageManager answer before installing.
  i=0
  while [ "$i" -lt 60 ]; do
    if adb -s "$SERIAL" shell service check activity 2>/dev/null | grep -q found; then
      break
    fi
    i=$((i + 1))
    sleep 1
  done
  i=0
  while [ "$i" -lt 5 ]; do
    adb -s "$SERIAL" install -r "$TESTAPP_APK" >/dev/null 2>&1 || true
    if adb -s "$SERIAL" shell pm path com.zek.testapp 2>/dev/null | grep -q 'package:'; then
      break
    fi
    i=$((i + 1))
    sleep 2
  done
  # `am start -W` can block for minutes on a freshly booted image; start without
  # waiting and poll for the fixture's seed file instead.
  i=0
  seeded=0
  while [ "$i" -lt 3 ]; do
    adb -s "$SERIAL" shell am start -n com.zek.testapp/.MainActivity >/dev/null 2>&1 || true
    j=0
    while [ "$j" -lt 30 ]; do
      if adb -s "$SERIAL" shell test -f /data/data/com.zek.testapp/files/zek-seed.txt 2>/dev/null; then
        seeded=1
        break
      fi
      j=$((j + 1))
      sleep 1
    done
    [ "$seeded" = 1 ] && break
    i=$((i + 1))
  done
  if [ "$seeded" != 1 ]; then
    echo "warn: fixture app did not seed data on API $api"
  fi
  # Deploy the working tree's payload (same layout as WebUI Install zek).
  adb -s "$SERIAL" shell "rm -rf /data/local/tmp/zek-src /data/local/tmp/zek-matrix && mkdir -p /data/local/tmp/zek-matrix/lib /data/local/tmp/zek-matrix/runtime /data/local/tmp/zek-src/tests" >/dev/null
  adb -s "$SERIAL" push "$ROOT/bin/zek" /data/local/tmp/zek-matrix/zek >/dev/null
  adb -s "$SERIAL" push "$ROOT/lib/." /data/local/tmp/zek-matrix/lib >/dev/null
  adb -s "$SERIAL" push "$ROOT/runtime/zek-headless.apk" /data/local/tmp/zek-matrix/runtime/zek-headless.apk >/dev/null
  adb -s "$SERIAL" push "$ROOT/tests/run-tests.sh" /data/local/tmp/zek-src/tests/run-tests.sh >/dev/null
  adb -s "$SERIAL" shell 'set -e; BASE=/data/adb/zek; mkdir -p "$BASE/bin" "$BASE/lib" "$BASE/.runtime" "$BASE/.tmp"; cp /data/local/tmp/zek-matrix/zek "$BASE/bin/zek"; chmod 0755 "$BASE/bin/zek"; rm -rf "$BASE/lib"; mkdir -p "$BASE/lib"; cp /data/local/tmp/zek-matrix/lib/*.sh "$BASE/lib/"; cp /data/local/tmp/zek-matrix/runtime/zek-headless.apk "$BASE/.runtime/zek-headless.apk"; echo "installed $(/data/adb/zek/bin/zek version)"' >/dev/null 2>&1
  adb -s "$SERIAL" shell "sh /data/local/tmp/zek-src/tests/run-tests.sh com.zek.testapp" >"$log" 2>&1
  rc=$?
  result=$(grep -E '^RESULT:' "$log" | tail -n 1)
  fails=$(grep -c '^FAIL' "$log" || true)
  release=$(adb -s "$SERIAL" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')
  if [ "$rc" = 0 ]; then
    echo "PASS API $api (Android $release): $result"
  else
    echo "FAIL API $api (Android $release): $result ($fails failing checks; see $log)"
    grep '^FAIL' "$log" | head -n 12 | sed 's/^/    /'
    failed=1
  fi
  summary="$summary
$api=$rc"
  adb -s "$SERIAL" emu kill >/dev/null 2>&1 || true
  wait "$emu_pid" 2>/dev/null || true
done
printf '\nmatrix:%s\n' "$summary"
[ "$failed" = 0 ]
