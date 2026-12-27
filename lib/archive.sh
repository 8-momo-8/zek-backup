

zek_normalize_compression() {
  compression=${1:-no}
  case "$compression" in
    none) printf 'no\n' ;;
    no|gz|zst) printf '%s\n' "$compression" ;;
    gzip) printf 'gz\n' ;;
    zstd) printf 'zst\n' ;;
    *) zek_die "unsupported compression '$compression' (use none, gz or zst)" ;;
  esac
}

zek_archive_name() {
  data_type=$1
  compression=$(zek_normalize_compression "$2")
  encrypted=$3

  case "$compression" in
    gz) archive_name=$data_type.tar.gz ;;
    zst) archive_name=$data_type.tar.zst ;;
    no) archive_name=$data_type.tar ;;
    *) zek_die "unsupported compression '$compression'" ;;
  esac

  if [ "$encrypted" = 1 ]; then
    archive_name=$archive_name.enc
  fi

  printf '%s\n' "$archive_name"
}

zek_archive_compression_from_name() {
  archive_name=$1
  case "$archive_name" in
    *.tar.gz|*.tar.gz.enc) printf 'gz\n' ;;
    *.tar.zst|*.tar.zst.enc) printf 'zst\n' ;;
    *.tar|*.tar.enc) printf 'no\n' ;;
    *) zek_die "unsupported archive '$archive_name'" ;;
  esac
}

zek_archive_encrypted_from_name() {
  archive_name=$1
  case "$archive_name" in
    *.enc) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

# Unpacks the snapshot's data archive so inspect can read inside it. The archive name comes from the
# snapshot metadata, so gz, zst, none and encrypted archives all work.
zek_snapshot_extract_data_root() {
  snapshot_dir=$1

  data_archive=$(zek_find_archive "$snapshot_dir" data "${compression_type:-gz}" "${encrypted_hint:-0}") || return 1
  extract_root=$(zek_temp_dir)
  [ -d "$extract_root" ] || return 1

  if ! zek_extract_archive "$data_archive" "$extract_root" >/dev/null 2>&1; then
    rm -rf "$extract_root"
    return 1
  fi

  printf '%s\n' "$extract_root"
}

zek_snapshot_strings_value_after_key() {
  file_path=$1
  key_name=$2

  if command -v strings >/dev/null 2>&1; then
    strings "$file_path" 2>/dev/null | {
      found=0
      while IFS= read -r strings_line; do
        if [ "$found" = 1 ]; then
          if [ -n "$strings_line" ]; then
            printf '%s\n' "$strings_line"
            break
          fi
        elif [ "$strings_line" = "$key_name" ]; then
          found=1
        fi
      done
    }
  else
    return 1
  fi
}

zek_snapshot_installation_uuid() {
  snapshot_root=$1
  installation_file=$snapshot_root/files/INSTALLATION

  [ -f "$installation_file" ] || return 1
  tr -d '\r\n' <"$installation_file"
}

zek_snapshot_auth_store_summary() {
  snapshot_root=$1
  auth_file=$snapshot_root/files/datastore/auth_store.preferences_pb

  [ -f "$auth_file" ] || return 0

  auth_bytes=$(zek_file_size "$auth_file")
  cookie_payload=$(zek_snapshot_strings_value_after_key "$auth_file" 'COOKIE_KEY' 2>/dev/null || true)
  datastore_version_present=0
  if command -v strings >/dev/null 2>&1 && strings "$auth_file" 2>/dev/null | grep -qx 'datastore_version'; then
    datastore_version_present=1
  fi

  cookie_type=unknown
  case "$cookie_payload" in
    *session_*|*production.*|*cookie*|*token*)
      cookie_type=legacy-readable
      ;;
    '')
      cookie_type=missing
      ;;
    *)
      cookie_type=opaque-encoded
      ;;
  esac

  cookie_length=$(printf '%s' "$cookie_payload" | wc -c | tr -d ' ')

  printf 'auth_store_bytes=%s\n' "$auth_bytes"
  printf 'auth_store_cookie_key_type=%s\n' "$cookie_type"
  printf 'auth_store_cookie_key_length=%s\n' "${cookie_length:-0}"
  printf 'auth_store_datastore_version_present=%s\n' "$datastore_version_present"
}

zek_snapshot_session_store_summary() {
  snapshot_root=$1
  session_file=$snapshot_root/files/datastore/firebaseSessions/sessionDataStore.data

  [ -f "$session_file" ] || return 0

  session_bytes=$(zek_file_size "$session_file")
  session_json=$(tr -d '\r\n' <"$session_file" 2>/dev/null || true)
  session_id=$(printf '%s' "$session_json" | sed -n 's/.*"sessionId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  first_session_id=$(printf '%s' "$session_json" | sed -n 's/.*"firstSessionId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  session_start_us=$(printf '%s' "$session_json" | sed -n 's/.*"sessionStartTimestampUs"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
  process_pid=$(printf '%s' "$session_json" | sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
  process_uuid=$(printf '%s' "$session_json" | sed -n 's/.*"uuid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)

  printf 'firebase_session_bytes=%s\n' "$session_bytes"
  printf 'firebase_session_id=%s\n' "${session_id:-}"
  printf 'firebase_first_session_id=%s\n' "${first_session_id:-}"
  printf 'firebase_session_start_us=%s\n' "${session_start_us:-}"
  printf 'firebase_process_pid=%s\n' "${process_pid:-}"
  printf 'firebase_process_uuid=%s\n' "${process_uuid:-}"
}

# Checks the snapshot's own APKs against this device: the API range they declare and the ABIs they
# ship. Returns 0 when they can be installed, 1 when they cannot, 2 when the answer is unknown
# (no APK in the snapshot, or no engine to read it).
zek_apk_compat_check() {
  compat_dir=$1
  compat_base_name=${base_apk_name:-base.apk}
  compat_base_path=$compat_dir/$compat_base_name
  [ -f "$compat_base_path" ] || return 2

  compat_split_paths=
  old_ifs=$IFS
  IFS='|'
  for compat_split_name in ${split_apk_names:-}; do
    [ -n "$compat_split_name" ] || continue
    [ -f "$compat_dir/$compat_split_name" ] || continue
    if [ -n "$compat_split_paths" ]; then
      compat_split_paths="$compat_split_paths|$compat_dir/$compat_split_name"
    else
      compat_split_paths="$compat_dir/$compat_split_name"
    fi
  done
  IFS=$old_ifs

  compat_output=$(zek_engine_run apk-info --apk "$compat_base_path" --split-apks "$compat_split_paths" 2>/dev/null) || return 2

  compat_min_sdk=$(zek_shell_assignment_value min_sdk "$compat_output")
  compat_target_sdk=$(zek_shell_assignment_value target_sdk "$compat_output")
  compat_abis=$(zek_shell_assignment_value abis "$compat_output")
  compat_device_sdk=$(zek_device_sdk)
  compat_abilist=$(zek_device_abilist)
  compat_bridge=$(zek_device_native_bridge)

  printf '  compat   min_sdk=%s target_sdk=%s device_sdk=%s\n' "${compat_min_sdk:-?}" "${compat_target_sdk:-?}" "${compat_device_sdk:-?}"
  printf '  compat   apk_abis=%s device_abilist=%s native_bridge=%s\n' "${compat_abis:-none}" "${compat_abilist:-?}" "$compat_bridge"

  compat_verdict=0

  case "$compat_min_sdk" in
    ''|*[!0-9]*)
      printf '  note     apk does not declare a usable min_sdk; the SDK check is skipped\n'
      ;;
    *)
      case "$compat_device_sdk" in
        ''|*[!0-9]*) ;;
        *)
          if [ "$compat_min_sdk" -gt "$compat_device_sdk" ]; then
            printf '  FAIL     apk requires Android API %s, this device is API %s\n' "$compat_min_sdk" "$compat_device_sdk"
            compat_verdict=1
          fi
          ;;
      esac
      ;;
  esac

  case "$compat_target_sdk:$compat_device_sdk" in
    *[!0-9:]*|:*|*:) ;;
    *)
      if [ "$compat_target_sdk" -gt "$compat_device_sdk" ]; then
        printf '  note     apk targets Android API %s on an API %s device; it was not built for this system\n' "$compat_target_sdk" "$compat_device_sdk"
      fi
      ;;
  esac

  case "$compat_abis" in
    '')
      printf '  note     apk ships no native libraries; the ABI check does not apply\n'
      ;;
    *)
      compat_native_set=$(zek_native_abi_set)
      compat_runs_native=0
      compat_runs_bridged=0
      compat_bridged_abi=

      old_ifs=$IFS
      IFS='|'
      for compat_abi in $compat_abis; do
        case ",$compat_abilist," in
          *",$compat_abi,"*)
            case " $compat_native_set " in
              *" $compat_abi "*) compat_runs_native=1 ;;
              *)
                compat_runs_bridged=1
                [ -n "$compat_bridged_abi" ] || compat_bridged_abi=$compat_abi
                ;;
            esac
            ;;
        esac
      done
      IFS=$old_ifs

      if [ "$compat_runs_native" = 0 ] && [ "$compat_runs_bridged" = 0 ]; then
        printf '  FAIL     apk ships %s but this device supports %s\n' "$compat_abis" "$compat_abilist"
        compat_verdict=1
      elif [ "$compat_runs_native" = 0 ]; then
        compat_bridged_runtime=0
        old_ifs=$IFS
        IFS='|'
        for compat_abi in $compat_abis; do
          case ",$compat_abilist," in
            *",$compat_abi,"*)
              case " $compat_native_set " in
                *" $compat_abi "*) ;;
                *)
                  if [ "$(zek_bridge_translation_runtime "$compat_abi")" = 1 ]; then
                    compat_bridged_runtime=1
                  fi
                  ;;
              esac
              ;;
          esac
        done
        IFS=$old_ifs

        if [ "$compat_bridged_runtime" = 1 ]; then
          printf '  note     apk ships no native %s code and runs through %s; translated native code can misbehave\n' "$(zek_cpu_arch)" "$compat_bridge"
        else
          printf '  FAIL     apk ships only %s, and this device advertises %s through %s without translated system libraries\n' "$compat_abis" "$compat_bridged_abi" "$compat_bridge"
          printf '  FAIL     the native loader cannot open that code here; the app aborts before its UI\n'
          compat_verdict=1
        fi
      fi
      ;;
  esac

  return "$compat_verdict"
}

zek_password_value() {
  if [ -n "${ZK_PASSWORD_FILE:-}" ]; then
    [ -f "$ZK_PASSWORD_FILE" ] || zek_die "password file was not found: $ZK_PASSWORD_FILE"
    head -n 1 "$ZK_PASSWORD_FILE"
    return 0
  fi

  if [ -n "${ZK_PASSWORD_ENV_NAME:-}" ]; then
    eval "password_value=\${$ZK_PASSWORD_ENV_NAME-}"
    [ -n "${password_value:-}" ] || zek_die "password environment variable '$ZK_PASSWORD_ENV_NAME' is empty"
    printf '%s\n' "$password_value"
    return 0
  fi

  if [ -n "${ZK_PASSWORD:-}" ]; then
    printf '%s\n' "$ZK_PASSWORD"
    return 0
  fi

  # Environment variable set by the bundled WebUI (kept for compatibility
  # with older WebUI versions that pass the password this way).
  if [ -n "${ZEK_UI_PASSWORD:-}" ]; then
    printf '%s\n' "$ZEK_UI_PASSWORD"
    return 0
  fi

  return 1
}

zek_cipher_type_for_mode() {
  encryption_mode=$1
  case "$encryption_mode" in
    none) printf '\n' ;;
    password) printf 'aes-256-gcm\n' ;;
    *) zek_die "unsupported encryption mode '$encryption_mode'" ;;
  esac
}

# Codecs run inside the engine, so a phone never needs gzip, zstd, openssl or sqlite3. gzip and a
# plain copy are the two cases where starting a binary is much cheaper than starting the engine
# (about 250 ms each), so they go straight to the system tool when it is present; zstd and anything
# encrypted stay inside the engine because no Android release ships a zstd or openssl binary. A
# compression level also stays inside the engine: the system gzip shortcut carries no level here.
zek_codec_transform() {
  codec_mode=$1
  codec_input=$2
  codec_output=$3
  codec_compression=$4
  codec_password=$5
  codec_level=${6:-}

  # The normalized token for "no compression" is `no`; matching on `none` here would silently leave
  # every uncompressed archive on the slower engine path.
  if [ -z "$codec_password" ] && [ "$codec_compression" = no ]; then
    cp "$codec_input" "$codec_output" || zek_die "copy failed ($codec_input)"
    return 0
  fi

  if [ -z "$codec_password" ] && [ -z "$codec_level" ] && [ "$codec_compression" = gz ] && command -v gzip >/dev/null 2>&1; then
    case "$codec_mode" in
      compress)
        gzip -c "$codec_input" >"$codec_output" || zek_die "gzip compress failed ($codec_input)"
        return 0
        ;;
      decompress)
        gzip -d -c "$codec_input" >"$codec_output" || zek_die "gzip decompress failed ($codec_input)"
        return 0
        ;;
    esac
  fi

  set -- codec --mode "$codec_mode" --format "$codec_compression" \
    --input "$codec_input" --output "$codec_output"
  [ -n "$codec_password" ] && set -- "$@" --password "$codec_password"
  [ -n "$codec_level" ] && set -- "$@" --level "$codec_level"

  zek_engine_run "$@" >/dev/null || zek_die "engine codec failed ($codec_mode $codec_input)"
}

zek_create_tar_file() {
  archive_source_dir=$1
  archive_output_file=$2
  archive_exclude_args=$3

  if [ -n "$archive_exclude_args" ]; then
    (cd "$archive_source_dir" && eval "zek_ub tar -cf \"\$archive_output_file\" $archive_exclude_args .")
  else
    (cd "$archive_source_dir" && zek_ub tar -cf "$archive_output_file" .)
  fi
}

# Streams a tar of the tree on stdout so a compressor can consume it without an intermediate file.
zek_stream_tar() {
  stream_source_dir=$1
  stream_exclude_args=$2

  if [ -n "$stream_exclude_args" ]; then
    (cd "$stream_source_dir" && eval "zek_ub tar -cf - $stream_exclude_args .")
  else
    (cd "$stream_source_dir" && zek_ub tar -cf - .)
  fi
}

zek_backup_tree() {
  backup_source_dir=$1
  backup_snapshot_dir=$2
  backup_data_type=$3
  backup_compression=$4
  backup_encryption_mode=$5
  backup_exclude_args=$6
  backup_compression_level=${7:-}

  [ -d "$backup_source_dir" ] || return 1

  encrypted=0
  if [ "$backup_encryption_mode" != "none" ]; then
    encrypted=1
  fi

  archive_file=$backup_snapshot_dir/$(zek_archive_name "$backup_data_type" "$backup_compression" "$encrypted")
  rm -f "$archive_file"

  password=
  if [ "$encrypted" = 1 ]; then
    password=$(zek_password_value) || zek_die "encrypted backups require ZK_PASSWORD, --password-file, or --password-env"
  fi

  zek_ui "  - backing up $backup_data_type from $backup_source_dir"

  # Uncompressed and plain gzip go straight from tar to the archive: an app's data tree is hundreds
  # of megabytes, and writing then reading a temporary tar cost a full extra pass over it. A tar
  # failure inside the pipe is invisible to gzip's exit status, so it is reported through a marker.
  if [ "$encrypted" = 0 ] && [ "$backup_compression" = no ]; then
    zek_create_tar_file "$backup_source_dir" "$archive_file" "$backup_exclude_args" ||
      zek_die "tar failed reading $backup_source_dir"
  elif [ "$encrypted" = 0 ] && [ -z "$backup_compression_level" ] && [ "$backup_compression" = gz ] && command -v gzip >/dev/null 2>&1; then
    codec_marker=$(zek_temp_file)
    ( zek_stream_tar "$backup_source_dir" "$backup_exclude_args" || printf 'failed\n' >"$codec_marker" ) |
      gzip -c >"$archive_file" || {
        rm -f "$codec_marker"
        rm -f "$archive_file"
        zek_die "gzip failed compressing $backup_source_dir"
      }
    if [ -s "$codec_marker" ]; then
      rm -f "$codec_marker"
      rm -f "$archive_file"
      zek_die "tar failed reading $backup_source_dir"
    fi
    rm -f "$codec_marker"
  else
    plain_tar=$(zek_temp_file)
    zek_create_tar_file "$backup_source_dir" "$plain_tar" "$backup_exclude_args" || {
      rm -f "$plain_tar"
      zek_die "tar failed reading $backup_source_dir"
    }
    zek_codec_transform compress "$plain_tar" "$archive_file" "$backup_compression" "$password" "$backup_compression_level"
    rm -f "$plain_tar"
  fi

  [ -f "$archive_file" ] || zek_die "failed to create $archive_file"
  return 0
}

zek_validate_target() {
  target_path=$1
  package_name=$2
  case "$target_path" in
    */"$package_name"|/data/misc/keystore) return 0 ;;
    *) zek_die "refusing to operate on unexpected target path '$target_path'" ;;
  esac
}

zek_wipe_directory() {
  target_dir=$1
  shift
  [ -d "$target_dir" ] || return 0
  for entry in "$target_dir"/* "$target_dir"/.[!.]* "$target_dir"/..?*; do
    [ -e "$entry" ] || continue
    keep=0
    entry_name=${entry##*/}
    for preserved_name in "$@"; do
      [ "$entry_name" = "$preserved_name" ] && keep=1 && break
    done
    [ "$keep" = 1 ] && continue
    rm -rf "$entry"
  done
}

zek_extract_archive() {
  # Every helper assigns its arguments as plain globals; these names are
  # extraction-scoped so no caller variable survives this function changed.
  extract_archive_file=$1
  extract_target_dir=$2

  mkdir -p "$extract_target_dir"

  extract_archive_name=${extract_archive_file##*/}
  extract_compression=$(zek_archive_compression_from_name "$extract_archive_name")
  extract_encrypted=$(zek_archive_encrypted_from_name "$extract_archive_name")

  extract_password=
  if [ "$extract_encrypted" = 1 ]; then
    extract_password=$(zek_password_value) || zek_die "encrypted restore requires ZK_PASSWORD, --password-file, or --password-env"
  fi

  # Single pass wherever the system has the codec: decompressing into a temporary tar meant writing
  # and then reading back the whole tree (hundreds of megabytes for a banking app). A codec failure
  # inside a pipe is invisible to tar's exit status, so it is reported through a marker file.
  if [ "$extract_encrypted" = 0 ] && [ "$extract_compression" = no ]; then
    zek_ub tar -xf "$extract_archive_file" -C "$extract_target_dir"
    return 0
  fi
  if [ "$extract_encrypted" = 0 ] && [ "$extract_compression" = gz ] && command -v gzip >/dev/null 2>&1; then
    extract_codec_marker=$(zek_temp_file)
    ( gzip -d -c "$extract_archive_file" || printf 'failed\n' >"$extract_codec_marker" ) |
      zek_ub tar -xf - -C "$extract_target_dir" || {
        rm -f "$extract_codec_marker"
        zek_die "tar could not extract $extract_archive_file"
      }
    if [ -s "$extract_codec_marker" ]; then
      rm -f "$extract_codec_marker"
      zek_die "gzip could not decompress $extract_archive_file"
    fi
    rm -f "$extract_codec_marker"
    return 0
  fi

  extract_plain_tar=$(zek_temp_file)
  zek_codec_transform decompress "$extract_archive_file" "$extract_plain_tar" "$extract_compression" "$extract_password"
  zek_ub tar -xf "$extract_plain_tar" -C "$extract_target_dir" || {
    rm -f "$extract_plain_tar"
    zek_die "tar could not extract $extract_archive_file"
  }
  rm -f "$extract_plain_tar"
}

zek_find_archive() {
  snapshot_dir=$1
  data_type=$2
  compression_hint=$(zek_normalize_compression "${3:-no}")
  encrypted_hint=${4:-0}
  seen_candidates='|'

  for try_encrypted in "$encrypted_hint" 0 1; do
    for try_compression in "$compression_hint" gz zst no; do
      candidate=$snapshot_dir/$(zek_archive_name "$data_type" "$try_compression" "$try_encrypted")
      case "$seen_candidates" in
        *"|$candidate|"*) continue ;;
      esac
      seen_candidates=$seen_candidates$candidate'|'
      if [ -f "$candidate" ]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
  done

  return 1
}
