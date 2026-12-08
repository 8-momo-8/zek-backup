#
# zek lib/trace.sh - forensic trace of what a run saw.
#
# Part of zek. Sourced by bin/zek; not executable on its own.
#

zek_trace_output_dir() {
  package_name=$1
  stage=$2
  printf '%s/_traces/%s/%s-%s\n' "$ZK_BACKUP_ROOT" "$package_name" "$(zek_now)" "$stage"
}

zek_trace_keystore_namespace() {
  package_name=$1
  user_id=$2
  app_uid=$3

  printf '[keystore]\n'
  printf 'package_name=%s\n' "$package_name"
  printf 'user_id=%s\n' "$user_id"
  printf 'app_uid=%s\n' "$app_uid"

  if [ -z "$app_uid" ]; then
    printf 'namespace_count=0\n'
    printf 'note=package uid unavailable\n'
    return 0
  fi

  if [ ! -f /data/misc/keystore/persistent.sqlite ]; then
    printf 'namespace_count=0\n'
    printf 'note=keystore database unavailable\n'
    return 0
  fi

  inspect_output=$(zek_keystore_inspect /data/misc/keystore/persistent.sqlite "$app_uid") || {
    printf 'namespace_count=0\n'
    printf 'note=engine could not read the keystore database\n'
    return 0
  }
  printf '%s\n' "$inspect_output"
}

zek_trace_identity_replay() {
  package_name=$1
  user_id=$2
  app_uid=$3
  installer_package=$4
  system_app=$5

  printf '[identity_replay]\n'
  printf 'package_name=%s\n' "$package_name"
  printf 'user_id=%s\n' "$user_id"
  printf 'app_uid=%s\n' "${app_uid:-}"
  printf 'system_app=%s\n' "${system_app:-0}"
  printf 'installer_package_name=%s\n' "${installer_package:-}"
  printf 'package_manager_owned=app_uid,installer_package_name,enabled_state,permissions\n'
  printf 'keystore_owned=namespace,%s\n' "${app_uid:-unknown}"
  printf 'app_owned=files,datastore,shared_prefs,webview,session blobs\n'
}

# Writes the whole [file_tree] section for the roots it is given, in the order listed. Doing this root by
# root cost five processes each (find, sed, sort, tr, xargs sha256sum), and on a phone the spawning, not
# the data, dominated: ten roots measured 934 ms against 138 ms in a single pass, and a root cost the same
# whether it held one file or twenty-seven. The digests are unchanged, and every entry is still printed
# relative to its own root, in the same order, with the same [tree] headers for empty roots.
zek_trace_file_tree() {
  trace_tree_roots=
  for trace_tree_root in "$@"; do
    if [ -d "$trace_tree_root" ]; then
      trace_tree_roots="$trace_tree_roots$trace_tree_root
"
    fi
  done
  if [ -z "$trace_tree_roots" ]; then
    return 0
  fi

  # The existing roots reach awk through the environment: toybox awk refuses a -v value that contains a
  # real newline, and a root list has one per root. A digest line is 'hash  path', and the paths arrive
  # sorted, which is the order the per-root form produced inside each root.
  find "$@" -type f -print0 2>/dev/null | sort -z | xargs -0 sha256sum 2>/dev/null |
    ZK_TRACE_ROOTS="$trace_tree_roots" awk '
      BEGIN {
        nr = split(ENVIRON["ZK_TRACE_ROOTS"], root, "\n")
        n = 0
        for (i = 1; i <= nr; i++) {
          if (root[i] != "") {
            n = n + 1
            order[n] = root[i]
          }
        }
      }
      {
        sep = index($0, "  ")
        if (sep == 0) {
          next
        }
        digest = substr($0, 1, sep - 1)
        path = substr($0, sep + 2)
        for (i = 1; i <= n; i++) {
          prefix = order[i] "/"
          if (substr(path, 1, length(prefix)) == prefix) {
            body[i] = body[i] digest "  " substr(path, length(prefix) + 1) "\n"
            break
          }
        }
      }
      END {
        for (i = 1; i <= n; i++) {
          printf "[tree] %s\n", order[i]
          printf "%s", body[i]
        }
      }
    '
}

zek_trace_state() {
  package_name=$1
  user_id=$2
  stage=$3
  output_file=$4

  # Cold restores can legitimately run before the package exists again, so the lookup is
  # best-effort. One engine call answers every question the trace header records, and every
  # variable name here is trace-specific so the caller's values survive.
  trace_package_info=$(zek_package_info "$package_name" "$user_id" || true)

  # Looking each field up on its own cost a command substitution plus sed and head: 352 ms for the six
  # fields of this header. They are collected in one pass instead, with the same first match and the same
  # quote handling, and the paths come out of the resolvers' ZK_RESOLVED_PATH rather than six more
  # substitutions for text the shell already knows.
  trace_app_uid=
  trace_version_code=
  trace_version_name=
  trace_installer_package=
  trace_system_app=
  trace_granted_permissions=
  while IFS= read -r trace_line; do
    case "$trace_line" in
      app_uid=*)
        zek_assignment_value "${trace_line#app_uid=}"
        trace_app_uid=$ZK_FIELD_VALUE
        ;;
      version_code=*)
        zek_assignment_value "${trace_line#version_code=}"
        trace_version_code=$ZK_FIELD_VALUE
        ;;
      version_name=*)
        zek_assignment_value "${trace_line#version_name=}"
        trace_version_name=$ZK_FIELD_VALUE
        ;;
      installer_package_name=*)
        zek_assignment_value "${trace_line#installer_package_name=}"
        trace_installer_package=$ZK_FIELD_VALUE
        ;;
      is_system=*)
        zek_assignment_value "${trace_line#is_system=}"
        trace_system_app=$ZK_FIELD_VALUE
        ;;
      granted_permissions=*)
        zek_assignment_value "${trace_line#granted_permissions=}"
        trace_granted_permissions=$ZK_FIELD_VALUE
        ;;
    esac
  done <<EOF
$trace_package_info
EOF
  trace_permissions=$(zek_filter_granted_permissions "$trace_granted_permissions")

  trace_ssaid=$(zek_package_ssaid "$user_id" "$trace_app_uid")

  zek_credential_data_path "$user_id" "$package_name"
  data_root=$ZK_RESOLVED_PATH
  zek_device_protected_path "$user_id" "$package_name"
  device_root=$ZK_RESOLVED_PATH
  zek_external_path "$user_id" "$package_name"
  external_root=$ZK_RESOLVED_PATH
  zek_obb_path "$user_id" "$package_name"
  obb_root=$ZK_RESOLVED_PATH
  zek_media_path "$user_id" "$package_name"
  media_root=$ZK_RESOLVED_PATH
  zek_keystore_path "$user_id"
  keystore_root=$ZK_RESOLVED_PATH

  case "$output_file" in
    */*) mkdir -p "${output_file%/*}" ;;
    *) mkdir -p . ;;
  esac

  {
    printf 'stage=%s\n' "$stage"
    printf 'timestamp=%s\n' "$(zek_now_iso)"
    printf 'package_name=%s\n' "$package_name"
    printf 'user_id=%s\n' "$user_id"
    printf 'app_uid=%s\n' "${trace_app_uid:-}"
    printf 'version_code=%s\n' "${trace_version_code:-}"
    printf 'version_name=%s\n' "${trace_version_name:-}"
    printf 'installer_package_name=%s\n' "${trace_installer_package:-}"
    printf 'permissions=%s\n' "${trace_permissions:-}"
    printf 'ssaid=%s\n' "${trace_ssaid:-}"
    printf '\n'
    zek_trace_keystore_namespace "$package_name" "$user_id" "$trace_app_uid"
    printf '\n[file_tree]\n'
    zek_trace_file_tree \
      "$data_root/cache" \
      "$data_root/code_cache" \
      "$data_root/databases" \
      "$data_root/files" \
      "$data_root/no_backup" \
      "$data_root/shared_prefs" \
      "$device_root/cache" \
      "$device_root/code_cache" \
      "$external_root" \
      "$obb_root" \
      "$media_root" \
      "$keystore_root"
    printf '\n'
    zek_trace_identity_replay "$package_name" "$user_id" "$trace_app_uid" "$trace_installer_package" "$trace_system_app"
  } > "$output_file"
}

zek_cmd_trace() {
  [ "$#" -ge 1 ] || zek_die "trace requires a package name"
  package_name=$1
  shift

  user_id=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --user)
        [ "$#" -ge 2 ] || zek_die "--user requires a value"
        user_id=$2
        shift 2
        ;;
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown trace option '$1'"
        ;;
    esac
  done

  trace_output=$(zek_trace_output_dir "$package_name" "manual")
  zek_trace_state "$package_name" "$user_id" "manual" "$trace_output/state.txt"
  printf '%s\n' "$trace_output/state.txt"
}
