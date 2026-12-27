

zek_special_root() {
  printf '%s/%s\n' "$ZK_BACKUP_ROOT" "$ZK_SPECIAL_DIR_NAME"
}

# Provider database locations differ by device and Android version, so each
# kind is looked for at every known location and the first file that exists
# wins. The call log additionally has to carry a calls table, because devices
# keep several provider databases side by side. /data/data is only a valid
# fallback for user 0: it is that user's directory under another name.
zek_special_sms_db_candidates() {
  if [ "$1" = 0 ]; then
    printf '%s\n' \
      "/data/user/$1/com.android.providers.telephony/databases/mmssms.db" \
      "/data/data/com.android.providers.telephony/databases/mmssms.db"
  else
    printf '%s\n' "/data/user/$1/com.android.providers.telephony/databases/mmssms.db"
  fi
}

zek_special_calllog_db_candidates() {
  if [ "$1" = 0 ]; then
    printf '%s\n' \
      "/data/user/$1/com.android.providers.telephony/databases/telephony.db" \
      "/data/user/$1/com.android.providers.contacts/databases/calllog.db" \
      "/data/data/com.android.providers.telephony/databases/telephony.db" \
      "/data/data/com.android.providers.contacts/databases/calllog.db"
  else
    printf '%s\n' \
      "/data/user/$1/com.android.providers.telephony/databases/telephony.db" \
      "/data/user/$1/com.android.providers.contacts/databases/calllog.db"
  fi
}

zek_special_wifi_config_candidates() {
  printf '%s\n' \
    "/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml" \
    "/data/misc/wifi/WifiConfigStore.xml" \
    "/data/misc_ce/$1/apexdata/com.android.wifi/WifiConfigStore.xml"
}

# /data/user/0/com.android.providers.telephony/databases/mmssms.db -> com.android.providers.telephony
zek_special_provider_package_of() {
  special_db_path=$1
  special_rest=$special_db_path
  case "$special_rest" in
    /data/user/*/) special_rest=${special_rest#/data/user/*/} ;;
    /data/data/*) special_rest=${special_rest#/data/data/} ;;
    *) printf '\n'; return 0 ;;
  esac
  printf '%s\n' "${special_rest%%/*}"
}

# True when the database exists and holds the named table. The engine's db-info
# reports one count_<table> line per table it finds.
zek_special_db_has_table() {
  special_probe_db=$1
  special_probe_table=$2
  [ -f "$special_probe_db" ] || return 1
  zek_engine_run db-info --file "$special_probe_db" 2>/dev/null |
    grep -q "^count_${special_probe_table}="
}

# The special metadata is plain key=value lines written by this tool, so it is
# read line by line and split on the first '=' only; values keep their spaces.
# Surrounding single quotes are stripped when present, so hand-edited files
# written the quoted way still load.
zek_special_load_metadata() {
  special_props_file=$1

  special_user_id=
  special_sms_db=
  special_sms_provider=
  special_sms_owner=
  special_sms_count=
  special_calllog_db=
  special_calllog_provider=
  special_calllog_owner=
  special_calllog_count=
  special_wifi_config=
  special_wifi_owner=
  special_wifi_networks=
  special_compression=
  special_cipher=

  special_meta=$(cat "$special_props_file" 2>/dev/null) || return 1
  while IFS= read -r special_meta_line; do
    case "$special_meta_line" in
      *=*) ;;
      *) continue ;;
    esac
    special_meta_key=${special_meta_line%%=*}
    special_meta_value=${special_meta_line#*=}
    case "$special_meta_value" in
      "'"*"'")
        special_meta_value=${special_meta_value#\'}
        special_meta_value=${special_meta_value%\'}
        ;;
    esac
    case "$special_meta_key" in
      user_id) special_user_id=$special_meta_value ;;
      sms_db) special_sms_db=$special_meta_value ;;
      sms_provider) special_sms_provider=$special_meta_value ;;
      sms_owner) special_sms_owner=$special_meta_value ;;
      sms_count) special_sms_count=$special_meta_value ;;
      calllog_db) special_calllog_db=$special_meta_value ;;
      calllog_provider) special_calllog_provider=$special_meta_value ;;
      calllog_owner) special_calllog_owner=$special_meta_value ;;
      calllog_count) special_calllog_count=$special_meta_value ;;
      wifi_config) special_wifi_config=$special_meta_value ;;
      wifi_owner) special_wifi_owner=$special_meta_value ;;
      wifi_networks) special_wifi_networks=$special_meta_value ;;
      compression) special_compression=$special_meta_value ;;
      cipher) special_cipher=$special_meta_value ;;
    esac
  done <<EOF
$special_meta
EOF
}

zek_special_find_snapshot_dir() {
  special_lookup_id=$1
  special_lookup_root=$(zek_special_root)

  [ -d "$special_lookup_root" ] || return 1

  if [ -n "$special_lookup_id" ]; then
    zek_validate_snapshot_name "$special_lookup_id"
    [ -d "$special_lookup_root/$special_lookup_id" ] || return 1
    printf '%s\n' "$special_lookup_root/$special_lookup_id"
    return 0
  fi

  special_found=
  special_found_mtime=
  for special_candidate in "$special_lookup_root"/*; do
    [ -d "$special_candidate" ] || continue
    case "${special_candidate##*/}" in
      *.zek-damaged) continue ;;
    esac
    special_candidate_mtime=$(stat -c %Y "$special_candidate" 2>/dev/null || printf '0')
    if [ -z "$special_found" ] || [ "$special_candidate_mtime" -gt "$special_found_mtime" ]; then
      special_found=$special_candidate
      special_found_mtime=$special_candidate_mtime
    fi
  done
  [ -n "$special_found" ] || return 1
  printf '%s\n' "$special_found"
}

zek_cmd_special_backup() {
  special_what=sms,calllogs,wifi
  special_snapshot_name=
  special_force=0
  special_compression=gz
  special_encryption=none
  special_user_id=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --what)
        [ "$#" -ge 2 ] || zek_die "--what requires a value"
        special_what=$2
        shift 2
        ;;
      --snapshot-name)
        [ "$#" -ge 2 ] || zek_die "--snapshot-name requires a value"
        special_snapshot_name=$2
        shift 2
        ;;
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      --compression)
        [ "$#" -ge 2 ] || zek_die "--compression requires a value"
        special_compression=$2
        shift 2
        ;;
      --encrypt)
        [ "$#" -ge 2 ] || zek_die "--encrypt requires a value"
        special_encryption=$2
        shift 2
        ;;
      --password-file)
        [ "$#" -ge 2 ] || zek_die "--password-file requires a value"
        ZK_PASSWORD_FILE=$2
        shift 2
        ;;
      --password-env)
        [ "$#" -ge 2 ] || zek_die "--password-env requires a value"
        ZK_PASSWORD_ENV_NAME=$2
        shift 2
        ;;
      --user)
        [ "$#" -ge 2 ] || zek_die "--user requires a value"
        special_user_id=$2
        shift 2
        ;;
      --force)
        special_force=1
        shift
        ;;
      *)
        zek_die "unknown special backup option '$1'"
        ;;
    esac
  done

  case "$special_encryption" in
    none|password) ;;
    *) zek_die "encryption must be 'none' or 'password'" ;;
  esac
  if [ "$special_encryption" = password ]; then
    zek_password_value >/dev/null 2>&1 || zek_die "encrypted backups require ZK_PASSWORD, --password-file, or --password-env"
  fi

  special_compression=$(zek_normalize_compression "$special_compression")

  special_want_sms=0
  special_want_calllogs=0
  special_want_wifi=0
  special_old_ifs=$IFS
  IFS=','
  for special_token in $special_what; do
    case "$special_token" in
      sms) special_want_sms=1 ;;
      calllogs|calllog) special_want_calllogs=1 ;;
      wifi) special_want_wifi=1 ;;
      ''|all) special_want_sms=1; special_want_calllogs=1; special_want_wifi=1 ;;
      *)
        IFS=$special_old_ifs
        zek_die "unknown special type '$special_token' (use sms, calllogs, wifi or all)"
        ;;
    esac
  done
  IFS=$special_old_ifs

  zek_ensure_dirs
  special_root=$(zek_special_root)
  mkdir -p "$special_root"

  if [ -n "$special_snapshot_name" ]; then
    zek_validate_snapshot_name "$special_snapshot_name"
    special_snapshot_id=$special_snapshot_name
  else
    special_snapshot_id="$(zek_now)-user_$special_user_id"
  fi

  special_dir=$special_root/$special_snapshot_id
  special_props=$special_root/$special_snapshot_id.properties

  if [ -e "$special_dir" ] || [ -e "$special_props" ]; then
    if [ "$special_force" != 1 ]; then
      zek_die "special snapshot '$special_snapshot_id' already exists; use --force to replace it"
    fi
    rm -rf "$special_dir" "$special_props"
  fi

  special_collect=$(zek_temp_dir)
  mkdir -p "$special_collect/sms" "$special_collect/calllogs" "$special_collect/wifi"

  special_got_sms=0
  special_got_calllogs=0
  special_got_wifi=0
  special_got_apns=0
  special_sms_db=
  special_sms_provider=
  special_sms_owner=
  special_sms_count=
  special_calllog_db=
  special_calllog_provider=
  special_calllog_owner=
  special_calllog_count=
  special_wifi_config=
  special_wifi_owner=
  special_wifi_networks=
  special_wifi_skipped=

  if [ "$special_want_sms" = 1 ]; then
    for special_candidate in $(zek_special_sms_db_candidates "$special_user_id"); do
      [ -f "$special_candidate" ] || continue
      special_sms_db=$special_candidate
      break
    done
    if [ -n "$special_sms_db" ]; then
      special_sms_provider=$(zek_special_provider_package_of "$special_sms_db")
      zek_ui "  - checkpointing and copying the SMS database ($special_sms_db)"
      [ -n "$special_sms_provider" ] &&
        am force-stop --user "$special_user_id" "$special_sms_provider" >/dev/null 2>&1 || true
      special_db_info=$(zek_engine_run db-info --file "$special_sms_db") ||
        zek_die "engine could not read the SMS database: $special_sms_db"
      special_sms_count=$(printf '%s\n' "$special_db_info" | sed -n "s/^count_sms='\([0-9]*\)'/\1/p" | head -n 1)
      special_sms_owner=$(stat -c '%u:%g' "$special_sms_db" 2>/dev/null || printf '0:0')
      cp -f "$special_sms_db" "$special_collect/sms/mmssms.db" || zek_die "copy failed: $special_sms_db"
      special_got_sms=1
    else
      zek_ui "  - note: no SMS database found for user $special_user_id; skipping sms"
    fi
  fi

  if [ "$special_want_calllogs" = 1 ]; then
    for special_candidate in $(zek_special_calllog_db_candidates "$special_user_id"); do
      [ -f "$special_candidate" ] || continue
      if zek_special_db_has_table "$special_candidate" calls; then
        special_calllog_db=$special_candidate
        break
      fi
    done
    if [ -n "$special_calllog_db" ]; then
      special_calllog_provider=$(zek_special_provider_package_of "$special_calllog_db")
      zek_ui "  - checkpointing and copying the call log database ($special_calllog_db)"
      [ -n "$special_calllog_provider" ] &&
        am force-stop --user "$special_user_id" "$special_calllog_provider" >/dev/null 2>&1 || true
      special_db_info=$(zek_engine_run db-info --file "$special_calllog_db") ||
        zek_die "engine could not read the call log database: $special_calllog_db"
      special_calllog_count=$(printf '%s\n' "$special_db_info" | sed -n "s/^count_calls='\([0-9]*\)'/\1/p" | head -n 1)
      special_calllog_owner=$(stat -c '%u:%g' "$special_calllog_db" 2>/dev/null || printf '0:0')
      cp -f "$special_calllog_db" "$special_collect/calllogs/calllog.db" || zek_die "copy failed: $special_calllog_db"
      special_got_calllogs=1
    else
      zek_ui "  - note: no call log database with a calls table found for user $special_user_id; skipping calllogs"
    fi
  fi

  if [ "$special_want_wifi" = 1 ]; then
    for special_candidate in $(zek_special_wifi_config_candidates "$special_user_id"); do
      [ -f "$special_candidate" ] || continue
      special_wifi_config=$special_candidate
      break
    done
    if [ -n "$special_wifi_config" ]; then
      zek_ui "  - parsing the wifi configuration ($special_wifi_config)"
      special_wifi_owner=$(stat -c '%u:%g' "$special_wifi_config" 2>/dev/null || printf '0:0')
      cp -f "$special_wifi_config" "$special_collect/wifi/WifiConfigStore.xml" || zek_die "copy failed: $special_wifi_config"
      special_wifi_info=$(zek_engine_run wifi-parse \
        --file "$special_collect/wifi/WifiConfigStore.xml" \
        --out-json "$special_collect/wifi/networks.json" \
        --out-sh "$special_collect/wifi/add-network.sh") ||
        zek_die "engine could not parse the wifi configuration"
      special_wifi_networks=$(printf '%s\n' "$special_wifi_info" | sed -n "s/^network_count='\([0-9]*\)'/\1/p" | head -n 1)
      special_wifi_skipped=$(printf '%s\n' "$special_wifi_info" | sed -n "s/^skipped_count='\([0-9]*\)'/\1/p" | head -n 1)
      special_got_wifi=1
      if [ -f /data/misc/apnsconf.xml ]; then
        cp -f /data/misc/apnsconf.xml "$special_collect/wifi/apnsconf.xml" 2>/dev/null && special_got_apns=1 || true
      fi
    else
      zek_ui "  - note: no WifiConfigStore.xml found; skipping wifi"
    fi
  fi

  mkdir -p "$special_dir"
  zek_backup_tree "$special_collect" "$special_dir" special_files "$special_compression" "$special_encryption" "" ""
  rm -rf "$special_collect"

  special_size=$(zek_dir_size "$special_dir")
  special_cipher_value=
  [ "$special_encryption" = password ] && special_cipher_value=aes-256-gcm

  {
    printf 'created=%s\n' "$(zek_now_iso)"
    printf 'zek_version=%s\n' "$ZK_VERSION"
    printf 'user_id=%s\n' "$special_user_id"
    printf 'device=%s\n' "$(getprop ro.product.device 2>/dev/null || true)"
    printf 'model=%s\n' "$(getprop ro.product.model 2>/dev/null || true)"
    printf 'build_fingerprint=%s\n' "$(getprop ro.build.fingerprint 2>/dev/null || true)"
    printf 'android=%s\n' "$(getprop ro.build.version.release 2>/dev/null || true)"
    printf 'sdk=%s\n' "$(getprop ro.build.version.sdk 2>/dev/null || true)"
    printf 'keystore_instance=%s\n' "$(zek_keystore_instance_id)"
    printf 'included=sms:%s,calllogs:%s,wifi:%s,apns:%s\n' \
      "$special_got_sms" "$special_got_calllogs" "$special_got_wifi" "$special_got_apns"
    printf 'sms_db=%s\n' "$special_sms_db"
    printf 'sms_provider=%s\n' "$special_sms_provider"
    printf 'sms_owner=%s\n' "$special_sms_owner"
    printf 'sms_count=%s\n' "${special_sms_count:-}"
    printf 'calllog_db=%s\n' "$special_calllog_db"
    printf 'calllog_provider=%s\n' "$special_calllog_provider"
    printf 'calllog_owner=%s\n' "$special_calllog_owner"
    printf 'calllog_count=%s\n' "${special_calllog_count:-}"
    printf 'wifi_config=%s\n' "$special_wifi_config"
    printf 'wifi_owner=%s\n' "$special_wifi_owner"
    printf 'wifi_networks=%s\n' "${special_wifi_networks:-}"
    printf 'wifi_skipped_eap=%s\n' "${special_wifi_skipped:-}"
    printf 'compression=%s\n' "$special_compression"
    printf 'cipher=%s\n' "$special_cipher_value"
    printf 'size=%s\n' "$special_size"
  } >"$special_props"

  zek_ui "saved special snapshot: $special_dir"
  zek_ui "  - sms=${special_sms_count:-0} calllogs=${special_calllog_count:-0} wifi_networks=${special_wifi_networks:-0} (eap skipped: ${special_wifi_skipped:-0})"
}

zek_cmd_special_list() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown special list option '$1'"
        ;;
    esac
  done

  special_root=$(zek_special_root)
  [ -d "$special_root" ] || zek_die "no special snapshots were found under $special_root"

  for special_candidate in "$special_root"/*; do
    [ -d "$special_candidate" ] || continue
    special_name=${special_candidate##*/}
    special_props_file=$special_root/$special_name.properties
    printf '%s' "$special_name"
    if [ -f "$special_props_file" ]; then
      special_created=$(sed -n "s/^created=//p" "$special_props_file" | head -n 1)
      special_included=$(sed -n "s/^included=//p" "$special_props_file" | head -n 1)
      special_sms_count=$(sed -n "s/^sms_count=//p" "$special_props_file" | head -n 1)
      special_call_count=$(sed -n "s/^calllog_count=//p" "$special_props_file" | head -n 1)
      special_wifi_count=$(sed -n "s/^wifi_networks=//p" "$special_props_file" | head -n 1)
      printf '\t%s\t%s\tsms=%s calls=%s wifi=%s' \
        "$special_created" "$special_included" \
        "${special_sms_count:-?}" "${special_call_count:-?}" "${special_wifi_count:-?}"
    else
      printf '\t(no metadata)'
    fi
    printf '\n'
  done
}

# Restores one database into the live provider location: checkpoint the live
# file first so nothing is lost mid-write, then overwrite it. A file that does
# not exist yet (a fresh device) is created at the recorded location with the
# recorded owner, and the provider is stopped across the whole move so it
# reopens the restored file instead of holding the old one.
zek_special_restore_db() {
  special_src_db=$1
  special_live_db=$2
  special_owner=$3
  special_provider=$4
  special_user_id=$5

  special_was_created=0
  if [ ! -f "$special_live_db" ]; then
    special_was_created=1
    mkdir -p "${special_live_db%/*}"
  fi

  if [ -n "$special_provider" ]; then
    am force-stop --user "$special_user_id" "$special_provider" >/dev/null 2>&1 || true
  fi
  if [ "$special_was_created" = 0 ]; then
    zek_engine_run db-info --file "$special_live_db" >/dev/null 2>&1 || true
  fi

  cp -f "$special_src_db" "$special_live_db" || zek_die "copy failed: $special_src_db -> $special_live_db"

  if [ "$special_was_created" = 1 ] && [ -n "$special_owner" ]; then
    chown "$special_owner" "$special_live_db" 2>/dev/null || true
  fi
  restorecon "$special_live_db" >/dev/null 2>&1 || true

  printf '%s' "$special_was_created"
}

zek_cmd_special_restore() {
  special_snapshot_id=
  special_no_wifi=0
  special_no_sms=0
  special_no_calllogs=0
  special_user_override=

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      --password-file)
        [ "$#" -ge 2 ] || zek_die "--password-file requires a value"
        ZK_PASSWORD_FILE=$2
        shift 2
        ;;
      --password-env)
        [ "$#" -ge 2 ] || zek_die "--password-env requires a value"
        ZK_PASSWORD_ENV_NAME=$2
        shift 2
        ;;
      --user)
        [ "$#" -ge 2 ] || zek_die "--user requires a value"
        special_user_override=$2
        shift 2
        ;;
      --no-wifi)
        special_no_wifi=1
        shift
        ;;
      --no-sms)
        special_no_sms=1
        shift
        ;;
      --no-calllogs)
        special_no_calllogs=1
        shift
        ;;
      *)
        if [ -z "$special_snapshot_id" ] && [ "${1#--}" = "$1" ]; then
          special_snapshot_id=$1
          shift
        else
          zek_die "unknown special restore option '$1'"
        fi
        ;;
    esac
  done

  special_dir=$(zek_special_find_snapshot_dir "$special_snapshot_id") ||
    zek_die "no special snapshot${special_snapshot_id:+ '$special_snapshot_id'} was found under $(zek_special_root)"
  special_props_file=${special_dir}.properties
  [ -f "$special_props_file" ] || zek_die "special snapshot metadata is missing: $special_props_file"

  zek_special_load_metadata "$special_props_file"
  special_user_id=${special_user_override:-$special_user_id}
  special_user_id=${special_user_id:-0}

  special_encrypted=0
  [ -n "$special_cipher" ] && special_encrypted=1

  special_archive=$(zek_find_archive "$special_dir" special_files "${special_compression:-gz}" "$special_encrypted") ||
    zek_die "special archive is missing for ${special_dir##*/}"

  zek_ui "restoring special snapshot ${special_dir##*/} for user $special_user_id"

  special_extract=$(zek_temp_dir)
  zek_extract_archive "$special_archive" "$special_extract"

  if [ "$special_no_sms" != 1 ] && [ -f "$special_extract/sms/mmssms.db" ]; then
    special_live=
    for special_candidate in $(zek_special_sms_db_candidates "$special_user_id"); do
      [ -f "$special_candidate" ] || continue
      special_live=$special_candidate
      break
    done
    if [ -z "$special_live" ]; then
      special_live=${special_sms_db:-$(zek_special_sms_db_candidates "$special_user_id" | head -n 1)}
    fi
    special_provider=${special_sms_provider:-$(zek_special_provider_package_of "$special_live")}
    special_created=$(zek_special_restore_db \
      "$special_extract/sms/mmssms.db" "$special_live" "${special_sms_owner:-}" "$special_provider" "$special_user_id")
    special_after=$(zek_engine_run db-info --file "$special_live" 2>/dev/null || true)
    special_after_count=$(printf '%s\n' "$special_after" | sed -n "s/^count_sms='\([0-9]*\)'/\1/p" | head -n 1)
    if [ -n "$special_after_count" ]; then
      zek_ui "  - sms: restored to $special_live ($special_after_count message(s) readable after restore)"
    else
      zek_ui "  - warning: sms: restored to $special_live but the database could not be read back"
    fi
  fi

  if [ "$special_no_calllogs" != 1 ] && [ -f "$special_extract/calllogs/calllog.db" ]; then
    special_live=
    for special_candidate in $(zek_special_calllog_db_candidates "$special_user_id"); do
      [ -f "$special_candidate" ] || continue
      if zek_special_db_has_table "$special_candidate" calls; then
        special_live=$special_candidate
        break
      fi
    done
    if [ -z "$special_live" ]; then
      special_live=${special_calllog_db:-$(zek_special_calllog_db_candidates "$special_user_id" | head -n 1)}
    fi
    special_provider=${special_calllog_provider:-$(zek_special_provider_package_of "$special_live")}
    zek_special_restore_db \
      "$special_extract/calllogs/calllog.db" "$special_live" "${special_calllog_owner:-}" "$special_provider" "$special_user_id" >/dev/null
    special_after=$(zek_engine_run db-info --file "$special_live" 2>/dev/null || true)
    special_after_count=$(printf '%s\n' "$special_after" | sed -n "s/^count_calls='\([0-9]*\)'/\1/p" | head -n 1)
    if [ -n "$special_after_count" ]; then
      zek_ui "  - calllogs: restored to $special_live ($special_after_count call log entries readable after restore)"
    else
      zek_ui "  - warning: calllogs: restored to $special_live but the database could not be read back"
    fi
  fi

  if [ "$special_no_wifi" != 1 ] && [ -f "$special_extract/wifi/add-network.sh" ]; then
    if ! cmd wifi list-networks >/dev/null 2>&1; then
      zek_ui "  - note: 'cmd wifi' is not available on this device; wifi networks were not injected"
    else
      special_ok=0
      special_fail=0
      if [ "${ZK_WIFI_DEBUG:-0}" = 1 ]; then
        zek_ui "  - debug: fds=$(ls /proc/self/fd 2>/dev/null | wc -l) script_head=$(dd if="$special_extract/wifi/add-network.sh" bs=60 count=1 2>/dev/null | od -c | head -n 2 | tr '\n' ' ')"
      fi
      # The script is read normally and every injected command gets its own
      # /dev/null stdin and stdout: on some builds the binder transaction behind
      # `cmd wifi add-network` fails when the calling process inherits a stdio
      # file whose SELinux label the wifi service cannot translate. A failed
      # command is rerun once with its output captured, for the reason line.
      while IFS= read -r special_line; do
        [ -n "$special_line" ] || continue
        case "$special_line" in
          \#*) continue ;;
        esac
        if eval "$special_line" </dev/null >/dev/null 2>&1; then
          special_ok=$((special_ok + 1))
        else
          special_rc=$?
          special_fail=$((special_fail + 1))
          eval "$special_line" </dev/null >"$ZK_TMP_ROOT/zek-wifi-out" 2>&1 || true
          zek_ui "  - warning: wifi restore failed rc=$special_rc: $special_line"
          zek_ui "    reason: $(head -n 3 "$ZK_TMP_ROOT/zek-wifi-out" 2>/dev/null | tr '\n' ' ')"
        fi
      done <"$special_extract/wifi/add-network.sh"
      zek_ui "  - wifi: $special_ok network(s) injected via cmd wifi, $special_fail failed"
    fi

    if [ -f "$special_extract/wifi/apnsconf.xml" ] && [ ! -f /data/misc/apnsconf.xml ]; then
      if cp -f "$special_extract/wifi/apnsconf.xml" /data/misc/apnsconf.xml 2>/dev/null; then
        restorecon /data/misc/apnsconf.xml >/dev/null 2>&1 || true
        zek_ui "  - wifi: restored apnsconf.xml"
      fi
    fi
  fi

  rm -rf "$special_extract"
  zek_ui "special restore finished"
}

# Decodes the special archive, then opens every database and re-parses the
# wifi configuration inside it, so a snapshot is proven readable and not just
# present.
zek_cmd_special_verify() {
  special_snapshot_id=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      --password-file)
        [ "$#" -ge 2 ] || zek_die "--password-file requires a value"
        ZK_PASSWORD_FILE=$2
        shift 2
        ;;
      --password-env)
        [ "$#" -ge 2 ] || zek_die "--password-env requires a value"
        ZK_PASSWORD_ENV_NAME=$2
        shift 2
        ;;
      *)
        if [ -z "$special_snapshot_id" ] && [ "${1#--}" = "$1" ]; then
          special_snapshot_id=$1
          shift
        else
          zek_die "unknown special verify option '$1'"
        fi
        ;;
    esac
  done

  special_dir=$(zek_special_find_snapshot_dir "$special_snapshot_id") ||
    zek_die "no special snapshot${special_snapshot_id:+ '$special_snapshot_id'} was found under $(zek_special_root)"
  special_props_file=${special_dir}.properties
  [ -f "$special_props_file" ] || zek_die "special snapshot metadata is missing: $special_props_file"

  zek_special_load_metadata "$special_props_file"
  special_encrypted=0
  [ -n "$special_cipher" ] && special_encrypted=1

  printf 'verifying special snapshot %s\n' "${special_dir##*/}"

  special_failures=0
  special_status=0
  zek_verify_archive special_files "$special_dir" "${special_compression:-gz}" "$special_encrypted" || special_status=$?
  [ "$special_status" = 0 ] || special_failures=$((special_failures + 1))

  special_archive=$(zek_find_archive "$special_dir" special_files "${special_compression:-gz}" "$special_encrypted") || special_archive=
  if [ -n "$special_archive" ]; then
    special_extract=$(zek_temp_dir)
    if zek_extract_archive "$special_archive" "$special_extract" 2>/dev/null; then
      for special_db in \
        "$special_extract/sms/mmssms.db" \
        "$special_extract/calllogs/calllog.db"; do
        [ -f "$special_db" ] || continue
        special_db_info=$(zek_engine_run db-info --file "$special_db" 2>/dev/null) || {
          printf '  FAIL     %s could not be opened as a database\n' "${special_db#"$special_extract"/}"
          special_failures=$((special_failures + 1))
          continue
        }
        special_table_counts=$(printf '%s\n' "$special_db_info" | sed -n "s/^count_\([a-z_]*\)='\([0-9]*\)'/  \1=\2/p" | tr '\n' ' ')
        printf '  ok       %s readable (%s)\n' "${special_db#"$special_extract"/}" "${special_table_counts:-no known tables}"
      done

      if [ -f "$special_extract/wifi/WifiConfigStore.xml" ]; then
        special_wifi_info=$(zek_engine_run wifi-parse --file "$special_extract/wifi/WifiConfigStore.xml" 2>/dev/null) || {
          printf '  FAIL     wifi configuration could not be parsed\n'
          special_failures=$((special_failures + 1))
        }
        if [ -n "$special_wifi_info" ]; then
          special_net_count=$(printf '%s\n' "$special_wifi_info" | sed -n "s/^network_count='\([0-9]*\)'/\1/p" | head -n 1)
          printf '  ok       wifi/WifiConfigStore.xml parses (%s network(s))\n' "${special_net_count:-?}"
        fi
      fi

      rm -rf "$special_extract"
    else
      printf '  FAIL     the archive could not be extracted\n'
      special_failures=$((special_failures + 1))
      rm -rf "$special_extract"
    fi
  fi

  if [ "$special_failures" = 0 ]; then
    printf 'RESULT: ok\n'
  else
    printf 'RESULT: %s failed check(s)\n' "$special_failures"
    exit 1
  fi
}

zek_cmd_special_delete() {
  special_delete_snapshot=
  special_delete_keep=
  special_delete_all=0

  if [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ]; then
    special_delete_snapshot=$1
    shift
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      --keep)
        [ "$#" -ge 2 ] || zek_die "--keep requires a number"
        special_delete_keep=$2
        shift 2
        ;;
      --all)
        special_delete_all=1
        shift
        ;;
      *)
        zek_die "unknown special delete option '$1'"
        ;;
    esac
  done

  special_root=$(zek_special_root)
  [ -d "$special_root" ] || zek_die "no special snapshots were found under $special_root"

  special_delete_one() {
    special_del_name=$1
    zek_validate_snapshot_name "$special_del_name"
    [ -d "$special_root/$special_del_name" ] || zek_die "special snapshot '$special_del_name' was not found"
    zek_ui "removing ${ZK_SPECIAL_DIR_NAME}/$special_del_name"
    rm -rf "$special_root/$special_del_name"
    rm -f "$special_root/$special_del_name.properties"
  }

  if [ -n "$special_delete_snapshot" ]; then
    if [ "$special_delete_all" = 1 ] || [ -n "$special_delete_keep" ]; then
      zek_die "give a snapshot name or --keep/--all, not both"
    fi
    special_delete_one "$special_delete_snapshot"
    return 0
  fi

  if [ "$special_delete_all" = 0 ] && [ -z "$special_delete_keep" ]; then
    zek_die "special delete needs a snapshot name, --keep N, or --all"
  fi

  if [ -n "$special_delete_keep" ]; then
    case "$special_delete_keep" in
      ''|*[!0-9]*) zek_die "--keep requires a non-negative number" ;;
    esac
  fi

  special_delete_total=0
  special_delete_removed=0
  while IFS="$(printf '\t')" read -r special_del_mtime special_del_path; do
    [ -n "$special_del_path" ] || continue
    special_delete_total=$((special_delete_total + 1))
    if [ "$special_delete_all" = 1 ] || [ "$special_delete_total" -gt "$special_delete_keep" ]; then
      special_delete_one "${special_del_path##*/}"
      special_delete_removed=$((special_delete_removed + 1))
    fi
  done <<EOF
$(zek_snapshot_dirs_newest_first "$ZK_SPECIAL_DIR_NAME")
EOF

  zek_ui "removed $special_delete_removed of $special_delete_total special snapshots"
}

zek_cmd_special() {
  special_sub=${1:-help}
  [ "$#" -eq 0 ] || shift

  case "$special_sub" in
    backup) zek_cmd_special_backup "$@" ;;
    list) zek_cmd_special_list "$@" ;;
    restore) zek_cmd_special_restore "$@" ;;
    verify) zek_cmd_special_verify "$@" ;;
    delete) zek_cmd_special_delete "$@" ;;
    help|-h|--help)
      cat <<'EOF'
zek special - device state that belongs to no single app

Usage:
  zek special backup [--what sms,calllogs,wifi|all] [--snapshot-name NAME] [--user N]
                     [--root DIR] [--compression gz|zst|none] [--encrypt none|password]
                     [--password-file FILE | --password-env NAME] [--force]
  zek special list [--root DIR]
  zek special restore [snapshot] [--user N] [--root DIR] [--no-sms] [--no-calllogs] [--no-wifi]
  zek special verify [snapshot] [--root DIR]
  zek special delete <snapshot> | --keep N | --all [--root DIR]

What it captures:
  sms       the SMS/MMS provider database (mmssms.db), checkpointed so the copy is complete
  calllogs  the call log database (telephony.db or calllog.db, whichever holds a calls table)
  wifi      WifiConfigStore.xml plus the `cmd wifi add-network` commands parsed from it;
            copying the XML alone does not carry networks to another device, injecting them does

Snapshots live under <backup root>/_special and use the same compression and encryption
as app snapshots. Restore re-injects wifi networks with cmd wifi and verifies every restored
database by reading it back.
EOF
      ;;
    *)
      zek_die "unknown special subcommand '$special_sub'; run 'zek special help'"
      ;;
  esac
}
