

zek_restore_ssaid() {
  user_id=$1
  package_name=$2
  ssaid=$3

  [ -n "$ssaid" ] || {
    zek_ui "  - ssaid is empty, skip."
    return 0
  }

  zek_ui "  - restoring SSAID (Android ID) from snapshot metadata (best-effort; reboot recommended)"
  if cmd settings put --user "$user_id" secure android_id "$ssaid" >/dev/null 2>&1 || settings put --user "$user_id" secure android_id "$ssaid" >/dev/null 2>&1 || cmd settings put secure android_id "$ssaid" >/dev/null 2>&1 || settings put secure android_id "$ssaid" >/dev/null 2>&1; then
    zek_ui "  - wrote SSAID for $package_name; a reboot may be required for every component to observe it"
  else
    zek_ui "  - warning: could not write SSAID with the settings command"
  fi
}

zek_path_context() {
  target_path=$1
  if [ ! -e "$target_path" ]; then
    printf '?\n'
    return 0
  fi
  context=$(ls -Zd "$target_path" 2>/dev/null | sed -n '1s/ .*//p')
  if [ -z "$context" ]; then
    printf '?\n'
  else
    printf '%s\n' "$context"
  fi
}

zek_owner_group_context_internal() {
  target_path=$1
  fallback_path=$2
  package_uid=$3

  if [ -e "$target_path" ]; then
    uid=$(zek_ub stat -c '%u' "$target_path")
    gid=$(zek_ub stat -c '%g' "$target_path")
    context=$(zek_path_context "$target_path")
  elif [ -n "$package_uid" ] && [ -e "$fallback_path" ]; then
    uid=$package_uid
    gid=$package_uid
    context=$(zek_path_context "$fallback_path")
  elif [ -e "$fallback_path" ]; then
    uid=$(zek_ub stat -c '%u' "$fallback_path")
    gid=$(zek_ub stat -c '%g' "$fallback_path")
    context=$(zek_path_context "$fallback_path")
  else
    uid=0
    gid=0
    context='?'
  fi

  printf '%s|%s|%s\n' "$uid" "$gid" "$context"
}

zek_owner_group_context_external() {
  target_path=$1
  fallback_path=$2
  app_data_path=$3
  package_uid=$4

  if [ -e "$target_path" ]; then
    uid=$(zek_ub stat -c '%u' "$target_path")
    gid=$(zek_ub stat -c '%g' "$target_path")
    context=$(zek_path_context "$target_path")
  elif [ -e "$fallback_path" ]; then
    if [ -e "$app_data_path" ]; then
      uid=$(zek_ub stat -c '%u' "$app_data_path")
    elif [ -n "$package_uid" ]; then
      uid=$package_uid
    else
      uid=$(zek_ub stat -c '%u' "$fallback_path")
    fi
    gid=$(zek_ub stat -c '%g' "$fallback_path")
    context=$(zek_path_context "$fallback_path")
  else
    uid=0
    gid=0
    context='?'
  fi

  printf '%s|%s|%s\n' "$uid" "$gid" "$context"
}

zek_cache_gid_from_app_gid() {
  app_gid=$1
  if zek_is_numeric "$app_gid"; then
    if [ "$app_gid" -ge 10000 ] && [ "$app_gid" -le 19999 ]; then
      printf '%s\n' $((app_gid + 10000))
    else
      printf '%s\n' "$app_gid"
    fi
  else
    case "$app_gid" in
      u*_a*)
        printf '%s_cache\n' "$app_gid"
        ;;
      *)
        printf '%s\n' "$app_gid"
        ;;
    esac
  fi
}

zek_apply_ownership_and_context() {
  target_dir=$1
  uid_gid_context=$2

  old_ifs=$IFS
  IFS='|'
  set -- $uid_gid_context
  IFS=$old_ifs

  uid=${1:-0}
  gid=${2:-0}
  context=${3:-?}
  cache_gid=$(zek_cache_gid_from_app_gid "$gid")

  chown "$uid:$gid" "$target_dir" 2>/dev/null || true

  for entry in "$target_dir"/* "$target_dir"/.[!.]* "$target_dir"/..?*; do
    [ -e "$entry" ] || continue
    case "${entry##*/}" in
      cache|code_cache)
        chown -R "$uid:$cache_gid" "$entry" 2>/dev/null || true
        ;;
      *)
        chown -R "$uid:$gid" "$entry" 2>/dev/null || true
        ;;
    esac
  done

  if [ "$context" != "?" ] && command -v chcon >/dev/null 2>&1; then
    chcon -R -h "$context" "$target_dir" >/dev/null 2>&1 || restorecon -RF "$target_dir" >/dev/null 2>&1 || true
  else
    restorecon -RF "$target_dir" >/dev/null 2>&1 || true
  fi
}

zek_wait_for_dir() {
  target_dir=$1
  max_tries=$2
  try_count=0
  # The caller's bound is in seconds; polling it at a fifth of a second keeps the same timeout but
  # stops a directory that appears quickly from costing a whole second.
  max_tries=$((max_tries * 5))
  while [ "$try_count" -lt "$max_tries" ]; do
    [ -d "$target_dir" ] && return 0
    try_count=$((try_count + 1))
    sleep 0.2
  done
  return 1
}

zek_restore_tree() {
  archive_file=$1
  target_dir=$2
  package_name=$3
  preserve_names=$4

  zek_validate_target "$target_dir" "$package_name"
  zek_ui "  - restoring $(basename "$archive_file") into $target_dir"

  preserve_a=
  preserve_b=
  preserve_c=
  preserve_d=
  preserve_e=
  old_ifs=$IFS
  IFS='|'
  set -- $preserve_names
  IFS=$old_ifs
  preserve_a=${1:-}
  preserve_b=${2:-}
  preserve_c=${3:-}
  preserve_d=${4:-}
  preserve_e=${5:-}

  # The archive is unpacked into a staging directory first: a wrong password or
  # a corrupt archive fails here, before the target's contents are replaced, so
  # a failed restore leaves the app's current data intact instead of wiping it.
  # Staging lives inside the target directory itself so the move afterwards is a
  # rename within one SELinux label and filesystem (Android 10 denies renaming a
  # staging tree under /data/adb, labelled adb_data_file, into app_data_file).
  # The EXIT trap removes the staging directory if extraction fails.
  mkdir -p "$target_dir" || zek_die "failed to create target directory $target_dir"
  restore_staging_dir=$(mktemp -d "$target_dir/.zek-staging.XXXXXX") ||
    zek_die "failed to create staging directory for $target_dir"
  restore_staging_name=${restore_staging_dir##*/}
  trap 'rm -rf "$restore_staging_dir"' EXIT HUP INT TERM
  zek_extract_archive "$archive_file" "$restore_staging_dir"

  zek_wipe_directory "$target_dir" "$preserve_a" "$preserve_b" "$preserve_c" "$preserve_d" "$preserve_e" "$restore_staging_name"

  # Entries the target preserves are merged with tar, which is what extracting
  # directly into the target did; everything else is moved into place.
  restore_staging_entry=
  for restore_staging_entry in "$restore_staging_dir"/* "$restore_staging_dir"/.[!.]* "$restore_staging_dir"/..?*; do
    [ -e "$restore_staging_entry" ] || continue
    restore_entry_name=${restore_staging_entry##*/}
    restore_preserved=0
    for preserved_name in "$preserve_a" "$preserve_b" "$preserve_c" "$preserve_d" "$preserve_e"; do
      [ "$restore_entry_name" = "$preserved_name" ] && { restore_preserved=1; break; }
    done
    if [ "$restore_preserved" = 1 ]; then
      (cd "$restore_staging_dir" && zek_ub tar -cf - "$restore_entry_name") |
        (cd "$target_dir" && zek_ub tar -xf -) ||
        zek_die "failed to merge preserved $restore_entry_name into $target_dir"
      rm -rf "$restore_staging_entry"
    else
      mv -f "$restore_staging_entry" "$target_dir"/ ||
        zek_die "failed to move $restore_entry_name into $target_dir"
    fi
  done

  rm -rf "$restore_staging_dir"
  restore_staging_dir=
  trap - EXIT HUP INT TERM
}

# /data/misc/keystore is shared by every app, so a restore must not swap the whole database out from
# under the others: keystore2 keys are merged as rows by the engine, and the per-key files keystore1
# keeps beside the database are copied individually and renamed to the installed UID. Every variable
# name here is unique: the helpers assign their arguments as plain globals.
zek_restore_keystore() {
  keystore_archive=$1
  keystore_dir=$2
  keystore_snapshot_uid=$3
  keystore_installed_uid=$4

  keystore_keys_restored=0
  keystore_recorded=
  keystore_here=
  keystore_staging=$(zek_temp_dir)
  [ -d "$keystore_staging" ] || zek_die "failed to create temp directory for the keystore restore"
  zek_extract_archive "$keystore_archive" "$keystore_staging"

  # Keystore2 (Android 10 and newer) keeps one row per alias; keystore1 (Android 9 and older, and some
  # vendor builds) keeps one file per key under user-N. Rows only travel between keystore2 databases and
  # files only between keystore1 ones, so each direction is handled once and the impossible one is said
  # out loud: a key that cannot move is a key the app has to re-create by signing in again.
  keystore_target_schema=$(zek_keystore_schema_name "$keystore_dir/persistent.sqlite")
  keystore_snapshot_schema=$(zek_keystore_schema_name "$keystore_staging/persistent.sqlite")

  if [ "$keystore_target_schema" = keystore2 ] && [ -n "$keystore_snapshot_uid" ] &&
    [ -n "$keystore_installed_uid" ] && [ -f "$keystore_staging/persistent.sqlite" ]; then
    case "$keystore_snapshot_schema" in
      keystore2)
        merge_output=$(zek_engine_run keystore-merge \
          --database "$keystore_dir/persistent.sqlite" \
          --snapshot-database "$keystore_staging/persistent.sqlite" \
          --old-uid "$keystore_snapshot_uid" --new-uid "$keystore_installed_uid" 2>&1) || {
          rm -rf "$keystore_staging"
          zek_die "engine could not merge the keystore database: $(printf '%s\n' "$merge_output" | head -n 1)"
        }
        eval "$merge_output"
        # The merge already counted both sides while it held the databases, so the report below needs no
        # further query.
        keystore_recorded=${snapshot_keys:-}
        keystore_here=${live_keys:-}
        # The merge rewrote this namespace's rows, so any answer recorded before it is stale.
        zek_keystore_inspect_forget "$keystore_dir/persistent.sqlite" "$keystore_installed_uid"
        case "${keystore_schema:-ok}" in
          ok)
            if [ "${merged_keys:-0}" = 0 ]; then
              zek_ui "  - warning: the snapshot held no keystore entries for uid $keystore_snapshot_uid"
            else
              zek_ui "  - keystore merged into the shared database: $merged_keys keys and $merged_dependants related rows restored, $deleted_keys stale rows replaced"
              keystore_keys_restored=1
            fi
            ;;
          *)
            zek_ui "  - note: the keystore merge stopped before touching this device ($keystore_schema); $package_name re-creates its keys, usually by signing in again"
            ;;
        esac
        ;;
      *)
        zek_ui "  - note: the snapshot's keys are in the keystore1 format (Android 9 and older), which keystore2 cannot read; $package_name re-creates its keys, usually by signing in again"
        ;;
    esac
  fi

  # Key files only mean something where this device reads files; on keystore2 they would be dead weight.
  if [ "$keystore_target_schema" != keystore2 ] && [ -n "$keystore_snapshot_uid" ] && [ -n "$keystore_installed_uid" ]; then
    keystore_files_copied=0
    for snapshot_user_dir in "$keystore_staging"/user_*; do
      [ -d "$snapshot_user_dir" ] || continue
      live_user_dir=$keystore_dir/${snapshot_user_dir##*/}
      [ -d "$live_user_dir" ] || continue
      key_owner_group=$(stat -c '%u:%g' "$live_user_dir" 2>/dev/null || printf 'keystore:keystore')
      for key_file in "$snapshot_user_dir"/* "$snapshot_user_dir"/.[!.]*; do
        [ -f "$key_file" ] || continue
        key_name=${key_file##*/}
        renamed_key=$(zek_keystore_v1_renamed_name "$key_name" "$keystore_snapshot_uid" "$keystore_installed_uid")
        [ -n "$renamed_key" ] || continue
        cp -f "$key_file" "$live_user_dir/$renamed_key"
        chown "$key_owner_group" "$live_user_dir/$renamed_key" 2>/dev/null || true
        keystore_files_copied=$((keystore_files_copied + 1))
      done
    done
    # Android 4.2 and older kept the same files directly in the keystore directory, with no user-N level.
    key_owner_group=$(stat -c '%u:%g' "$keystore_dir" 2>/dev/null || printf 'keystore:keystore')
    for key_file in "$keystore_staging"/* "$keystore_staging"/.[!.]*; do
      [ -f "$key_file" ] || continue
      key_name=${key_file##*/}
      case "$key_name" in
        persistent.sqlite*|timestamp|.metadata|vpnprofilestore.sqlite*) continue ;;
      esac
      renamed_key=$(zek_keystore_v1_renamed_name "$key_name" "$keystore_snapshot_uid" "$keystore_installed_uid")
      [ -n "$renamed_key" ] || continue
      cp -f "$key_file" "$keystore_dir/$renamed_key"
      chown "$key_owner_group" "$keystore_dir/$renamed_key" 2>/dev/null || true
      keystore_files_copied=$((keystore_files_copied + 1))
    done
    if [ "$keystore_files_copied" -gt 0 ]; then
      zek_ui "  - restored $keystore_files_copied keystore1 key file(s) for uid $keystore_installed_uid"
      keystore_keys_restored=1
    elif [ "$keystore_snapshot_schema" = keystore2 ]; then
      zek_ui "  - note: this device keeps keystore keys as files (keystore1) and the snapshot's keys are keystore2 rows, so they cannot be imported; $package_name re-creates its keys, usually by signing in again"
    else
      zek_ui "  - warning: the snapshot held no keystore1 key files for uid $keystore_snapshot_uid"
    fi
  fi

  # Counting both sides turns the cross-device warning into a number: the keys this device does not
  # hold cannot be used by the app, so it re-establishes that part of its state itself, usually by
  # signing in again. The count only means something on a keystore2 target, where keys are rows; a
  # keystore1 device answers with its key files instead. A merge that ran has already reported both
  # numbers, so only the paths that did not merge have to ask.
  if [ "$keystore_target_schema" = keystore2 ] && [ -z "$keystore_recorded" ] && [ -z "$keystore_here" ]; then
    keystore_recorded=$(zek_keystore_key_count "$keystore_snapshot_uid" "$keystore_staging/persistent.sqlite")
    keystore_here=$(zek_keystore_key_count "$keystore_installed_uid")
  fi
  if [ -n "$keystore_recorded" ] && [ -n "$keystore_here" ] && [ "$keystore_recorded" != "$keystore_here" ]; then
    zek_ui "  - this device holds $keystore_here of $keystore_recorded keystore key(s) the snapshot recorded for this app; the app re-establishes the rest itself, usually by signing in again"
  fi

  rm -rf "$keystore_staging"
}

# Sets aside paths the caller named with --skip-path, after the data is in place. Some app state is bound
# to the source device in a form no tool can identify generically: a store encrypted with a key alias that
# could not be imported, or an app's own marker that says "registered on another handset". The mechanism
# is generic and the path list is the caller's; every match is renamed to *.zek-skipped, never deleted.
zek_set_aside_skipped_paths() {
  skipped_user_id=$1
  skipped_package_name=$2

  [ -n "$zek_opt_skip_paths" ] || return 0

  skipped_total=0
  for skipped_root in "$(zek_credential_data_path "$skipped_user_id" "$skipped_package_name")" \
                      "$(zek_device_protected_path "$skipped_user_id" "$skipped_package_name")"; do
    [ -d "$skipped_root" ] || continue
    for skipped_pattern in $zek_opt_skip_paths; do
      case "$skipped_pattern" in
        ''|/*|*..*) continue ;;
      esac
      # unquoted on purpose: the pattern globs inside the app's own data root
      for skipped_match in "$skipped_root"/$skipped_pattern; do
        [ -e "$skipped_match" ] || continue
        case "$skipped_match" in
          *.zek-skipped) continue ;;
        esac
        mv "$skipped_match" "$skipped_match.zek-skipped" 2>/dev/null || continue
        skipped_total=$((skipped_total + 1))
        zek_ui "  - set aside ${skipped_match#"$skipped_root"/} as ${skipped_match##*/}.zek-skipped, as --skip-path asked"
      done
    done
  done

  if [ "$skipped_total" = 0 ]; then
    zek_ui "  - note: --skip-path matched no file or directory in the restored data"
  fi
}

zek_restore_compat_datastore() {
  package_name=$1
  donor_snapshot_id=$2
  user_id=$3
  compression_type=$4
  encrypted_hint=$5

  [ -n "$donor_snapshot_id" ] || return 0

  donor_snapshot_dir=$(zek_snapshot_dir "$package_name" "$donor_snapshot_id")
  [ -d "$donor_snapshot_dir" ] || zek_die "compat snapshot directory does not exist: $donor_snapshot_dir"

  donor_archive=$(zek_find_archive "$donor_snapshot_dir" data "$compression_type" "$encrypted_hint") || zek_die "data archive is missing for compat snapshot '$donor_snapshot_id'"

  donor_extract_dir=$(zek_temp_dir)
  [ -d "$donor_extract_dir" ] || zek_die "failed to create temp directory for compat replay"

  zek_extract_archive "$donor_archive" "$donor_extract_dir"

  donor_datastore_dir=$donor_extract_dir/files/datastore
  target_data_root=$(zek_credential_data_path "$user_id" "$package_name")/files
  target_datastore_dir=$target_data_root/datastore

  if [ ! -d "$donor_datastore_dir" ]; then
    rm -rf "$donor_extract_dir"
    return 0
  fi

  zek_ui "  - replaying datastore subtree from compat snapshot '$donor_snapshot_id'"
  rm -rf "$target_datastore_dir"
  mkdir -p "$target_data_root"
  (
    cd "$donor_extract_dir/files" && tar -cf - datastore
  ) | (
    cd "$target_data_root" && tar -xf -
  )

  app_uid=$(zek_app_uid "$package_name" 2>/dev/null || true)
  uid_gid_context=$(zek_owner_group_context_internal "$target_datastore_dir" "$(zek_parent_dir "$target_datastore_dir")" "$app_uid")
  zek_apply_ownership_and_context "$target_datastore_dir" "$uid_gid_context"

  rm -rf "$donor_extract_dir"
}

# Granting is verified against PackageManager, not against dumpsys formatting: the engine reports
# what the app requests and what is granted, so the loop can tell "already granted" from
# "this build no longer asks for it".
zek_restore_granted_permissions() {
  user_id=$1
  package_name=$2
  permissions_pipe=$3

  [ -n "$permissions_pipe" ] || return 0

  requested_permissions=$(zek_package_info_field requested_permissions "$package_name" "$user_id")
  granted_permissions=$(zek_package_info_field granted_permissions "$package_name" "$user_id")
  runtime_permissions=$(zek_package_info_field runtime_permissions "$package_name" "$user_id")
  skipped_non_runtime=0

  old_ifs=$IFS
  IFS='|'
  for permission_name in $permissions_pipe; do
    [ -n "$permission_name" ] || continue

    case "|$granted_permissions|" in
      *"|$permission_name|"*)
        continue
        ;;
    esac

    case "|$requested_permissions|" in
      *"|$permission_name|"*)
        ;;
      *)
        zek_ui "  - skipped $permission_name: this version of the app does not request it"
        continue
        ;;
    esac

    # Normal and signature permissions are fixed at install time; pm grant returns 255 for them.
    case "|$runtime_permissions|" in
      *"|$permission_name|"*)
        ;;
      *)
        skipped_non_runtime=$((skipped_non_runtime + 1))
        continue
        ;;
    esac

    pm grant --user "$user_id" "$package_name" "$permission_name" >/dev/null 2>&1 || true
    # On a freshly installed package the granted flags can lag behind pm grant
    # for several seconds, so poll before calling a grant missing.
    permission_granted=0
    attempt=0
    while [ "$permission_granted" = 0 ] && [ "$attempt" -lt 5 ]; do
      attempt=$((attempt + 1))
      sleep 2
      case "|$(zek_package_info_field granted_permissions "$package_name" "$user_id")|" in
        *"|$permission_name|"*) permission_granted=1 ;;
      esac
    done
    if [ "$permission_granted" = 0 ]; then
      # One dumpsys look before calling it missing: on a freshly installed
      # package the granted flag can stay out of the engine's view for a
      # while even though PackageManager already holds it.
      case "$(dumpsys package "$package_name" 2>/dev/null)" in
        *" $permission_name: granted=true"*) permission_granted=1 ;;
      esac
    fi
    if [ "$permission_granted" = 1 ]; then
      zek_ui "  - granted $permission_name"
    else
      zek_ui "  - warning: $permission_name is still not granted after pm grant"
    fi
  done
  IFS=$old_ifs

  if [ "$skipped_non_runtime" -gt 0 ]; then
    zek_ui "  - $skipped_non_runtime normal/signature permission(s) are set at install time and were not re-granted"
  fi
}

zek_restore_one() {
  package_name=$1
  snapshot_id=$zek_opt_snapshot_name
  apk_snapshot_id=$zek_opt_apk_snapshot
  data_snapshot_id=$zek_opt_data_snapshot
  user_id_override=$zek_opt_user_id
  include_apk=$zek_opt_include_apk
  include_data=$zek_opt_include_data
  include_device_protected=$zek_opt_include_device_protected
  include_external=$zek_opt_include_external
  include_obb=$zek_opt_include_obb
  include_media=$zek_opt_include_media
  include_keystore=$zek_opt_include_keystore
  allow_downgrade=$zek_opt_allow_downgrade
  restore_permissions=$zek_opt_restore_permissions
  restore_ssaid=$zek_opt_restore_ssaid
  spoof_playstore=$zek_opt_spoof_playstore
  apk_source_dir_override=$zek_opt_apk_dir
  trace_state=$zek_opt_trace_state
  compat_datastore_snapshot=$zek_opt_compat_datastore
  restore_uid=$zek_opt_restore_uid
  keystore_uid_match_only=$zek_opt_keystore_uid_match_only
  keystore_same_instance_only=$zek_opt_keystore_same_instance_only
  keep_encrypted_prefs=$zek_opt_keep_encrypted_prefs

  [ -n "$snapshot_id" ] || snapshot_id=
  [ -n "$apk_snapshot_id" ] || apk_snapshot_id=$snapshot_id
  [ -n "$data_snapshot_id" ] || data_snapshot_id=$snapshot_id
  [ -n "$apk_snapshot_id" ] || apk_snapshot_id=$data_snapshot_id
  [ -n "$data_snapshot_id" ] || data_snapshot_id=$apk_snapshot_id

  data_snapshot_dir=$(zek_snapshot_dir "$package_name" "$data_snapshot_id")
  data_metadata_file=$(zek_metadata_file_for_snapshot "$package_name" "$data_snapshot_dir") || zek_die "backup metadata is missing for $data_snapshot_dir"

  if [ -n "$apk_source_dir_override" ]; then
    apk_source_dir=$apk_source_dir_override
    apk_snapshot_dir=$apk_source_dir_override
    apk_metadata_file=$(zek_metadata_file_for_dir "$apk_source_dir" "$package_name" || true)
    if [ -n "$apk_metadata_file" ]; then
      zek_load_metadata "$package_name" "$apk_metadata_file"
      zek_derive_apk_names_from_sources
    fi
  else
    apk_snapshot_dir=$(zek_snapshot_dir "$package_name" "$apk_snapshot_id")
    apk_metadata_file=$(zek_metadata_file_for_snapshot "$package_name" "$apk_snapshot_dir") || zek_die "backup metadata is missing for $apk_snapshot_dir"
    zek_load_metadata "$package_name" "$apk_metadata_file"
    zek_derive_apk_names_from_sources
    apk_source_dir=$apk_snapshot_dir
  fi

  apk_package_label=${package_label:-$package_name}
  apk_version_name=${version_name:-}
  apk_version_code=${version_code:-0}
  apk_user_id=${user_id:-${profile_id:-0}}
  if [ -z "$apk_source_dir" ]; then
    apk_source_dir=${source_dir:-}
  fi
  apk_split_source_dirs=${split_source_dirs:-}
  apk_base_apk_name=${base_apk_name:-}
  apk_split_apk_names=${split_apk_names:-}
  apk_is_system=${is_system:-0}
  apk_permissions=${permissions:-}
  apk_installer_package_name=${installer_package_name:-}
  apk_ssaid=${ssaid:-}
  apk_has_apk=${has_apk:-0}
  if [ "$apk_has_apk" != 1 ] && zek_source_has_apk_files "$apk_source_dir"; then
    apk_has_apk=1
  fi

  if [ "$data_snapshot_dir" != "$apk_snapshot_dir" ]; then
    zek_load_metadata "$package_name" "$data_metadata_file"
  fi

  snapshot_device_fingerprint=$(zek_note_device_identity_field "${note:-}" build_fingerprint)
  device_identity_matches=0
  if [ -n "$snapshot_device_fingerprint" ]; then
    if zek_device_identity_matches_note "${note:-}"; then
      device_identity_matches=1
      if [ "$restore_uid" = 0 ]; then
        restore_uid=1
        zek_ui "  - snapshot device/build identity matches this device; enabling UID-sensitive replay automatically"
      fi
    else
      zek_ui "  - snapshot device/build identity does not match this device; UID-sensitive replay stays manual unless you force it"
    fi
  fi

  # Whether the snapshot's keys can be used here at all. A key blob opens only on the key hardware that
  # created it, and the same android_id means the same device - an uninstall/reinstall or a UID change,
  # which is exactly when the blobs still open. A snapshot written before the instance was recorded
  # falls back to the build identity, the only evidence such a snapshot carries.
  keystore_portable=0
  snapshot_keystore_instance=$(zek_note_device_identity_field "${note:-}" keystore_instance)
  if [ -n "$snapshot_keystore_instance" ]; then
    if [ "$snapshot_keystore_instance" = "$(zek_keystore_instance_id)" ]; then
      keystore_portable=1
    fi
  elif [ "$device_identity_matches" = 1 ]; then
    keystore_portable=1
  fi

  if [ -n "$user_id_override" ]; then
    restore_user_id=$user_id_override
  else
    restore_user_id=$apk_user_id
  fi

  compression_type=$(zek_normalize_compression "${compression_type:-${compression:-no}}")
  cipher_type=${cipher_type:-}
  has_data=${has_app_data:-${has_data:-0}}
  has_device_protected=${has_devices_protected_data:-${has_device_protected:-0}}
  has_external=${has_external_data:-${has_external:-0}}
  has_obb=${has_obb_data:-${has_obb:-0}}
  has_media=${has_media_data:-${has_media:-0}}
  permissions=${permissions:-$apk_permissions}
  ssaid=${ssaid:-$apk_ssaid}
  restore_installer_package=${apk_installer_package_name:-}
  base_apk_name=${apk_base_apk_name:-}
  split_apk_names=${apk_split_apk_names:-}
  source_dir=${apk_source_dir:-}
  split_source_dirs=${apk_split_source_dirs:-}
  version_code=${apk_version_code:-0}
  version_name=${apk_version_name:-}
  is_system=${apk_is_system:-0}
  encrypted_hint=0
  if [ -n "$cipher_type" ]; then
    encrypted_hint=1
  fi

  installed_version_code=
  keep_installed_apk=0
  has_apk=$apk_has_apk
  if [ "$include_apk" = 1 ] && [ "$apk_has_apk" = 1 ] && zek_package_exists "$restore_user_id" "$package_name"; then
    installed_version_code=$(zek_package_info_field version_code "$package_name" "$restore_user_id")
    case "$installed_version_code" in
      ''|*[!0-9]*) installed_version_code= ;;
    esac
    case "${version_code:-}" in
      ''|*[!0-9]*) ;;
      *)
        if [ -n "$installed_version_code" ] && [ "$installed_version_code" -gt "$version_code" ]; then
          keep_installed_apk=1
          zek_ui "  - keeping installed APK version $installed_version_code because it is newer than snapshot version $version_code"
        fi
        ;;
    esac
  fi

  if [ "$spoof_playstore" = 1 ]; then
    restore_installer_package=com.android.vending
  fi
  if [ -n "$restore_installer_package" ] && ! zek_package_exists_any_user "$restore_installer_package"; then
    if [ "$spoof_playstore" = 1 ]; then
      zek_ui "  - warning: --spoof-playstore requested but $restore_installer_package is not present; continuing without installer attribution"
    else
      zek_ui "  - warning: stored installer package '$restore_installer_package' is not present; continuing without installer attribution"
    fi
    restore_installer_package=
  fi

  if [ "$zek_opt_apk_only" = 1 ] && [ "$include_apk" != 1 ]; then
    zek_die "--apk-only cannot be combined with --no-apk"
  fi

  package_present_before_restore=0
  if zek_package_exists "$restore_user_id" "$package_name"; then
    package_present_before_restore=1
  fi

  if [ "$include_apk" = 0 ] && [ "$package_present_before_restore" = 0 ]; then
    zek_die "data-only restore requires '$package_name' to already be installed; use a normal restore if you want APKs installed too"
  fi

  snapshot_app_uid=${app_uid:-$(zek_note_identity_state_field "${note:-}" app_uid)}
  installed_app_uid=$(zek_app_uid "$package_name" 2>/dev/null || true)
  preserve_names='lib|no_backup|cache|code_cache'
  data_target_dir=$(zek_credential_data_path "$restore_user_id" "$package_name")

  if [ "$apk_snapshot_dir" = "$data_snapshot_dir" ]; then
    zek_ui "restoring $package_name from $(basename "$apk_snapshot_dir") for user $restore_user_id"
  else
    zek_ui "restoring $package_name APK from $(basename "$apk_snapshot_dir") and data from $(basename "$data_snapshot_dir") for user $restore_user_id"
  fi
  am force-stop --user "$restore_user_id" "$package_name" >/dev/null 2>&1 || true

  if [ "$include_apk" = 1 ] && [ "$apk_has_apk" = 1 ] && [ "$keep_installed_apk" = 0 ] &&
    zek_apk_files_already_installed "$apk_source_dir" "$package_name" "$restore_user_id" "$restore_installer_package"; then
    keep_installed_apk=1
    zek_ui "  - installed APK files are identical to the snapshot; skipping the reinstall"
  fi

  if [ "$include_apk" = 1 ] && [ "$apk_has_apk" = 1 ] && [ "$keep_installed_apk" = 0 ]; then
    restore_compat_status=0
    zek_apk_compat_check "$apk_snapshot_dir" || restore_compat_status=$?
    if [ "$restore_compat_status" = 1 ]; then
      zek_die "the snapshot apks cannot run on this device; the compat lines above name the reason"
    fi
    zek_install_apks_from_dir "$apk_source_dir" "$package_name" "$restore_user_id" "${base_apk_name:-}" "${split_apk_names:-}" "$allow_downgrade" "$restore_installer_package"
    app_uid=$(zek_app_uid "$package_name")
    installed_app_uid=$app_uid
  fi

  if zek_package_exists "$restore_user_id" "$package_name"; then
    if zek_package_enable "$package_name" "$restore_user_id"; then
      zek_ui "  - ensured PackageManager enables the package before data restore completes"
    fi
  fi

  # A forced keystore import also needs the installed UID, even when UID matching is disabled, so
  # the merge can move the snapshot's rows to the UID PackageManager just assigned.
  if [ "$restore_uid" = 1 ] || [ "$keystore_uid_match_only" = 1 ] || [ "$include_keystore" = 1 ]; then
    retry_uid=$(zek_wait_for_package_uid "$package_name" 75 0.2 || true)
    if [ -n "$retry_uid" ]; then
      installed_app_uid=$retry_uid
      app_uid=$retry_uid
    elif [ "$device_identity_matches" = 1 ] && [ -n "$snapshot_app_uid" ]; then
      installed_app_uid=$snapshot_app_uid
      app_uid=$snapshot_app_uid
      zek_ui "  - package UID was still unavailable; using snapshot UID $snapshot_app_uid for same-device keystore replay"
    fi
  fi

  if [ "$include_data" = 1 ] || [ "$include_device_protected" = 1 ] || [ "$include_external" = 1 ] || [ "$include_obb" = 1 ] || [ "$include_media" = 1 ] || [ "$restore_permissions" = 1 ] || [ "$restore_ssaid" = 1 ]; then
    zek_package_exists "$restore_user_id" "$package_name" || zek_die "package '$package_name' is not installed for user $restore_user_id; restore the APK first or omit --no-apk only for already installed apps"
  fi

  # The buckets are independent trees, so they are extracted at the same
  # time; each job reports through a marker file and a job that dies without
  # one fails the run. The markers live in the snapshot directory itself: it
  # belongs to this snapshot alone and nothing sweeps it mid-run, while a
  # shared temp directory can be cleaned under a parallel job. One code path
  # per job - several jobs at once.
  bucket_launched=

  if [ "$include_data" = 1 ] && [ "${has_data:-0}" = 1 ]; then
    (
      archive_file=$(zek_find_archive "$data_snapshot_dir" data "$compression_type" "$encrypted_hint") ||
        zek_die "data archive is missing for $package_name"
      target_dir=$(zek_credential_data_path "$restore_user_id" "$package_name")
      zek_wait_for_dir "$target_dir" 30 || true
      uid_gid_context=$(zek_owner_group_context_internal "$target_dir" "$(zek_parent_dir "$target_dir")" "$app_uid")
      mkdir -p "$target_dir"
      zek_restore_tree "$archive_file" "$target_dir" "$package_name" "$preserve_names"
      zek_apply_ownership_and_context "$target_dir" "$uid_gid_context"
      printf '1\n' >"$data_snapshot_dir/.zek-bucket-data"
    ) &
    bucket_launched="$bucket_launched data"
  fi

  if [ "$include_device_protected" = 1 ] && [ "${has_device_protected:-0}" = 1 ]; then
    (
      archive_file=$(zek_find_archive "$data_snapshot_dir" device_protected_files "$compression_type" "$encrypted_hint") ||
        zek_die "device protected archive is missing for $package_name"
      target_dir=$(zek_device_protected_path "$restore_user_id" "$package_name")
      zek_wait_for_dir "$target_dir" 30 || true
      uid_gid_context=$(zek_owner_group_context_internal "$target_dir" "$(zek_parent_dir "$target_dir")" "$app_uid")
      mkdir -p "$target_dir"
      zek_restore_tree "$archive_file" "$target_dir" "$package_name" "$preserve_names"
      zek_apply_ownership_and_context "$target_dir" "$uid_gid_context"
      printf '1\n' >"$data_snapshot_dir/.zek-bucket-device_protected"
    ) &
    bucket_launched="$bucket_launched device_protected"
  fi

  if [ "$include_external" = 1 ] && [ "${has_external:-0}" = 1 ]; then
    (
      archive_file=$(zek_find_archive "$data_snapshot_dir" external_files "$compression_type" "$encrypted_hint") ||
        zek_die "external data archive is missing for $package_name"
      target_dir=$(zek_external_path "$restore_user_id" "$package_name")
      uid_gid_context=$(zek_owner_group_context_external "$target_dir" "$(zek_parent_dir "$target_dir")" "$(zek_credential_data_path "$restore_user_id" "$package_name")" "$app_uid")
      mkdir -p "$target_dir"
      zek_restore_tree "$archive_file" "$target_dir" "$package_name" "$preserve_names"
      zek_apply_ownership_and_context "$target_dir" "$uid_gid_context"
      printf '1\n' >"$data_snapshot_dir/.zek-bucket-external"
    ) &
    bucket_launched="$bucket_launched external"
  fi

  if [ "$include_obb" = 1 ] && [ "${has_obb:-0}" = 1 ]; then
    (
      archive_file=$(zek_find_archive "$data_snapshot_dir" obb_files "$compression_type" "$encrypted_hint") ||
        zek_die "obb archive is missing for $package_name"
      target_dir=$(zek_obb_path "$restore_user_id" "$package_name")
      uid_gid_context=$(zek_owner_group_context_external "$target_dir" "$(zek_parent_dir "$target_dir")" "$(zek_credential_data_path "$restore_user_id" "$package_name")" "$app_uid")
      mkdir -p "$target_dir"
      zek_restore_tree "$archive_file" "$target_dir" "$package_name" "$preserve_names"
      zek_apply_ownership_and_context "$target_dir" "$uid_gid_context"
      printf '1\n' >"$data_snapshot_dir/.zek-bucket-obb"
    ) &
    bucket_launched="$bucket_launched obb"
  fi

  if [ "$include_media" = 1 ] && [ "${has_media:-0}" = 1 ]; then
    (
      archive_file=$(zek_find_archive "$data_snapshot_dir" media_files "$compression_type" "$encrypted_hint") ||
        zek_die "media archive is missing for $package_name"
      target_dir=$(zek_media_path "$restore_user_id" "$package_name")
      uid_gid_context=$(zek_owner_group_context_external "$target_dir" "$(zek_parent_dir "$target_dir")" "$(zek_credential_data_path "$restore_user_id" "$package_name")" "$app_uid")
      mkdir -p "$target_dir"
      zek_restore_tree "$archive_file" "$target_dir" "$package_name" "$preserve_names"
      zek_apply_ownership_and_context "$target_dir" "$uid_gid_context"
      printf '1\n' >"$data_snapshot_dir/.zek-bucket-media"
    ) &
    bucket_launched="$bucket_launched media"
  fi

  wait || true
  bucket_failed=
  for bucket_name in $bucket_launched; do
    bucket_marker="$data_snapshot_dir/.zek-bucket-$bucket_name"
    if [ -f "$bucket_marker" ]; then
      rm -f "$bucket_marker"
    else
      bucket_failed="$bucket_failed $bucket_name"
    fi
  done
  [ -z "$bucket_failed" ] || zek_die "restore failed while extracting:$bucket_failed - see the errors above"

  restore_keystore=0
  if [ "$include_keystore" = 1 ] && [ "${has_keystore:-0}" = 1 ]; then
    restore_keystore=1
    if [ "$keystore_portable" != 1 ] && [ "$keystore_same_instance_only" = 1 ]; then
      restore_keystore=0
      zek_ui "  - note: this snapshot's keystore keys were sealed by another device's key hardware; --keystore-if-same-instance leaves them in the snapshot instead of importing them"
    fi
    if [ "$restore_keystore" = 1 ] && [ "$keystore_uid_match_only" = 1 ]; then
      if [ -z "${snapshot_app_uid:-}" ] || [ -z "${installed_app_uid:-}" ]; then
        if [ "$device_identity_matches" = 1 ] && [ -n "${snapshot_app_uid:-}" ]; then
          zek_ui "  - UID matching is enabled but one UID is unavailable; using same-device snapshot UID $snapshot_app_uid for keystore restore"
        else
          restore_keystore=0
          zek_ui "  - skipping keystore restore because UID matching is enabled but the snapshot UID or installed UID is unavailable; pass --keystore to import it anyway"
        fi
      elif [ "$snapshot_app_uid" != "$installed_app_uid" ]; then
        if [ "$device_identity_matches" = 1 ]; then
          zek_ui "  - snapshot UID $snapshot_app_uid does not match installed UID $installed_app_uid, but device/build identity matches; continuing with keystore namespace remap"
        else
          restore_keystore=0
          zek_ui "  - skipping keystore restore because snapshot UID $snapshot_app_uid does not match installed UID $installed_app_uid; pass --keystore to import it anyway"
        fi
      fi
    fi
  fi

  if [ "$restore_keystore" = 1 ]; then
    if [ -z "${snapshot_app_uid:-}" ] || [ -z "${installed_app_uid:-}" ]; then
      zek_ui "  - warning: the keystore database merge is skipped because the snapshot or installed UID is unavailable"
    elif [ "$keystore_portable" != 1 ]; then
      zek_ui "  - note: importing the snapshot's keystore onto another device's key hardware; Android's keystore can reject a blob made by a different device (INVALID_KEY_BLOB) when the app uses it, and the app then re-creates that key"
    fi
    zek_ui "  - stopping $(zek_keystore_service_name) before restoring keystore archive"
    zek_keystore_service stop
    archive_file=$(zek_find_archive "$data_snapshot_dir" keystore_files "$compression_type" "$encrypted_hint") || zek_die "keystore archive is missing for $package_name"
    keystore_dir=$(zek_keystore_path "$restore_user_id")
    mkdir -p "$keystore_dir"
    zek_restore_keystore "$archive_file" "$keystore_dir" "$snapshot_app_uid" "$installed_app_uid"
    restorecon -RF "$keystore_dir" >/dev/null 2>&1 || true
    # bring the keystore service back now: the encrypted-preference re-wrap below needs to use a key
    zek_ui "  - restarting $(zek_keystore_service_name) after restore"
    zek_keystore_service start
  fi

  keystore_keys_available=0
  if [ "$restore_keystore" = 1 ] && [ "${keystore_keys_restored:-0}" = 1 ] && [ "$keystore_portable" = 1 ]; then
    keystore_keys_available=1
  fi
  zek_set_aside_skipped_paths "$restore_user_id" "$package_name"
  zek_restore_encrypted_prefs "$keystore_keys_available" "$data_snapshot_dir" "$restore_user_id" "$package_name" "$installed_app_uid" "$compression_type"

  case "${note:-}" in
    *restore_state=possible_volatile_session*|*license_state=possible_local_cache*)
      zek_ui "  - note: snapshot contains volatile session or local-cache state; the app may still require re-authentication after restore"
      ;;
  esac

  case "${note:-}" in
    *identity_replay=*)
      zek_ui "  - identity replay note: PackageManager state and app-owned session blobs are captured in metadata for diagnostics"
      ;;
  esac

  zek_restore_identity_note "$note" "$package_present_before_restore"

  if [ "$restore_permissions" = 1 ]; then
    zek_restore_granted_permissions "$restore_user_id" "$package_name" "$permissions"
  fi

  if [ "$restore_ssaid" = 1 ]; then
    zek_restore_ssaid "$restore_user_id" "$package_name" "${ssaid:-}"
  fi

  if [ -n "$compat_datastore_snapshot" ]; then
    zek_restore_compat_datastore "$package_name" "$compat_datastore_snapshot" "$restore_user_id" "$compression_type" "$encrypted_hint"
  fi

  # The keystore merge already writes this app's rows under the installed UID, so the namespace
  # remap only applies when the live keystore database keeps its own rows: those rows belong to
  # this device's earlier install of the app, so they still need moving to the new UID.
  if [ "$restore_keystore" != 1 ] && [ "$restore_uid" = 1 ] && [ -n "$snapshot_app_uid" ] &&
    [ -n "$installed_app_uid" ] && [ "$snapshot_app_uid" != "$installed_app_uid" ]; then
    zek_remap_keystore_namespace "$package_name" "$restore_user_id" "$snapshot_app_uid" "$installed_app_uid"
  fi

  if [ -n "$snapshot_app_uid" ] && [ -n "$installed_app_uid" ] && [ "$snapshot_app_uid" != "$installed_app_uid" ]; then
    zek_ui "  - snapshot app UID $snapshot_app_uid does not match installed UID $installed_app_uid; preserving volatile auth/session blobs from the snapshot"
  fi

  if [ "$trace_state" = 1 ]; then
    trace_output=$(zek_trace_output_dir "$package_name" "restore")
    zek_trace_state "$package_name" "$restore_user_id" "restore" "$trace_output/state.txt"
    zek_ui "  - wrote trace state to $trace_output/state.txt"
  fi

  zek_ui "restore finished for $package_name"
}

zek_cmd_restore() {
  zek_parse_options restore "$@"

  set -- $zek_positional
  package_name=${1:-}
  [ -n "$package_name" ] || zek_die "restore requires a package name"
  shift
  if [ "$#" -gt 0 ]; then
    [ -z "$zek_opt_snapshot_name" ] || zek_die "give the snapshot as an argument or with --snapshot-name, not both"
    zek_opt_snapshot_name=$1
    shift
    [ "$#" -eq 0 ] || zek_die "unexpected arguments after the snapshot name"
  fi

  zek_restore_one "$package_name"
}
