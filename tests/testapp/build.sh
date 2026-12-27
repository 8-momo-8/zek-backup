#!/bin/sh
# Builds the tiny universal test APK used by tests/emulator-matrix.sh.
# Pure Java, no resources/native libs, minSdk 26: installs on every image.
set -eu

HERE=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
SDK=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/.local/android-sdk}}
[ -d "$SDK" ] || { echo "error: set ANDROID_HOME to an Android SDK" >&2; exit 1; }
PLATFORM_JAR=$(ls -1 "$SDK"/platforms/android-34/android.jar "$SDK"/platforms/android-*/android.jar 2>/dev/null | sort -V | tail -n 1)
[ -f "$PLATFORM_JAR" ] || { echo "error: no android.jar under $SDK/platforms" >&2; exit 1; }
BUILD_TOOLS=$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -n 1)
[ -n "$BUILD_TOOLS" ] || { echo "error: no build-tools under $SDK" >&2; exit 1; }
command -v javac >/dev/null 2>&1 || { echo "error: javac not found (set JAVA_HOME)" >&2; exit 1; }

WORK=${TMPDIR:-/tmp}/zek-testapp-build
rm -rf "$WORK"
mkdir -p "$WORK/classes" "$WORK/out"
"$BUILD_TOOLS/aapt2" link -o "$WORK/unsigned.apk" \
  --manifest "$HERE/AndroidManifest.xml" -I "$PLATFORM_JAR" --java "$WORK"
javac -source 8 -target 8 -bootclasspath "$PLATFORM_JAR" -d "$WORK/classes" \
  "$HERE/src/com/zek/testapp/MainActivity.java" 2>/dev/null
"$BUILD_TOOLS/d8" --lib "$PLATFORM_JAR" --output "$WORK/out" \
  "$WORK/classes/com/zek/testapp/MainActivity.class"
python3 - "$WORK/unsigned.apk" "$WORK/out/classes.dex" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'a') as z:
    z.write(sys.argv[2], 'classes.dex')
PY
"$BUILD_TOOLS/zipalign" -f 4 "$WORK/unsigned.apk" "$WORK/aligned.apk"
"$BUILD_TOOLS/apksigner" sign \
  --ks "${DEBUG_KEYSTORE:-$HOME/.android/debug.keystore}" \
  --ks-pass pass:android --key-pass pass:android --ks-key-alias androiddebugkey \
  --out "$HERE/zek-testapp.apk" "$WORK/aligned.apk"
echo "built $HERE/zek-testapp.apk"
