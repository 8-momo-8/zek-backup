#
# zek lib/reports.sh - outdated, housekeeping, manifest and doctor.
#
# Part of zek. Sourced by bin/zek; not executable on its own.
#


# ---------------------------------------------------------------------------
# outdated: which backed-up apps have moved on since their snapshot. One engine
# scan reads every snapshot's metadata, one engine call reads every installed
# version, and the comparison happens here. Exits 1 when anything is outdated,
# so a script can tell without parsing.
# ---------------------------------------------------------------------------

zek_cmd_outdated() {
  outdated_user_id=0
  outdated_all_installed=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      --user)
        [ "$#" -ge 2 ] || zek_die "--user requires a value"
        outdated_user_id=$2
        shift 2
        ;;
      --all-installed)
        outdated_all_installed=1
        shift
        ;;
      *)
        zek_die "unknown outdated option '$1'"
        ;;
    esac
  done

  [ -d "$ZK_BACKUP_ROOT" ] || zek_die "backup root does not exist: $ZK_BACKUP_ROOT"

  outdated_scan=$(zek_engine_run snapshots-scan --root "$ZK_BACKUP_ROOT" --latest-only 1) ||
    zek_die "could not scan snapshots under $ZK_BACKUP_ROOT"

  outdated_packages=
  while IFS="$(printf '\t')" read -r outdated_pkg outdated_snap outdated_state _rest; do
    [ -n "$outdated_pkg" ] || continue
    [ "$outdated_state" = ok ] || continue
    case " $outdated_packages " in
      *" $outdated_pkg "*) ;;
      *) outdated_packages="$outdated_packages $outdated_pkg" ;;
    esac
  done <<EOF
$outdated_scan
EOF

  if [ -z "$outdated_packages" ]; then
    printf 'no snapshots were found under %s\n' "$ZK_BACKUP_ROOT"
    exit 0
  fi

  outdated_pipe=$(printf '%s' "$outdated_packages" | tr ' ' '|')
  outdated_versions=$(zek_engine_run versions --packages "$outdated_pipe" --user "$outdated_user_id") ||
    zek_die "could not read installed versions"

  outdated_vers_file=$(zek_temp_file)
  printf '%s\n' "$outdated_versions" >"$outdated_vers_file"

  outdated_outdated=0
  outdated_current=0
  outdated_uninstalled=0
  outdated_unknown=0

  printf '%-14s %-42s %10s %10s  %-32s %s\n' STATE PACKAGE INSTALLED SNAPSHOT LATEST_SNAPSHOT DATE
  while IFS="$(printf '\t')" read -r outdated_pkg outdated_snap outdated_state outdated_vc outdated_vn outdated_date _rest; do
    [ -n "$outdated_pkg" ] || continue
    [ "$outdated_state" = ok ] || continue

    outdated_installed=$(awk -F '\t' -v p="$outdated_pkg" '$1 == p { print $2 }' "$outdated_vers_file" | head -n 1)
    outdated_state_label=
    case "$outdated_installed" in
      absent)
        outdated_state_label=UNINSTALLED
        outdated_uninstalled=$((outdated_uninstalled + 1))
        ;;
      ''|*[!0-9]*)
        outdated_state_label=UNKNOWN
        outdated_unknown=$((outdated_unknown + 1))
        ;;
      *)
        case "$outdated_vc" in
          ''|*[!0-9]*)
            outdated_state_label=UNKNOWN
            outdated_unknown=$((outdated_unknown + 1))
            ;;
          *)
            if [ "$outdated_installed" -gt "$outdated_vc" ]; then
              outdated_state_label=OUTDATED
              outdated_outdated=$((outdated_outdated + 1))
            elif [ "$outdated_installed" -lt "$outdated_vc" ]; then
              outdated_state_label=SNAPSHOT-NEWER
              outdated_current=$((outdated_current + 1))
            else
              outdated_state_label=CURRENT
              outdated_current=$((outdated_current + 1))
            fi
            ;;
        esac
        ;;
    esac

    printf '%-14s %-42s %10s %10s  %s %s\n' \
      "$outdated_state_label" "$outdated_pkg" "${outdated_installed:-?}" "${outdated_vc:-?}" \
      "$outdated_snap" "${outdated_date:-}"
  done <<EOF
$outdated_scan
EOF

  if [ "$outdated_all_installed" = 1 ]; then
    while IFS="$(printf '\t')" read -r installed_pkg installed_apk installed_system; do
      [ -n "$installed_pkg" ] || continue
      case " $outdated_packages " in
        *" $installed_pkg "*) continue ;;
      esac
      printf '%-14s %-42s %10s %10s  %s\n' NEVER-BACKED-UP "$installed_pkg" installed "?" -
    done <<EOF
$(zek_list_packages_raw "$outdated_user_id" 0)
EOF
  fi

  rm -f "$outdated_vers_file"

  printf '\n%s outdated, %s current, %s uninstalled-with-backups, %s unknown\n' \
    "$outdated_outdated" "$outdated_current" "$outdated_uninstalled" "$outdated_unknown"

  [ "$outdated_outdated" = 0 ]
}

# ---------------------------------------------------------------------------
# housekeeping: inventory every snapshot, apply a retention limit across all
# packages, and find or clean damaged ones. Damaged snapshots are set aside as
# *.zek-damaged, never deleted, so the data stays on disk until the owner says
# otherwise.
# ---------------------------------------------------------------------------

zek_cmd_housekeeping() {
  housekeeping_keep=
  housekeeping_dry_run=0
  housekeeping_clean_damaged=0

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
        housekeeping_keep=$2
        shift 2
        ;;
      --dry-run)
        housekeeping_dry_run=1
        shift
        ;;
      --clean-damaged)
        housekeeping_clean_damaged=1
        shift
        ;;
      *)
        zek_die "unknown housekeeping option '$1'"
        ;;
    esac
  done

  if [ -n "$housekeeping_keep" ]; then
    case "$housekeeping_keep" in
      ''|*[!0-9]*) zek_die "--keep requires a non-negative number" ;;
    esac
  fi

  [ -d "$ZK_BACKUP_ROOT" ] || zek_die "backup root does not exist: $ZK_BACKUP_ROOT"

  housekeeping_scan=$(zek_engine_run snapshots-scan --root "$ZK_BACKUP_ROOT") ||
    zek_die "could not scan snapshots under $ZK_BACKUP_ROOT"

  printf '[inventory]\n'
  printf '%-42s %8s %12s  %s\n' PACKAGE SNAPSHOTS BYTES LATEST
  # The device's awk has no array-sort function, so the aggregation prints
  # one line per package and sort orders them by package name.
  printf '%s\n' "$housekeeping_scan" | awk -F '\t' '
    NF >= 13 {
      count[$1]++
      size[$1] += ($7 + 0)
      if ($3 == "ok" && (latest[$1] == "" || $6 > latest[$1])) latest[$1] = $6
      if ($3 == "damaged") damaged[$1]++
    }
    END {
      for (p in count)
        printf "%s\t%d\t%d\t%s\t%d\n", p, count[p], size[p], latest[p], damaged[p]
    }
  ' | sort | while IFS="$(printf '\t')" read -r inv_pkg inv_count inv_size inv_latest inv_damaged; do
    [ -n "$inv_pkg" ] || continue
    if [ "$inv_damaged" -gt 0 ] 2>/dev/null; then
      printf '%-42s %8s %12s  %s  (damaged: %s)\n' "$inv_pkg" "$inv_count" "$inv_size" "$inv_latest" "$inv_damaged"
    else
      printf '%-42s %8s %12s  %s\n' "$inv_pkg" "$inv_count" "$inv_size" "$inv_latest"
    fi
  done

  housekeeping_packages=0
  housekeeping_damaged=0
  housekeeping_orphaned=0
  housekeeping_removed=0
  housekeeping_set_aside=0

  for housekeeping_pkg_root in "$ZK_BACKUP_ROOT"/*; do
    [ -d "$housekeeping_pkg_root" ] || continue
    housekeeping_pkg_name=${housekeeping_pkg_root##*/}
    case "$housekeeping_pkg_name" in
      _traces|_special|.|..) continue ;;
    esac
    housekeeping_packages=$((housekeeping_packages + 1))

    # Orphaned metadata: a .properties file whose snapshot directory is gone.
    for housekeeping_props in "$housekeeping_pkg_root"/*.properties; do
      [ -f "$housekeeping_props" ] || continue
      housekeeping_orphan_name=${housekeeping_props##*/}
      housekeeping_orphan_id=${housekeeping_orphan_name%.properties}
      case "$housekeeping_orphan_id" in
        *.zek-damaged) continue ;;
      esac
      if [ ! -d "$housekeeping_pkg_root/$housekeeping_orphan_id" ]; then
        housekeeping_orphaned=$((housekeeping_orphaned + 1))
        printf 'orphaned metadata: %s/%s\n' "$housekeeping_pkg_name" "$housekeeping_orphan_name"
        if [ "$housekeeping_clean_damaged" = 1 ]; then
          if [ "$housekeeping_dry_run" = 1 ]; then
            printf '  would set aside %s as .zek-damaged\n' "$housekeeping_orphan_name"
            housekeeping_set_aside=$((housekeeping_set_aside + 1))
          else
            mv "$housekeeping_props" "$housekeeping_props.zek-damaged"
            housekeeping_set_aside=$((housekeeping_set_aside + 1))
          fi
        fi
      fi
    done

    # Damaged snapshots: a directory whose metadata is missing or unparseable.
    if [ -n "$housekeeping_scan" ]; then
      housekeeping_damaged_ids=$(printf '%s\n' "$housekeeping_scan" | awk -F '\t' -v p="$housekeeping_pkg_name" '$1 == p && $3 == "damaged" { print $2 }')
      for housekeeping_damaged_id in $housekeeping_damaged_ids; do
        housekeeping_damaged=$((housekeeping_damaged + 1))
        printf 'damaged snapshot: %s/%s (metadata missing or unparseable)\n' "$housekeeping_pkg_name" "$housekeeping_damaged_id"
        if [ "$housekeeping_clean_damaged" = 1 ]; then
          if [ "$housekeeping_dry_run" = 1 ]; then
            printf '  would set aside %s as .zek-damaged\n' "$housekeeping_damaged_id"
            housekeeping_set_aside=$((housekeeping_set_aside + 1))
          else
            mv "$housekeeping_pkg_root/$housekeeping_damaged_id" "$housekeeping_pkg_root/$housekeeping_damaged_id.zek-damaged"
            [ ! -f "$housekeeping_pkg_root/$housekeeping_damaged_id.properties" ] ||
              mv "$housekeeping_pkg_root/$housekeeping_damaged_id.properties" "$housekeeping_pkg_root/$housekeeping_damaged_id.properties.zek-damaged"
            housekeeping_set_aside=$((housekeeping_set_aside + 1))
          fi
        fi
      done
    fi

    # Retention: keep the N newest snapshot directories, remove the rest.
    if [ -n "$housekeeping_keep" ]; then
      housekeeping_index=0
      while IFS="$(printf '\t')" read -r housekeeping_mtime housekeeping_path; do
        [ -n "$housekeeping_path" ] || continue
        housekeeping_index=$((housekeeping_index + 1))
        if [ "$housekeeping_index" -gt "$housekeeping_keep" ]; then
          if [ "$housekeeping_dry_run" = 1 ]; then
            printf 'would remove: %s/%s\n' "$housekeeping_pkg_name" "${housekeeping_path##*/}"
            housekeeping_removed=$((housekeeping_removed + 1))
          else
            zek_delete_snapshot "$housekeeping_pkg_name" "${housekeeping_path##*/}"
            housekeeping_removed=$((housekeeping_removed + 1))
          fi
        fi
      done <<EOF
$(zek_snapshot_dirs_newest_first "$housekeeping_pkg_name")
EOF
    fi
  done

  printf '\n'
  if [ "$housekeeping_dry_run" = 1 ]; then
    printf 'housekeeping (dry run): %s package(s), %s removal(s) planned, %s set-aside(s) planned\n' \
      "$housekeeping_packages" "$housekeeping_removed" "$housekeeping_set_aside"
  else
    printf 'housekeeping: %s package(s), %s removed, %s set aside, %s damaged, %s orphaned\n' \
      "$housekeeping_packages" "$housekeeping_removed" "$housekeeping_set_aside" \
      "$housekeeping_damaged" "$housekeeping_orphaned"
  fi
}

# ---------------------------------------------------------------------------
# manifest: every snapshot's metadata as one TSV stream, the audit record of
# the whole backup root. Same columns the engine's snapshots-scan emits.
# ---------------------------------------------------------------------------

zek_cmd_manifest() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown manifest option '$1'"
        ;;
    esac
  done

  [ -d "$ZK_BACKUP_ROOT" ] || zek_die "backup root does not exist: $ZK_BACKUP_ROOT"

  printf '# package\tsnapshot\tstate\tversion_code\tversion_name\tbackup_date\tsize\tcompression\tcipher\thas_apk\thas_data\thas_keystore\tprofile_id\n'
  zek_engine_run snapshots-scan --root "$ZK_BACKUP_ROOT"
}

zek_cmd_doctor() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown doctor option '$1'"
        ;;
    esac
  done

  # A backup creates its root on first use, so doctor checks the same root a backup would use.
  mkdir -p "$ZK_BACKUP_ROOT" 2>/dev/null || true

  doctor_problems=0

  printf '[device]\n'
  printf 'model=%s\n' "$(getprop ro.product.model 2>/dev/null || true)"
  printf 'brand=%s\n' "$(getprop ro.product.brand 2>/dev/null || true)"
  printf 'android=%s sdk=%s abi=%s\n' "$(getprop ro.build.version.release 2>/dev/null || true)" "$(getprop ro.build.version.sdk 2>/dev/null || true)" "$(zek_cpu_arch)"
  printf 'abilist=%s native_bridge=%s\n' "$(zek_device_abilist)" "$(zek_device_native_bridge)"
  printf 'root=ok (uid 0)\n'
  printf 'utilbox=%s\n' "$ZK_UTILBOX"

  printf '\n[engine]\n'
  if zek_engine_available; then
    printf 'apk=%s (%s bytes)\n' "$ZK_ENGINE_APK" "$(zek_file_size "$ZK_ENGINE_APK")"
    printf 'launcher=%s\n' "$ZK_ENGINE_LAUNCHER"

    doctor_version=$(zek_engine_run version 2>/dev/null || true)
    printf 'version=%s\n' "$(zek_shell_assignment_value engine_version "$doctor_version")"

    doctor_selftest=$(zek_engine_run selftest 2>/dev/null || true)
    doctor_provider=$(zek_shell_assignment_value provider "$doctor_selftest")
    doctor_gcm=$(zek_shell_assignment_value update_all_then_final "$doctor_selftest")
    doctor_zstd=$(zek_shell_assignment_value zstd "$doctor_selftest")
    doctor_merge=$(zek_shell_assignment_value keystore_merge "$doctor_selftest")

    printf 'crypto=%s/%s\n' "${doctor_provider:-?}" "${doctor_gcm:-?}"
    printf 'zstd=%s\n' "${doctor_zstd:-?}"
    printf 'keystore_merge=%s\n' "${doctor_merge:-?}"

    [ "$doctor_gcm" = ok ] || doctor_problems=$((doctor_problems + 1))
    [ "$doctor_zstd" = ok ] || doctor_problems=$((doctor_problems + 1))
    case "${doctor_merge:-}" in
      ok*) ;;
      *) doctor_problems=$((doctor_problems + 1)) ;;
    esac
  else
    printf 'apk=missing at %s\n' "$ZK_ENGINE_APK"
    if zek_detect_engine_launcher; then
      printf 'launcher=%s\n' "$ZK_ENGINE_LAUNCHER"
    else
      printf 'launcher=missing\n'
    fi
    doctor_problems=$((doctor_problems + 1))
  fi

  printf '\n[tools]\n'
  for doctor_tool in tar stat restorecon pm am getprop; do
    if command -v "$doctor_tool" >/dev/null 2>&1; then
      printf '%s=%s\n' "$doctor_tool" "$(command -v "$doctor_tool")"
    else
      printf '%s=missing\n' "$doctor_tool"
      doctor_problems=$((doctor_problems + 1))
    fi
  done

  printf '\n[backup]\n'
  printf 'root=%s\n' "$ZK_BACKUP_ROOT"
  doctor_probe=$ZK_BACKUP_ROOT/.zek-doctor-probe
  if (printf 'ok\n' >"$doctor_probe") 2>/dev/null; then
    rm -f "$doctor_probe"
    printf 'writable=1\n'
  else
    printf 'writable=0\n'
    doctor_problems=$((doctor_problems + 1))
  fi
  doctor_free=$(df -k "$ZK_BACKUP_ROOT" 2>/dev/null | awk 'NR == 2 { print $4 }')
  printf 'free_kb=%s\n' "${doctor_free:-?}"
  printf 'package_roots=%s\n' "$(ls -1 "$ZK_BACKUP_ROOT" 2>/dev/null | wc -l | tr -d ' ')"

  printf '\n[keystore]\n'
  doctor_service=$(zek_keystore_service_name)
  if [ -n "$doctor_service" ]; then
    printf 'service=%s\n' "$doctor_service"
    printf 'state=%s\n' "$(getprop "init.svc.$doctor_service" 2>/dev/null || true)"
  else
    printf 'service=none\n'
  fi
  if [ -f /data/misc/keystore/persistent.sqlite ]; then
    doctor_schema=$(zek_keystore_schema_name)
    printf 'database=present schema=%s\n' "${doctor_schema:-unreadable}"
  else
    printf 'database=absent schema=none\n'
  fi
  doctor_instance=$(zek_keystore_instance_id)
  [ -n "$doctor_instance" ] && printf 'instance=%s\n' "$doctor_instance"

  printf '\n[specials]\n'
  doctor_sms_db=
  for doctor_candidate in $(zek_special_sms_db_candidates 0); do
    [ -f "$doctor_candidate" ] && { doctor_sms_db=$doctor_candidate; break; }
  done
  printf 'sms_db=%s\n' "${doctor_sms_db:-absent}"
  doctor_call_db=
  for doctor_candidate in $(zek_special_calllog_db_candidates 0); do
    [ -f "$doctor_candidate" ] && { doctor_call_db=$doctor_candidate; break; }
  done
  printf 'calllog_db=%s\n' "${doctor_call_db:-absent}"
  doctor_wifi_config=
  for doctor_candidate in $(zek_special_wifi_config_candidates 0); do
    [ -f "$doctor_candidate" ] && { doctor_wifi_config=$doctor_candidate; break; }
  done
  printf 'wifi_config=%s\n' "${doctor_wifi_config:-absent}"
  if cmd wifi list-networks >/dev/null 2>&1; then
    printf 'cmd_wifi=ok\n'
  else
    printf 'cmd_wifi=unavailable\n'
  fi
  printf 'note=special backups are optional; absent sources are skipped, not failures\n'

  printf '\n'
  if [ "$doctor_problems" = 0 ]; then
    printf 'RESULT: ok\n'
  else
    printf 'RESULT: %s problem(s)\n' "$doctor_problems"
    exit 1
  fi
}
