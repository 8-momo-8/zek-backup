

zek_help() {
  cat <<'EOF'
Zek 0.5.1

Usage:
  zek help
  zek version
  zek list [--user N] [--system]
  zek snapshots <package> [--long]   # snapshots for one package, newest first
  zek inspect <package> [snapshot]    # metadata and file listing
  zek verify <package> [snapshot]     # decode every archive, check the APKs, compare against the device
  zek backup <package>... [options]   # create a snapshot
  zek restore <package> [snapshot] [options]
  zek delete <package> [snapshot] [--keep N | --all]
  zek rename <package> <old> <new>    # rename a snapshot
  zek special backup|list|restore|verify|delete [options]
  zek outdated [--user N] [--all-installed]
  zek housekeeping [--keep N] [--dry-run] [--clean-damaged]
  zek manifest
  zek stats                           # backup-root summary (packages, snapshots, bytes)
  zek doctor                          # environment check in one pass
  zek selftest                        # engine crypto/zstd/keystore round-trip checks
  zek trace <package> [options]       # forensic record of what a run saw

Common options:
  --root DIR                Backup root directory. Default: /sdcard/zek. When that
                            root's storage is locked - credential-encrypted storage
                            stays unavailable until the device is unlocked once after
                            boot - zek falls back to the device-encrypted
                            /data/local/tmp/zek and says so, so backup and restore keep
                            working while the screen is locked.
  --user N                  Android user/profile id. Default: 0
  --password-file FILE      Read encryption password from a file
  --password-env NAME       Read encryption password from an environment variable

Backup options:
  --all                     Backup all visible packages for the selected user
  --system                  Include system apps when used with list/backup --all
  --file LIST               Read additional package names from a file, one per line;
                            blank lines and #-comments are ignored
  --all-users               Backup for every Android user: with --all each user's package
                            list, otherwise the named packages for every user that has them
  --snapshot-name NAME      Manually name the snapshot directory
  --compression gz|zst|none Archive compression. Default: gz
  --level N                 Compression level: 1..9 for gz, 1..22 for zst. Default: codec default
  --encrypt none|password   Encrypt data archives. APK files stay raw
  --exclude-cache           Skip the app's cache and code_cache directories
  --exclude PATH            Skip one more path relative to the app data root
                            (repeatable, shell globs allowed, e.g. files/big.bin)
  --apk-only                Backup only the APKs and exclude app data, OBB, media, and other app files
  --no-apk
  --no-data
  --no-device-protected
  --no-external
  --no-obb
  --no-media
  --keystore               Include /data/misc/keystore in the snapshot (default)
  --no-keystore            Skip /data/misc/keystore
  --package-data-states     Add an optional PackageDataStates-style snapshot note with package identity and selected parts
  --force                   Replace an already-created snapshot directory if names collide
  --trace-state             Write a forensic trace file for this package into the snapshot root (default)
  --no-trace-state          Skip the default forensic trace file for backup

Restore options:
  --snapshot-name NAME      Restore a manually named snapshot directory
  --allow-downgrade         Allow the engine to reinstall a lower versionCode
  --apk-snapshot NAME       Restore APKs from this snapshot
  --apk-dir DIR             Restore APKs from this local directory
  --data-snapshot NAME      Restore app data from this snapshot
  --apk-only                Restore only the APKs and skip app data, OBB, media, and other app files
  --data-only               Restore only app data and skip APK installation
  --no-apk
  --no-data
  --no-device-protected
  --no-external
  --no-obb
  --no-media
  --keystore               Include the snapshot's keystore in the restore (the default): the keys are imported even onto another device, so nothing is dropped; an app re-creates any blob its own keystore rejects
  --keystore-force         Same as --keystore, and cancels --keystore-if-same-instance or --keystore-if-uid-match
  --no-keystore
  --keystore-if-uid-match  Conservative: restore /data/misc/keystore only when the snapshot UID still matches the installed app UID
  --keystore-if-same-instance
                            Conservative: import the snapshot's keystore only when it was sealed by this device's key hardware; keys from another device stay in the snapshot
  --keep-encrypted-prefs   Leave keystore-encrypted preference files exactly as they were restored: neither re-wrap them under this device's key nor set them aside
  --skip-path PATH          Set aside a path relative to the app's data directory after restore (repeatable, shell globs allowed). Use it for state an app binds to the source device that no tool can name generically, such as a store encrypted with a key alias that could not be imported; every match is renamed to *.zek-skipped and kept on disk
  --no-permissions          Skip re-granting captured package permissions
  --restore-ssaid           Best-effort restore of captured SSAID/Android ID (reboot recommended)
  --compat-datastore-snapshot NAME
                            Replay the `files/datastore` subtree from another snapshot after restore
  --restore-uid             Force UID-sensitive replay, including keystore namespace remap when the snapshot UID changed
  --spoof-playstore         Force installer attribution to `com.android.vending` during restore (best-effort)
  --trace-state             Write a forensic trace file after restore into the trace root (default)
  --no-trace-state          Skip the default forensic trace file after restore

Special backups (device state that belongs to no single app):
  zek special backup [--what sms,calllogs,wifi|all] [--snapshot-name NAME] [--user N]
                     [--compression gz|zst|none] [--encrypt none|password] [--force]
                            SMS/MMS database, call log database and wifi networks, checkpointed
                            and archived under <backup root>/_special like app snapshots
  zek special list           Snapshots with their captured counts
  zek special restore [snapshot] [--no-sms] [--no-calllogs] [--no-wifi]
                            Copy the databases back and inject the wifi networks with cmd wifi;
                            every restored database is read back to prove it works
  zek special verify [snapshot]
                            Decode the archive, open every database and re-parse the wifi config
  zek special delete <snapshot> | --keep N | --all

Snapshot maintenance and reports:
  zek verify <package> [snapshot]
                            Decode every archive through the engine and list it with tar; checks the
                            gzip/zstd stream, the AES-GCM tag and the tar headers, checks that the
                            APKs are present and are real zip files, and checks the APKs' min_sdk,
                            target_sdk and native ABIs against this device
  zek snapshots <package> [--long]
                            List snapshots newest first; --long adds a TSV table with date, version,
                            size, compression, cipher and which parts each snapshot holds
  zek rename <package> <old> <new>
                            Rename a snapshot directory and its metadata file
  zek delete <package> <snapshot>
                            Remove one snapshot directory and its .properties file
  zek delete <package> --keep N
                            Keep the N newest snapshots and remove the rest
  zek delete <package> --all
                            Remove every snapshot of the package
  zek outdated [--all-installed]
                            Compare the newest snapshot of every backed-up package against the
                            installed version; exits 1 when anything is outdated. With
                            --all-installed, also lists installed packages that were never backed up
  zek housekeeping [--keep N] [--dry-run] [--clean-damaged]
                            Inventory every snapshot, apply a retention limit across all packages,
                            and find damaged ones (missing or unparseable metadata). Damaged
                            snapshots are set aside as *.zek-damaged with --clean-damaged, never
                            deleted
  zek manifest              Every snapshot's metadata as one TSV stream: the audit record of the
                            whole backup root
  zek stats                 Summary of the backup root: packages, snapshots, damaged/encrypted counts,
                            bytes, largest snapshot and latest backup date
  zek doctor                 Check root, the engine, crypto, zstd, keystore merge, tools, the backup
                            root, the device SDK/ABI, the keystore service and the special-backup
                            sources in one report
  zek selftest               Run the engine's AES-GCM, zstd and keystore-merge self-tests and print
                            RESULT: ok when every check on this ROM/framework passes

Examples:
  su 0 zek list
  su 0 zek backup com.termux
  su 0 zek backup com.termux --apk-only
  su 0 zek backup com.termux --compression zst --level 19
  su 0 zek backup com.termux --exclude 'files/cache*' --exclude-cache
  su 0 zek backup --file /sdcard/pkglist.txt --exclude-cache
  su 0 zek backup --all --all-users
  su 0 zek snapshots com.termux --long
  su 0 zek rename com.termux old-name new-name
  su 0 zek stats
  su 0 zek trace com.termux
  su 0 ZK_PASSWORD=secret zek backup com.termux --encrypt password
  su 0 zek special backup --what sms,calllogs,wifi
  su 0 zek special restore
  su 0 zek special verify
  su 0 zek outdated
  su 0 zek housekeeping --keep 5 --clean-damaged
  su 0 zek manifest
  su 0 zek snapshots com.termux
  su 0 zek verify com.termux
  su 0 zek delete com.termux --keep 3
  su 0 zek doctor
  su 0 zek selftest
  su 0 zek restore com.termux
  su 0 zek restore com.termux --apk-only
  su 0 zek restore com.termux --keystore-force
  su 0 zek restore com.termux --apk-dir /sdcard/zek/fresh_clean --data-snapshot latest-clean-2026-03-20
  adb shell su 0 zek backup com.termux --root /sdcard/zek-demo
EOF
}

zek_cmd_list() {
  user_id=0
  include_system=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --user)
        [ "$#" -ge 2 ] || zek_die "--user requires a value"
        user_id=$2
        shift 2
        ;;
      --system)
        include_system=1
        shift
        ;;
      --root)
        [ "$#" -ge 2 ] || zek_die "--root requires a value"
        ZK_BACKUP_ROOT=$2
        zek_resolve_backup_root
        shift 2
        ;;
      *)
        zek_die "unknown list option '$1'"
        ;;
    esac
  done

  zek_list_packages_raw "$user_id" "$include_system"
}

# One parser serves every command: an option means the same thing everywhere, and an option
# given to the wrong command is rejected instead of being silently ignored.
zek_parse_options() {
  command_label=$1
  shift

  zek_opt_user_id=
  zek_opt_include_system=0
  zek_opt_include_apk=1
  zek_opt_include_data=1
  zek_opt_include_device_protected=1
  zek_opt_include_external=1
  zek_opt_include_obb=1
  zek_opt_include_media=1
  zek_opt_include_keystore=1
  # importing the snapshot's keystore is the default: a UID change or foreign hardware must not
  # silently drop the keys an app created for itself (device key, database key)
  zek_opt_keystore_uid_match_only=0
  zek_opt_keystore_same_instance_only=0
  zek_opt_keep_encrypted_prefs=0
  zek_opt_skip_paths=
  zek_opt_compression=gz
  zek_opt_encryption=none
  zek_opt_level=
  zek_opt_exclude_cache=0
  zek_opt_exclude_paths=
  zek_opt_package_file=
  zek_opt_all_users=0
  zek_opt_snapshot_name=
  zek_opt_apk_snapshot=
  zek_opt_data_snapshot=
  zek_opt_apk_dir=
  zek_opt_backup_all=0
  zek_opt_force=0
  zek_opt_package_data_states=0
  zek_opt_apk_only=0
  zek_opt_allow_downgrade=0
  zek_opt_restore_permissions=1
  zek_opt_restore_ssaid=0
  zek_opt_spoof_playstore=0
  zek_opt_restore_uid=0
  zek_opt_compat_datastore=
  zek_opt_trace_state=0
  zek_positional=

  # Backups record trace state unless told otherwise; restores do not.
  if [ "$command_label" = backup ]; then
    zek_opt_trace_state=1
  fi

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
        zek_opt_user_id=$2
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
      --snapshot-name)
        [ "$#" -ge 2 ] || zek_die "--snapshot-name requires a value"
        zek_opt_snapshot_name=$2
        shift 2
        ;;
      --apk-snapshot)
        [ "$#" -ge 2 ] || zek_die "--apk-snapshot requires a value"
        zek_opt_apk_snapshot=$2
        shift 2
        ;;
      --data-snapshot)
        [ "$#" -ge 2 ] || zek_die "--data-snapshot requires a value"
        zek_opt_data_snapshot=$2
        shift 2
        ;;
      --apk-dir)
        [ "$#" -ge 2 ] || zek_die "--apk-dir requires a value"
        zek_opt_apk_dir=$2
        shift 2
        ;;
      --compat-datastore-snapshot|--compat-datastore)
        [ "$#" -ge 2 ] || zek_die "$1 requires a snapshot name"
        zek_opt_compat_datastore=$2
        shift 2
        ;;
      --compression)
        [ "$command_label" = backup ] || zek_die "--compression is a backup option"
        [ "$#" -ge 2 ] || zek_die "--compression requires a value"
        zek_opt_compression=$2
        shift 2
        ;;
      --encrypt)
        [ "$command_label" = backup ] || zek_die "--encrypt is a backup option"
        [ "$#" -ge 2 ] || zek_die "--encrypt requires a value"
        zek_opt_encryption=$2
        shift 2
        ;;
      --level)
        [ "$command_label" = backup ] || zek_die "--level is a backup option"
        [ "$#" -ge 2 ] || zek_die "--level requires a value"
        zek_opt_level=$2
        shift 2
        ;;
      --exclude-cache)
        [ "$command_label" = backup ] || zek_die "--exclude-cache is a backup option"
        zek_opt_exclude_cache=1
        shift
        ;;
      --exclude)
        [ "$command_label" = backup ] || zek_die "--exclude is a backup option"
        [ "$#" -ge 2 ] || zek_die "--exclude requires a value"
        zek_exclude_value=$2
        case "$zek_exclude_value" in
          ''|/*|*..*|*[!A-Za-z0-9._/*?-]*)
            zek_die "--exclude needs a relative path without .. or spaces (for example files/big.bin or cache*)"
            ;;
        esac
        zek_opt_exclude_paths="${zek_opt_exclude_paths}${zek_opt_exclude_paths:+ }$zek_exclude_value"
        shift 2
        ;;
      --file)
        [ "$command_label" = backup ] || zek_die "--file is a backup option"
        [ "$#" -ge 2 ] || zek_die "--file requires a value"
        zek_opt_package_file=$2
        shift 2
        ;;
      --all-users)
        [ "$command_label" = backup ] || zek_die "--all-users is a backup option"
        zek_opt_all_users=1
        shift
        ;;
      --apk-only)
        zek_opt_apk_only=1
        zek_opt_include_data=0
        zek_opt_include_device_protected=0
        zek_opt_include_external=0
        zek_opt_include_obb=0
        zek_opt_include_media=0
        zek_opt_include_keystore=0
        shift
        ;;
      --data-only)
        [ "$command_label" = restore ] || zek_die "--data-only is a restore option"
        zek_opt_include_apk=0
        zek_opt_include_data=1
        zek_opt_include_device_protected=1
        zek_opt_include_external=1
        zek_opt_include_obb=1
        zek_opt_include_media=1
        zek_opt_include_keystore=1
        shift
        ;;
      --no-apk)
        zek_opt_include_apk=0
        shift
        ;;
      --no-data)
        zek_opt_include_data=0
        zek_opt_include_keystore=0
        shift
        ;;
      --no-device-protected)
        zek_opt_include_device_protected=0
        shift
        ;;
      --no-external)
        zek_opt_include_external=0
        shift
        ;;
      --no-obb)
        zek_opt_include_obb=0
        shift
        ;;
      --no-media)
        zek_opt_include_media=0
        shift
        ;;
      --keystore)
        zek_opt_include_keystore=1
        zek_opt_keystore_uid_match_only=0
        shift
        ;;
      --keystore-force)
        [ "$command_label" = restore ] || zek_die "--keystore-force is a restore option"
        zek_opt_include_keystore=1
        zek_opt_keystore_uid_match_only=0
        zek_opt_keystore_same_instance_only=0
        shift
        ;;
      --keystore-if-same-instance)
        [ "$command_label" = restore ] || zek_die "--keystore-if-same-instance is a restore option"
        zek_opt_keystore_same_instance_only=1
        shift
        ;;
      --keystore-if-uid-match)
        zek_opt_include_keystore=1
        zek_opt_keystore_uid_match_only=1
        shift
        ;;
      --no-keystore)
        zek_opt_include_keystore=0
        zek_opt_keystore_uid_match_only=0
        shift
        ;;
      --keep-encrypted-prefs)
        [ "$command_label" = restore ] || zek_die "--keep-encrypted-prefs is a restore option"
        zek_opt_keep_encrypted_prefs=1
        shift
        ;;
      --skip-path)
        [ "$command_label" = restore ] || zek_die "--skip-path is a restore option"
        [ "$#" -ge 2 ] || zek_die "--skip-path requires a path"
        zek_skip_path=$2
        case "$zek_skip_path" in
          ''|/*|*..*)
            zek_die "--skip-path needs a path relative to the app's data directory, without .. (for example files/app.keystore)"
            ;;
        esac
        zek_opt_skip_paths="$zek_opt_skip_paths $zek_skip_path"
        shift 2
        ;;
      --allow-downgrade)
        zek_opt_allow_downgrade=1
        shift
        ;;
      --no-permissions)
        zek_opt_restore_permissions=0
        shift
        ;;
      --restore-ssaid)
        zek_opt_restore_ssaid=1
        shift
        ;;
      --spoof-playstore)
        zek_opt_spoof_playstore=1
        shift
        ;;
      --restore-uid)
        zek_opt_restore_uid=1
        shift
        ;;
      --trace-state)
        zek_opt_trace_state=1
        shift
        ;;
      --no-trace-state)
        zek_opt_trace_state=0
        shift
        ;;
      --all)
        [ "$command_label" = backup ] || zek_die "--all is a backup option"
        zek_opt_backup_all=1
        shift
        ;;
      --system)
        [ "$command_label" = backup ] || zek_die "--system is a backup option"
        zek_opt_include_system=1
        shift
        ;;
      --force)
        [ "$command_label" = backup ] || zek_die "--force is a backup option"
        zek_opt_force=1
        shift
        ;;
      --package-data-states|--package-state)
        [ "$command_label" = backup ] || zek_die "--package-data-states is a backup option"
        zek_opt_package_data_states=1
        shift
        ;;
      --*)
        zek_die "unknown $command_label option '$1'"
        ;;
      *)
        zek_positional="$zek_positional $1"
        shift
        ;;
    esac
  done
}
zek_main() {
  command_name=${1:-help}
  shift || true

  zek_require_root
  zek_detect_utilbox
  zek_ensure_dirs

  case "$command_name" in
    help|-h|--help)
      zek_help
      ;;
    version)
      printf '%s\n' "$ZK_VERSION"
      ;;
    list)
      zek_cmd_list "$@"
      ;;
    snapshots)
      zek_cmd_snapshots "$@"
      ;;
    inspect)
      zek_cmd_inspect "$@"
      ;;
    verify)
      zek_cmd_verify "$@"
      ;;
    delete)
      zek_cmd_delete "$@"
      ;;
    rename)
      zek_cmd_rename "$@"
      ;;
    special)
      zek_cmd_special "$@"
      ;;
    outdated)
      zek_cmd_outdated "$@"
      ;;
    housekeeping)
      zek_cmd_housekeeping "$@"
      ;;
    manifest)
      zek_cmd_manifest "$@"
      ;;
    stats)
      zek_cmd_stats "$@"
      ;;
    doctor)
      zek_cmd_doctor "$@"
      ;;
    selftest)
      zek_cmd_selftest "$@"
      ;;
    backup)
      zek_cmd_backup "$@"
      ;;
    trace)
      zek_cmd_trace "$@"
      ;;
    restore)
      zek_cmd_restore "$@"
      ;;
    *)
      zek_die "unknown command '$command_name'; run 'zek help'"
      ;;
  esac
}
