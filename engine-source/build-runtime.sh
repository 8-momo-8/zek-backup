#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
RUNTIME_DIR="$SCRIPT_DIR/../runtime"
RUNTIME_APK="$RUNTIME_DIR/zek-headless.apk"

if [ -z "${ANDROID_HOME:-}" ] && [ -z "${ANDROID_SDK_ROOT:-}" ] && [ -d "$HOME/Library/Android/sdk" ]; then
  export ANDROID_HOME="$HOME/Library/Android/sdk"
fi

find_tool() {
  tool_name=$1
  if command -v "$tool_name" >/dev/null 2>&1; then
    command -v "$tool_name"
    return 0
  fi

  for root in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}" "$HOME/Library/Android/sdk"; do
    [ -n "$root" ] || continue
    candidate=$(find "$root/build-tools" -type f -name "$tool_name" 2>/dev/null | sort -V | tail -n 1)
    if [ -n "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

(
  cd "$SCRIPT_DIR"
  ./gradlew --no-daemon assembleRelease
)

OUTPUT_APK=$(find "$SCRIPT_DIR/build/outputs/apk/release" -maxdepth 1 -name '*.apk' | head -n 1)

[ -n "$OUTPUT_APK" ] || {
  echo "error: no release APK was produced" >&2
  exit 1
}

mkdir -p "$RUNTIME_DIR"
ZIPALIGN=$(find_tool zipalign || true)
APKSIGNER=$(find_tool apksigner || true)
DEBUG_KEYSTORE=${DEBUG_KEYSTORE:-$HOME/.android/debug.keystore}

if [ -n "$ZIPALIGN" ] && [ -f "$DEBUG_KEYSTORE" ]; then
  ALIGNED_APK=$(mktemp "$RUNTIME_DIR/zek-headless-aligned.XXXXXX.apk")
  "$ZIPALIGN" -f 4 "$OUTPUT_APK" "$ALIGNED_APK"
else
  ALIGNED_APK="$OUTPUT_APK"
fi

if [ -n "$APKSIGNER" ] && [ -f "$DEBUG_KEYSTORE" ]; then
  "$APKSIGNER" sign \
    --ks "$DEBUG_KEYSTORE" \
    --ks-key-alias androiddebugkey \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$RUNTIME_APK" \
    "$ALIGNED_APK"
else
  cp "$ALIGNED_APK" "$RUNTIME_APK"
fi

if [ "$ALIGNED_APK" != "$OUTPUT_APK" ]; then
  rm -f "$ALIGNED_APK"
fi
echo "$RUNTIME_APK"
