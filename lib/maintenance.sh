#
# zek lib/maintenance.sh - snapshots, inspect, delete and verify of snapshots.
#
# Part of zek. Sourced by bin/zek; not executable on its own.
#


zek_cmd_snapshots() {
  [ "$#" -ge 1 ] || zek_die "snapshots requires a package name"
  package_name=$1
  shift
  snapshots_long=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --long|--details)
        snapshots_long=1
        shift
        ;;
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown snapshots option '$1'"
        ;;
    esac
  done

  package_root=$ZK_BACKUP_ROOT/$package_name
  [ -d "$package_root" ] || zek_die "no snapshots were found for $package_name"
  if [ "$snapshots_long" = 1 ]; then
    printf '# snapshot\tbackup_date\tversion_name\tversion_code\tsize\tcompression\tcipher\thas_apk\thas_data\thas_keystore\tstate\n'
  fi
  while IFS="$(printf '\t')" read -r snapshots_mtime snapshots_dir; do
    [ -n "$snapshots_dir" ] || continue
    if [ "$snapshots_long" != 1 ]; then
      printf '%s\n' "${snapshots_dir##*/}"
      continue
    fi
    (
      snapshots_name=${snapshots_dir##*/}
      snapshots_meta=$(zek_metadata_file_for_snapshot "$package_name" "$snapshots_dir" 2>/dev/null) || snapshots_meta=
      snapshots_state=damaged
      if [ -n "$snapshots_meta" ]; then
        zek_reset_metadata_env
        snapshots_env=$(zek_engine_run read-props --input "$snapshots_meta" --backup-root "$package_root" 2>/dev/null) && {
          eval "$snapshots_env"
          snapshots_state=ok
        }
      fi
      if [ "$snapshots_state" = ok ]; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tok\n' \
          "$snapshots_name" "${backup_date:-}" "${version_name:-}" "${version_code:-}" "${size:-0}" \
          "${compression:-}" "${cipher_type:-}" "${has_apk:-0}" \
          "${has_app_data:-${has_data:-0}}" "${has_keystore_data:-${has_keystore:-0}}"
      else
        printf '%s\t\t\t\t\t\t\t\t\t\tdamaged\n' "$snapshots_name"
      fi
    )
  done <<EOF
$(zek_snapshot_dirs_newest_first "$package_name")
EOF
}

zek_cmd_inspect() {
  [ "$#" -ge 1 ] || zek_die "inspect requires a package name"
  package_name=$1
  shift
  snapshot_id=

  if [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ]; then
    snapshot_id=$1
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
      *)
        zek_die "unknown inspect option '$1'"
      ;;
    esac
  done

  zek_ensure_dirs
  zek_detect_utilbox
  snapshot_dir=$(zek_snapshot_dir "$package_name" "$snapshot_id")
  metadata_file=$(zek_metadata_file_for_snapshot "$package_name" "$snapshot_dir") || zek_die "backup metadata is missing for $snapshot_dir"
  zek_load_metadata "$package_name" "$metadata_file"
  cat "$metadata_file"
  printf '\n'
  inspect_user_id=${user_id:-${profile_id:-0}}
  # Every live package fact comes from one engine call; the snapshot values captured in metadata win
  # because inspect is about the snapshot.
  snapshot_permissions=${permissions:-}
  snapshot_ssaid=${ssaid:-}
  snapshot_installer_package=${installer_package_name:-}
  live_package_info=
  if live_package_info=$(zek_package_info "$package_name" "$inspect_user_id"); then
    eval "$live_package_info"
  fi
  live_ssaid=$(zek_package_ssaid "$inspect_user_id" "${app_uid:-}" 2>/dev/null || true)
  printf '[identity_summary]\n'
  printf 'package_name=%s\n' "$package_name"
  printf 'app_uid=%s\n' "${app_uid:-}"
  printf 'system_app=%s\n' "${is_system:-0}"
  printf 'installer_package_name=%s\n' "${snapshot_installer_package:-${installer_package_name:-}}"
  printf 'source_dir=%s\n' "${source_dir:-}"
  printf 'permissions=%s\n' "${snapshot_permissions:-${granted_permissions:-}}"
  printf 'ssaid=%s\n' "${snapshot_ssaid:-${live_ssaid:-}}"
  printf 'snapshot_backup_date=%s\n' "${backup_date:-}"
  package_data_states_package_name=$(zek_note_package_data_states_field "${note:-}" package_name)
  if [ -n "${package_data_states_package_name:-}" ]; then
    printf '[package_data_states]\n'
    package_data_states_segment=${note#*package_data_states=}
    printf '%s\n' "$package_data_states_segment" | tr ';' '\n'
    printf '\n'
  fi
  snapshot_summary_root=
  if ! snapshot_summary_root=$(zek_snapshot_extract_data_root "$snapshot_dir" 2>/dev/null); then
    printf 'data_summary=unavailable (the data archive is encrypted or could not be unpacked)\n'
    snapshot_summary_root=
  fi
  if [ -n "$snapshot_summary_root" ]; then
    installation_uuid=$(zek_snapshot_installation_uuid "$snapshot_summary_root" 2>/dev/null || true)
    if [ -n "$installation_uuid" ]; then
      printf 'installation_uuid=%s\n' "$installation_uuid"
    fi
    zek_snapshot_auth_store_summary "$snapshot_summary_root"
    zek_snapshot_session_store_summary "$snapshot_summary_root"
    rm -rf "$snapshot_summary_root" 2>/dev/null || true
  fi
  if [ "${has_apk:-0}" = 1 ]; then
    inspect_compat_status=0
    zek_apk_compat_check "$snapshot_dir" || inspect_compat_status=$?
    if [ "$inspect_compat_status" = 2 ]; then
      printf '  note     apk compatibility was not checked (engine or apk unavailable)\n'
    fi
  fi
  printf '\n'
  for candidate in "$snapshot_dir"/*; do
    [ -e "$candidate" ] || continue
    printf '%s\n' "${candidate##*/}"
  done
}

# Snapshot directories of one package, newest first, as "<mtime>\t<path>" lines.
zek_snapshot_dirs_newest_first() {
  sort_package_name=$1
  sort_package_root=$ZK_BACKUP_ROOT/$sort_package_name

  [ -d "$sort_package_root" ] || return 1

  for sort_candidate in "$sort_package_root"/*; do
    [ -d "$sort_candidate" ] || continue
    case "${sort_candidate##*/}" in
      .*|*.zek-damaged) continue ;;
    esac
    printf '%s\t%s\n' "$(stat -c %Y "$sort_candidate" 2>/dev/null || printf '0')" "$sort_candidate"
  done | sort -rn -k1,1
}

zek_delete_snapshot() {
  delete_package_name=$1
  delete_snapshot_id=$2

  zek_validate_snapshot_name "$delete_snapshot_id"
  delete_snapshot_path=$ZK_BACKUP_ROOT/$delete_package_name/$delete_snapshot_id
  [ -d "$delete_snapshot_path" ] || zek_die "snapshot '$delete_snapshot_id' was not found for $delete_package_name"

  zek_ui "removing $delete_package_name/$delete_snapshot_id"
  rm -rf "$delete_snapshot_path"
  rm -f "$delete_snapshot_path.properties"
}

zek_cmd_delete() {
  [ "$#" -ge 1 ] || zek_die "delete requires a package name"
  delete_package=$1
  shift

  case "$delete_package" in
    ''|.|..|*/*|*[!A-Za-z0-9._-]*) zek_die "invalid package name '$delete_package'" ;;
  esac

  delete_snapshot=
  delete_keep=
  delete_all=0

  if [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ]; then
    delete_snapshot=$1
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
        delete_keep=$2
        shift 2
        ;;
      --all)
        delete_all=1
        shift
        ;;
      *)
        zek_die "unknown delete option '$1'"
        ;;
    esac
  done

  if [ -n "$delete_snapshot" ]; then
    if [ "$delete_all" = 1 ] || [ -n "$delete_keep" ]; then
      zek_die "give a snapshot name or --keep/--all, not both"
    fi
    zek_delete_snapshot "$delete_package" "$delete_snapshot"
    return 0
  fi

  if [ "$delete_all" = 0 ] && [ -z "$delete_keep" ]; then
    zek_die "delete needs a snapshot name, --keep N, or --all"
  fi

  if [ -n "$delete_keep" ]; then
    case "$delete_keep" in
      ''|*[!0-9]*) zek_die "--keep requires a non-negative number" ;;
    esac
  fi

  [ -d "$ZK_BACKUP_ROOT/$delete_package" ] || zek_die "no snapshots were found for $delete_package"

  delete_total=0
  delete_removed=0
  while IFS="$(printf '\t')" read -r delete_mtime delete_path; do
    [ -n "$delete_path" ] || continue
    delete_total=$((delete_total + 1))
    if [ "$delete_all" = 1 ] || [ "$delete_total" -gt "$delete_keep" ]; then
      zek_delete_snapshot "$delete_package" "${delete_path##*/}"
      delete_removed=$((delete_removed + 1))
    fi
  done <<EOF
$(zek_snapshot_dirs_newest_first "$delete_package")
EOF

  zek_ui "removed $delete_removed of $delete_total snapshots for $delete_package"
}

zek_cmd_rename() {
  [ "$#" -ge 3 ] || zek_die "rename requires a package, the old snapshot name and the new snapshot name"
  rename_package=$1
  rename_old=$2
  rename_new=$3
  shift 3

  case "$rename_package" in
    ''|.|..|*/*|*[!A-Za-z0-9._-]*) zek_die "invalid package name '$rename_package'" ;;
  esac
  zek_validate_snapshot_name "$rename_old"
  zek_validate_snapshot_name "$rename_new"
  [ "$rename_old" != "$rename_new" ] || zek_die "the old and new snapshot names are the same"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown rename option '$1'"
        ;;
    esac
  done

  rename_root=$ZK_BACKUP_ROOT/$rename_package
  rename_old_dir=$rename_root/$rename_old
  rename_new_dir=$rename_root/$rename_new
  [ -d "$rename_old_dir" ] || zek_die "snapshot '$rename_old' was not found for $rename_package"
  [ ! -e "$rename_new_dir" ] || zek_die "snapshot '$rename_new' already exists for $rename_package"
  [ ! -e "$rename_root/$rename_new.properties" ] || zek_die "snapshot metadata '$rename_new.properties' already exists for $rename_package"

  mv "$rename_old_dir" "$rename_new_dir" || zek_die "could not rename snapshot directory $rename_old_dir"
  if [ -f "$rename_root/$rename_old.properties" ]; then
    mv "$rename_root/$rename_old.properties" "$rename_root/$rename_new.properties" || {
      mv "$rename_new_dir" "$rename_old_dir" 2>/dev/null || true
      zek_die "could not rename snapshot metadata $rename_old.properties"
    }
  fi
  zek_ui "renamed $rename_package/$rename_old -> $rename_new"
  printf '%s\n' "$rename_new_dir"
}

# Decodes one archive through the engine and lists it with tar, so a damaged gzip/zstd stream, a
# failed AES-GCM tag or a truncated tar all fail here instead of during a restore.
zek_verify_archive() {
  verify_type=$1
  verify_dir=$2
  verify_expected_compression=$3
  verify_expected_encrypted=$4

  verify_path=$(zek_find_archive "$verify_dir" "$verify_type" "$verify_expected_compression" "$verify_expected_encrypted") || {
    printf '  FAIL     %s archive is missing\n' "$verify_type"
    return 1
  }

  verify_name=${verify_path##*/}
  verify_format=$(zek_archive_compression_from_name "$verify_name")
  verify_encrypted=$(zek_archive_encrypted_from_name "$verify_name")

  verify_password=
  if [ "$verify_encrypted" = 1 ]; then
    if ! verify_password=$(zek_password_value); then
      printf '  SKIP     %s (encrypted archive needs ZK_PASSWORD, --password-file, or --password-env)\n' "$verify_name"
      return 2
    fi
  fi

  verify_plain=$(zek_temp_file)
  verify_listing=$(zek_temp_file)

  set -- codec --mode decompress --format "$verify_format" --input "$verify_path" --output "$verify_plain"
  [ -n "$verify_password" ] && set -- "$@" --password "$verify_password"

  verify_engine_ok=1
  verify_engine_error=$(zek_engine_run "$@" 2>&1 >/dev/null) || verify_engine_ok=0

  if [ "$verify_engine_ok" = 0 ]; then
    printf '  FAIL     %s (%s)\n' "$verify_name" "$(printf '%s\n' "$verify_engine_error" | head -n 1 | sed 's/^error: //')"
    rm -f "$verify_plain" "$verify_listing"
    return 1
  fi

  if ! zek_ub tar -tf "$verify_plain" >"$verify_listing" 2>/dev/null; then
    printf '  FAIL     %s (decoded, but the tar listing is corrupt)\n' "$verify_name"
    rm -f "$verify_plain" "$verify_listing"
    return 1
  fi

  verify_entries=$(wc -l <"$verify_listing" | tr -d ' ')

  if [ "$verify_format" != "$verify_expected_compression" ] || [ "$verify_encrypted" != "$verify_expected_encrypted" ]; then
    printf '  note     %s does not match the recorded compression/encryption; the file itself decides\n' "$verify_name"
  fi

  printf '  ok       %s (%s bytes, %s entries)\n' "$verify_name" "$(zek_file_size "$verify_path")" "$verify_entries"
  rm -f "$verify_plain" "$verify_listing"
}

zek_verify_apk_file() {
  verify_apk_path=$1
  verify_apk_name=${verify_apk_path##*/}

  if [ ! -f "$verify_apk_path" ]; then
    printf '  FAIL     %s is missing\n' "$verify_apk_name"
    return 1
  fi

  verify_apk_magic=$(dd if="$verify_apk_path" bs=1 count=2 2>/dev/null || true)
  if [ "$verify_apk_magic" != "PK" ]; then
    printf '  FAIL     %s is not a zip/apk file\n' "$verify_apk_name"
    return 1
  fi

  printf '  ok       %s (%s bytes)\n' "$verify_apk_name" "$(zek_file_size "$verify_apk_path")"
}

zek_cmd_verify() {
  [ "$#" -ge 1 ] || zek_die "verify requires a package name"
  verify_package=$1
  shift

  verify_snapshot_id=
  if [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ]; then
    verify_snapshot_id=$1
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
        zek_die "unknown verify option '$1'"
        ;;
    esac
  done

  zek_detect_utilbox
  verify_snapshot_dir=$(zek_snapshot_dir "$verify_package" "$verify_snapshot_id")
  verify_metadata=$(zek_metadata_file_for_snapshot "$verify_package" "$verify_snapshot_dir") || zek_die "backup metadata is missing for $verify_snapshot_dir"
  zek_load_metadata "$verify_package" "$verify_metadata"

  verify_compression=${compression_type:-gz}
  verify_encrypted=0
  if [ -n "${cipher_type:-}" ]; then
    verify_encrypted=1
  fi

  printf 'verifying %s/%s\n' "$verify_package" "${verify_snapshot_dir##*/}"
  printf 'metadata=%s\n' "$verify_metadata"
  printf 'compression=%s cipher=%s\n' "$verify_compression" "${cipher_type:-none}"

  verify_parts=0
  verify_failures=0
  verify_skips=0

  for verify_entry in \
    "data:${has_data:-0}" \
    "device_protected_files:${has_device_protected:-0}" \
    "external_files:${has_external:-0}" \
    "obb_files:${has_obb:-0}" \
    "media_files:${has_media:-0}" \
    "keystore_files:${has_keystore:-0}"; do
    verify_type=${verify_entry%%:*}
    verify_has=${verify_entry##*:}
    [ "$verify_has" = 1 ] || continue
    verify_parts=$((verify_parts + 1))
    verify_status=0
    zek_verify_archive "$verify_type" "$verify_snapshot_dir" "$verify_compression" "$verify_encrypted" || verify_status=$?
    case "$verify_status" in
      0) ;;
      2) verify_skips=$((verify_skips + 1)) ;;
      *) verify_failures=$((verify_failures + 1)) ;;
    esac
  done

  if [ "${has_apk:-0}" = 1 ]; then
    verify_parts=$((verify_parts + 1))
    zek_verify_apk_file "$verify_snapshot_dir/${base_apk_name:-base.apk}" || verify_failures=$((verify_failures + 1))

    old_ifs=$IFS
    IFS='|'
    for verify_split in ${split_apk_names:-}; do
      [ -n "$verify_split" ] || continue
      verify_parts=$((verify_parts + 1))
      zek_verify_apk_file "$verify_snapshot_dir/$verify_split" || verify_failures=$((verify_failures + 1))
    done
    IFS=$old_ifs

    verify_compat_status=0
    zek_apk_compat_check "$verify_snapshot_dir" || verify_compat_status=$?
    case "$verify_compat_status" in
      0) ;;
      2) printf '  note     apk compatibility was not checked (engine or apk unavailable)\n' ;;
      *) verify_failures=$((verify_failures + 1)) ;;
    esac
  fi

  if [ "$verify_failures" = 0 ] && [ "$verify_skips" = 0 ]; then
    printf 'RESULT: ok (%s parts verified)\n' "$verify_parts"
  elif [ "$verify_failures" = 0 ]; then
    printf 'RESULT: %s part(s) skipped; nothing failed, but they were not verified\n' "$verify_skips"
    exit 1
  else
    printf 'RESULT: %s failed, %s skipped, out of %s parts\n' "$verify_failures" "$verify_skips" "$verify_parts"
    exit 1
  fi
}
