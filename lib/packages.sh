

# The SSAID lives in a settings file, which PackageManager cannot answer, so it stays a shell read.
zek_package_ssaid() {
  user_id=$1
  package_uid=$2

  [ -n "$package_uid" ] || return 0

  ssaid_file=/data/system/users/$user_id/settings_ssaid.xml
  if [ -f "$ssaid_file" ]; then
    ssaid=$(grep -F "name=\"$package_uid\"" "$ssaid_file" 2>/dev/null | head -n 1 | sed -n 's/.*value="\([^"]*\)".*/\1/p')
    if [ -n "$ssaid" ]; then
      printf '%s\n' "$ssaid"
      return 0
    fi
  fi

  settings_android_id=$(settings get secure android_id 2>/dev/null | tr -d '\r')
  [ -n "$settings_android_id" ] && printf '%s\n' "$settings_android_id"
}

zek_wait_for_package_uid() {
  package_name=$1
  attempts=${2:-10}
  delay_seconds=${3:-1}

  i=1
  while [ "$i" -le "$attempts" ]; do
    uid=$(zek_app_uid "$package_name" 2>/dev/null || true)
    case "$uid" in
      ''|*[!0-9]*)
        ;;
      *)
        printf '%s\n' "$uid"
        return 0
        ;;
    esac
    # The loop exists to watch PackageManager change its answer, so every retry must bypass the memo.
    # A first attempt that succeeds does not: its answer is dropped only when it has to be asked again.
    zek_package_info_invalidate
    sleep "$delay_seconds"
    i=$((i + 1))
  done

  return 1
}

zek_package_info_invalidate() {
  rm -rf "$ZK_PACKAGE_INFO_CACHE_DIR" 2>/dev/null || true
}

zek_package_info() {
  info_package=$1
  info_user_id=${2:-0}
  mkdir -p "$ZK_PACKAGE_INFO_CACHE_DIR" 2>/dev/null || return 1
  info_cache="$ZK_PACKAGE_INFO_CACHE_DIR/$info_package@$info_user_id"

  if [ -f "$info_cache" ]; then
    cat "$info_cache"
    return 0
  fi
  info_output=$(zek_engine_run package-info --package "$info_package" --user "$info_user_id" \
    --with-keystore 1 2>&1) || return 1
  printf '%s\n' "$info_output" >"$info_cache" 2>/dev/null || true

  # When the answer carried the keystore fields, cache them under the database
  # and uid they belong to, so the key-count read later in a run reuses them
  # without an engine start and without scanning every other cached answer.
  info_ks_db=$(printf '%s\n' "$info_output" | sed -n "s/^keystore_db='\(.*\)'$/\1/p")
  info_ks_uid=$(printf '%s\n' "$info_output" | sed -n "s/^app_uid='\(.*\)'$/\1/p")
  if [ -n "$info_ks_db" ] && [ -n "$info_ks_uid" ]; then
    info_ks_cache="$ZK_KEYSTORE_INSPECT_CACHE_DIR/$(zek_keystore_inspect_key "$info_ks_db" "$info_ks_uid")"
    mkdir -p "$ZK_KEYSTORE_INSPECT_CACHE_DIR" 2>/dev/null || true
    printf '%s\n' "$info_output" |
      sed -n -E "s/^(keystore_schema|namespace_count|entry)='(.*)'$/\1=\2/p" |
      sed "s/'\"'\"'/'/g" >"$info_ks_cache" 2>/dev/null || true
  fi

  printf '%s\n' "$info_output"
}

zek_package_info_field() {
  field_name=$1
  package_name=$2
  info_user_id=${3:-0}

  zek_shell_assignment_value "$field_name" "$(zek_package_info "$package_name" "$info_user_id")"
}

zek_package_exists() {
  user_id=$1
  package_name=$2
  cmd package list packages --user "$user_id" "$package_name" 2>/dev/null | grep -Fqx "package:$package_name"
}

zek_package_exists_any_user() {
  query_package_name=$1
  cmd package list packages "$query_package_name" 2>/dev/null | grep -Fqx "package:$query_package_name"
}

zek_package_enable() {
  package_name=$1
  user_id=$2

  pm enable --user "$user_id" "$package_name" >/dev/null 2>&1 || return 1
  # Enabling changes one field of PackageManager's answer, so the recorded answer is corrected in place
  # rather than thrown away; dropping it would cost a whole engine start for one word.
  enable_cache="$ZK_PACKAGE_INFO_CACHE_DIR/$package_name@$user_id"
  if [ -f "$enable_cache" ]; then
    sed -i 's/^enabled=.*/enabled=1/' "$enable_cache" 2>/dev/null || zek_package_info_invalidate
  fi
  return 0
}

zek_list_packages_raw() {
  user_id=$1
  include_system=$2

  cmd package list packages -f --user "$user_id" 2>/dev/null | while IFS= read -r line; do
    [ -n "$line" ] || continue
    package_name=${line##*=}
    apk_path=${line#package:}
    apk_path=${apk_path%=*}
    is_system=0
    case "$apk_path" in
      /system/*|/product/*|/vendor/*|/system_ext/*|/odm/*)
        is_system=1
        ;;
    esac
    [ "$include_system" = 1 ] || [ "$is_system" = 0 ] || continue
    # echo is a shell builtin on Android while printf may be /system/bin/printf;
    # for hundreds of packages, one external printf per line costs seconds.
    echo "$package_name	$apk_path	$is_system"
  done
}

zek_installer_package_name() {
  user_id=$1
  package_name=$2
  zek_package_info_field installer_package_name "$package_name" "$user_id"
}

zek_credential_data_path() {
  user_id=$1
  package_name=$2
  ZK_RESOLVED_PATH=/data/user/$user_id/$package_name
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_device_protected_path() {
  user_id=$1
  package_name=$2
  ZK_RESOLVED_PATH=/data/user_de/$user_id/$package_name
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_external_path() {
  user_id=$1
  package_name=$2
  ZK_RESOLVED_PATH=/data/media/$user_id/Android/data/$package_name
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_obb_path() {
  user_id=$1
  package_name=$2
  ZK_RESOLVED_PATH=/data/media/$user_id/Android/obb/$package_name
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_media_path() {
  user_id=$1
  package_name=$2
  ZK_RESOLVED_PATH=/data/media/$user_id/Android/media/$package_name
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_keystore_path() {
  ZK_RESOLVED_PATH=/data/misc/keystore
  printf '%s\n' "$ZK_RESOLVED_PATH"
}

zek_detect_system_app() {
  package_name=$1
  user_id=$2
  zek_package_info_field is_system "$package_name" "$user_id"
}

zek_cpu_arch() {
  cpu_arch=$(getprop ro.product.cpu.abi 2>/dev/null | head -n 1)
  if [ -z "$cpu_arch" ]; then
    cpu_arch=$(getprop ro.product.cpu.abilist 2>/dev/null | cut -d, -f1)
  fi
  if [ -z "$cpu_arch" ]; then
    cpu_arch=$(uname -m 2>/dev/null || printf 'unknown')
  fi
  printf '%s\n' "$cpu_arch"
}

zek_device_sdk() {
  device_sdk_value=$(getprop ro.build.version.sdk 2>/dev/null | head -n 1)
  printf '%s\n' "$device_sdk_value"
}

zek_device_abilist() {
  device_abilist_value=$(getprop ro.product.cpu.abilist 2>/dev/null | head -n 1)
  if [ -z "$device_abilist_value" ]; then
    device_abilist_value=$(zek_cpu_arch)
  fi
  printf '%s\n' "$device_abilist_value"
}

zek_device_native_bridge() {
  device_bridge_isa=$(getprop ro.dalvik.vm.isa.arm64 2>/dev/null | head -n 1)
  if [ -n "$device_bridge_isa" ]; then
    printf '%s translation\n' "$device_bridge_isa"
    return 0
  fi
  if [ "$(getprop ro.enable.native.bridge.exec 2>/dev/null | head -n 1)" = 1 ]; then
    printf 'enabled\n'
    return 0
  fi
  printf 'none\n'
}

# The ABIs this device executes on its own CPU, including the 32-bit mode of a 64-bit CPU.
# Everything else in ro.product.cpu.abilist is only reachable through the native bridge.
zek_native_abi_set() {
  case "$(zek_cpu_arch)" in
    arm64-v8a) printf 'arm64-v8a armeabi-v7a armeabi\n' ;;
    armeabi-v7a) printf 'armeabi-v7a armeabi\n' ;;
    x86_64) printf 'x86_64 x86\n' ;;
    x86) printf 'x86\n' ;;
    mips64) printf 'mips64 mips\n' ;;
    mips) printf 'mips\n' ;;
    riscv64) printf 'riscv64\n' ;;
    *) printf '%s\n' "$(zek_cpu_arch)" ;;
  esac
}

# A bridged ABI is only usable when the translation runtime ships real system libraries for it.
# A device can advertise arm64-v8a in its abilist while carrying nothing that can execute it.
zek_bridge_translation_runtime() {
  zek_bridge_abi=$1
  zek_bridge_runtime=0
  case "$zek_bridge_abi" in
    arm64*)
      for zek_bridge_path in \
        /system/lib64/arm64 \
        /vendor/lib64/arm64 \
        /product/lib64/arm64 \
        /system_ext/lib64/arm64; do
        if [ -d "$zek_bridge_path" ] && [ -n "$(ls -A "$zek_bridge_path" 2>/dev/null)" ]; then
          zek_bridge_runtime=1
        fi
      done
      for zek_bridge_path in \
        /system/lib64/libndk_translation.so \
        /system/lib64/libndk_translation_arm64.so \
        /system/lib64/libhoudini.so \
        /system/lib64/libhoudini_arm64.so \
        /vendor/lib64/libndk_translation.so \
        /vendor/lib64/libhoudini.so; do
        [ -e "$zek_bridge_path" ] && zek_bridge_runtime=1
      done
      ;;
    armeabi*|arm)
      for zek_bridge_path in \
        /system/lib/arm \
        /vendor/lib/arm \
        /product/lib/arm \
        /system_ext/lib/arm; do
        if [ -d "$zek_bridge_path" ] && [ -n "$(ls -A "$zek_bridge_path" 2>/dev/null)" ]; then
          zek_bridge_runtime=1
        fi
      done
      for zek_bridge_path in \
        /system/lib/libndk_translation.so \
        /system/lib/libhoudini.so \
        /vendor/lib/libhoudini.so; do
        [ -e "$zek_bridge_path" ] && zek_bridge_runtime=1
      done
      ;;
  esac
  printf '%s' "$zek_bridge_runtime"
}

zek_is_ignored_permission() {
  permission_name=$1
  case "$permission_name" in
    android.permission.ACCESS_WIFI_STATE|\
    android.permission.ACCESS_NETWORK_STATE|\
    android.permission.CHANGE_WIFI_MULTICAST_STATE|\
    android.permission.FOREGROUND_SERVICE|\
    android.permission.INSTALL_SHORTCUT|\
    android.permission.INTERNET|\
    android.permission.QUERY_ALL_PACKAGES|\
    android.permission.REQUEST_DELETE_PACKAGES|\
    android.permission.READ_SYNC_SETTINGS|\
    android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS|\
    android.permission.USE_FINGERPRINT|\
    android.permission.WAKE_LOCK)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

zek_filter_granted_permissions() {
  # The engine reports every granted permission; drop the ones PackageManager
  # tracks itself and that pm grant cannot set.
  granted_list=$1
  filtered=
  old_ifs=$IFS
  IFS='|'
  for permission_name in $granted_list; do
    [ -n "$permission_name" ] || continue
    zek_is_ignored_permission "$permission_name" && continue
    filtered="$filtered|$permission_name"
  done
  IFS=$old_ifs
  printf '%s\n' "${filtered#|}"
}

zek_package_permissions() {
  user_id=$1
  package_name=$2
  zek_filter_granted_permissions "$(zek_package_info_field granted_permissions "$package_name" "$user_id")"
}

zek_app_uid() {
  package_name=$1
  resolved_uid=$(zek_package_info_field app_uid "$package_name" "${2:-0}")
  case "$resolved_uid" in
    ''|*[!0-9]*)
      return 1
      ;;
    *)
      printf '%s\n' "$resolved_uid"
      ;;
  esac
}
