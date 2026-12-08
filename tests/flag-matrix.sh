#!/system/bin/sh
#
# zek flag-combination matrix.
#
# Exercises every CLI flag at least once functionally, plus the combinations
# that matter: bucket exclusions, codec x encryption, keystore import modes,
# multi-user, retention flags, split-snapshot restores and the error paths
# around each. Slower than run-tests.sh by design (it exercises the flags on
# the real-data app); run it after changes to option parsing or any flagged
# code path.
#
# Usage on the device, as root. Keep the script outside ZK_TEST_ROOT: the
# suite wipes that directory at start.
#
#   adb push tests /data/local/tmp/zek-src
#   adb shell su 0 sh /data/local/tmp/zek-src/tests/flag-matrix.sh
#
# Environment:
#   ZK            path to the zek CLI        (default /data/adb/zek/bin/zek)
#   ZK_BIG_APP    app with real data         (default com.bankofireland.mobilebanking)
#   ZK_TEST_ROOT  scratch backup root        (default /data/local/tmp/zek-flags)
#
set -u

ZEK=${ZK:-/data/adb/zek/bin/zek}
BIG=${ZK_BIG_APP:-com.bankofireland.mobilebanking}
ROOT=${ZK_TEST_ROOT:-/data/local/tmp/zek-flags}
PW=/data/local/tmp/zek-flag-pw
PW_BAD=/data/local/tmp/zek-flag-pw-bad

pass=0
fail=0
out=

ok() {
  pass=$((pass + 1))
  printf 'PASS  %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL  %s\n      %s\n' "$1" "${2:-}"
}

expect_exit() {
  expect_name=$1
  expect_want=$2
  shift 2
  out=$("$@" 2>&1)
  expect_got=$?
  if [ "$expect_got" = "$expect_want" ]; then
    ok "$expect_name"
  else
    bad "$expect_name" "exit $expect_got, wanted $expect_want: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
  fi
}

expect_grep() {
  expect_name=$1
  expect_pattern=$2
  shift 2
  out=$("$@" 2>&1)
  if printf '%s\n' "$out" | grep -qE "$expect_pattern"; then
    ok "$expect_name"
  else
    bad "$expect_name" "no match for /$expect_pattern/: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
  fi
}

expect_nogrep() {
  expect_name=$1
  expect_pattern=$2
  shift 2
  out=$("$@" 2>&1)
  if printf '%s\n' "$out" | grep -qE "$expect_pattern"; then
    bad "$expect_name" "unexpected match for /$expect_pattern/: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
  else
    ok "$expect_name"
  fi
}

check() {
  check_name=$1
  shift
  if "$@"; then
    ok "$check_name"
  else
    bad "$check_name" "test failed: $*"
  fi
}

# The engine's JSON serializer omits booleans that equal their default value,
# so an excluded bucket is recorded either as false or with the key absent;
# "recorded false" means "not recorded true".
not_recorded_true() {
  ! grep -q "\"$1\": true" "$2"
}

printf 'zek flag matrix\n'
printf '  cli    %s\n' "$ZEK"
printf '  app    %s\n' "$BIG"
printf '  root   %s\n\n' "$ROOT"

[ -x "$ZEK" ] || {
  printf 'error: %s is not installed or not executable\n' "$ZEK" >&2
  exit 1
}

printf 'secretpw\n' >"$PW"
printf 'wrongpw\n' >"$PW_BAD"
rm -rf "$ROOT"
mkdir -p "$ROOT/com.zek.seed"

printf '[backup: codec and encryption flags]\n'
expect_exit "compression none backup succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-raw --compression none --no-trace-state
expect_grep "compression none verifies" 'RESULT: ok' \
  "$ZEK" verify "$BIG" f-raw --root "$ROOT"
check "compression none leaves an uncompressed archive" \
  test -f "$ROOT/$BIG/f-raw/data.tar"
expect_exit "zstd level 1 backup succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-z1 --compression zst --level 1 --no-trace-state
expect_grep "zstd level 1 verifies" 'RESULT: ok' \
  "$ZEK" verify "$BIG" f-z1 --root "$ROOT"
expect_exit "zstd level 22 backup succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-z22 --compression zst --level 22 --no-trace-state
expect_grep "zstd level 22 verifies" 'RESULT: ok' \
  "$ZEK" verify "$BIG" f-z22 --root "$ROOT"
expect_exit "gzip level 9 backup succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-g9 --compression gz --level 9 --no-trace-state
expect_grep "gzip level 9 verifies" 'RESULT: ok' \
  "$ZEK" verify "$BIG" f-g9 --root "$ROOT"
expect_exit "encrypted backup via --password-env succeeds" 0 \
  env ZK_FP=secretpw "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-env \
  --encrypt password --password-env ZK_FP --no-trace-state
expect_grep "encrypted backup verifies via --password-env" 'RESULT: ok' \
  env ZK_FP=secretpw "$ZEK" verify "$BIG" f-env --root "$ROOT" --password-env ZK_FP
expect_exit "a missing --password-file is rejected" 1 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-pwmiss \
  --encrypt password --password-file /no/such/file --no-trace-state

printf '\n[backup: snapshot-name and --force]\n'
expect_exit "an existing snapshot is refused without --force" 1 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-raw --no-trace-state
expect_grep "the refusal says the directory exists" 'already exists' \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-raw --no-trace-state
expect_exit "--force replaces the existing snapshot" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-raw --force --no-trace-state
expect_exit "an invalid snapshot name is rejected" 1 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name 'bad name!' --no-trace-state

printf '\n[backup: bucket and note flags]\n'
expect_exit "combined bucket exclusions succeed" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-buckets \
  --no-external --no-obb --no-media --no-trace-state
check "excluded external bucket is recorded false" \
  not_recorded_true hasExternalData "$ROOT/$BIG/f-buckets.properties"
check "excluded obb bucket is recorded false" \
  not_recorded_true hasObbData "$ROOT/$BIG/f-buckets.properties"
check "excluded media bucket is recorded false" \
  not_recorded_true hasMediaData "$ROOT/$BIG/f-buckets.properties"
expect_grep "combined bucket exclusions verify" 'RESULT: ok' \
  "$ZEK" verify "$BIG" f-buckets --root "$ROOT"
expect_exit "--no-device-protected succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-nodev --no-device-protected --no-trace-state
check "device-protected bucket is recorded false" \
  not_recorded_true hasDevicesProtectedData "$ROOT/$BIG/f-nodev.properties"
expect_exit "--no-keystore succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-nokeys --no-keystore --no-trace-state
check "keystore bucket is recorded false" \
  not_recorded_true hasKeystoreData "$ROOT/$BIG/f-nokeys.properties"
expect_exit "explicit --keystore succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-keys --keystore --no-trace-state
check "keystore bucket is recorded true" \
  grep -q '"hasKeystoreData": true' "$ROOT/$BIG/f-keys.properties"
expect_exit "--package-data-states succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-states --package-data-states --no-trace-state
check "the states note is recorded" \
  grep -qE "data_states|PackageDataStates" "$ROOT/$BIG/f-states.properties"

printf '\n[backup: --user 999 and --system]\n'
expect_exit "backup --user 999 succeeds" 0 \
  "$ZEK" backup com.whatsapp --user 999 --root "$ROOT" --snapshot-name f-u999 --no-trace-state
expect_grep "restore --user 999 finishes" 'restore finished' \
  "$ZEK" restore com.whatsapp f-u999 --user 999 --root "$ROOT"
sys_pkg=$(pm list packages -s | sed 's/^package://' | grep -m1 'settings$' || true)
if [ -n "$sys_pkg" ]; then
  expect_exit "a system package backs up with --system" 0 \
    "$ZEK" backup "$sys_pkg" --system --no-apk --root "$ROOT" --snapshot-name f-sys --no-trace-state
  check "the snapshot records isSystem true" \
    grep -q '"isSystem": true' "$ROOT/$sys_pkg/f-sys.properties"
else
  bad "a system package backs up with --system" "no system settings package found"
  bad "the snapshot records isSystem true" "skipped"
fi

printf '\n[restore: split snapshots and alternate sources]\n'
expect_exit "apk-only snapshot succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-apkonly --apk-only --no-trace-state
expect_exit "data-only snapshot succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-nodevice --no-apk --no-trace-state
expect_grep "restore mixes --apk-snapshot and --data-snapshot" 'restore finished' \
  "$ZEK" restore "$BIG" --apk-snapshot f-apkonly --data-snapshot f-nodevice --root "$ROOT"
mkdir -p /data/local/tmp/zek-apkdir
cp "$ROOT/$BIG/f-apkonly/base.apk" /data/local/tmp/zek-apkdir/
expect_grep "restore --apk-dir installs from the directory" 'restore finished' \
  "$ZEK" restore "$BIG" f-nodevice --apk-dir /data/local/tmp/zek-apkdir --root "$ROOT"
expect_grep "restore --data-only finishes" 'restore finished' \
  "$ZEK" restore "$BIG" f-nodevice --data-only --root "$ROOT"
expect_exit "restore of a missing snapshot is rejected" 1 \
  "$ZEK" restore "$BIG" no-such-snapshot --root "$ROOT"
expect_grep "the refusal names the snapshot" 'no-such-snapshot' \
  "$ZEK" restore "$BIG" no-such-snapshot --root "$ROOT"

printf '\n[restore: identity, permissions and skip-path flags]\n'
expect_grep "restore with identity replay flags finishes" 'restore finished' \
  "$ZEK" restore "$BIG" f-nodevice --restore-ssaid --restore-uid --spoof-playstore --root "$ROOT"
expect_grep "restore --no-permissions finishes" 'restore finished' \
  "$ZEK" restore "$BIG" f-nodevice --no-permissions --root "$ROOT"
expect_nogrep "--no-permissions grants nothing" 'granted android' \
  "$ZEK" restore "$BIG" f-nodevice --no-permissions --root "$ROOT"
expect_grep "restore --allow-downgrade finishes" 'restore finished' \
  "$ZEK" restore "$BIG" f-nodevice --allow-downgrade --root "$ROOT"
expect_grep "restore --skip-path sets the file aside" 'set aside' \
  "$ZEK" restore "$BIG" f-nodevice --skip-path 'shared_prefs/BOIOneAPP.xml' --root "$ROOT"
check "the skipped file carries the .zek-skipped suffix" \
  test -e "/data/data/$BIG/shared_prefs/BOIOneAPP.xml.zek-skipped"

printf '\n[restore: keystore import modes]\n'
expect_grep "--keystore-if-same-instance imports on the same device" 'merged into the shared database' \
  "$ZEK" restore "$BIG" f-keys --keystore-if-same-instance --root "$ROOT"
expect_grep "--keystore-force imports" 'merged into the shared database' \
  "$ZEK" restore "$BIG" f-keys --keystore-force --root "$ROOT"
expect_grep "--keep-encrypted-prefs skips the re-wrap" 'restore finished' \
  "$ZEK" restore "$BIG" f-keys --keep-encrypted-prefs --root "$ROOT"
expect_nogrep "--keep-encrypted-prefs reports no re-wrap" 're-wrapped' \
  "$ZEK" restore "$BIG" f-keys --keep-encrypted-prefs --root "$ROOT"
pm uninstall "$BIG" >/dev/null 2>&1
expect_grep "--keystore-if-uid-match survives a UID change" 'namespace remap|merged into the shared database' \
  "$ZEK" restore "$BIG" f-keys --keystore-if-uid-match --root "$ROOT"
expect_nogrep "--keystore-if-uid-match does not skip on a same-device remap" 'skipping keystore restore' \
  "$ZEK" restore "$BIG" f-keys --keystore-if-uid-match --root "$ROOT"

printf '\n[restore: --compat-datastore]\n'
expect_exit "the donor snapshot succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-donor --no-apk --no-trace-state
expect_grep "the datastore subtree is replayed" 'replaying datastore subtree' \
  "$ZEK" restore "$BIG" f-nodevice --compat-datastore f-donor --root "$ROOT"

printf '\n[restore: encrypted snapshots and the wrong password]\n'
expect_exit "encrypted backup succeeds" 0 \
  "$ZEK" backup "$BIG" --root "$ROOT" --snapshot-name f-enc --encrypt password --password-file "$PW" --no-trace-state
expect_exit "the wrong password fails the restore" 1 \
  "$ZEK" restore "$BIG" f-enc --root "$ROOT" --password-file "$PW_BAD"
expect_grep "the right password finishes the restore" 'restore finished' \
  "$ZEK" restore "$BIG" f-enc --root "$ROOT" --password-file "$PW"

printf '\n[special: --what all, --no-* and delete --keep]\n'
expect_exit "special backup --what all succeeds" 0 \
  "$ZEK" special backup --what all --root "$ROOT" --snapshot-name f-sp1
expect_grep "special list shows the counts" 'sms=' \
  "$ZEK" special list --root "$ROOT"
expect_exit "a second special snapshot succeeds" 0 \
  "$ZEK" special backup --what all --root "$ROOT" --snapshot-name f-sp2
expect_exit "special restore with every --no-* flag succeeds" 0 \
  "$ZEK" special restore f-sp2 --no-sms --no-calllogs --no-wifi --root "$ROOT"
expect_exit "special delete --keep 1 succeeds" 0 \
  "$ZEK" special delete --keep 1 --root "$ROOT"
out=$("$ZEK" special list --root "$ROOT" 2>&1)
sp_count=$(printf '%s\n' "$out" | grep -c 'f-sp' || true)
if [ "$sp_count" = 1 ]; then
  ok "special delete --keep 1 left exactly one snapshot"
else
  bad "special delete --keep 1 left exactly one snapshot" "found $sp_count: $out"
fi

printf '\n[reports: housekeeping --clean-damaged, --keep, outdated --all-installed]\n'
rm -rf "$ROOT/$BIG/f-g9"
check "the orphan fixture exists (properties without a directory)" \
  test -f "$ROOT/$BIG/f-g9.properties"
rm -rf "$ROOT/$BIG/f-damaged"
cp -r "$ROOT/$BIG/f-z1" "$ROOT/$BIG/f-damaged"
rm -f "$ROOT/$BIG/f-damaged.properties"
expect_grep "housekeeping --clean-damaged sets the fixtures aside" 'set aside' \
  "$ZEK" housekeeping --root "$ROOT" --clean-damaged
check "a .zek-damaged artifact exists" \
  sh -c "find '$ROOT' -name '*.zek-damaged*' | grep -q ."
expect_exit "housekeeping --keep 1 runs for real" 0 \
  "$ZEK" housekeeping --root "$ROOT" --keep 1
keep_dirs=$(find "$ROOT/$BIG" -mindepth 1 -maxdepth 1 -type d ! -name '*.zek-damaged' 2>/dev/null | wc -l)
if [ "$keep_dirs" -le 1 ]; then
  ok "housekeeping --keep 1 left at most one snapshot per package ($keep_dirs)"
else
  bad "housekeeping --keep 1 left at most one snapshot per package" "$keep_dirs remain"
fi
out=$("$ZEK" outdated --all-installed --root "$ROOT" 2>&1)
ot_rc=$?
if [ "$ot_rc" -le 1 ] && [ -n "$out" ]; then
  ok "outdated --all-installed runs and reports (rc=$ot_rc)"
else
  bad "outdated --all-installed runs and reports" "rc=$ot_rc empty=$out"
fi

printf '\n[list and delete flags]\n'
expect_grep "list shows the big app" "$BIG" "$ZEK" list
expect_grep "list --user 999 shows whatsapp" 'com.whatsapp' "$ZEK" list --user 999
sys_lines=$("$ZEK" list --system 2>&1 | wc -l)
if [ "$sys_lines" -gt 50 ]; then
  ok "list --system shows the system packages ($sys_lines lines)"
else
  bad "list --system shows the system packages" "$sys_lines lines"
fi
expect_exit "delete --keep 1 succeeds" 0 "$ZEK" delete "$BIG" --keep 1 --root "$ROOT"
expect_exit "delete --all succeeds" 0 "$ZEK" delete "$BIG" --all --root "$ROOT"
leftover=$(find "$ROOT/$BIG" -mindepth 1 -maxdepth 1 -type d ! -name '*.zek-damaged' 2>/dev/null | wc -l)
if [ "$leftover" = 0 ]; then
  ok "delete --all removed every snapshot of the package"
else
  bad "delete --all removed every snapshot of the package" "$leftover remain"
fi

printf '\n'
printf 'RESULT: %s passed, %s failed\n' "$pass" "$fail"
rm -f "$PW" "$PW_BAD"
rm -rf /data/local/tmp/zek-apkdir
[ "$fail" = 0 ]
