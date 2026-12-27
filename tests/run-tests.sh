#!/system/bin/sh
#
# zek on-device test suite.
#
# Exercises the installed zek end to end against a scratch backup root:
# backup, verify, inspect, manifest, trace, restore, encryption, compression
# levels, cache exclusion, batch resilience, package lists, all-users, special
# backups, housekeeping, outdated, root fallback and option rejection.
#
# Usage on the device, as root. Keep the script outside ZK_TEST_ROOT: the
# suite wipes that directory at start and would delete itself.
#
#   adb push bin lib tests /data/local/tmp/zek-src
#   adb shell su 0 sh /data/local/tmp/zek-src/tests/run-tests.sh [package]
#
# Environment:
#   ZEK            path to the zek CLI        (default /data/adb/zek/bin/zek)
#   ZK_TEST_ROOT   scratch backup root        (default /data/local/tmp/zek-tests)
#
# Every check prints PASS or FAIL; the suite exits non-zero when anything
# fails. The default package is com.laert.rootchecker; any installed app
# with some data works.
#
set -u

ZEK=${ZEK:-${ZK:-/data/adb/zek/bin/zek}}
APP=${1:-com.laert.rootchecker}
ROOT=${ZK_TEST_ROOT:-/data/local/tmp/zek-tests}
PW=/data/local/tmp/zek-test-pw
PW_BAD=/data/local/tmp/zek-test-pw-bad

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

# expect_exit <name> <wanted exit status> <command...>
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

# expect_grep <name> <pattern> <command...>
expect_grep() {
  expect_name=$1
  expect_pattern=$2
  shift 2
  out=$("$@" 2>&1)
  if printf '%s\n' "$out" | grep -q "$expect_pattern"; then
    ok "$expect_name"
  else
    bad "$expect_name" "no match for /$expect_pattern/: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
  fi
}

# check <name> <command...>
check() {
  check_name=$1
  shift
  if "$@"; then
    ok "$check_name"
  else
    bad "$check_name" "test failed: $*"
  fi
}

printf 'zek test suite\n'
printf '  cli    %s\n' "$ZEK"
printf '  app    %s\n' "$APP"
printf '  root   %s\n\n' "$ROOT"

[ -x "$ZEK" ] || {
  printf 'error: %s is not installed or not executable\n' "$ZEK" >&2
  exit 1
}

printf 'passwords\n' >"$PW"
printf 'wrong password\n' >"$PW_BAD"
rm -rf "$ROOT"
mkdir -p "$ROOT"
# The cross-root preference in core.sh redirects a snapshot-less root to
# another root that already holds snapshots. Seeding one package directory
# keeps this scratch root authoritative, so the literal path checks below
# are valid no matter what else lives on the device.
mkdir -p "$ROOT/com.zek.seed"

# A freshly installed app holds only the directories PackageManager creates
# on its own, and a backup of it would then capture no real data. Seed one
# file owned by the app so the restore check below tests extraction rather
# than the app's history.
seed_uid=$(stat -c %u "/data/data/$APP" 2>/dev/null || true)
seed_gid=$(stat -c %g "/data/data/$APP" 2>/dev/null || true)
mkdir -p "/data/data/$APP/files"
printf 'zek suite seed\n' >"/data/data/$APP/files/zek-seed.txt"
printf 'exclude me\n' >"/data/data/$APP/files/zek-exclude-me.txt"
if [ -n "$seed_uid" ]; then
  chown "$seed_uid:$seed_gid" "/data/data/$APP/files" "/data/data/$APP/files/zek-seed.txt" "/data/data/$APP/files/zek-exclude-me.txt"
fi

printf '[core]\n'
expect_grep "version reports 0.5.1" '^0\.5\.1' "$ZEK" version
expect_grep "help names 0.5.1" '^Zek 0\.5\.1' "$ZEK" help
expect_grep "doctor is ok" 'RESULT: ok' "$ZEK" doctor
expect_grep "engine selftest is ok" 'RESULT: ok' "$ZEK" selftest
expect_exit "unknown command is rejected" 1 "$ZEK" bogus-command
expect_exit "backup option on restore is rejected" 1 "$ZEK" restore "$APP" --compression gz
expect_exit "unknown backup option is rejected" 1 "$ZEK" backup --bogus-option "$APP"
expect_exit "--exclude needs a relative path" 1 "$ZEK" backup "$APP" --exclude /absolute --root "$ROOT"
expect_exit "--skip-path needs a value" 1 "$ZEK" restore "$APP" --skip-path

printf '\n[backup]\n'
expect_exit "backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --no-trace-state --snapshot-name t-base
check "snapshot directory exists" test -d "$ROOT/$APP/t-base"
check "snapshot metadata exists" test -f "$ROOT/$APP/t-base.properties"
expect_grep "snapshots lists the snapshot" 't-base' "$ZEK" snapshots "$APP" --root "$ROOT"
expect_grep "snapshots --long has the header" '# snapshot.*backup_date' "$ZEK" snapshots "$APP" --long --root "$ROOT"
expect_grep "snapshots --long lists t-base" '^t-base[[:space:]].*[[:space:]]ok$' "$ZEK" snapshots "$APP" --long --root "$ROOT"
expect_grep "inspect shows the package" 'package_name' "$ZEK" inspect "$APP" t-base --root "$ROOT"
expect_grep "verify passes" 'RESULT: ok' "$ZEK" verify "$APP" t-base --root "$ROOT"
expect_grep "manifest lists the snapshot" 't-base' "$ZEK" manifest --root "$ROOT"
expect_grep "trace writes a state file" 'state\.txt' "$ZEK" trace "$APP" --root "$ROOT"
expect_grep "restore finishes" 'restore finished' "$ZEK" restore "$APP" t-base --root "$ROOT"
# The restore must actually leave data on disk: count the live data directory
# excluding what PackageManager creates on its own (cache, code_cache, oat).
live_data_entries=$(ls "/data/data/$APP" 2>/dev/null | grep -cvE '^(cache|code_cache|oat)$' || true)
check "restore leaves real data on disk" test "$live_data_entries" -ge 1

printf '\n[encryption]\n'
expect_exit "encrypted backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-enc --encrypt password --password-file "$PW" --no-trace-state
expect_grep "encrypted verify passes with the password" 'RESULT: ok' "$ZEK" verify "$APP" t-enc --root "$ROOT" --password-file "$PW"
expect_exit "encrypted verify fails with the wrong password" 1 "$ZEK" verify "$APP" t-enc --root "$ROOT" --password-file "$PW_BAD"
expect_exit "encrypted restore fails with the wrong password" 1 "$ZEK" restore "$APP" t-enc --root "$ROOT" --password-file "$PW_BAD"
expect_grep "encrypted restore passes with the password" 'restore finished' "$ZEK" restore "$APP" t-enc --root "$ROOT" --password-file "$PW"
expect_grep "encrypted verify accepts the WebUI env fallback" 'RESULT: ok' env ZEK_UI_PASSWORD=passwords "$ZEK" verify "$APP" t-enc --root "$ROOT"

printf '\n[compression]\n'
expect_exit "zstd level 19 backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-z19 --no-apk --compression zst --level 19 --no-trace-state
expect_grep "zstd level 19 verify passes" 'RESULT: ok' "$ZEK" verify "$APP" t-z19 --root "$ROOT"
expect_exit "gzip level 1 backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-g1 --no-apk --compression gz --level 1 --no-trace-state
expect_grep "gzip level 1 verify passes" 'RESULT: ok' "$ZEK" verify "$APP" t-g1 --root "$ROOT"
expect_exit "out-of-range level is rejected" 1 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-bad --no-apk --compression zst --level 99
check "zstd 19 is not larger than gzip default" test "$(stat -c %s "$ROOT/$APP/t-z19/data.tar.zst" 2>/dev/null || echo 999999999)" -le "$(stat -c %s "$ROOT/$APP/t-g1/data.tar.gz" 2>/dev/null || echo 0)"

printf '\n[cache exclusion]\n'
expect_exit "exclude-cache backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-nocache --no-apk --exclude-cache --no-trace-state
nocache_entries=$(gzip -d -c "$ROOT/$APP/t-nocache/data.tar.gz" 2>/dev/null | toybox tar -tf - 2>/dev/null | grep -c '^\./cache/' || true)
check "exclude-cache drops cache entries" test "$nocache_entries" = 0
if [ -d "/data/user/0/$APP/cache" ]; then
  expect_exit "control backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-cache --no-apk --no-trace-state
  cache_entries=$(gzip -d -c "$ROOT/$APP/t-cache/data.tar.gz" 2>/dev/null | toybox tar -tf - 2>/dev/null | grep -c '^\./cache/' || true)
  check "without the flag cache entries are kept" test "$cache_entries" -gt 0
fi

printf '\n[exclude paths]\n'
expect_exit "exclude path backup succeeds" 0 "$ZEK" backup "$APP" --root "$ROOT" --snapshot-name t-excl --no-apk --compression none --exclude 'files/zek-exclude-me.txt' --no-trace-state
if [ -f "$ROOT/$APP/t-excl/data.tar" ]; then
  excl_listing=$(toybox tar -tf "$ROOT/$APP/t-excl/data.tar" 2>/dev/null || true)
  if printf '%s\n' "$excl_listing" | grep -Eq '^\./files/zek-exclude-me\.txt$'; then
    bad "exclude path drops the matching file" "excluded file still listed"
  else
    ok "exclude path drops the matching file"
  fi
  if printf '%s\n' "$excl_listing" | grep -Eq '^\./files/zek-seed\.txt$'; then
    ok "exclude path keeps other files"
  else
    bad "exclude path keeps other files" "seed file missing from plain tar"
  fi
else
  bad "exclude path drops the matching file" "plain data.tar missing"
fi

printf '\n[batches]\n'
out=$("$ZEK" backup "$APP" com.no.such.app --root "$ROOT" --no-trace-state 2>&1)
batch_got=$?
if [ "$batch_got" = 1 ] && printf '%s\n' "$out" | grep -q 'failed:'; then
  ok "batch continues past a failing package and exits 1"
else
  bad "batch continues past a failing package and exits 1" "exit $batch_got: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
fi
printf '# a package list\n\n%s\n' "$APP" >"$ROOT/pkglist.txt"
expect_exit "backup --file succeeds" 0 "$ZEK" backup --file "$ROOT/pkglist.txt" --root "$ROOT" --snapshot-name t-file --no-trace-state
expect_grep "backup --all-users reaches every user" 'user 0' "$ZEK" backup "$APP" --all-users --apk-only --root "$ROOT" --no-trace-state

printf '\n[specials]\n'
expect_exit "special backup succeeds" 0 "$ZEK" special backup --what sms,wifi --root "$ROOT" --snapshot-name t-sp
expect_grep "special list shows the snapshot" 't-sp' "$ZEK" special list --root "$ROOT"
expect_grep "special verify passes" 'RESULT: ok' "$ZEK" special verify t-sp --root "$ROOT"
expect_grep "special restore finishes" 'special restore finished' "$ZEK" special restore t-sp --root "$ROOT"
expect_exit "special delete succeeds" 0 "$ZEK" special delete t-sp --root "$ROOT"

printf '\n[reports]\n'
expect_exit "rename succeeds" 0 "$ZEK" rename "$APP" t-g1 t-g1-ren --root "$ROOT"
check "rename moves the snapshot directory" test -d "$ROOT/$APP/t-g1-ren"
check "rename removes the old directory" test ! -e "$ROOT/$APP/t-g1"
expect_grep "renamed snapshot still verifies" 'RESULT: ok' "$ZEK" verify "$APP" t-g1-ren --root "$ROOT"
expect_grep "stats summarizes the root" '^snapshots=' "$ZEK" stats --root "$ROOT"
expect_grep "stats counts package roots" '^packages=1$' "$ZEK" stats --root "$ROOT"
expect_grep "housekeeping inventories" 'inventory' "$ZEK" housekeeping --root "$ROOT" --dry-run
expect_grep "housekeeping --keep plans removals" 'would remove' "$ZEK" housekeeping --root "$ROOT" --keep 1 --dry-run
expect_grep "outdated reports the package" "$APP" "$ZEK" outdated --root "$ROOT"

printf '\n[root fallback]\n'
expect_grep "locked configured root falls back and says so" 'not available' env ZK_BACKUP_ROOT_DEFAULT=/dev/full/zek ZK_FALLBACK_ROOT_DEFAULT="$ROOT" "$ZEK" snapshots "$APP"
expect_grep "both roots unusable is reported" 'no usable backup root' env ZK_BACKUP_ROOT_DEFAULT=/dev/full/zek ZK_FALLBACK_ROOT_DEFAULT=/dev/full/zek-b "$ZEK" snapshots "$APP"
expect_exit "concurrent zek commands do not fight over the root probe" 0 sh -c 'rc=0; pids=; i=0; while [ "$i" -lt 6 ]; do "$0" list --system >/dev/null 2>&1 & pids="$pids $!"; i=$((i+1)); done; for p in $pids; do wait "$p" || rc=1; done; exit $rc' "$ZEK"

printf '\n'
printf 'RESULT: %s passed, %s failed\n' "$pass" "$fail"
rm -f "$PW" "$PW_BAD"
[ "$fail" = 0 ]