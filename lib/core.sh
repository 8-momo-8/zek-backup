#
# zek lib/core.sh - globals, backup-root resolution, engine launch, temp and snapshot plumbing.
#
# Part of zek. Sourced by bin/zek; not executable on its own.
#


ZK_VERSION=0.5.1
ZK_BASE_DIR=${ZK_BASE_DIR:-/data/adb/zek}
ZK_BACKUP_ROOT_DEFAULT=${ZK_BACKUP_ROOT_DEFAULT:-/sdcard/zek}
# Device-encrypted snapshot root, used when the configured root's storage is
# locked: /sdcard lives on credential-encrypted storage on many devices, and
# that storage stays unavailable until the device is unlocked once after boot.
# /data/local/tmp is device-encrypted, so it is reachable as root from the
# moment boot finishes, whatever the screen lock does.
ZK_FALLBACK_ROOT_DEFAULT=${ZK_FALLBACK_ROOT_DEFAULT:-/data/local/tmp/zek}
ZK_TMP_ROOT_DEFAULT=$ZK_BASE_DIR/.tmp
ZK_RUNTIME_ROOT_DEFAULT=$ZK_BASE_DIR/.runtime
ZK_BACKUP_ROOT=$ZK_BACKUP_ROOT_DEFAULT
ZK_TMP_ROOT=$ZK_TMP_ROOT_DEFAULT
ZK_ENGINE_APK=${ZK_ENGINE_APK:-$ZK_RUNTIME_ROOT_DEFAULT/zek-headless.apk}
ZK_ENGINE_CLASS=com.zek.backup.engine.cli.HeadlessMain
ZK_COMPANION_SERVICE=com.zek.backup.engine.cli.HeadlessInstallerService
ZK_ENGINE_LAUNCHER=
ZK_UTILBOX=
ZK_PASSWORD_FILE=${ZK_PASSWORD_FILE:-}
ZK_PASSWORD_ENV_NAME=${ZK_PASSWORD_ENV_NAME:-}

# One resolver for every live package fact: the engine reads PackageManager and prints shell
# assignments, and this picks a single field out of them without disturbing other variables.
# The answer is cached in a file, because callers ask from inside $( ) subshells where a shell
# variable cannot survive, and asking field by field used to start the engine once per field.
# Anything that can change the package invalidates the cache.
ZK_PACKAGE_INFO_CACHE_DIR=${ZK_RUNTIME_ROOT_DEFAULT:-/data/local/tmp}/package-info/$$

# Every keystore question is answered by the same engine command, and the answer for one database and one
# UID cannot change during a run unless a merge rewrites rows. Like package-info the answer is cached in a
# file, because callers ask from inside $( ) subshells where a shell variable cannot survive.
ZK_KEYSTORE_INSPECT_CACHE_DIR=${ZK_RUNTIME_ROOT_DEFAULT:-/data/local/tmp}/keystore-inspect/$$

# ---------------------------------------------------------------------------
# Special backups: device state that belongs to no single app - SMS/MMS, the
# call log and the wifi networks. One snapshot directory under _special, the
# same archive code path as app data, and a plain key=value metadata file of
# its own. The provider databases are checkpointed before they are copied so
# the copy is complete, and the wifi XML is parsed into ready-to-run
# `cmd wifi add-network` commands, because copying the XML to another device
# does not carry the networks.
# ---------------------------------------------------------------------------

ZK_SPECIAL_DIR_NAME=_special


zek_ui() {
  printf '%s\n' "$*" >&2
}

zek_die() {
  zek_ui "error: $*"
  exit 1
}

zek_is_root() {
  [ "$(id -u)" = "0" ]
}

zek_require_root() {
  if ! zek_is_root; then
    zek_die "root is required; run from a root shell or via: su 0 zek ..."
  fi
}

zek_detect_utilbox() {
  if [ -z "${ZK_UTILBOX:-}" ]; then
    ZK_UTILBOX=$(command -v toybox 2>/dev/null)
    [ -n "$ZK_UTILBOX" ] || zek_die "toybox is required but was not found on this device"
  fi
}

zek_ub() {
  "$ZK_UTILBOX" "$@"
}

zek_detect_engine_launcher() {
  if [ -z "${ZK_ENGINE_LAUNCHER:-}" ]; then
    if [ -x /system/bin/app_process64 ]; then
      ZK_ENGINE_LAUNCHER=/system/bin/app_process64
    elif [ -x /system/bin/app_process ]; then
      ZK_ENGINE_LAUNCHER=/system/bin/app_process
    else
      return 1
    fi
  fi
}

zek_engine_available() {
  [ -f "$ZK_ENGINE_APK" ] && zek_detect_engine_launcher
}

zek_engine_run() {
  engine_command=$1
  shift

  zek_engine_available || return 1

  CLASSPATH="$ZK_ENGINE_APK" "$ZK_ENGINE_LAUNCHER" /system/bin "$ZK_ENGINE_CLASS" "$engine_command" "$@"
}

zek_ensure_dirs() {
  zek_resolve_backup_root
  mkdir -p "$ZK_BACKUP_ROOT" "$ZK_TMP_ROOT" "$ZK_RUNTIME_ROOT_DEFAULT" 2>/dev/null || true
  chmod 0700 "$ZK_BASE_DIR" "$ZK_TMP_ROOT" "$ZK_RUNTIME_ROOT_DEFAULT" 2>/dev/null || true
  # Temp files from interrupted runs older than a day are stale; drop them so a failed run never
  # leaves hundreds of megabytes behind.
  find "$ZK_TMP_ROOT" -mindepth 1 -mtime +0 -exec rm -rf {} + 2>/dev/null || true
  # Every command starts with a fresh view of PackageManager and of the keystore probes.
  # The directories are per-process ($$) so concurrent zek runs (e.g. WebUI jobs)
  # never delete each other's cache; stale directories from killed runs are swept
  # once they are older than a day.
  rm -rf "$ZK_PACKAGE_INFO_CACHE_DIR" 2>/dev/null || true
  rm -rf "${ZK_KEYSTORE_INSPECT_CACHE_DIR:-}" 2>/dev/null || true
  find "${ZK_RUNTIME_ROOT_DEFAULT}/package-info" -mindepth 1 -maxdepth 1 -mtime +0 -exec rm -rf {} + 2>/dev/null || true
  find "${ZK_RUNTIME_ROOT_DEFAULT}/keystore-inspect" -mindepth 1 -maxdepth 1 -mtime +0 -exec rm -rf {} + 2>/dev/null || true
  if [ -n "$ZK_ROOT_NOTE" ] && [ "$ZK_ROOT_NOTE_SHOWN" != 1 ]; then
    ZK_ROOT_NOTE_SHOWN=1
    zek_ui "note: $ZK_ROOT_NOTE"
  fi
}

# True when snapshots can be written and read under this root right now.
zek_root_usable() {
  root_probe=$1
  # Unique probe per process: concurrent zek invocations must not delete each
  # other's probe file in the same root and falsely report the root as locked.
  root_probe_file=$root_probe/.zek-root-probe.$$
  mkdir -p "$root_probe" 2>/dev/null || return 1
  if ! (printf 'ok\n' >"$root_probe_file") 2>/dev/null; then
    rm -f "$root_probe_file" 2>/dev/null || true
    return 1
  fi
  rm -f "$root_probe_file" 2>/dev/null || true
  return 0
}

# True when the root holds at least one package snapshot directory.
zek_root_has_snapshots() {
  root_scan=$1
  [ -d "$root_scan" ] || return 1
  for root_candidate in "$root_scan"/*; do
    [ -d "$root_candidate" ] || continue
    root_name=${root_candidate##*/}
    case "$root_name" in
      _traces|_special) continue ;;
      .*|*.zek-damaged) continue ;;
    esac
    return 0
  done
  return 1
}

# Picks the backup root for this run from whatever ZK_BACKUP_ROOT currently
# holds, so it is safe to call again after an explicit --root changed it. The
# configured root wins whenever its storage is available; when it is not - on
# many devices /sdcard is credential-encrypted storage that stays locked until
# the device is unlocked once after boot - the device-encrypted fallback keeps
# backup and restore working while the screen is locked. When both roots are
# reachable but only one holds snapshots, the one with snapshots wins, so a
# run never misses a snapshot that merely lives on the other root.
zek_resolve_backup_root() {
  ZK_BACKUP_ROOT_CONFIGURED=$ZK_BACKUP_ROOT
  ZK_ROOT_NOTE=

  if zek_root_usable "$ZK_BACKUP_ROOT"; then
    ZK_RESOLVED_ROOT=$ZK_BACKUP_ROOT
  elif zek_root_usable "$ZK_FALLBACK_ROOT_DEFAULT"; then
    ZK_RESOLVED_ROOT=$ZK_FALLBACK_ROOT_DEFAULT
    ZK_ROOT_NOTE="the configured backup root $ZK_BACKUP_ROOT is not available (its storage is locked until the device is unlocked once after boot); using $ZK_FALLBACK_ROOT_DEFAULT"
  else
    zek_die "no usable backup root: $ZK_BACKUP_ROOT and $ZK_FALLBACK_ROOT_DEFAULT are both unavailable"
  fi

  if ! zek_root_has_snapshots "$ZK_RESOLVED_ROOT"; then
    for zek_other_root in "$ZK_BACKUP_ROOT_CONFIGURED" "$ZK_FALLBACK_ROOT_DEFAULT"; do
      [ "$zek_other_root" = "$ZK_RESOLVED_ROOT" ] && continue
      zek_root_usable "$zek_other_root" || continue
      zek_root_has_snapshots "$zek_other_root" || continue
      ZK_ROOT_NOTE="$ZK_ROOT_NOTE${ZK_ROOT_NOTE:+; }the snapshots live under $zek_other_root; using that root for this run"
      ZK_RESOLVED_ROOT=$zek_other_root
      break
    done
  fi

  if [ "${ZK_LAST_RESOLVED_ROOT:-}" != "$ZK_RESOLVED_ROOT" ]; then
    ZK_LAST_RESOLVED_ROOT=$ZK_RESOLVED_ROOT
    ZK_ROOT_NOTE_SHOWN=0
  fi

  ZK_BACKUP_ROOT=$ZK_RESOLVED_ROOT
}

zek_now() {
  zek_ub date '+%Y-%m-%d-%H-%M-%S'
}

zek_now_iso() {
  zek_ub date '+%Y-%m-%dT%H:%M:%S%z'
}

# Splits one TSV line from the engine into ZK_F1..ZK_F13 while preserving empty
# columns. Android's `read` with IFS=<tab> collapses adjacent whitespace fields,
# and old Android releases do not ship awk, so parameter expansion is the only
# fast portable parser.
zek_tsv_split13() {
  ZK_TSV_REST=$1
  ZK_F1=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F2=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F3=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F4=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F5=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F6=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F7=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F8=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F9=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F10=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F11=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F12=${ZK_TSV_REST%%	*}; ZK_TSV_REST=${ZK_TSV_REST#*	}
  ZK_F13=$ZK_TSV_REST
}

zek_validate_snapshot_name() {
  snapshot_name=$1
  case "$snapshot_name" in
    ''|.|..|.*|*/*)
      zek_die "invalid snapshot name '$snapshot_name'"
      ;;
    *[!A-Za-z0-9._-]*)
      zek_die "snapshot name may only contain letters, numbers, dot, underscore, and dash"
      ;;
  esac
}

zek_parent_dir() {
  path=$1
  case "$path" in
    */*) printf '%s\n' "${path%/*}" ;;
    *) printf '.\n' ;;
  esac
}

zek_join_pipe() {
  list=$1
  first=1
  for item in $list; do
    if [ "$first" = 1 ]; then
      printf '%s' "$item"
      first=0
    else
      printf '|%s' "$item"
    fi
  done
}

zek_file_size() {
  file_path=$1
  wc -c <"$file_path" | tr -d ' '
}

zek_dir_size() {
  dir_path=$1
  total_size=0
  for candidate in "$dir_path"/*; do
    [ -e "$candidate" ] || continue
    [ -f "$candidate" ] || continue
    total_size=$((total_size + $(zek_file_size "$candidate")))
  done
  printf '%s\n' "$total_size"
}

zek_temp_file() {
  mktemp "$ZK_TMP_ROOT/zek.XXXXXX"
}

zek_temp_dir() {
  mktemp -d "$ZK_TMP_ROOT/zek.XXXXXX"
}

zek_shell_assignment_value() {
  field_name=$1
  assignment_block=$2

  printf '%s\n' "$assignment_block" |
    sed -n "s/^$field_name='\(.*\)'$/\1/p;s/^$field_name=\(.*\)$/\1/p" |
    head -n 1
}

# Strips the surrounding quotes from one assignment's value with no subshell; the caller reads the result
# from ZK_FIELD_VALUE. Command substitutions are not free - about 28 ms each on a phone - so a caller that
# wants several fields from the same block collects them in one pass with this.
zek_assignment_value() {
  ZK_FIELD_VALUE=$1
  case "$ZK_FIELD_VALUE" in
    "'"*"'")
      ZK_FIELD_VALUE=${ZK_FIELD_VALUE#\'}
      ZK_FIELD_VALUE=${ZK_FIELD_VALUE%\'}
      ;;
  esac
}

zek_is_numeric() {
  case "$1" in
    ''|*[!0-9]*)
      return 1
      ;;
    *)
      return 0
      ;;
  esac
}

zek_metadata_file_for_snapshot() {
  package_name=$1
  snapshot_dir=$2
  snapshot_id=${snapshot_dir##*/}
  package_root=$ZK_BACKUP_ROOT/$package_name

  for candidate in "$package_root/$snapshot_id.properties" "$snapshot_dir/backup.properties"; do
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

zek_metadata_file_for_dir() {
  source_dir=$1
  package_name=$2

  for candidate in "$source_dir/backup.properties" "$source_dir/$package_name.properties"; do
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

zek_reset_metadata_env() {
  unset user_id profile_id package_label version_name version_code source_dir split_source_dirs split_apk_names base_apk_name is_system backup_date compression compression_type cipher_type iv iv_base64 cpu_arch permissions ssaid installer_package_name size has_apk has_data has_app_data has_device_protected has_devices_protected_data has_external has_external_data has_obb has_obb_data has_media has_media_data has_keystore has_keystore_data persistent note backup_version_code created_at
}

zek_load_metadata() {
  package_name=$1
  metadata_file=$2
  package_root=$ZK_BACKUP_ROOT/$package_name

  zek_reset_metadata_env
  metadata_env=$(zek_engine_run read-props --input "$metadata_file" --backup-root "$package_root" 2>/dev/null) ||
    zek_die "could not read snapshot metadata: $metadata_file"
  eval "$metadata_env"
}

zek_is_empty_directory() {
  dir_path=$1
  [ -d "$dir_path" ] || return 1
  [ -z "$(ls -A "$dir_path" 2>/dev/null)" ]
}

zek_derive_apk_names_from_sources() {
  if [ -z "${base_apk_name:-}" ] && [ -n "${source_dir:-}" ]; then
    base_apk_name=${source_dir##*/}
  fi

  if [ -z "${split_apk_names:-}" ] && [ -n "${split_source_dirs:-}" ]; then
    split_name_list=
    old_ifs=$IFS
    IFS='|'
    for split_source_path in $split_source_dirs; do
      [ -n "$split_source_path" ] || continue
      split_name_list="$split_name_list ${split_source_path##*/}"
    done
    IFS=$old_ifs
    split_apk_names=$(zek_join_pipe "$split_name_list")
  fi
}

zek_source_has_apk_files() {
  source_dir=$1

  for candidate in "$source_dir"/*.apk; do
    [ -f "$candidate" ] && return 0
  done

  return 1
}

zek_latest_snapshot() {
  package_name=$1
  package_root=$ZK_BACKUP_ROOT/$package_name
  [ -d "$package_root" ] || return 1
  latest=
  latest_mtime=
  for candidate in "$package_root"/*; do
    [ -d "$candidate" ] || continue
    case "${candidate##*/}" in
      .*|*.zek-damaged) continue ;;
    esac
    candidate_mtime=$(stat -c %Y "$candidate" 2>/dev/null || printf '0')
    if [ -z "$latest" ] || [ "$candidate_mtime" -gt "$latest_mtime" ]; then
      latest=$candidate
      latest_mtime=$candidate_mtime
    fi
  done
  [ -n "$latest" ] || return 1
  printf '%s\n' "$latest"
}

zek_snapshot_dir() {
  package_name=$1
  snapshot_id=$2

  if [ -n "$snapshot_id" ]; then
    [ -d "$ZK_BACKUP_ROOT/$package_name/$snapshot_id" ] || zek_die "snapshot '$snapshot_id' was not found for $package_name"
    printf '%s\n' "$ZK_BACKUP_ROOT/$package_name/$snapshot_id"
    return 0
  fi

  zek_latest_snapshot "$package_name" || {
    if [ "${ZK_RESOLVED_ROOT:-}" = "$ZK_FALLBACK_ROOT_DEFAULT" ]; then
      zek_die "no snapshots were found for $package_name under $ZK_BACKUP_ROOT; the snapshots may live on $ZK_BACKUP_ROOT_CONFIGURED, whose storage is locked until the device is unlocked once after boot"
    fi
    zek_die "no snapshots were found for $package_name"
  }
}
