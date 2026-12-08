

zek_license_keywords() {
  printf '%s\n' 'license|licence|pairip|entitle|billing|subscription|purchase|receipt|paywall'
}

zek_volatile_state_keywords() {
  printf '%s\n' 'session|token|auth|refresh|cookie|webview|turnkey|sardine|passkey|oauth'
}

zek_apk_has_pairip_license() {
  apk_file=$1
  [ -f "$apk_file" ] || return 1

  unzip_tool=$(command -v unzip 2>/dev/null || true)
  strings_tool=$(command -v strings 2>/dev/null || true)

  if [ -n "$unzip_tool" ] && [ -n "$strings_tool" ]; then
    # One pass over every dex in the package, both markers in one alternation: reading the archive
    # once per dex, twice over, cost about a second per pass on an 80 MB APK.
    if "$unzip_tool" -p "$apk_file" 'classes*.dex' 2>/dev/null | "$strings_tool" |
      zek_ub grep -a -qi -E 'com/pairip/licensecheck|LICENSE_CHECK_FAILED'; then
      return 0
    fi
  fi

  zek_ub grep -a -q 'com/pairip/licensecheck' "$apk_file" 2>/dev/null
}

# One grep over every candidate file instead of one process per file: a banking app's shared_prefs
# and files trees hold dozens of files, and the fork cost dominated the scan.
zek_first_keyword_match() {
  match_keywords=$1
  match_candidates=$2
  [ -n "$match_candidates" ] || return 1

  printf '%s\n' "$match_candidates" | tr '\n' '\0' |
    xargs -0 grep -a -l -i -E "$match_keywords" 2>/dev/null | head -n 1
}

zek_license_cache_hint_in_root() {
  root_dir=$1
  [ -d "$root_dir" ] || return 1

  license_candidates=
  for candidate in \
    "$root_dir"/shared_prefs/* \
    "$root_dir"/files/* \
    "$root_dir"/databases/* \
    "$root_dir"/no_backup/* \
    "$root_dir"/app_*/* \
    "$root_dir"/.license* \
    "$root_dir"/license* \
    "$root_dir"/licence* \
    "$root_dir"/pairip*
  do
    [ -e "$candidate" ] || continue
    case "${candidate##*/}" in
      *license*|*licence*|*pairip*|*entitle*|*billing*|*subscription*|*purchase*|*receipt*|*paywall*)
        printf '%s\n' "$candidate"
        return 0
        ;;
    esac
    case "${candidate##*.}" in
      xml|txt|json|properties|dat|prefs|db)
        license_candidates="$license_candidates$candidate
"
        ;;
    esac
  done

  match=$(zek_first_keyword_match "$(zek_license_keywords)" "$license_candidates")
  [ -n "$match" ] || return 1
  printf '%s\n' "$match"
}

zek_volatile_state_hint_in_root() {
  root_dir=$1
  [ -d "$root_dir" ] || return 1

  state_candidates=
  for candidate in \
    "$root_dir"/app_webview/Default/Local\ Storage/leveldb/* \
    "$root_dir"/app_webview/Default/Session\ Storage/* \
    "$root_dir"/app_webview/Default/IndexedDB/*/* \
    "$root_dir"/files/datastore/* \
    "$root_dir"/shared_prefs/* \
    "$root_dir"/databases/* \
    "$root_dir"/no_backup/*
  do
    [ -e "$candidate" ] || continue
    case "${candidate##*/}" in
      *session*|*token*|*auth*|*cookie*|*webview*|*turnkey*|*sardine*|*passkey*|*oauth*)
        printf '%s\n' "$candidate"
        return 0
        ;;
    esac
    case "${candidate##*.}" in
      xml|txt|json|properties|dat|prefs|db|log)
        state_candidates="$state_candidates$candidate
"
        ;;
    esac
  done

  match=$(zek_first_keyword_match "$(zek_volatile_state_keywords)" "$state_candidates")
  [ -n "$match" ] || return 1
  printf '%s\n' "$match"
}

zek_license_state_note() {
  snapshot_dir=$1
  package_name=$2
  user_id=$3
  include_apk=$4
  include_data=$5
  include_device_protected=$6
  include_external=$7
  include_obb=$8
  include_media=$9

  pairip_found=0
  cache_hint=

  if [ "$include_apk" = 1 ]; then
    for apk_file in "$snapshot_dir"/*.apk; do
      [ -f "$apk_file" ] || continue
      if zek_apk_has_pairip_license "$apk_file"; then
        pairip_found=1
        break
      fi
    done
  fi

  if [ "$include_data" = 1 ]; then
    cache_hint=$(zek_license_cache_hint_in_root "$(zek_credential_data_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$cache_hint" ] && [ "$include_device_protected" = 1 ]; then
    cache_hint=$(zek_license_cache_hint_in_root "$(zek_device_protected_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$cache_hint" ] && [ "$include_external" = 1 ]; then
    cache_hint=$(zek_license_cache_hint_in_root "$(zek_external_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$cache_hint" ] && [ "$include_obb" = 1 ]; then
    cache_hint=$(zek_license_cache_hint_in_root "$(zek_obb_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$cache_hint" ] && [ "$include_media" = 1 ]; then
    cache_hint=$(zek_license_cache_hint_in_root "$(zek_media_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi

  if [ -n "$cache_hint" ] && [ "$pairip_found" = 1 ]; then
    printf '%s\n' "license_state=possible_local_cache; license_framework=pairip"
  elif [ -n "$cache_hint" ]; then
    printf '%s\n' "license_state=possible_local_cache"
  elif [ "$pairip_found" = 1 ]; then
    printf '%s\n' "license_state=license_framework_present"
  else
    printf '\n'
  fi
}

zek_restore_state_note() {
  package_name=$1
  user_id=$2
  include_data=$3
  include_device_protected=$4
  include_external=$5
  include_obb=$6
  include_media=$7

  state_hint=

  if [ "$include_data" = 1 ]; then
    state_hint=$(zek_volatile_state_hint_in_root "$(zek_credential_data_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$state_hint" ] && [ "$include_device_protected" = 1 ]; then
    state_hint=$(zek_volatile_state_hint_in_root "$(zek_device_protected_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$state_hint" ] && [ "$include_external" = 1 ]; then
    state_hint=$(zek_volatile_state_hint_in_root "$(zek_external_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$state_hint" ] && [ "$include_obb" = 1 ]; then
    state_hint=$(zek_volatile_state_hint_in_root "$(zek_obb_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi
  if [ -z "$state_hint" ] && [ "$include_media" = 1 ]; then
    state_hint=$(zek_volatile_state_hint_in_root "$(zek_media_path "$user_id" "$package_name")" 2>/dev/null || true)
  fi

  if [ -n "$state_hint" ]; then
    printf '%s\n' "restore_state=possible_volatile_session; restore_state_hint=$state_hint"
  else
    printf '\n'
  fi
}

zek_join_notes() {
  first=$1
  second=$2
  if [ -n "$first" ] && [ -n "$second" ]; then
    printf '%s; %s\n' "$first" "$second"
  elif [ -n "$first" ]; then
    printf '%s\n' "$first"
  elif [ -n "$second" ]; then
    printf '%s\n' "$second"
  else
    printf '\n'
  fi
}

zek_restore_identity_note() {
  note=$1
  package_present_before_restore=${2:-0}

  case "$note" in
    *identity_state=*)
      if [ "$package_present_before_restore" = 1 ]; then
        zek_ui "  - identity note: package was already installed before restore"
      else
        zek_ui "  - identity note: snapshot captured package metadata for diagnostics"
      fi
      ;;
  esac
  case "$note" in
    *ssaid=*)
      zek_ui "  - identity note: snapshot captured SSAID metadata for diagnostics"
      ;;
  esac
  case "$note" in
    *permissions=*)
      zek_ui "  - identity note: snapshot captured runtime permissions for diagnostics"
      ;;
  esac
  case "$note" in
    *package_data_states=*)
      zek_ui "  - package data states note: snapshot captured package-state context for diagnostics"
      ;;
  esac
}

zek_note_identity_state_field() {
  note=$1
  field_name=$2

  case "$note" in
    *identity_state=*)
      identity_state_segment=${note#*identity_state=}
      identity_state_segment=${identity_state_segment%%; identity_replay=*}
      printf '%s\n' "$identity_state_segment" | tr ';' '\n' | sed -n "s/^[[:space:]]*$field_name=\(.*\)$/\1/p" | head -n 1
      ;;
  esac
}

# The backup already asked the engine for these facts, so the notes are built from what is in hand
# instead of querying the package again.
zek_identity_state_note() {
  app_uid=$1
  is_system=$2
  installer_package=$3
  permissions=$4
  ssaid=$5

  if [ -z "$app_uid" ] && [ -z "$is_system" ] && [ -z "$installer_package" ] && [ -z "$permissions" ] && [ -z "$ssaid" ]; then
    printf '\n'
    return 0
  fi

  printf 'identity_state=app_uid=%s; system_app=%s; installer_package_name=%s; permissions=%s; ssaid=%s\n' "${app_uid:-}" "${is_system:-}" "${installer_package:-}" "${permissions:-}" "${ssaid:-}"
}

# The identity block needs eleven properties. One `getprop` dump parsed with
# shell builtins costs a single process start instead of eleven, and the dump
# is parsed once per run; every identity consumer reads the cached values.
ZK_DEVICE_PROPS=
ZK_DEVICE_PROPS_DONE=0
ZK_DEVICE_NAME=
ZK_PRODUCT_NAME=
ZK_MODEL_NAME=
ZK_BRAND_NAME=
ZK_MANUFACTURER_NAME=
ZK_BUILD_FINGERPRINT=
ZK_BUILD_ID=
ZK_BUILD_INCREMENTAL=
ZK_ANDROID_RELEASE=
ZK_SDK_INT=
ZK_SECURITY_PATCH=

zek_load_device_props() {
  [ "$ZK_DEVICE_PROPS_DONE" = 1 ] && return 0
  ZK_DEVICE_PROPS_DONE=1
  ZK_DEVICE_PROPS=$(getprop 2>/dev/null || true)
  while IFS= read -r zek_dp_line; do
    case "$zek_dp_line" in
      "[ro.product.device]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_DEVICE_NAME=${zek_dp_value%\]} ;;
      "[ro.product.name]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_PRODUCT_NAME=${zek_dp_value%\]} ;;
      "[ro.product.model]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_MODEL_NAME=${zek_dp_value%\]} ;;
      "[ro.product.brand]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_BRAND_NAME=${zek_dp_value%\]} ;;
      "[ro.product.manufacturer]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_MANUFACTURER_NAME=${zek_dp_value%\]} ;;
      "[ro.build.fingerprint]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_BUILD_FINGERPRINT=${zek_dp_value%\]} ;;
      "[ro.build.id]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_BUILD_ID=${zek_dp_value%\]} ;;
      "[ro.build.version.incremental]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_BUILD_INCREMENTAL=${zek_dp_value%\]} ;;
      "[ro.build.version.release]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_ANDROID_RELEASE=${zek_dp_value%\]} ;;
      "[ro.build.version.sdk]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_SDK_INT=${zek_dp_value%\]} ;;
      "[ro.build.version.security_patch]: "[*)
        zek_dp_value=${zek_dp_line#*]: }; zek_dp_value=${zek_dp_value#\[}
        ZK_SECURITY_PATCH=${zek_dp_value%\]} ;;
    esac
  done <<EOF
$ZK_DEVICE_PROPS
EOF
  return 0
}

zek_device_identity_note() {
  zek_load_device_props
  keystore_instance=$(zek_keystore_instance_id)

  printf 'device_identity=device=%s; product=%s; model=%s; brand=%s; manufacturer=%s; build_fingerprint=%s; build_id=%s; incremental=%s; release=%s; sdk=%s; security_patch=%s; keystore_instance=%s\n' \
    "${ZK_DEVICE_NAME:-}" \
    "${ZK_PRODUCT_NAME:-}" \
    "${ZK_MODEL_NAME:-}" \
    "${ZK_BRAND_NAME:-}" \
    "${ZK_MANUFACTURER_NAME:-}" \
    "${ZK_BUILD_FINGERPRINT:-}" \
    "${ZK_BUILD_ID:-}" \
    "${ZK_BUILD_INCREMENTAL:-}" \
    "${ZK_ANDROID_RELEASE:-}" \
    "${ZK_SDK_INT:-}" \
    "${ZK_SECURITY_PATCH:-}" \
    "${keystore_instance:-}"
}

zek_note_device_identity_field() {
  note=$1
  field_name=$2

  case "$note" in
    *device_identity=*)
      device_identity_segment=${note#*device_identity=}
      device_identity_segment=${device_identity_segment%%; identity_state=*}
      device_identity_segment=${device_identity_segment%%; identity_replay=*}
      device_identity_segment=${device_identity_segment%%; package_data_states=*}
      printf '%s\n' "$device_identity_segment" | tr ';' '\n' | sed -n "s/^[[:space:]]*$field_name=\(.*\)$/\1/p" | head -n 1
      ;;
  esac
}

zek_current_device_identity_fingerprint() {
  zek_load_device_props
  printf '%s\n' "${ZK_BUILD_FINGERPRINT}"
}

zek_current_device_identity_field() {
  field_name=$1
  zek_load_device_props
  case "$field_name" in
    device) printf '%s\n' "${ZK_DEVICE_NAME}" ;;
    product) printf '%s\n' "${ZK_PRODUCT_NAME}" ;;
    model) printf '%s\n' "${ZK_MODEL_NAME}" ;;
    brand) printf '%s\n' "${ZK_BRAND_NAME}" ;;
    manufacturer) printf '%s\n' "${ZK_MANUFACTURER_NAME}" ;;
    build_id) printf '%s\n' "${ZK_BUILD_ID}" ;;
    incremental) printf '%s\n' "${ZK_BUILD_INCREMENTAL}" ;;
    release) printf '%s\n' "${ZK_ANDROID_RELEASE}" ;;
    sdk) printf '%s\n' "${ZK_SDK_INT}" ;;
    security_patch) printf '%s\n' "${ZK_SECURITY_PATCH}" ;;
    *) printf '\n' ;;
  esac
}

zek_device_identity_matches_note() {
  note=$1

  current_fingerprint=$(zek_current_device_identity_fingerprint)
  snapshot_fingerprint=$(zek_note_device_identity_field "$note" build_fingerprint)
  if [ -n "$current_fingerprint" ] && [ -n "$snapshot_fingerprint" ] && [ "$current_fingerprint" = "$snapshot_fingerprint" ]; then
    return 0
  fi

  for field in device product model brand manufacturer build_id incremental release sdk security_patch; do
    current_value=$(zek_current_device_identity_field "$field")
    snapshot_value=$(zek_note_device_identity_field "$note" "$field")
    if [ -z "$current_value" ] || [ -z "$snapshot_value" ] || [ "$current_value" != "$snapshot_value" ]; then
      return 1
    fi
  done

  return 0
}

zek_package_data_states_note() {
  package_name=$1
  user_id=$2
  include_apk=$3
  include_data=$4
  include_device_protected=$5
  include_external=$6
  include_obb=$7
  include_media=$8
  include_keystore=$9
  source_dir=${10}
  split_source_dirs=${11}
  version_code=${12}
  version_name=${13}
  app_uid=${14}
  installer_package=${15}
  permissions=${16}
  ssaid=${17}
  is_system=${18}

  printf 'package_data_states=package_name=%s; user_id=%s; app_uid=%s; system_app=%s; installer_package_name=%s; source_dir=%s; split_source_dirs=%s; version_code=%s; version_name=%s; selected_parts=apk:%s,data:%s,device_protected:%s,external:%s,obb:%s,media:%s,keystore:%s; permissions=%s; ssaid=%s\n' \
    "$package_name" \
    "$user_id" \
    "${app_uid:-}" \
    "${is_system:-0}" \
    "${installer_package:-}" \
    "${source_dir:-}" \
    "${split_source_dirs:-}" \
    "${version_code:-}" \
    "${version_name:-}" \
    "$include_apk" \
    "$include_data" \
    "$include_device_protected" \
    "$include_external" \
    "$include_obb" \
    "$include_media" \
    "$include_keystore" \
    "${permissions:-}" \
    "${ssaid:-}"
}

zek_identity_replay_note() {
  app_uid=$1
  installer_package=$2
  permissions=$3
  ssaid=$4

  if [ -z "$app_uid" ] && [ -z "$installer_package" ] && [ -z "$permissions" ] && [ -z "$ssaid" ]; then
    printf '\n'
    return 0
  fi

  printf 'identity_replay=package_manager_owned:app_uid=%s,installer_package_name=%s,permissions=%s; keystore_owned:namespace=%s; settings_owned:ssaid=%s; app_owned:files,datastore,shared_prefs,webview,session_blobs\n' "${app_uid:-unknown}" "${installer_package:-unknown}" "${permissions:-}" "${app_uid:-unknown}" "${ssaid:-}"
}

zek_note_package_data_states_field() {
  note=$1
  field_name=$2

  case "$note" in
    *package_data_states=*)
      package_data_states_segment=${note#*package_data_states=}
      printf '%s\n' "$package_data_states_segment" | tr ';' '\n' | sed -n "s/^[[:space:]]*$field_name=\(.*\)$/\1/p" | head -n 1
      ;;
  esac
}

zek_write_metadata() {
  metadata_file=$1
  package_name=$2
  package_label=$3
  user_id=$4
  backup_date=$5
  split_apk_names=$6
  source_dir=$7
  split_source_dirs=$8
  compression_type=$9
  cipher_type=${10}
  has_apk=${11}
  has_data=${12}
  has_device_protected=${13}
  has_external=${14}
  has_obb=${15}
  has_media=${16}
  has_keystore=${17}
  version_code=${18}
  version_name=${19}
  is_system=${20}
  permissions=${21}
  cpu_arch=${22}
  ssaid=${23}
  installer_package_name=${24}
  app_uid=${25}
  size=${26}
  note=${27}

  # Snapshot metadata is a fixed JSON format written by the engine: stable field names mean one
  # parser everywhere, and snapshots stay readable by other backup tools.
  zek_engine_run write-props \
    --output "$metadata_file" \
    --backup-root "$ZK_BACKUP_ROOT/$package_name" \
    --package-name "$package_name" \
    --package-label "$package_label" \
    --version-name "$version_name" \
    --version-code "$version_code" \
    --profile-id "$user_id" \
    --source-dir "$source_dir" \
    --split-source-dirs "$split_source_dirs" \
    --is-system "$is_system" \
    --backup-date "$backup_date" \
    --has-apk "$has_apk" \
    --has-app-data "$has_data" \
    --has-device-protected "$has_device_protected" \
    --has-external "$has_external" \
    --has-obb "$has_obb" \
    --has-media "$has_media" \
    --has-keystore "$has_keystore" \
    --compression-type "$compression_type" \
    --cipher-type "$cipher_type" \
    --cpu-arch "$cpu_arch" \
    --permissions "$permissions" \
    --ssaid "$ssaid" \
    --installer-package-name "$installer_package_name" \
    --app-uid "$app_uid" \
    --note "$note" \
    --size "$size" \
    >/dev/null || zek_die "could not write snapshot metadata: $metadata_file"
}
