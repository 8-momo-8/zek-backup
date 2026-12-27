

# Counts the keystore keys that belong to one app UID, for reporting only.
# Prints nothing when the count cannot be measured, so callers can stay silent.
# The database defaults to this device's shared one; the restore passes the snapshot's copy to count
# what the source device held. keystore2 answers with rows, keystore1 with the per-UID key files that
# are the only record a pre-Android-10 device keeps.
zek_keystore_key_count() {
  count_app_uid=$1
  count_db=${2:-/data/misc/keystore/persistent.sqlite}
  [ -n "$count_app_uid" ] || return 0
  if [ ! -f "$count_db" ]; then
    return 0
  fi
  # One engine answer carries both the layout and the row count, cached per database and UID.
  count_output=$(zek_keystore_inspect "$count_db" "$count_app_uid" || true)
  case "$(printf '%s\n' "$count_output" | sed -n 's/^keystore_schema=//p' | head -n 1)" in
    keystore2)
      count_value=$(printf '%s\n' "$count_output" | sed -n 's/^namespace_count=\([0-9]*\)$/\1/p' | head -n 1)
      ;;
    keystore1)
      count_dir=${count_db%/*}
      count_value=0
      for count_file in "$count_dir"/user_*/* "$count_dir"/user_*/.[!.]* "$count_dir"/* "$count_dir"/.[!.]*; do
        [ -f "$count_file" ] || continue
        count_name=${count_file##*/}
        count_name=${count_name#.}
        count_name=${count_name#"${count_app_uid}"_}
        case "$count_name" in
          USRPKEY_*|USRSKEY_*) count_value=$((count_value + 1)) ;;
        esac
      done
      ;;
    *)
      return 0
      ;;
  esac
  [ -n "$count_value" ] || return 0
  printf '%s' "$count_value"
}

zek_keystore_inspect_key() {
  printf '%s@%s' "$(printf '%s' "$1" | tr '/' '_')" "$2"
}

zek_keystore_inspect() {
  inspect_db=$1
  inspect_uid=${2:-0}
  [ -f "$inspect_db" ] || return 1
  inspect_cache="$ZK_KEYSTORE_INSPECT_CACHE_DIR/$(zek_keystore_inspect_key "$inspect_db" "$inspect_uid")"

  if [ -f "$inspect_cache" ]; then
    cat "$inspect_cache"
    return 0
  fi

  # A package-info answer cached for this run carries the keystore fields of
  # the database it was read from; reuse those instead of starting the engine
  # a second time for the same answer. Only an exact database and uid match
  # counts, so a snapshot's staging copy still goes to the engine.
  for inspect_info in "$ZK_PACKAGE_INFO_CACHE_DIR"/*; do
    [ -f "$inspect_info" ] || continue
    grep -q "^keystore_db='$inspect_db'$" "$inspect_info" 2>/dev/null || continue
    grep -q "^app_uid='$inspect_uid'$" "$inspect_info" 2>/dev/null || continue
    sed -n -E "s/^(keystore_schema|namespace_count|entry)='(.*)'$/\1=\2/p" "$inspect_info" |
      sed "s/'\"'\"'/'/g"
    return 0
  done

  inspect_raw=$(zek_engine_run keystore-inspect --database "$inspect_db" --uid "$inspect_uid" 2>/dev/null) || return 1
  inspect_answer=$(printf '%s\n' "$inspect_raw" | tr -d "'")
  mkdir -p "$ZK_KEYSTORE_INSPECT_CACHE_DIR" 2>/dev/null || true
  printf '%s\n' "$inspect_answer" >"$inspect_cache" 2>/dev/null || true
  printf '%s\n' "$inspect_answer"
}

# Drops the recorded answer for one database and UID, used after a merge has rewritten rows.
zek_keystore_inspect_forget() {
  rm -f "$ZK_KEYSTORE_INSPECT_CACHE_DIR/$(zek_keystore_inspect_key "$1" "$2")" 2>/dev/null || true
}

# Which storage format a keystore database uses: keystore2 keeps one row per alias, keystore1 keeps one
# file per key beside the database (Android 9 and older, and some vendor builds). A restore moves rows
# between keystore2 databases and files between keystore1 ones; the two formats never mix, so the answer
# decides what is moved and what has to be reported as unmovable. Prints nothing when unreadable.
zek_keystore_schema_name() {
  schema_db=${1:-/data/misc/keystore/persistent.sqlite}
  schema_answer=$(zek_keystore_inspect "$schema_db" 0) || return 0
  printf '%s\n' "$schema_answer" | sed -n 's/^keystore_schema=//p' | head -n 1
}

# Identifies the key hardware a snapshot's keystore keys belong to. Android seals every key with the
# device's keymaster, so a key blob only opens on the device that created it: copying the rows is not
# enough, because the keystore rejects a foreign blob with INVALID_KEY_BLOB when the app uses the key
# (measured on keystore2, Android 13 against a phone snapshot). Settings' android_id is generated once
# per device and is cleared by the same factory reset that clears the keystore, so it follows the key
# lifetime on every Android version. Hashed so snapshots do not carry the identifier itself; prints
# nothing when it cannot be read, which callers treat as unmeasured rather than as a match.
zek_keystore_instance_id() {
  instance_android_id=$(settings get secure android_id 2>/dev/null | head -n 1)
  case "$instance_android_id" in
    ''|null|*[!0-9a-fA-F]*) return 0 ;;
  esac
  printf '%s' "$instance_android_id" | sha256sum | cut -c1-32
}

# The name a keystore1 key file gets under another uid, or nothing when the file belongs to another app.
# keystore1 puts the uid first (`10116_USRPKEY_<alias>`, and `.10116_chr_...` for the characteristics file
# that has to travel with it); a few builds put it in a suffix instead (`<name>_<uid>.der`). Both forms
# are renamed and every other file in the directory is ignored.
zek_keystore_v1_renamed_name() {
  v1_file_name=$1
  v1_source_uid=$2
  v1_target_uid=$3
  case "$v1_file_name" in
    ."$v1_source_uid"_*)
      printf '.%s_%s\n' "$v1_target_uid" "${v1_file_name#."$v1_source_uid"_}"
      ;;
    "$v1_source_uid"_*)
      printf '%s_%s\n' "$v1_target_uid" "${v1_file_name#"$v1_source_uid"_}"
      ;;
    *_"$v1_source_uid".der|*_"$v1_source_uid".ss)
      printf '%s_%s.%s\n' "${v1_file_name%_"$v1_source_uid".*}" "$v1_target_uid" "${v1_file_name##*.}"
      ;;
  esac
}

zek_remap_keystore_namespace() {
  package_name=$1
  user_id=$2
  snapshot_app_uid=$3
  installed_app_uid=$4

  [ -n "$snapshot_app_uid" ] || return 0
  [ -n "$installed_app_uid" ] || return 0
  [ "$snapshot_app_uid" != "$installed_app_uid" ] || return 0

  if [ ! -f /data/misc/keystore/persistent.sqlite ]; then
    zek_ui "  - warning: could not remap keystore namespace for $package_name because persistent.sqlite is unavailable"
    return 0
  fi

  remap_output=$(zek_engine_run keystore-remap --database /data/misc/keystore/persistent.sqlite --old-uid "$snapshot_app_uid" --new-uid "$installed_app_uid" 2>/dev/null) || {
    zek_ui "  - warning: engine could not remap the keystore namespace for $package_name"
    return 0
  }

  updated_rows=$(printf '%s\n' "$remap_output" | sed -n "s/^remapped_rows='//;s/'$//p" | head -n 1)
  case "$updated_rows" in
    ''|*[!0-9]*)
      updated_rows=0
      ;;
  esac

  if [ "$updated_rows" -gt 0 ]; then
    zek_ui "  - remapped keystore namespace from $snapshot_app_uid to $installed_app_uid for $package_name ($updated_rows row(s))"
  else
    zek_ui "  - warning: no keystore rows matched uid $snapshot_app_uid"
  fi
}

zek_keystore_service_name() {
  # keystore2 replaced the v1 keystore daemon in Android 10, but containers and older builds still run
  # `keystore`. init normally advertises which one is live; where it does not, the database's own layout
  # answers (rows mean keystore2, per-key files mean keystore1), so every device still gets the daemon
  # that actually owns its keys stopped before the merge. Cached because the restore asks several times.
  if [ -n "${zek_keystore_service_cached+x}" ]; then
    printf '%s\n' "$zek_keystore_service_cached"
    return 0
  fi
  if [ -n "$(getprop init.svc.keystore2 2>/dev/null)" ]; then
    zek_keystore_service_cached=keystore2
  elif [ -n "$(getprop init.svc.keystore 2>/dev/null)" ]; then
    zek_keystore_service_cached=keystore
  else
    case "$(zek_keystore_schema_name)" in
      keystore2) zek_keystore_service_cached=keystore2 ;;
      keystore1) zek_keystore_service_cached=keystore ;;
      *) zek_keystore_service_cached= ;;
    esac
  fi
  printf '%s\n' "$zek_keystore_service_cached"
}

zek_keystore_service() {
  action=$1
  service=$(zek_keystore_service_name)
  [ -n "$service" ] || return 0

  case "$action" in
    stop) wanted=stopped ;;
    start) wanted=running ;;
    *) return 0 ;;
  esac

  "$action" "$service" >/dev/null 2>&1 || setprop "ctl.$action" "$service" >/dev/null 2>&1 || true
  # Polling at a fifth of a second keeps the same ten-second bound while stopping the wait from
  # costing a whole second each time the service answers quickly, which is the usual case.
  for _ in $(seq 1 50); do
    state=$(getprop "init.svc.$service" 2>/dev/null || true)
    [ "$state" = "$wanted" ] && break
    sleep 0.2
  done
}

# Android's EncryptedSharedPreferences writes values the app can only read back with its own keystore
# key. The marker naming those files is written by androidx.security itself, so plain preference files
# are never touched. At backup the keys behind them are recorded on the device that owns them; at
# restore they are re-wrapped under this device's key so the app reads the values it restored instead
# of dying on them or starting again at its sign-in screen.
zek_encrypted_prefs_sidecar_name() {
  printf '%s.txt' "$(printf '%s' "$1" | tr '/' '_')"
}

# What is recorded is the app's own key material, so it is stored with the same compression and
# encryption the snapshot uses. The suffix on the name says how, exactly as the data archives do.
zek_encrypted_prefs_codec_suffix() {
  prefs_codec_suffix=
  case "$(zek_normalize_compression "$1")" in
    gz) prefs_codec_suffix=.gz ;;
    zst) prefs_codec_suffix=.zst ;;
  esac
  if [ "$2" = 1 ]; then
    prefs_codec_suffix=$prefs_codec_suffix.enc
  fi
  printf '%s' "$prefs_codec_suffix"
}

# The engine drops to the app's uid before touching the keystore, so the plain sidecar has to live where
# that uid may both reach and write; the tool's own state under /data/adb is mode 0700 and would block
# it. It is deleted as soon as the engine is done, because in there it is key material in the clear.
zek_encrypted_prefs_tmp_dir() {
  prefs_tmp_dir=/data/local/tmp/zek-keystore-prefs
  mkdir -p "$prefs_tmp_dir" 2>/dev/null || return 1
  chmod 777 "$prefs_tmp_dir" 2>/dev/null || true
  printf '%s' "$prefs_tmp_dir"
}

zek_encrypted_prefs_codec() {
  prefs_codec_mode=$1
  prefs_codec_from=$2
  prefs_codec_to=$3
  prefs_codec_format=$4
  prefs_codec_password=$5

  # The same shortcuts as zek_codec_transform: the sidecar files are tiny, so the cost here is the
  # process, not the data, and starting the system gzip is far cheaper than starting the engine.
  if [ -z "$prefs_codec_password" ] && [ "$prefs_codec_format" = no ]; then
    cp "$prefs_codec_from" "$prefs_codec_to"
    return 0
  fi
  if [ -z "$prefs_codec_password" ] && [ "$prefs_codec_format" = gz ] && command -v gzip >/dev/null 2>&1; then
    case "$prefs_codec_mode" in
      compress)
        gzip -c "$prefs_codec_from" >"$prefs_codec_to"
        return 0
        ;;
      decompress)
        gzip -d -c "$prefs_codec_from" >"$prefs_codec_to"
        return 0
        ;;
    esac
  fi

  set -- codec --mode "$prefs_codec_mode" --format "$prefs_codec_format" \
    --input "$prefs_codec_from" --output "$prefs_codec_to"
  if [ -n "$prefs_codec_password" ]; then
    set -- "$@" --password "$prefs_codec_password"
  fi

  zek_engine_run "$@" >/dev/null 2>&1
}

zek_backup_encrypted_prefs() {
  prefs_snapshot_dir=$1
  prefs_user_id=$2
  prefs_package_name=$3
  prefs_compression=$4
  prefs_encryption_mode=$5

  [ -n "${app_uid:-}" ] || return 0
  zek_engine_available || return 0

  prefs_encrypted=0
  prefs_password=
  if [ "$prefs_encryption_mode" != "none" ]; then
    prefs_encrypted=1
    prefs_password=$(zek_password_value)
  fi

  prefs_tmp_dir=$(zek_encrypted_prefs_tmp_dir) || return 0
  prefs_store_dir=$prefs_snapshot_dir/keystore_prefs
  mkdir -p "$prefs_store_dir" 2>/dev/null || return 0

  prefs_recorded=0
  for prefs_root in "$(zek_credential_data_path "$prefs_user_id" "$prefs_package_name")" \
                    "$(zek_device_protected_path "$prefs_user_id" "$prefs_package_name")"; do
    [ -d "$prefs_root/shared_prefs" ] || continue
    # One grep over the directory instead of one per file.
    prefs_files=
    prefs_joined=
    for prefs_file in $(grep -l '__androidx_security_crypto_' "$prefs_root"/shared_prefs/*.xml 2>/dev/null || true); do
      [ -f "$prefs_file" ] || continue
      prefs_files="$prefs_files $prefs_file"
      prefs_joined="${prefs_joined:+$prefs_joined|}$prefs_file"
      rm -f "$prefs_tmp_dir/$(zek_encrypted_prefs_sidecar_name "$prefs_file")"
    done
    [ -n "$prefs_joined" ] || continue

    # One engine start for the whole directory: every file is unwrapped with
    # the app's key and each sidecar is written under the naming convention
    # the tool reads it back with.
    zek_engine_run keystore-prefs --files "$prefs_joined" --uid "$app_uid" \
      --unwrap-out-dir "$prefs_tmp_dir" >/dev/null 2>&1 || true

    for prefs_file in $prefs_files; do
      prefs_name=$(zek_encrypted_prefs_sidecar_name "$prefs_file")
      if [ -s "$prefs_tmp_dir/$prefs_name" ] &&
         zek_encrypted_prefs_codec compress "$prefs_tmp_dir/$prefs_name" \
           "$prefs_store_dir/$prefs_name$(zek_encrypted_prefs_codec_suffix "$prefs_compression" "$prefs_encrypted")" \
           "$prefs_compression" "$prefs_password"; then
        prefs_recorded=$((prefs_recorded + 1))
      fi
      rm -f "$prefs_tmp_dir/$prefs_name"
    done
  done

  [ "$prefs_recorded" -gt 0 ] || return 0
  zek_ui "  - recorded $prefs_recorded keystore-encrypted preference key set(s) so a restore onto other hardware can re-wrap them"
}

zek_restore_encrypted_prefs() {
  prefs_keys_available=$1
  prefs_snapshot_dir=$2
  prefs_user_id=$3
  prefs_package_name=$4
  prefs_uid=$5
  prefs_compression=$6

  if [ "$prefs_keys_available" = 1 ] || [ "$keep_encrypted_prefs" = 1 ]; then
    return 0
  fi

  # The key the file is re-wrapped under belongs to the app's UID. With no UID the tool would use its
  # own root key, which the app cannot read, so the files are set aside instead.
  if [ -z "$prefs_uid" ]; then
    prefs_uid=$(zek_wait_for_package_uid "$prefs_package_name" 25 0.2 || true)
  fi

  prefs_rewrapped=0
  prefs_setaside=0
  for prefs_root in "$(zek_credential_data_path "$prefs_user_id" "$prefs_package_name")" \
                    "$(zek_device_protected_path "$prefs_user_id" "$prefs_package_name")"; do
    [ -d "$prefs_root/shared_prefs" ] || continue
    # One grep over the directory instead of one per file.
    prefs_files=
    for prefs_file in $(grep -l '__androidx_security_crypto_' "$prefs_root"/shared_prefs/*.xml 2>/dev/null || true); do
      [ -f "$prefs_file" ] || continue
      prefs_files="$prefs_files $prefs_file"
    done

    # Files with a recorded sidecar are decompressed into the shared tmp dir
    # and re-wrapped by one engine start for the whole directory; everything
    # else is set aside right away.
    prefs_tmp_dir=$(zek_encrypted_prefs_tmp_dir) || prefs_tmp_dir=/data/local/tmp
    prefs_pending=
    prefs_pending_joined=
    for prefs_file in $prefs_files; do
      prefs_name=$(zek_encrypted_prefs_sidecar_name "$prefs_file")
      prefs_store=
      for prefs_candidate in \
          "$prefs_snapshot_dir/keystore_prefs/$prefs_name$(zek_encrypted_prefs_codec_suffix "$prefs_compression" 1)" \
          "$prefs_snapshot_dir/keystore_prefs/$prefs_name$(zek_encrypted_prefs_codec_suffix "$prefs_compression" 0)"; do
        if [ -f "$prefs_candidate" ]; then
          prefs_store=$prefs_candidate
          break
        fi
      done

      if [ -n "$prefs_store" ] && [ -n "$prefs_uid" ] && zek_engine_available; then
        prefs_password=
        case "$prefs_store" in
          *.enc) prefs_password=$(zek_password_value) ;;
        esac

        # The stored sidecar keeps the snapshot's own codec, so the format has to come from its name.
        prefs_format=no
        case "${prefs_store%.enc}" in
          *.gz) prefs_format=gz ;;
          *.zst) prefs_format=zst ;;
        esac

        rm -f "$prefs_tmp_dir/$prefs_name"
        if zek_encrypted_prefs_codec decompress "$prefs_store" "$prefs_tmp_dir/$prefs_name" "$prefs_format" "$prefs_password" &&
           chmod 644 "$prefs_tmp_dir/$prefs_name" 2>/dev/null; then
          prefs_pending="$prefs_pending $prefs_file"
          prefs_pending_joined="${prefs_pending_joined:+$prefs_pending_joined|}$prefs_file"
          continue
        fi
      fi

      rm -f "$prefs_tmp_dir/$prefs_name"
      mv -f "$prefs_file" "$prefs_file.zek-foreign-key"
      prefs_setaside=$((prefs_setaside + 1))
    done

    [ -n "$prefs_pending_joined" ] || continue
    prefs_wrap_result="$prefs_tmp_dir/wrap-result"
    if zek_engine_run keystore-prefs --files "$prefs_pending_joined" --uid "$prefs_uid" \
         --wrap-from-dir "$prefs_tmp_dir" >"$prefs_wrap_result" 2>&1; then
      prefs_index=0
      for prefs_file in $prefs_pending; do
        prefs_index=$((prefs_index + 1))
        prefs_name=$(zek_encrypted_prefs_sidecar_name "$prefs_file")
        if grep -qE "wrap_state_$prefs_index='rewrote [1-9]" "$prefs_wrap_result" 2>/dev/null; then
          prefs_rewrapped=$((prefs_rewrapped + 1))
        else
          mv -f "$prefs_file" "$prefs_file.zek-foreign-key"
          prefs_setaside=$((prefs_setaside + 1))
        fi
        rm -f "$prefs_tmp_dir/$prefs_name"
      done
    else
      for prefs_file in $prefs_pending; do
        prefs_name=$(zek_encrypted_prefs_sidecar_name "$prefs_file")
        mv -f "$prefs_file" "$prefs_file.zek-foreign-key"
        prefs_setaside=$((prefs_setaside + 1))
        rm -f "$prefs_tmp_dir/$prefs_name"
      done
    fi
    rm -f "$prefs_wrap_result"
  done

  if [ "$prefs_setaside" -gt 0 ] && [ -z "$prefs_uid" ]; then
    zek_ui "  - note: the installed UID was unavailable, so keystore-encrypted preference files could not be re-wrapped"
  fi
  if [ "$prefs_rewrapped" -gt 0 ]; then
    zek_ui "  - re-wrapped $prefs_rewrapped keystore-encrypted preference file(s) under this device's key, so the app reads the values it restored"
  fi
  if [ "$prefs_setaside" -gt 0 ]; then
    zek_ui "  - set aside $prefs_setaside keystore-encrypted preference file(s) as *.zek-foreign-key: no recorded key reached them, so the app starts at its sign-in screen and the data is kept on disk"
  fi
}
