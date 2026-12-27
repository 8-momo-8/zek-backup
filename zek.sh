#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
ADB_BIN=${ADB:-}
RUNTIME_APK="$SCRIPT_DIR/runtime/zek-headless.apk"
DEFAULT_OUTPUT_ZIP="$SCRIPT_DIR/../zek-root.zip"
TEMP_DIR=/data/local/tmp/zek-installer
DEFAULT_TARGET_PATH=/data/adb/zek/bin/zek
LIB_DIR="$SCRIPT_DIR/lib"

if [ -z "$ADB_BIN" ]; then
  if command -v adb >/dev/null 2>&1; then
    ADB_BIN=$(command -v adb)
  elif [ -x "$HOME/Library/Android/sdk/platform-tools/adb" ]; then
    ADB_BIN="$HOME/Library/Android/sdk/platform-tools/adb"
  fi
fi

usage() {
  cat <<'EOF'
usage:
  zek.sh build
  zek.sh install [TARGET_PATH]
  zek.sh build-install [TARGET_PATH]
  zek.sh zip [OUTPUT_FILE]

examples:
  ./zek.sh build
  ./zek.sh install
  ./zek.sh build-install /data/adb/zek/bin/zek
  ./zek.sh zip
EOF
}

ensure_adb() {
  command -v "$ADB_BIN" >/dev/null 2>&1 || {
    echo "error: adb is required (set ADB=/full/path/to/adb if it is not on PATH)" >&2
    exit 1
  }
}

build_runtime() {
  echo "==> building headless runtime"
  "$SCRIPT_DIR/engine-source/build-runtime.sh"
}

build_zip() {
  output_file=${1:-"$DEFAULT_OUTPUT_ZIP"}
  command -v zip >/dev/null 2>&1 || {
    echo "error: zip is required to build the root package archive" >&2
    exit 1
  }

  rm -f "$output_file"
  (
    cd "$SCRIPT_DIR"
    zip -r "$output_file" . \
      -x '.git/*' \
      -x 'engine-source/.gradle/*' \
      -x 'engine-source/build/*' \
      -x 'engine-source/.kotlin/*' \
      -x 'engine-source/.DS_Store' \
      -x 'webui/cache/*' \
      -x 'webui/*.log' \
      -x 'webui/__pycache__/*' \
      -x 'tests/testapp/zek-testapp.apk' \
      -x 'backups/*' \
      -x 'banking-test-apps/*' \
      -x 'credentials/*' \
      -x 'keys/*' \
      -x '*.env' \
      >/dev/null
  )
  echo "$output_file"
}

install_to_device() {
  target_path=${1:-$DEFAULT_TARGET_PATH}

  ensure_adb
  [ -f "$RUNTIME_APK" ] || build_runtime
  [ -d "$LIB_DIR" ] || {
    echo "error: $LIB_DIR is missing; the CLI is split into modules" >&2
    exit 1
  }

  echo "==> installing to connected device via adb"
  tmp_install=$(mktemp "${TMPDIR:-/tmp}/zek-install.XXXXXX")
  cat >"$tmp_install" <<'EOF'
#!/system/bin/sh

set -eu

TARGET_PATH=${1:-/data/adb/zek/bin/zek}
SOURCE_NB=${2:-}
SOURCE_RUNTIME=${3:-}
SOURCE_LIB=${4:-}
TARGET_PATH_FALLBACK=/data/local/tmp/zek/bin/zek
BASE_DIR_FALLBACK=/data/local/tmp/zek
TARGET_DIR=${TARGET_PATH%/*}
BASE_DIR=${ZK_BASE_DIR:-/data/adb/zek}
RUNTIME_FALLBACK=/data/local/tmp/zek-headless.apk
BACKUP_ROOT=${ZK_BACKUP_ROOT_DEFAULT:-/sdcard/zek}

[ "$(id -u)" = "0" ] || {
  echo "error: root is required; run via su -c" >&2
  exit 1
}

[ -n "$SOURCE_NB" ] || {
  echo "error: source CLI not found" >&2
  exit 1
}

install_target() {
  install_path=$1
  install_base=$2
  runtime_path=$3

  mkdir -p "${install_path%/*}" "$install_base" "$install_base/.tmp" "$install_base/.runtime" "$install_base/lib" "$BACKUP_ROOT"
  cp "$SOURCE_NB" "$install_path"
  chmod 0755 "$install_path"
  chmod 0700 "$install_base" "$install_base/.tmp" "$install_base/.runtime"

  if [ -n "$SOURCE_LIB" ]; then
    for lib_file in "$SOURCE_LIB"/*.sh; do
      [ -f "$lib_file" ] || continue
      cp "$lib_file" "$install_base/lib/"
      chmod 0644 "$install_base/lib/$(basename "$lib_file")"
    done
  fi

  if [ -n "$SOURCE_RUNTIME" ] && [ -f "$SOURCE_RUNTIME" ]; then
    cp "$SOURCE_RUNTIME" "$runtime_path"
    chmod 0644 "$runtime_path"
  fi

  printf '%s\n' "$install_path"
  printf '%s\n' "$install_base"
  printf '%s\n' "$runtime_path"
}

install_path=$TARGET_PATH
install_base=$BASE_DIR
runtime_path=$BASE_DIR/.runtime/zek-headless.apk

if ! install_result=$(install_target "$install_path" "$install_base" "$runtime_path" "$SOURCE_LIB" 2>/dev/null); then
  install_path=$TARGET_PATH_FALLBACK
  install_base=$BASE_DIR_FALLBACK
  runtime_path=$RUNTIME_FALLBACK
  install_result=$(install_target "$install_path" "$install_base" "$runtime_path" "$SOURCE_LIB")
  echo "warning: preferred /data/adb install path was not writable; using /data/local/tmp fallback" >&2
fi

set -- $install_result
installed_path=$1
installed_base=$2
installed_runtime=$3

cat <<EOF2
Installed:
  $installed_path

Data root:
  $installed_base

Backup root:
  $BACKUP_ROOT

Runtime engine:
  $installed_runtime
EOF2
EOF
  "$ADB_BIN" shell "mkdir -p '$TEMP_DIR/bin' '$TEMP_DIR/runtime' '$TEMP_DIR/lib'" >/dev/null
  "$ADB_BIN" push "$tmp_install" "$TEMP_DIR/install.sh" >/dev/null
  "$ADB_BIN" push "$SCRIPT_DIR/bin/zek" "$TEMP_DIR/bin/zek" >/dev/null
  "$ADB_BIN" push "$LIB_DIR" "$TEMP_DIR/lib" >/dev/null
  "$ADB_BIN" push "$RUNTIME_APK" "$TEMP_DIR/runtime/zek-headless.apk" >/dev/null
  "$ADB_BIN" push "$SCRIPT_DIR/bin/zek" /data/local/tmp/zek >/dev/null
  rm -f "$tmp_install"
  "$ADB_BIN" shell su 0 chmod 0755 "$TEMP_DIR/install.sh" "$TEMP_DIR/bin/zek"
  "$ADB_BIN" shell su 0 pm install -r "$TEMP_DIR/runtime/zek-headless.apk" >/dev/null 2>&1 || true
  "$ADB_BIN" shell su 0 sh "$TEMP_DIR/install.sh" "$target_path" "$TEMP_DIR/bin/zek" "$TEMP_DIR/runtime/zek-headless.apk" "$TEMP_DIR/lib"

  cat <<EOF
Installed:
  $target_path

Run:
  adb shell su -c 'sh $target_path help'
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] || [ $# -eq 0 ]; then
  usage
  exit 0
fi

command_name=$1
shift

case "$command_name" in
  build)
    build_runtime
    ;;
  install)
    install_to_device "${1:-$DEFAULT_TARGET_PATH}"
    ;;
  build-install)
    build_runtime
    install_to_device "${1:-$DEFAULT_TARGET_PATH}"
    ;;
  zip)
    build_zip "${1:-$DEFAULT_OUTPUT_ZIP}"
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac
