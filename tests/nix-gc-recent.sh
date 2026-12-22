#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/nix-gc-recent-tests.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT

fake_bin="$fixture/bin"
log_file="$fixture/commands.log"
roots_dir="$fixture/gcroots/nix-gc-recent"
mkdir -p "$fake_bin" "$fixture/gcroots"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local needle=$1
  local file=$2
  grep -Fq -- "$needle" "$file" || fail "missing '$needle' in $file"
}

assert_not_contains() {
  local needle=$1
  local file=$2
  if grep -Fq -- "$needle" "$file"; then
    fail "unexpected '$needle' in $file"
  fi
}

# BSD wc pads its counts, so the counts are matched with a regex.
assert_matches() {
  local pattern=$1
  local file=$2
  grep -Eq -- "$pattern" "$file" || fail "no line matches '$pattern' in $file"
}

assert_before() {
  local first=$1
  local second=$2
  local file=$3
  local first_match
  local second_match

  assert_contains "$first" "$file"
  assert_contains "$second" "$file"
  first_match=$(grep -Fnm1 -- "$first" "$file")
  second_match=$(grep -Fnm1 -- "$second" "$file")
  if (( ${first_match%%:*} >= ${second_match%%:*} )); then
    fail "'$first' did not precede '$second' in $file"
  fi
}

# Fakes are created at runtime, after any patchShebangs, and the Linux sandbox
# has no /usr/bin/env, so they use the interpreter running this test.
write_fake() {
  { printf '#!%s\n' "$BASH"; cat; } >"$1"
  chmod +x "$1"
}

write_fake "$fake_bin/id" <<'EOF'
printf '%s\n' "${FAKE_UID:-0}"
EOF

# 1000 KiB in total, FAKE_FREE_PERCENT of it available.
write_fake "$fake_bin/df" <<'EOF'
printf 'df' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/disk3s7 1000 %d %d %d%% /nix\n' \
  $((1000 - FAKE_FREE_PERCENT * 10)) $((FAKE_FREE_PERCENT * 10)) $((100 - FAKE_FREE_PERCENT))
EOF

# The dead paths do not exist, so their registration time comes from a table.
write_fake "$fake_bin/stat" <<'EOF'
set -euo pipefail
[[ "$1" == -c && "$2" == '%X %n' ]] || exit 64
shift 2
# GNU xargs stops with 124 when a command returns 255.
[[ -z "${FAKE_STAT_STATUS:-}" ]] || exit "$FAKE_STAT_STATUS"
status=0
for path in "$@"; do
  if [[ "$path" == "${FAKE_VANISHED:-}" ]]; then status=1; continue; fi
  printf '%s %s\n' "$(awk -v path="$path" '$2 == path { print $1 }' "$FAKE_ATIMES")" "$path"
done
exit "$status"
EOF

# Records which protection roots exist at the moment of collection.
write_fake "$fake_bin/nix-store" <<'EOF'
set -euo pipefail
printf 'nix-store' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
case "$*" in
  '--gc --print-dead') awk '{ print $2 }' "$FAKE_ATIMES" ;;
  '--gc --quiet')
    # Signal only the script, before this collection has read the roots, and
    # give it time to remove them.
    if [[ -n "${FAKE_SIGNAL:-}" ]]; then
      kill "-$FAKE_SIGNAL" "$PPID"
      sleep 0.5
    fi
    for root in "$NIX_GC_ROOTS_DIR"/*; do
      if [[ -L "$root" ]]; then
        printf 'root %s -> %s\n' "${root##*/}" "$(readlink "$root")" >>"$FAKE_COMMAND_LOG"
      fi
    done
    ;;
  *) exit 64 ;;
esac
EOF

# The real lockf is macOS-only; this one checks that fd 9 is open and reports a
# held lock (75) or another failure on request.
write_fake "$fake_bin/lockf" <<'EOF'
printf 'lockf' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
[[ "$*" == '-s -t 0 9' ]] || exit 64
{ : >&9; } 2>/dev/null || exit 74
exit "${FAKE_LOCK_STATUS:-0}"
EOF

now=$(date +%s)
printf '%s /nix/store/aaaaaaaa-old\n%s /nix/store/bbbbbbbb-recent\n' \
  $((now - 30 * 86400)) $((now - 86400)) >"$fixture/atimes"

export PATH="$fake_bin:$PATH"
export FAKE_COMMAND_LOG=$log_file
export FAKE_ATIMES=$fixture/atimes
export NIX_GC_ROOTS_DIR=$roots_dir
export NIX_GC_LOCK_FILE=$fixture/nix-gc-recent.lock
export NIX_GC_VOLUME=/fake-nix
export NIX_GC_MIN_AGE_DAYS=14
export NIX_GC_START_BELOW_FREE_PERCENT=20
export NIX_GC_URGENT_BELOW_FREE_PERCENT=5

# Invoke through $BASH: the script's own shebang may not be patched here.
gc_recent() {
  "$BASH" "$repo_root/config/nix-gc/nix-gc-recent" "$@"
}

# Enough free space: only df runs, nothing is locked or collected.
: >"$log_file"
FAKE_FREE_PERCENT=50 gc_recent >"$fixture/out"
[[ ! -s "$fixture/out" ]] || fail 'idle run printed output'
assert_contains 'df <-Pk> </fake-nix>' "$log_file"
assert_not_contains 'nix-store' "$log_file"
assert_not_contains 'lockf' "$log_file"

if gc_recent --bogus >/dev/null 2>&1; then
  fail 'unknown option unexpectedly accepted'
fi

# A real run needs root; a dry run does not.
: >"$log_file"
if FAKE_UID=501 FAKE_FREE_PERCENT=10 gc_recent >/dev/null 2>"$fixture/err"; then
  fail 'non-root collection unexpectedly ran'
fi
assert_contains 'must run as root' "$fixture/err"
assert_not_contains 'nix-store' "$log_file"

: >"$log_file"
FAKE_UID=501 FAKE_FREE_PERCENT=50 gc_recent --force --dry-run >"$fixture/out"
assert_matches 'sparing +1 of +2 unreachable paths younger than 14 days' "$fixture/out"
assert_contains 'dry run, nothing collected' "$fixture/out"
assert_contains 'nix-store <--gc> <--print-dead>' "$log_file"
[[ "$(grep -c '^nix-store' "$log_file")" == 1 ]] || fail 'dry run collected garbage'
assert_not_contains 'lockf' "$log_file"
[[ ! -e "$roots_dir" ]] || fail 'dry run created the roots dir'

# Low on space: recent dead paths are rooted before the collection, old ones
# are not, stale roots of an interrupted run are gone, and the roots are
# removed afterwards.
: >"$log_file"
mkdir -p "$roots_dir"
ln -s /nix/store/cccccccc-stale "$roots_dir/cccccccc-stale"
FAKE_FREE_PERCENT=15 gc_recent >"$fixture/out"
assert_contains '15% free on /fake-nix' "$fixture/out"
assert_matches 'sparing +1 of +2 unreachable paths younger than 14 days' "$fixture/out"
assert_before 'lockf <-s> <-t> <0> <9>' 'nix-store <--gc> <--print-dead>' "$log_file"
assert_matches '^nix-store <--gc> <--quiet>$' "$log_file"
# The fake collection logs the roots it sees.
assert_contains 'root bbbbbbbb-recent -> /nix/store/bbbbbbbb-recent' "$log_file"
assert_not_contains 'aaaaaaaa-old ->' "$log_file"
assert_not_contains 'cccccccc-stale' "$log_file"
[[ ! -e "$roots_dir" ]] || fail 'protection roots were left behind'

# A signal must not remove the roots under the running collection.
for signal in HUP:129 TERM:143; do
  : >"$log_file"
  status=0
  FAKE_SIGNAL=${signal%:*} FAKE_FREE_PERCENT=15 gc_recent >/dev/null 2>&1 || status=$?
  [[ "$status" == "${signal#*:}" ]] || fail "run ended by $signal returned $status"
  assert_contains 'root bbbbbbbb-recent -> /nix/store/bbbbbbbb-recent' "$log_file"
  [[ ! -e "$roots_dir" ]] || fail "$signal left the protection roots behind"
done

# Nearly full: the age protection is dropped.
: >"$log_file"
FAKE_FREE_PERCENT=3 gc_recent >"$fixture/out"
assert_contains 'below 5% free, ignoring age protection' "$fixture/out"
assert_matches 'sparing +0 of +2 unreachable paths younger than 0 days' "$fixture/out"
assert_matches '^nix-store <--gc> <--quiet>$' "$log_file"
assert_not_contains 'root ' "$log_file"

# An overlapping run must leave the active run's roots alone.
: >"$log_file"
mkdir -p "$roots_dir"
ln -s /nix/store/bbbbbbbb-recent "$roots_dir/bbbbbbbb-recent"
FAKE_LOCK_STATUS=75 FAKE_FREE_PERCENT=15 gc_recent >/dev/null 2>"$fixture/err"
assert_contains 'another run is active' "$fixture/err"
assert_not_contains 'nix-store' "$log_file"
[[ -L "$roots_dir/bbbbbbbb-recent" ]] || fail 'overlapping run removed the active roots'

# Any other lockf failure is an error, not a skipped run, and collects nothing.
: >"$log_file"
if FAKE_LOCK_STATUS=71 FAKE_FREE_PERCENT=15 gc_recent >/dev/null 2>"$fixture/err"; then
  fail 'run without a working lock unexpectedly succeeded'
fi
assert_contains 'lockf failed with status 71' "$fixture/err"
assert_not_contains 'nix-store' "$log_file"

# Nor does a dry run touch the roots of an active run.
FAKE_FREE_PERCENT=15 gc_recent --dry-run >/dev/null
[[ -L "$roots_dir/bbbbbbbb-recent" ]] || fail 'dry run removed the active roots'
rm -rf -- "$roots_dir"

# A recent path that cannot be protected stops the run before the collection.
write_fake "$fake_bin/ln" <<'EOF'
exit 1
EOF
: >"$log_file"
if FAKE_FREE_PERCENT=15 gc_recent >/dev/null 2>&1; then
  fail 'run without protection roots unexpectedly succeeded'
fi
rm "$fake_bin/ln"
assert_contains 'nix-store <--gc> <--print-dead>' "$log_file"
assert_not_contains 'nix-store <--gc> <--quiet>' "$log_file"

# The thresholds themselves: exactly 20% free is enough, exactly 5% is not yet
# urgent.
: >"$log_file"
FAKE_FREE_PERCENT=20 gc_recent >"$fixture/out"
[[ ! -s "$fixture/out" ]] || fail 'run at the start threshold did not stay idle'
FAKE_FREE_PERCENT=5 gc_recent >"$fixture/out"
assert_not_contains 'ignoring age protection' "$fixture/out"

# A dead path may vanish between the listing and stat; the others stay
# protected. Any other xargs failure must not pass as "nothing is recent".
printf '%s /nix/store/dddddddd-vanished\n' "$now" >>"$fixture/atimes"
: >"$log_file"
FAKE_VANISHED=/nix/store/dddddddd-vanished FAKE_FREE_PERCENT=15 gc_recent >"$fixture/out"
assert_matches 'sparing +1 of +3 unreachable paths' "$fixture/out"
assert_contains 'root bbbbbbbb-recent' "$log_file"
: >"$log_file"
if FAKE_STAT_STATUS=255 FAKE_FREE_PERCENT=15 gc_recent >/dev/null 2>&1; then
  fail 'run without registration times unexpectedly succeeded'
fi
assert_not_contains 'nix-store <--gc> <--quiet>' "$log_file"

# No dead paths: nothing to stat, nothing to protect.
: >"$log_file"
: >"$fixture/atimes"
FAKE_FREE_PERCENT=15 gc_recent >"$fixture/out"
assert_matches 'sparing +0 of +0 unreachable paths' "$fixture/out"

printf 'nix-gc-recent tests passed\n'
