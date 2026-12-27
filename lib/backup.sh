

zek_backup_exclude_args() {
  # Back up the full app tree. Some apps keep critical state in directories
  # that used to be excluded here, such as no_backup or cache. --exclude-cache
  # drops the two cache directories when the caller asks for it, and every
  # --exclude PATTERN adds one more tar directory relative to the data root.
  # The patterns are quoted so that eval hands tar the literal glob instead of
  # the shell expanding it against the source directory first.
  backup_exclude_args_out=
  if [ "${zek_opt_exclude_cache:-0}" = 1 ]; then
    backup_exclude_args_out="--exclude './cache*' --exclude './code_cache*'"
  fi
  for backup_exclude_path in ${zek_opt_exclude_paths:-}; do
    backup_exclude_path=${backup_exclude_path#./}
    backup_exclude_args_out="$backup_exclude_args_out --exclude './$backup_exclude_path'"
  done
  printf '%s' "$backup_exclude_args_out"
}

# Prints "name digest" lines for the given files, sorted by name, so two sets of files can be compared
# directly. sha256sum is called once for the whole batch.
zek_apk_digest_manifest() {
  printf '%s\0' "$@" | xargs -0 sha256sum 2>/dev/null |
    while IFS= read -r digest_line; do
      digest_hash=${digest_line%% *}
      digest_path=${digest_line#* }
      digest_path=${digest_path# }
      digest_name=${digest_path##*/}
      printf '%s %s\n' "$digest_name" "$digest_hash"
    done | sort
}

# Reinstalling an 80 MB APK costs about 4.5 seconds on a phone, so a snapshot holding exactly the files
# PackageManager already has should not be reinstalled. Names and digests are both compared, which costs
# about 0.2 seconds. The installer name is part of the test because the engine sets it on every install.
zek_apk_files_already_installed() {
  compare_dir=$1
  compare_package=$2
  compare_user_id=$3
  compare_installer=$4

  zek_package_exists "$compare_user_id" "$compare_package" || return 1
  installed_source=$(zek_package_info_field source_dir "$compare_package" "$compare_user_id")
  [ -n "$installed_source" ] || return 1
  installed_splits=$(zek_package_info_field split_source_dirs "$compare_package" "$compare_user_id")
  installed_installer=$(zek_package_info_field installer_package_name "$compare_package" "$compare_user_id")
  if [ -n "$compare_installer" ] && [ "$installed_installer" != "$compare_installer" ]; then
    return 1
  fi

  set -- "$compare_dir"/*.apk
  [ -e "$1" ] || return 1
  snapshot_manifest=$(zek_apk_digest_manifest "$@")

  set -- "$installed_source"
  old_ifs=$IFS
  IFS='|'
  for split_path in $installed_splits; do
    [ -n "$split_path" ] || continue
    set -- "$@" "$split_path"
  done
  IFS=$old_ifs
  installed_manifest=$(zek_apk_digest_manifest "$@")

  [ -n "$snapshot_manifest" ] && [ "$snapshot_manifest" = "$installed_manifest" ]
}

zek_install_apks_from_dir() {
  source_dir=$1
  package_name=$2
  user_id=$3
  base_apk_name=$4
  split_apk_names=$5
  allow_downgrade=$6
  installer_package=$7

  if [ -z "$base_apk_name" ]; then
    if [ -f "$source_dir/base.apk" ]; then
      base_apk_name=base.apk
    else
      for candidate in "$source_dir"/*.apk; do
        [ -e "$candidate" ] || continue
        base_apk_name=${candidate##*/}
        break
      done
    fi
  fi

  apk_files=$source_dir/$base_apk_name
  [ -f "$source_dir/$base_apk_name" ] || zek_die "base apk '$base_apk_name' is missing from $source_dir"

  if [ -n "$split_apk_names" ]; then
    old_ifs=$IFS
    IFS='|'
    for split_name in $split_apk_names; do
      [ -n "$split_name" ] || continue
      [ -f "$source_dir/$split_name" ] || zek_die "split apk '$split_name' is missing from $source_dir"
      apk_files="$apk_files $source_dir/$split_name"
    done
    IFS=$old_ifs
  else
    for candidate in "$source_dir"/*.apk; do
      [ -e "$candidate" ] || continue
      [ "$candidate" = "$source_dir/$base_apk_name" ] && continue
      apk_files="$apk_files $candidate"
    done
  fi

  zek_ui "  - installing apks via engine"
  set -- install-apks --snapshot-dir "$source_dir" --package-name "$package_name" \
    --user-id "$user_id" --base-apk-name "$base_apk_name" --split-apk-names "$split_apk_names" \
    --allow-downgrade "$allow_downgrade" --package-source store
  if [ -n "$installer_package" ]; then
    set -- "$@" --installer-package "$installer_package"
  fi

  install_output=$(zek_engine_run "$@" 2>&1) || {
    if [ "${ZK_ENGINE_INSTALL_DEBUG:-0}" = 1 ]; then
      printf '%s\n' "$install_output" | sed 's/^/  - engine: /' >&2
    fi
    engine_message=$(printf '%s\n' "$install_output" | grep -v -e '^[[:space:]]*at ' -e '^[[:space:]]*$' | head -n 1)
    case "$install_output" in
      *"play_protect_confirmed='got it'"*)
        zek_ui "  - note: Play Protect offered only 'Got it', which dismisses without approving; run the restore again - the next attempt offers 'Install anyway', which zek presses for you"
        ;;
    esac
    zek_die "engine install failed for $package_name: ${engine_message:-no output from engine}"
  }

  # PackageManager just changed: the new UID and version code are only visible to a fresh lookup.
  zek_package_info_invalidate
}

zek_backup_one() {
  package_name=$1
  user_id=${zek_opt_user_id:-0}
  include_apk=$zek_opt_include_apk
  include_data=$zek_opt_include_data
  include_device_protected=$zek_opt_include_device_protected
  include_external=$zek_opt_include_external
  include_obb=$zek_opt_include_obb
  include_media=$zek_opt_include_media
  include_keystore=$zek_opt_include_keystore
  package_data_states=$zek_opt_package_data_states
  compression=$(zek_normalize_compression "$zek_opt_compression")
  compression_level=$zek_opt_level
  encryption_mode=$zek_opt_encryption
  force_backup=$zek_opt_force
  snapshot_name=$zek_opt_snapshot_name

  package_info=$(zek_package_info "$package_name" "$user_id") ||
    zek_die "engine could not read package info for $package_name: $(printf '%s\n' "$package_info" | head -n 1)"
  eval "$package_info"
  permissions=$(zek_filter_granted_permissions "$granted_permissions")
  ssaid=$(zek_package_ssaid "$user_id" "$app_uid")
  cpu_arch=$(zek_cpu_arch)
  cipher_type=$(zek_cipher_type_for_mode "$encryption_mode")

  package_root=$ZK_BACKUP_ROOT/$package_name

  # Snapshot naming: a <snapshot>/ directory plus a sibling <snapshot>.properties metadata file.
  # Without --snapshot-name the engine names it from the backup moment.
  if [ -n "$snapshot_name" ]; then
    zek_validate_snapshot_name "$snapshot_name"
    snapshot_id=$snapshot_name
    snapshot_dir=$package_root/$snapshot_id
    metadata_file=$package_root/$snapshot_id.properties
  else
    metadata_plan=$(zek_engine_run plan-snapshot \
      --backup-root "$package_root" \
      --package-name "$package_name" \
      --package-label "$package_label" \
      --version-name "$version_name" \
      --version-code "$version_code" \
      --profile-id "$user_id" \
      --is-system "$is_system" \
      --permissions "$permissions" 2>&1) ||
      zek_die "engine could not plan the snapshot: $(printf '%s\n' "$metadata_plan" | head -n 1)"
    eval "$metadata_plan"
    snapshot_dir=$backup_dir
    metadata_file=$backup_props_file
    snapshot_id=${snapshot_dir##*/}
  fi

  backup_date=$(zek_now_iso)
  if [ "$force_backup" = 1 ]; then
    rm -rf "$snapshot_dir"
    rm -f "$metadata_file" "$package_root/$snapshot_id.properties"
  fi

  if [ -e "$snapshot_dir" ]; then
    if ! zek_is_empty_directory "$snapshot_dir" || [ -e "$metadata_file" ]; then
      zek_die "snapshot directory already exists: $snapshot_dir"
    fi
  fi
  [ ! -e "$metadata_file" ] || zek_die "snapshot metadata already exists: $metadata_file"
  mkdir -p "$snapshot_dir"

  am force-stop --user "$user_id" "$package_name" >/dev/null 2>&1 || true

  base_apk_name=
  split_apk_names=
  has_apk=0
  has_data=0
  has_device_protected=0
  has_external=0
  has_obb=0
  has_media=0
  has_keystore=0

  # The engine already resolved the live APK paths, so the backup copies exactly what
  # PackageManager reports: one base APK plus its splits.
  if [ "$include_apk" = 1 ]; then
    [ -n "$source_dir" ] || zek_die "could not resolve the APK path for $package_name"
    base_apk_name=${source_dir##*/}
    cp -f "$source_dir" "$snapshot_dir/$base_apk_name"
    for split_source_path in $(printf '%s' "$split_source_dirs" | tr '|' ' '); do
      [ -n "$split_source_path" ] || continue
      split_apk_name=${split_source_path##*/}
      cp -f "$split_source_path" "$snapshot_dir/$split_apk_name"
      split_apk_names="$split_apk_names $split_apk_name"
    done
    split_apk_names=$(zek_join_pipe "$split_apk_names")
    has_apk=1
  fi

  data_excludes=$(zek_backup_exclude_args)

  # The buckets are independent trees, so they are archived at the same time;
  # wall time becomes the slowest bucket instead of the sum. Each job reports
  # through a marker file: "1" archived, "0" nothing to archive, and a job
  # that dies without writing its marker fails the run. The markers live in
  # the snapshot directory itself: it belongs to this run alone and nothing
  # sweeps it mid-run, while a shared temp directory can be cleaned under a
  # parallel job. One code path per job - several jobs at once.
  bucket_launched=

  if [ "$include_data" = 1 ]; then
    (
      if zek_backup_tree "$(zek_credential_data_path "$user_id" "$package_name")" "$snapshot_dir" data "$compression" "$encryption_mode" "$data_excludes" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-data"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-data"
      fi
    ) &
    bucket_launched="$bucket_launched data"
  fi

  if [ "$include_device_protected" = 1 ]; then
    (
      if zek_backup_tree "$(zek_device_protected_path "$user_id" "$package_name")" "$snapshot_dir" device_protected_files "$compression" "$encryption_mode" "$data_excludes" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-device_protected"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-device_protected"
      fi
    ) &
    bucket_launched="$bucket_launched device_protected"
  fi

  if [ "$include_external" = 1 ]; then
    (
      if zek_backup_tree "$(zek_external_path "$user_id" "$package_name")" "$snapshot_dir" external_files "$compression" "$encryption_mode" "$data_excludes" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-external"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-external"
      fi
    ) &
    bucket_launched="$bucket_launched external"
  fi

  if [ "$include_obb" = 1 ]; then
    (
      if zek_backup_tree "$(zek_obb_path "$user_id" "$package_name")" "$snapshot_dir" obb_files "$compression" "$encryption_mode" "" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-obb"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-obb"
      fi
    ) &
    bucket_launched="$bucket_launched obb"
  fi

  if [ "$include_media" = 1 ]; then
    (
      if zek_backup_tree "$(zek_media_path "$user_id" "$package_name")" "$snapshot_dir" media_files "$compression" "$encryption_mode" "" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-media"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-media"
      fi
    ) &
    bucket_launched="$bucket_launched media"
  fi

  if [ "$include_keystore" = 1 ]; then
    (
      if zek_backup_tree "$(zek_keystore_path "$user_id")" "$snapshot_dir" keystore_files "$compression" "$encryption_mode" "" "$compression_level"; then
        printf '1\n' >"$snapshot_dir/.zek-bucket-keystore"
      else
        printf '0\n' >"$snapshot_dir/.zek-bucket-keystore"
      fi
    ) &
    bucket_launched="$bucket_launched keystore"
  fi

  wait || true
  bucket_failed=
  for bucket_name in $bucket_launched; do
    bucket_marker="$snapshot_dir/.zek-bucket-$bucket_name"
    if [ ! -f "$bucket_marker" ]; then
      bucket_failed="$bucket_failed $bucket_name"
      continue
    fi
    read -r bucket_result <"$bucket_marker" 2>/dev/null || bucket_result=
    rm -f "$bucket_marker"
    case "$bucket_name" in
      data) [ "$bucket_result" = 1 ] && has_data=1 ;;
      device_protected) [ "$bucket_result" = 1 ] && has_device_protected=1 ;;
      external) [ "$bucket_result" = 1 ] && has_external=1 ;;
      obb) [ "$bucket_result" = 1 ] && has_obb=1 ;;
      media) [ "$bucket_result" = 1 ] && has_media=1 ;;
      keystore) [ "$bucket_result" = 1 ] && has_keystore=1 ;;
    esac
  done
  [ -z "$bucket_failed" ] || zek_die "backup failed while archiving:$bucket_failed - see the errors above"

  if [ "$has_keystore" = 1 ]; then
    keystore_key_count=$(zek_keystore_key_count "$app_uid")
    if [ -n "$keystore_key_count" ]; then
      if [ "$keystore_key_count" = 0 ]; then
        zek_ui "  - note: no keystore key belongs to uid $app_uid, so the app's own device keys were already absent before this backup"
      else
        zek_ui "  - recorded $keystore_key_count keystore key(s) for uid $app_uid"
      fi
    fi
  fi

  if [ "$include_data" = 1 ]; then
    zek_backup_encrypted_prefs "$snapshot_dir" "$user_id" "$package_name" "$compression" "$encryption_mode"
  fi

  size=$(zek_dir_size "$snapshot_dir")
  license_note=$(zek_license_state_note "$snapshot_dir" "$package_name" "$user_id" "$include_apk" "$include_data" "$include_device_protected" "$include_external" "$include_obb" "$include_media")
  restore_note=$(zek_restore_state_note "$package_name" "$user_id" "$include_data" "$include_device_protected" "$include_external" "$include_obb" "$include_media")
  identity_note=$(zek_identity_state_note "$app_uid" "$is_system" "$installer_package_name" "$permissions" "$ssaid")
  replay_note=$(zek_identity_replay_note "$app_uid" "$installer_package_name" "$permissions" "$ssaid")
  device_identity_note=$(zek_device_identity_note)
  package_data_states_note=
  if [ "$package_data_states" = 1 ]; then
    package_data_states_note=$(zek_package_data_states_note "$package_name" "$user_id" "$include_apk" "$include_data" "$include_device_protected" "$include_external" "$include_obb" "$include_media" "$include_keystore" "$source_dir" "$split_source_dirs" "$version_code" "$version_name" "$app_uid" "$installer_package_name" "$permissions" "$ssaid" "$is_system")
  fi
  compression_level_note=
  if [ -n "$compression_level" ]; then
    compression_level_note="compression_level=$compression_level"
  fi
  note=$(zek_join_notes "$(zek_join_notes "$(zek_join_notes "$(zek_join_notes "$(zek_join_notes "$(zek_join_notes "$license_note" "$restore_note")" "$identity_note")" "$replay_note")" "$device_identity_note")" "$package_data_states_note")" "$compression_level_note")
  zek_write_metadata "$metadata_file" "$package_name" "$package_label" "$user_id" "$backup_date" "$split_apk_names" "$source_dir" "$split_source_dirs" "$compression" "$cipher_type" "$has_apk" "$has_data" "$has_device_protected" "$has_external" "$has_obb" "$has_media" "$has_keystore" "$version_code" "$version_name" "$is_system" "$permissions" "$cpu_arch" "$ssaid" "$installer_package_name" "$app_uid" "$size" "$note"
  zek_ui "saved snapshot: $snapshot_dir"
}

# One user's batch. Each package runs in its own subshell: a failure is reported and the rest of
# the list continues, and no package's shell state leaks into the next one's backup.
zek_backup_user_batch() {
  batch_packages=$1
  batch_user_id=$2

  ZK_BATCH_OK=0
  ZK_BATCH_FAILED=

  for package_name in $batch_packages; do
    zek_ui "backing up $package_name (user $batch_user_id)"
    if (
      zek_opt_user_id=$batch_user_id
      zek_backup_one "$package_name"
      if [ "$zek_opt_trace_state" = 1 ]; then
        trace_output=$(zek_trace_output_dir "$package_name" "backup")
        zek_trace_state "$package_name" "$batch_user_id" "backup" "$trace_output/state.txt"
        zek_ui "  - wrote trace state to $trace_output/state.txt"
      fi
    ); then
      ZK_BATCH_OK=$((ZK_BATCH_OK + 1))
    else
      ZK_BATCH_FAILED="$ZK_BATCH_FAILED $package_name"
      zek_ui "  - FAILED $package_name; continuing with the rest of the list"
    fi
  done
}

zek_batch_summary() {
  if [ -n "$ZK_BATCH_FAILED" ]; then
    zek_ui "backup finished: ${ZK_BATCH_OK:-0} ok, failed:${ZK_BATCH_FAILED}"
    exit 1
  fi
  zek_ui "backup finished: ${ZK_BATCH_OK:-0} ok"
}

# --all-users walks every Android user: with --all it backs up each user's package list, otherwise
# it backs up the named packages for every user that has them installed.
zek_backup_all_users() {
  all_users_packages=$1

  all_users_list=$(pm list users 2>/dev/null | sed -n 's/^[[:space:]]*UserInfo{\([0-9]*\):.*/\1/p')
  [ -n "$all_users_list" ] || zek_die "could not list Android users"

  total_ok=0
  total_failed=

  for all_users_user in $all_users_list; do
    zek_ui "== user $all_users_user =="

    if [ "$zek_opt_backup_all" = 1 ]; then
      all_users_user_packages=
      while IFS="$(printf '\t')" read -r all_users_package all_users_apk all_users_system; do
        [ -n "$all_users_package" ] || continue
        all_users_user_packages="$all_users_user_packages $all_users_package"
      done <<EOF
$(zek_list_packages_raw "$all_users_user" "$zek_opt_include_system")
EOF
      if [ -z "$all_users_user_packages" ]; then
        zek_ui "  - no packages for user $all_users_user"
        continue
      fi
    else
      all_users_user_packages=
      for all_users_package in $all_users_packages; do
        if zek_package_exists "$all_users_user" "$all_users_package"; then
          all_users_user_packages="$all_users_user_packages $all_users_package"
        else
          zek_ui "  - skipping $all_users_package: not installed for user $all_users_user"
        fi
      done
      [ -n "$all_users_user_packages" ] || continue
    fi

    zek_backup_user_batch "$all_users_user_packages" "$all_users_user"
    total_ok=$((total_ok + ZK_BATCH_OK))
    total_failed="$total_failed$ZK_BATCH_FAILED"
  done

  ZK_BATCH_OK=$total_ok
  ZK_BATCH_FAILED=$total_failed
  zek_batch_summary
}

zek_cmd_backup() {
  zek_parse_options backup "$@"

  case "$zek_opt_encryption" in
    none|password) ;;
    *) zek_die "encryption must be 'none' or 'password'" ;;
  esac
  [ "$zek_opt_include_apk" = 1 ] || [ "$zek_opt_apk_only" != 1 ] || zek_die "--apk-only cannot be combined with --no-apk"
  if [ "$zek_opt_encryption" = password ]; then
    zek_password_value >/dev/null 2>&1 || zek_die "encrypted backups require ZK_PASSWORD, --password-file, or --password-env"
  fi

  if [ -n "$zek_opt_level" ]; then
    case "$zek_opt_level" in
      ''|*[!0-9]*) zek_die "--level requires a number" ;;
    esac
    case "$(zek_normalize_compression "$zek_opt_compression")" in
      gz)
        [ "$zek_opt_level" -ge 1 ] && [ "$zek_opt_level" -le 9 ] || zek_die "--level for gz must be 1..9"
        ;;
      zst)
        [ "$zek_opt_level" -ge 1 ] && [ "$zek_opt_level" -le 22 ] || zek_die "--level for zst must be 1..22"
        ;;
      no)
        zek_ui "note: --level is ignored with --compression none"
        ;;
    esac
  fi

  packages=$zek_positional
  if [ -n "$zek_opt_package_file" ]; then
    [ -f "$zek_opt_package_file" ] || zek_die "--file was not found: $zek_opt_package_file"
    # One package per line; blank lines and #-comments are ignored, so the file can be maintained
    # by hand or generated by another command.
    file_packages=$(sed -e 's/#.*$//' "$zek_opt_package_file" | tr -d '\r' |
      sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$')
    for file_package in $file_packages; do
      case "$file_package" in
        ''|*[!A-Za-z0-9._-]*) zek_die "invalid package name in --file: '$file_package'" ;;
      esac
    done
    packages="$packages $file_packages"
  fi
  if [ "$zek_opt_backup_all" = 1 ]; then
    packages=
    while IFS="$(printf '\t')" read -r package_name apk_path is_system; do
      [ -n "$package_name" ] || continue
      packages="$packages $package_name"
    done <<EOF
$(zek_list_packages_raw "${zek_opt_user_id:-0}" "$zek_opt_include_system")
EOF
  fi

  # Deduplicate while keeping the order the packages were given in.
  packages_dedup=
  for backup_pkg_name in $packages; do
    case " $packages_dedup " in
      *" $backup_pkg_name "*) ;;
      *) packages_dedup="$packages_dedup $backup_pkg_name" ;;
    esac
  done
  packages=$packages_dedup

  [ -n "$packages" ] || zek_die "backup requires one or more package names, --all, or --file"

  zek_ensure_dirs

  if [ "$zek_opt_all_users" = 1 ]; then
    zek_backup_all_users "$packages"
  else
    zek_backup_user_batch "$packages" "${zek_opt_user_id:-0}"
    zek_batch_summary
  fi
}
