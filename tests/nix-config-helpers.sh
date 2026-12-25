#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/nix-config-helper-tests.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT

# Exercise URL encoding so the production Git flake reference also works for
# checkout paths containing characters with URL semantics.
fake_repo="$fixture/repo with space#fragment"
fake_bin="$fixture/bin"
fake_homebrew="$fixture/homebrew-preflight"
fake_system="$fixture/darwin-system"
log_file="$fixture/commands.log"
mkdir -p "$fake_repo" "$fake_bin" "$fake_homebrew/bin" "$fake_system" "$fixture/tmp" "$fixture/homebrew-prefix"
printf '{}\n' >"$fake_repo/flake.nix"
mkdir "$fake_repo/.git"

# A lock with the real input layout: Homebrew's own taps, two third-party
# taps, nix-homebrew and an unrelated input.
cat >"$fixture/flake.lock" <<'EOF'
{
  "nodes": {
    "homebrew-azd": { "locked": { "type": "github", "owner": "Azure", "repo": "homebrew-azd", "rev": "a000000000000000000000000000000000000001" } },
    "homebrew-cask": { "locked": { "type": "github", "owner": "homebrew", "repo": "homebrew-cask", "rev": "c000000000000000000000000000000000000001" } },
    "homebrew-core": { "locked": { "type": "github", "owner": "homebrew", "repo": "homebrew-core", "rev": "d000000000000000000000000000000000000001" } },
    "homebrew-silverstein-tap": { "locked": { "type": "github", "owner": "silverstein", "repo": "homebrew-tap", "rev": "e000000000000000000000000000000000000001" } },
    "nix-homebrew": { "locked": { "type": "github", "owner": "zhaofengli", "repo": "nix-homebrew", "rev": "f000000000000000000000000000000000000001" } },
    "nixpkgs": { "locked": { "type": "tarball", "url": "https://example.test/nixpkgs.tar.gz" } },
    "root": {
      "inputs": {
        "homebrew-azd": "homebrew-azd",
        "homebrew-cask": "homebrew-cask",
        "homebrew-core": "homebrew-core",
        "homebrew-silverstein-tap": "homebrew-silverstein-tap",
        "nix-homebrew": "nix-homebrew",
        "nixpkgs": "nixpkgs"
      }
    }
  },
  "root": "root",
  "version": 7
}
EOF
cp "$fixture/flake.lock" "$fake_repo/flake.lock"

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

assert_count() {
  local expected=$1
  local needle=$2
  local file=$3
  local actual
  actual=$(grep -Fc -- "$needle" "$file" || true)
  [[ "$actual" == "$expected" ]] || fail "expected $expected lines with '$needle' in $file, got $actual"
}

# Fakes are created after the build's patchShebangs ran, and the Linux sandbox
# has no /usr/bin/env, so they use the interpreter running this test.
write_fake() {
  { printf '#!%s\n' "$BASH"; cat; } >"$1"
  chmod +x "$1"
}

# Every case starts from an empty log, the pristine lock file, Homebrew
# state that still needs its cleanup and activation checks that pass.
reset() {
  : >"$log_file"
  cp "$fixture/flake.lock" "$fake_repo/flake.lock"
  rm -f "$fixture/cleaned" "$fixture/activate-status"
}

write_fake "$fake_bin/nix" <<'EOF'
set -euo pipefail
printf 'nix' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"

if [[ " $* " == *' flake prefetch '* ]]; then
  if [[ "${FAKE_PREFETCH_STATUS:-0}" != 0 ]]; then exit "$FAKE_PREFETCH_STATUS"; fi
  rev_json=null
  if [[ -n "${FAKE_SNAPSHOT_REV:-}" ]]; then rev_json="\"$FAKE_SNAPSHOT_REV\""; fi
  if [[ -n "${FAKE_STORE_PATH:-}" ]]; then
    printf '{"storePath":"%s","locked":{}}\n' "$FAKE_STORE_PATH"
  elif [[ -f "$NIX_CONFIG_REPO/mutated" ]]; then
    printf '{"storePath":"/nix/store/changed-source","locked":{"rev":%s}}\n' "$rev_json"
  else
    printf '{"storePath":"/nix/store/test-source","locked":{"rev":%s}}\n' "$rev_json"
  fi
fi

# The GC root for the snapshot itself.
if [[ " $* " == *' build --out-link '* ]] && [[ " $* " == *' /nix/store/'* ]]; then
  exit "${FAKE_ROOT_STATUS:-0}"
fi

if [[ " $* " == *' flake update '* ]] && [[ -n "${FAKE_UPDATE_INPUT:-}" ]]; then
  jq --arg input "$FAKE_UPDATE_INPUT" --arg rev "$FAKE_UPDATE_REV" \
    '.nodes[$input].locked.rev = $rev' "$NIX_CONFIG_REPO/flake.lock" >"$NIX_CONFIG_REPO/flake.lock.new"
  mv "$NIX_CONFIG_REPO/flake.lock.new" "$NIX_CONFIG_REPO/flake.lock"
fi

if [[ " $* " == *' eval '* ]]; then
  if [[ " $* " == *' --apply '* ]]; then
    [[ "${FAKE_DECLARED_STATUS:-0}" == 0 ]] || exit "$FAKE_DECLARED_STATUS"
    printf '%s\n' "$FAKE_DECLARED_TOOLS"
  elif [[ " $* " == *'nix-homebrew.package.version'* ]]; then
    printf '%s' "${FAKE_EXPECTED_BREW_VERSION:-6.0.15}"
  else
    mode=${FAKE_BREWFILE_MODE:-complete}
    [[ "$mode" != empty ]] || exit 0
    [[ "$mode" == missing-header ]] || printf '%s\n' '# Created by `nix-darwin`'"'"'s `homebrew` module'
    [[ "$mode" == missing-chatgpt ]] || printf '%s\n' 'cask "chatgpt", trusted: true'
    [[ "$mode" == missing-minutes ]] || printf '%s\n' 'cask "silverstein/tap/minutes", trusted: true'
    printf '%s\n' 'brew "hashicorp/tap/terraform", trusted: true'
    [[ "$mode" != nix-owned-mas ]] || printf '%s\n' 'brew "mas"'
  fi
fi

if [[ " $* " == *' flake check '* ]]; then
  if [[ "${FAKE_MUTATE_REPO:-0}" == 1 ]]; then touch "$NIX_CONFIG_REPO/mutated"; fi
  exit "${FAKE_NIX_CHECK_STATUS:-0}"
fi

if [[ " $* " == *' build '* ]] && [[ " $* " == *'#homebrew-preflight '* ]]; then
  printf '%s\n' "$FAKE_HOMEBREW_PREFLIGHT_OUT"
  exit "${FAKE_NIX_BUILD_STATUS:-0}"
fi

if [[ " $* " == *' build '* ]] && [[ " $* " == *'#darwinConfigurations.macos.system '* ]]; then
  printf '%s\n' "$FAKE_DARWIN_SYSTEM_OUT"
fi

if [[ " $* " == *' switch '* ]]; then
  # The fake sudo execs, so the parent is apply. Give it time to clean up.
  if [[ -n "${FAKE_SWITCH_SIGNAL:-}" ]]; then
    kill "-$FAKE_SWITCH_SIGNAL" "$PPID"
    sleep 0.5
    printf 'switch sees %s work dirs\n' "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'nix-config-apply.*' | wc -l | tr -d ' ')" >>"$FAKE_COMMAND_LOG"
  fi
  exit "${FAKE_SWITCH_STATUS:-0}"
fi
EOF

# Like nix-darwin's activate: `env -i` in the first line clears the
# environment, so the fake can only use builtins and paths baked in here.
{
  printf '#!/usr/bin/env -i %s\n' "$BASH"
  cat <<EOF
printf 'activate checkActivation=%s HOME=%s\\n' "\${checkActivation:-unset}" "\${HOME:-unset}" >>'$log_file'
status=0
if [[ -f '$fixture/activate-status' ]]; then read -r status <'$fixture/activate-status'; fi
exit "\$status"
EOF
} >"$fake_system/activate"
chmod +x "$fake_system/activate"

write_fake "$fake_homebrew/bin/brew" <<'EOF'
set -euo pipefail
printf 'pinned-brew' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"

case "${1:-} ${2:-} ${3:-}" in
  'ruby -e '*) exit "${FAKE_BREW_TAP_CHECK_STATUS:-0}" ;;
  '--version  ')
    printf '%s\n' "${FAKE_BREW_VERSION_OUTPUT:-Homebrew 6.0.15}"
    exit "${FAKE_BREW_VERSION_STATUS:-0}"
    ;;
  'info --json=v2 --formula'|'info --json=v2 --cask')
    for name in "${@:5}"; do
      if [[ "$name" == "${FAKE_BREW_INFO_FAIL_NAME:-__never__}" ]]; then
        exit "${FAKE_BREW_INFO_STATUS:-42}"
      fi
    done
    ;;
  'list --formula ')
    printf '%s\n' "${FAKE_FORMULA_LIST:-openssl@3}"
    exit "${FAKE_BREW_FORMULA_LIST_STATUS:-0}"
    ;;
  'list --cask ')
    printf '%s\n' "${FAKE_CASK_LIST:-chatgpt}"
    exit "${FAKE_BREW_CASK_LIST_STATUS:-0}"
    ;;
  'outdated --json=v2 ')
    printf '%s\n' "${FAKE_BREW_OUTDATED:-{\}}"
    exit "${FAKE_BREW_OUTDATED_STATUS:-0}"
    ;;
  'bundle list --all') exit "${FAKE_BREW_BUNDLE_LIST_STATUS:-0}" ;;
  'bundle check --verbose')
    if [[ "${FAKE_BREW_CHECK_STATUS:-0}" == 1 && "${FAKE_CHECK_CRASH:-0}" != 1 ]]; then
      printf "brew bundle can't satisfy your Brewfile's dependencies.\n" >&2
    fi
    exit "${FAKE_BREW_CHECK_STATUS:-0}"
    ;;
  'bundle cleanup --all')
    if [[ " $* " == *' --force '* ]]; then
      # Like Bundle, report success even when an uninstall failed.
      if [[ "${FAKE_CLEANUP_LEAVES_ITEMS:-0}" != 1 ]]; then touch "$FAKE_STATE_DIR/cleaned"; fi
      # Its trailing `brew cleanup` can still fail and end the run non-zero.
      exit "${FAKE_FORCE_CLEANUP_STATUS:-0}"
    fi
    # A preview that can read an answer could ask to remove the list.
    if IFS= read -r answer; then printf 'cleanup preview read <%s>\n' "$answer" >>"$FAKE_COMMAND_LOG"; fi
    if [[ -e "$FAKE_STATE_DIR/cleaned" ]]; then
      exit "${FAKE_REMAINING_STATUS:-0}"
    elif [[ "${FAKE_CLEANUP_CRASH:-0}" == 1 ]]; then
      printf 'Error: undefined method for nil\n' >&2
      exit 1
    elif [[ "${FAKE_CLEANUP_OLD_VERSIONS:-0}" == 1 ]]; then
      printf 'Would `brew cleanup`:\nWould remove: /opt/homebrew/Cellar/example/1.0\n'
    elif [[ "${FAKE_BREW_CLEANUP_STATUS:-0}" == 1 ]]; then
      printf 'Would uninstall casks:\n%s\n' "${FAKE_CLEANUP_ITEM:-example}"
    fi
    exit "${FAKE_BREW_CLEANUP_STATUS:-0}"
    ;;
esac
EOF

write_fake "$fake_bin/brew" <<'EOF'
printf 'live-brew' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
printf 'live-brew must not be called\n' >&2
exit 99
EOF

write_fake "$fake_bin/dix" <<'EOF'
printf 'dix' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
if [[ "${FAKE_DIX_INTERRUPTED:-0}" == 1 ]]; then
  # Ctrl-C reaches the whole process group; nix and dix then just fail.
  kill -INT "$PPID"
  exit 1
fi
if [[ " $* " == *' --output json '* ]]; then
  printf '%s\n' "$FAKE_DIX_JSON"
else
  printf 'dix listing\n'
fi
exit "${FAKE_DIX_STATUS:-0}"
EOF

write_fake "$fake_bin/sudo" <<'EOF'
set -euo pipefail
printf 'sudo' >>"$FAKE_COMMAND_LOG"
printf ' <%s>' "$@" >>"$FAKE_COMMAND_LOG"
printf '\n' >>"$FAKE_COMMAND_LOG"
if [[ "${1:-}" == -- ]]; then
  shift
fi
# The Linux build sandbox has no /usr/bin/env.
if [[ "${1:-}" == /usr/bin/env ]]; then
  shift
  exec env "$@"
fi
exec "$@"
EOF

write_fake "$fake_bin/nix-collect-garbage" <<'EOF'
set -euo pipefail
printf 'nix-collect-garbage\n' >>"$FAKE_COMMAND_LOG"
EOF

export PATH="$fake_bin:$PATH"
export TMPDIR="$fixture/tmp"
export FAKE_COMMAND_LOG=$log_file
export FAKE_STATE_DIR=$fixture
export NIX_CONFIG_REPO=$fake_repo
export NIX_CONFIG_TESTING=1
export NIX_CONFIG_TEST_TAPS_DIR=$fixture/declarative-taps
export NIX_CONFIG_TEST_HOMEBREW_PREFIX=$fixture/homebrew-prefix
export FAKE_HOMEBREW_PREFLIGHT_OUT=$fake_homebrew
export FAKE_DARWIN_SYSTEM_OUT=$fake_system
export NIX_CONFIG_TEST_RUNNING_GENERATION=$fixture/running-generation
mkdir "$NIX_CONFIG_TEST_RUNNING_GENERATION"
export FAKE_DECLARED_TOOLS='[
  {"name": "kubectl", "version": "1.38.0", "changelog": null},
  {"name": "ripgrep", "version": "16.0.0", "changelog": "https://example.test/ripgrep"},
  {"name": "jq", "version": "1.8.2", "changelog": "https://example.test/jq"},
  {"name": "git", "version": "2.56.1", "changelog": null},
  {"name": "oh-my-zsh", "version": "2027-01-02", "changelog": null},
  {"name": "dive", "version": "0.13.1", "changelog": null}
]'
export FAKE_DIX_JSON='{"diffs": [
  {"name": "dive", "status": "Added", "versions": [{"kind": "added", "version": {"name": "0.13.1", "amount": 1}}]},
  {"name": "git", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "2.56.0", "amount": 1}, "new": {"name": "2.56.1", "amount": 1}},
    {"kind": "changed", "old": {"name": "2.56.0-doc", "amount": 1}, "new": {"name": "2.56.1-doc", "amount": 1}}]},
  {"name": "jq", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "1.8.1-bin", "amount": 1}, "new": {"name": "1.8.2-bin", "amount": 1}},
    {"kind": "changed", "old": {"name": "1.6", "amount": 1}, "new": {"name": "1.7", "amount": 1}},
    {"kind": "amount_changed", "version": {"name": null}, "old_amount": 1, "new_amount": 2}]},
  {"name": "kubectl", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "1.37.4", "amount": 1}, "new": {"name": "1.38.0", "amount": 1}}]},
  {"name": "oh-my-zsh", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "2026-12-04", "amount": 1}, "new": {"name": "2027-01-02", "amount": 1}}]},
  {"name": "openssl", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "3.6.0", "amount": 1}, "new": {"name": "4.0.0", "amount": 1}}]},
  {"name": "ripgrep", "status": "Upgraded", "versions": [
    {"kind": "changed", "old": {"name": "15.2.0", "amount": 1}, "new": {"name": "16.0.0", "amount": 1}}]}
]}'
export FAKE_BREW_OUTDATED='{
  "formulae": [
    {"name": "hashicorp/tap/terraform", "installed_versions": ["1.17.3"], "current_version": "1.18.0", "pinned": false},
    {"name": "glib", "installed_versions": ["2.86.0"], "current_version": "2.88.0", "pinned": false}
  ],
  "casks": [
    {"name": "chatgpt", "installed_versions": ["1.0"], "current_version": "2.0", "pinned": false},
    {"name": "minutes", "installed_versions": ["0.9"], "current_version": "0.10", "pinned": true}
  ]
}'
fake_flake_ref="git+file://${fake_repo// /%20}"
fake_git_ref=${fake_flake_ref//#/%23}
fake_flake_ref=path:/nix/store/test-source
update="$repo_root/config/nix-config/nix-config-update"
preflight="$repo_root/config/nix-config/nix-config-preflight"
apply="$repo_root/config/nix-config/nix-config-apply"
old_tap_rev=e000000000000000000000000000000000000001
new_tap_rev=e1234567890abcdef00000000000000000000000

# The Homebrew cohort comes from the lock file, not from a hand-kept list.
reset
NIX_CONFIG_TEST_SYSTEM=Linux "$update" homebrew
assert_contains 'nix <flake> <update> <homebrew-azd> <homebrew-cask> <homebrew-core> <homebrew-silverstein-tap> <nix-homebrew>' "$log_file"
assert_not_contains '<nixpkgs>' "$log_file"
assert_contains "nix <flake> <check> <--no-update-lock-file> <$fake_flake_ref>" "$log_file"

reset
NIX_CONFIG_TEST_SYSTEM=Linux "$update"
assert_contains 'nix <flake> <update>' "$log_file"
assert_contains "nix <flake> <check> <--no-update-lock-file> <$fake_flake_ref>" "$log_file"

if "$update" invalid >/dev/null 2>&1; then
  fail 'invalid update mode unexpectedly succeeded'
fi
if "$update" all homebrew >/dev/null 2>&1; then
  fail 'two update modes unexpectedly succeeded'
fi

# A lock without Homebrew inputs must never fall back to updating everything.
reset
printf '{}\n' >"$fake_repo/flake.lock"
if NIX_CONFIG_TEST_SYSTEM=Linux "$update" homebrew >/dev/null 2>"$fixture/update.err"; then
  fail 'homebrew update without Homebrew inputs unexpectedly succeeded'
fi
assert_contains 'no nix-homebrew or homebrew-* inputs' "$fixture/update.err"
assert_not_contains '<update>' "$log_file"

reset
update_status=0
FAKE_NIX_CHECK_STATUS=23 NIX_CONFIG_TEST_SYSTEM=Linux \
  "$update" homebrew >"$fixture/update.out" 2>"$fixture/update.err" || update_status=$?
[[ "$update_status" == 23 ]] || fail "failed preflight returned $update_status instead of 23"
assert_contains 'flake.lock was intentionally left at the updated revisions' "$fixture/update.err"

# A pending cleanup approval is passed on as exit 3, not reported as a failure.
reset
update_status=0
FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$update" homebrew >"$fixture/update.out" 2>"$fixture/update.err" || update_status=$?
[[ "$update_status" == 3 ]] || fail "cleanup approval returned $update_status instead of 3"
assert_contains 'nix-config-apply --accept-zap' "$fixture/update.err"
assert_not_contains 'preflight failed' "$fixture/update.err"

# A changed third-party tap is shown and needs a confirmation before the
# preflight loads its code.
reset
update_status=0
FAKE_UPDATE_INPUT=homebrew-silverstein-tap FAKE_UPDATE_REV=$new_tap_rev NIX_CONFIG_TEST_SYSTEM=Linux \
  "$update" homebrew </dev/null >"$fixture/update.out" 2>"$fixture/update.err" || update_status=$?
[[ "$update_status" == 1 ]] || fail "unconfirmed tap change returned $update_status instead of 1"
assert_contains 'homebrew-silverstein-tap (silverstein/homebrew-tap): e00000000000 -> e1234567890a' "$fixture/update.err"
assert_contains "https://github.com/silverstein/homebrew-tap/compare/$old_tap_rev...$new_tap_rev" "$fixture/update.err"
assert_not_contains 'homebrew-azd' "$fixture/update.err"
assert_contains 'Stopped before the preflight' "$fixture/update.err"
assert_contains "\"rev\": \"$new_tap_rev\"" "$fake_repo/flake.lock"
assert_not_contains '<check>' "$log_file"

reset
printf 'y\n' | FAKE_UPDATE_INPUT=homebrew-silverstein-tap FAKE_UPDATE_REV=$new_tap_rev NIX_CONFIG_TEST_SYSTEM=Linux \
  "$update" homebrew >/dev/null 2>&1
assert_contains '<check>' "$log_file"

reset
FAKE_UPDATE_INPUT=homebrew-silverstein-tap FAKE_UPDATE_REV=$new_tap_rev NIX_CONFIG_TEST_SYSTEM=Linux \
  "$update" --yes homebrew </dev/null >/dev/null 2>"$fixture/update.err"
assert_contains 'compare/' "$fixture/update.err"
assert_contains '<check>' "$log_file"

# Homebrew's own taps need no extra confirmation.
reset
FAKE_UPDATE_INPUT=homebrew-core FAKE_UPDATE_REV=d000000000000000000000000000000000000002 NIX_CONFIG_TEST_SYSTEM=Linux \
  "$update" homebrew </dev/null >/dev/null 2>"$fixture/update.err"
assert_not_contains 'Third-party' "$fixture/update.err"
assert_contains '<check>' "$log_file"

reset
FAKE_BREW_CHECK_STATUS=1 \
FAKE_BREW_CLEANUP_STATUS=0 \
NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >"$fixture/preflight.out"
assert_contains 'apply will install them' "$fixture/preflight.out"
assert_contains "nix <flake> <check> <--no-update-lock-file> <$fake_flake_ref>" "$log_file"
assert_matches "^nix <build> <--out-link> <$fixture/tmp/nix-config-preflight\.[^/>]*/source> </nix/store/test-source>$" "$log_file"
assert_matches "^nix <build> <--out-link> <$fixture/tmp/nix-config-preflight\.[^/>]*/homebrew-preflight> <--print-out-paths> <--no-update-lock-file> <$fake_flake_ref#homebrew-preflight>$" "$log_file"
assert_contains 'pinned-brew <--version>' "$log_file"
assert_contains 'pinned-brew <bundle> <list> <--all>' "$log_file"
assert_contains 'pinned-brew <list> <--formula>' "$log_file"
assert_contains 'pinned-brew <list> <--cask>' "$log_file"
assert_contains 'pinned-brew <info> <--json=v2> <--formula> <--> <openssl@3>' "$log_file"
assert_contains 'pinned-brew <info> <--json=v2> <--cask> <--> <chatgpt>' "$log_file"
assert_contains 'pinned-brew <bundle> <check> <--verbose> <--no-upgrade>' "$log_file"
assert_contains 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--file=' "$log_file"
assert_not_contains '<--formula> <--cask> <--tap> <--zap>' "$log_file"
assert_not_contains '<--force>' "$log_file"
assert_not_contains 'live-brew' "$log_file"
assert_contains 'export MAS_NO_AUTO_INDEX=1' \
  "$repo_root/config/nix-config/homebrew-preflight-wrapper.sh.in"
assert_contains 'HOMEBREW_VERSION MAS_NO_AUTO_INDEX' "$repo_root/packages/homebrew-preflight/default.nix"
assert_before 'pinned-brew <--version>' 'pinned-brew <bundle>' "$log_file"
assert_before 'pinned-brew <info> <--json=v2> <--formula> <--> <openssl@3>' \
  'pinned-brew <bundle>' "$log_file"
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'preflight left temporary files behind'

# The overview compares the running generation with the snapshot's, marks big
# steps of the declared tools with their release notes, and lists what Homebrew
# would upgrade. It comes before the cleanup preview.
reset
NIX_CONFIG_TEST_SYSTEM=Darwin "$preflight" >"$fixture/preflight.out" 2>"$fixture/preflight.err"
new_generation="$fixture/tmp/nix-config-changes\.[^/>]*/new-generation"
assert_matches "^nix <build> <--out-link> <$new_generation> <--no-update-lock-file> <$fake_flake_ref#darwinConfigurations\.macos\.system>$" "$log_file"
assert_matches "^dix <diff> <$NIX_CONFIG_TEST_RUNNING_GENERATION> <$new_generation>$" "$log_file"
assert_before 'dix <diff>' 'pinned-brew <bundle> <cleanup>' "$log_file"
sed -n '/^dix listing/,/^Previewing/p' "$fixture/preflight.out" >"$fixture/changes.out"
diff -u - "$fixture/changes.out" <<'EOF' || fail 'unexpected change overview'
dix listing

Declared tools with a new version (! = big step, see the release notes):
! kubectl    1.37.4 -> 1.38.0
    https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md
! ripgrep    15.2.0 -> 16.0.0
    https://example.test/ripgrep
  dive       0.13.1 (new)
  git        2.56.0 -> 2.56.1
  jq         1.8.1 -> 1.8.2
  oh-my-zsh  2026-12-04 -> 2027-01-02

Homebrew upgrades during activation (! = big step, see the release notes):
! terraform  1.17.3 -> 1.18.0
    https://github.com/hashicorp/terraform/releases/tag/v1.18.0
  chatgpt    1.0 -> 2.0

Outdated Homebrew dependencies, upgraded once a formula needs it:
  glib  2.86.0 -> 2.88.0

Pinned in Homebrew, not upgraded:
  minutes  0.9 -> 0.10

Previewing the zap cleanup (read-only; no --force)...
EOF
[[ ! -s "$fixture/preflight.err" ]] || fail 'the change overview wrote to stderr'
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'the change overview left temporary files behind'

# The same steps from two evaluations, as the weekly input update lists them.
jq -r -L "$repo_root/config/nix-config" --argjson before '[
  {"name": "kubectl", "version": "1.37.4"}, {"name": "ripgrep", "version": "16.0.0"},
  {"name": "jq", "version": "1.8.1"}, {"name": "git", "version": "2.56.1"},
  {"name": "oh-my-zsh", "version": "2027-01-02"}
]' 'include "changes"; steps_from_declared($before) | ranked | markdown' \
  <<<"$FAKE_DECLARED_TOOLS" >"$fixture/changes.md"
diff -u - "$fixture/changes.md" <<'EOF' || fail 'unexpected change table'
| | Tool | Old | New |
| --- | --- | --- | --- |
| ⚠️ | [kubectl](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md) | 1.37.4 | 1.38.0 |
|  | dive | new | 0.13.1 |
|  | [jq](https://example.test/jq) | 1.8.1 | 1.8.2 |
EOF

# Without a declared formula or cask to upgrade it says so.
reset
FAKE_BREW_OUTDATED='{"formulae": [], "casks": []}' NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >"$fixture/preflight.out"
assert_contains 'no declared formula or cask would be upgraded' "$fixture/preflight.out"

# It is information only: no failure in it changes the exit status or the
# approval hash, not even the statuses with a meaning of their own.
approval_hash() {
  sed -n 's/.*--accept-zap \([a-f0-9]*\)$/\1/p' "$1"
}
reset
preflight_status=0
FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>"$fixture/preflight.err" || preflight_status=$?
[[ "$preflight_status" == 3 ]] || fail "pending cleanup returned $preflight_status instead of 3"
expected_hash=$(approval_hash "$fixture/preflight.err")
[[ ${#expected_hash} == 64 ]] || fail 'missing approval token'
for failure in FAKE_DIX_STATUS=2 FAKE_DIX_STATUS=3 FAKE_DIX_JSON=junk FAKE_DECLARED_STATUS=1 \
  FAKE_BREW_OUTDATED_STATUS=3 FAKE_BREW_OUTDATED=junk \
  "NIX_CONFIG_TEST_RUNNING_GENERATION=$fixture/none"; do
  for cleanup in 0:0 1:3; do
    reset
    preflight_status=0
    env "$failure" "FAKE_BREW_CLEANUP_STATUS=${cleanup%:*}" NIX_CONFIG_TEST_SYSTEM=Darwin \
      "$preflight" >"$fixture/preflight.out" 2>"$fixture/preflight.err" || preflight_status=$?
    [[ "$preflight_status" == "${cleanup#*:}" ]] \
      || fail "$failure changed the preflight status to $preflight_status"
    if [[ "$failure" == NIX_CONFIG_TEST_RUNNING_GENERATION=* ]]; then
      assert_contains 'No running generation' "$fixture/preflight.out"
    else
      assert_contains 'this does not affect the preflight' "$fixture/preflight.err"
    fi
    if [[ "$cleanup" == 1:3 && "$(approval_hash "$fixture/preflight.err")" != "$expected_hash" ]]; then
      fail "$failure changed the approval hash"
    fi
  done
done

# Ctrl-C during the overview stops apply instead of only skipping the overview.
for system in Darwin Linux; do
  reset
  apply_status=0
  FAKE_DIX_INTERRUPTED=1 NIX_CONFIG_TEST_SYSTEM=$system \
    "$apply" >/dev/null 2>&1 || apply_status=$?
  [[ "$apply_status" == 130 ]] || fail "interrupted overview returned $apply_status instead of 130"
  assert_contains 'dix <diff>' "$log_file"
  assert_not_contains '<cleanup>' "$log_file"
  assert_not_contains '<switch>' "$log_file"
done
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'an interrupted run left temporary files behind'

# brew's generic crash status 1 is not "dependencies missing".
reset
if FAKE_BREW_CHECK_STATUS=1 FAKE_CHECK_CRASH=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>"$fixture/preflight.err"; then
  fail 'crashed dependency check unexpectedly passed preflight'
fi
assert_contains 'without listing missing dependencies' "$fixture/preflight.err"
assert_not_contains 'pinned-brew <bundle> <cleanup>' "$log_file"

# Nor is it a cleanup list: an error message never receives an approval hash.
reset
preflight_status=0
FAKE_CLEANUP_CRASH=1 FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>"$fixture/preflight.err" || preflight_status=$?
[[ "$preflight_status" == 2 ]] || fail "crashed cleanup preview returned $preflight_status instead of 2"
assert_contains 'without a removal list' "$fixture/preflight.err"
assert_not_contains '--accept-zap' "$fixture/preflight.err"

# Installed packages are loaded in one brew call per kind.
reset
FAKE_FORMULA_LIST=$'openssl@3\nxz' FAKE_CASK_LIST=$'chatgpt\nghostty' NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null
assert_contains 'pinned-brew <info> <--json=v2> <--formula> <--> <openssl@3> <xz>' "$log_file"
assert_contains 'pinned-brew <info> <--json=v2> <--cask> <--> <chatgpt> <ghostty>' "$log_file"
assert_count 1 'pinned-brew <info> <--json=v2> <--cask>' "$log_file"

# A failed batch is retried by name so the error names the broken package.
reset
if FAKE_FORMULA_LIST=$'openssl@3\nxz' FAKE_BREW_INFO_FAIL_NAME=xz NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'broken installed formula unexpectedly passed preflight'
fi
assert_contains 'pinned-brew <info> <--json=v2> <--formula> <--> <xz>' "$log_file"
assert_not_contains 'pinned-brew <info> <--json=v2> <--cask>' "$log_file"
assert_not_contains 'pinned-brew <bundle> <check>' "$log_file"

reset
mkdir -p "$fixture/legacy-taps"
if NIX_CONFIG_TEST_TAPS_DIR="$fixture/legacy-taps" NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'legacy mutable Taps directory unexpectedly passed preflight'
fi
assert_contains 'pinned-brew <--version>' "$log_file"
assert_contains 'pinned-brew <info> <--json=v2> <--formula> <--> <openssl@3>' "$log_file"
assert_not_contains 'pinned-brew <bundle>' "$log_file"

reset
if FAKE_BREW_INFO_FAIL_NAME=openssl@3 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'parser compatibility failure unexpectedly succeeded'
fi
assert_not_contains 'pinned-brew <bundle> <check>' "$log_file"

reset
if FAKE_BREW_VERSION_OUTPUT='Homebrew 6.0.14' NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'wrong pinned Homebrew version unexpectedly succeeded'
fi
assert_not_contains 'pinned-brew <info> <--json=v2> <--formula>' "$log_file"

reset
FAKE_EXPECTED_BREW_VERSION=6.0.16 \
FAKE_BREW_VERSION_OUTPUT='Homebrew 6.0.16' \
FAKE_BREW_CHECK_STATUS=1 \
FAKE_BREW_CLEANUP_STATUS=0 \
NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null
assert_contains 'pinned-brew <--version>' "$log_file"
assert_contains 'pinned-brew <info> <--json=v2> <--formula> <--> <openssl@3>' "$log_file"

# Every name is validated before any of them reaches brew.
reset
if FAKE_FORMULA_LIST='valid-formula
bad formula' NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'malformed installed formula name unexpectedly passed preflight'
fi
assert_not_contains '<valid-formula>' "$log_file"
assert_not_contains '<bad formula>' "$log_file"
for name in ../evil a/../b a/./b a//b --force; do
  reset
  if FAKE_FORMULA_LIST=$name NIX_CONFIG_TEST_SYSTEM=Darwin "$preflight" >/dev/null 2>&1; then
    fail "installed formula name $name unexpectedly passed preflight"
  fi
  assert_not_contains "<$name>" "$log_file"
done

reset
if FAKE_BREW_CASK_LIST_STATUS=17 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'installed cask list failure unexpectedly passed preflight'
fi
assert_not_contains 'pinned-brew <bundle> <check>' "$log_file"

reset
if FAKE_BREW_BUNDLE_LIST_STATUS=19 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$preflight" >/dev/null 2>&1; then
  fail 'Brewfile parser failure unexpectedly passed preflight'
fi
assert_not_contains 'pinned-brew <list> <--formula>' "$log_file"

# The tap/disabled-package check runs on the Brewfile and blocks the apply.
reset
if FAKE_BREW_TAP_CHECK_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >/dev/null 2>&1; then
  fail 'formula tap conflict or disabled package unexpectedly passed preflight'
fi
assert_contains 'pinned-brew <ruby> <-e>' "$log_file"
assert_matches '> <--> <[^>]*/Brewfile>$' "$log_file"
assert_not_contains 'pinned-brew <bundle> <check>' "$log_file"
assert_not_contains 'sudo' "$log_file"

# An empty or foreign Brewfile would mark every installed package for removal,
# and the retained casks and Nix-owned tools are fixed boundaries.
for mode in empty missing-header missing-chatgpt missing-minutes nix-owned-mas; do
  reset
  preflight_status=0
  FAKE_BREWFILE_MODE=$mode NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$preflight" >/dev/null 2>&1 || preflight_status=$?
  [[ "$preflight_status" == 2 ]] || fail "Brewfile mode $mode returned $preflight_status instead of 2"
  assert_contains '#darwinConfigurations.macos.config.homebrew.brewfile>' "$log_file"
  assert_not_contains 'pinned-brew <bundle>' "$log_file"
done

# Unusable build results never reach brew.
for brew_out in '' "$fake_homebrew"$'\n'"$fake_homebrew" "$fixture/no-brew"; do
  reset
  preflight_status=0
  FAKE_HOMEBREW_PREFLIGHT_OUT=$brew_out NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$preflight" >/dev/null 2>&1 || preflight_status=$?
  [[ "$preflight_status" == 2 ]] || fail "invalid homebrew-preflight output returned $preflight_status instead of 2"
  assert_not_contains 'pinned-brew' "$log_file"
done

# A snapshot outside the store is not immutable, and a directory that is no
# flake checkout would be copied into the store unfiltered.
for helper in "$preflight" "$apply"; do
  reset
  if FAKE_STORE_PATH="$fake_repo" NIX_CONFIG_TEST_SYSTEM=Linux "$helper" >/dev/null 2>&1; then
    fail 'snapshot outside the Nix store unexpectedly accepted'
  fi
  assert_not_contains '<check>' "$log_file"
done
reset
if NIX_CONFIG_TEST_SYSTEM=Linux "$preflight" --snapshot "path:$fake_repo" >/dev/null 2>&1; then
  fail 'mutable --snapshot unexpectedly accepted'
fi
mkdir -p "$fixture/no-git" "$fixture/no-flake/.git"
cp "$fake_repo/flake.nix" "$fake_repo/flake.lock" "$fixture/no-git/"
for bad_repo in "$fixture/no-git" "$fixture/no-flake"; do
  for helper in "$update" "$preflight" "$apply"; do
    helper_status=0
    NIX_CONFIG_REPO=$bad_repo NIX_CONFIG_TEST_SYSTEM=Linux "$helper" >/dev/null 2>&1 || helper_status=$?
    [[ "$helper_status" == 2 ]] || fail "$helper returned $helper_status instead of 2 for $bad_repo"
  done
done
[[ ! -s "$log_file" ]] || fail 'a rejected source still reached nix'

reset
NIX_CONFIG_TEST_SYSTEM=Linux "$apply" >/dev/null
assert_contains "nix <run> <$fake_flake_ref#home-manager> <--> <switch> <--flake> <$fake_flake_ref#default>" "$log_file"
assert_not_contains 'nix-collect-garbage' "$log_file"
assert_not_contains 'nixpkgs#home-manager' "$log_file"
assert_matches "^nix <build> <--out-link> <$new_generation> <--no-update-lock-file> <$fake_flake_ref#homeConfigurations\.default\.activationPackage>$" "$log_file"
assert_contains "dix <diff> <$NIX_CONFIG_TEST_RUNNING_GENERATION>" "$log_file"
assert_not_contains 'brew' "$log_file"

# An empty cleanup preview removes nothing before the switch, and the
# activation checks run without touching the system profile first. They
# run activate itself in check mode, not `darwin-rebuild check`, whose
# checkActivation the `env -i` line of activate would drop.
reset
NIX_CONFIG_TEST_SYSTEM=Darwin "$apply" >/dev/null
assert_matches "^nix <build> <--out-link> <$fixture/tmp/nix-config-apply\.[^/>]*/source> </nix/store/test-source>$" "$log_file"
assert_matches "^nix <build> <--out-link> <$fixture/tmp/nix-config-apply\.[^/>]*/homebrew-preflight> " "$log_file"
assert_matches "^nix <build> <--out-link> <$fixture/tmp/nix-config-apply\.[^/>]*/system> <--print-out-paths> <--no-update-lock-file> <$fake_flake_ref#darwinConfigurations\.macos\.system>$" "$log_file"
assert_contains "sudo <--> </usr/bin/env> <-i> <checkActivation=1> <$BASH> <$fake_system/activate>" "$log_file"
assert_contains 'activate checkActivation=1 HOME=unset' "$log_file"
assert_not_contains '<--> <check>' "$log_file"
assert_contains "sudo <--> <$fake_bin/nix> <run> <$fake_flake_ref#darwin-rebuild> <--> <switch> <--flake> <$fake_flake_ref#macos>" "$log_file"
assert_before 'activate checkActivation=1' '#darwin-rebuild> <--> <switch>' "$log_file"
assert_contains "nix <run> <$fake_flake_ref#darwin-rebuild> <--> <switch> <--flake> <$fake_flake_ref#macos>" "$log_file"
assert_not_contains '<--force>' "$log_file"
assert_not_contains 'nix-collect-garbage' "$log_file"
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'apply left temporary files behind'

# A failed activation check stops before switch moves the system profile.
reset
printf '2\n' >"$fixture/activate-status"
apply_status=0
NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >/dev/null 2>"$fixture/check.err" || apply_status=$?
[[ "$apply_status" == 2 ]] || fail "failed activation check returned $apply_status instead of 2"
assert_contains 'system profile is unchanged' "$fixture/check.err"
assert_contains 'activate checkActivation=1' "$log_file"
assert_not_contains '<switch>' "$log_file"
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'apply left temporary files behind'

# Exit 3 is reserved for a pending cleanup approval, so neither the activation
# check, the switch nor a failing brew may pass its own 3 on.
reset
printf '3\n' >"$fixture/activate-status"
apply_status=0
NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >/dev/null 2>"$fixture/check.err" || apply_status=$?
[[ "$apply_status" == 2 ]] || fail "activation check status 3 returned $apply_status instead of 2"
assert_contains 'system profile is unchanged' "$fixture/check.err"
assert_not_contains '<switch>' "$log_file"
for system in Darwin Linux; do
  reset
  apply_status=0
  FAKE_SWITCH_STATUS=3 NIX_CONFIG_TEST_SYSTEM=$system \
    "$apply" --gc >/dev/null 2>&1 || apply_status=$?
  [[ "$apply_status" == 2 ]] || fail "$system switch status 3 returned $apply_status instead of 2"
  assert_contains '<switch>' "$log_file"
  assert_not_contains 'nix-collect-garbage' "$log_file"
done
# A signal ends apply only after the running switch, which still needs the
# snapshot's GC root in the work directory, and before the collection.
for signal in HUP:129 TERM:143; do
  reset
  apply_status=0
  FAKE_SWITCH_SIGNAL=${signal%:*} NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$apply" --gc >/dev/null 2>&1 || apply_status=$?
  [[ "$apply_status" == "${signal#*:}" ]] || fail "apply ended by $signal returned $apply_status"
  assert_contains 'switch sees 1 work dirs' "$log_file"
  assert_not_contains 'nix-collect-garbage' "$log_file"
done
for failure in FAKE_BREW_VERSION_STATUS FAKE_BREW_TAP_CHECK_STATUS FAKE_BREW_CASK_LIST_STATUS \
  FAKE_BREW_CHECK_STATUS FAKE_BREW_CLEANUP_STATUS; do
  reset
  update_status=0
  env "$failure=3" NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$update" homebrew >/dev/null 2>"$fixture/update.err" || update_status=$?
  [[ "$update_status" == 2 ]] || fail "$failure=3 returned $update_status instead of 2"
  assert_contains 'preflight failed' "$fixture/update.err"
  assert_not_contains '--accept-zap' "$fixture/update.err"
done
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'a failed run left temporary files behind'

# activate must still start with the `env -i` line the check mode relies on.
reset
cp "$fake_system/activate" "$fixture/activate.orig"
printf '#!/bin/bash\nexit 0\n' >"$fake_system/activate"
apply_status=0
NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >/dev/null 2>"$fixture/check.err" || apply_status=$?
mv "$fixture/activate.orig" "$fake_system/activate"
[[ "$apply_status" == 2 ]] || fail "unexpected activate interpreter returned $apply_status instead of 2"
assert_contains 'unexpected first line' "$fixture/check.err"
assert_not_contains 'sudo' "$log_file"

# A failed snapshot capture must never fall back to evaluating the checkout.
reset
if FAKE_PREFETCH_STATUS=7 NIX_CONFIG_TEST_SYSTEM=Linux \
  "$apply" >/dev/null 2>&1; then
  fail 'apply continued after snapshot capture failed'
fi
assert_not_contains '<check>' "$log_file"
assert_not_contains '<run>' "$log_file"

# Nor may it continue with a snapshot it could not protect from GC.
reset
if FAKE_ROOT_STATUS=9 NIX_CONFIG_TEST_SYSTEM=Linux \
  "$apply" >/dev/null 2>&1; then
  fail 'apply continued without a GC root for its snapshot'
fi
assert_not_contains '<check>' "$log_file"
assert_not_contains '<run>' "$log_file"

# Approval must match the actual cleanup list and checked source snapshot.
reset
if FAKE_CLEANUP_OLD_VERSIONS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >"$fixture/old-versions.out" 2>"$fixture/old-versions.err"; then
  fail 'zero-exit preview with old-version removals unexpectedly applied'
fi
assert_not_contains 'Cleanup preview is empty.' "$fixture/old-versions.out"
assert_not_contains 'sudo' "$log_file"
assert_not_contains '<--force>' "$log_file"
old_versions_approval=$(sed -n 's/.*--accept-zap \([a-f0-9]*\)$/\1/p' "$fixture/old-versions.err")
[[ ${#old_versions_approval} == 64 ]] || fail 'missing old-version cleanup approval token'
reset
FAKE_CLEANUP_OLD_VERSIONS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$old_versions_approval" >/dev/null
assert_before 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--force>' 'sudo' "$log_file"

reset
apply_status=0
FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" >"$fixture/zap.out" 2>"$fixture/zap.err" || apply_status=$?
[[ "$apply_status" == 3 ]] || fail "unapproved cleanup returned $apply_status instead of 3"
assert_not_contains 'sudo' "$log_file"
assert_not_contains '<--force>' "$log_file"
# Run from a checkout, the hint names that checkout's apply helper, not an
# older installed one.
expected_helper=$(printf '%q' "$repo_root/config/nix-config/nix-config-apply")
assert_contains "After review, run: $expected_helper --accept-zap " "$fixture/zap.err"
approval=$(sed -n 's/.*--accept-zap \([a-f0-9]*\)$/\1/p' "$fixture/zap.err")
[[ ${#approval} == 64 ]] || fail 'missing approval token'

# The approved list is removed by apply itself, with the pinned brew and the
# checked Brewfile, verified, and only then is the system switched.
reset
FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null <<<y
assert_not_contains 'cleanup preview read' "$log_file"
assert_matches "^pinned-brew <bundle> <cleanup> <--all> <--zap> <--force> <--file=$fixture/tmp/nix-config-apply\.[^/>]*/Brewfile>$" "$log_file"
assert_before 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--force>' 'sudo' "$log_file"
assert_before 'activate checkActivation=1' '#darwin-rebuild> <--> <switch>' "$log_file"
# The system is built before anything is removed, so a failed build leaves the
# approved packages installed.
assert_before '/system> <--print-out-paths> <--no-update-lock-file>' 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--force>' "$log_file"
assert_count 2 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--file=' "$log_file"
assert_count 1 '<--force>' "$log_file"
assert_not_contains 'live-brew' "$log_file"
assert_contains "nix <run> <$fake_flake_ref#darwin-rebuild>" "$log_file"
[[ -z "$(ls -A "$fixture/tmp")" ]] || fail 'apply left temporary files behind'

# Bundle ignores failed uninstalls; leftovers stop apply before the switch.
reset
if FAKE_CLEANUP_LEAVES_ITEMS=1 FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null 2>"$fixture/zap.err"; then
  fail 'incomplete cleanup unexpectedly continued to the switch'
fi
assert_contains 'did not complete' "$fixture/zap.err"
assert_contains '<--force>' "$log_file"
assert_not_contains 'sudo' "$log_file"

# So does a re-check that fails without naming what is left.
reset
apply_status=0
FAKE_REMAINING_STATUS=1 FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null 2>"$fixture/zap.err" || apply_status=$?
[[ "$apply_status" == 2 ]] || fail "failed cleanup re-check returned $apply_status instead of 2"
assert_contains 'did not complete' "$fixture/zap.err"
assert_not_contains 'sudo' "$log_file"

# A failed or ambiguous system build removes nothing.
for system_out in '' "$fake_system"$'\n'"$fake_system" "$fixture/no-system"; do
  reset
  apply_status=0
  FAKE_DARWIN_SYSTEM_OUT=$system_out FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$apply" --accept-zap "$approval" >/dev/null 2>&1 || apply_status=$?
  [[ "$apply_status" == 2 ]] || fail "invalid system build returned $apply_status instead of 2"
  assert_not_contains '<--force>' "$log_file"
  assert_not_contains 'sudo' "$log_file"
done

# A failing forced run still gets the re-check and stops with exit 2.
reset
apply_status=0
FAKE_FORCE_CLEANUP_STATUS=1 FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null 2>"$fixture/zap.err" || apply_status=$?
[[ "$apply_status" == 2 ]] || fail "failed forced cleanup returned $apply_status instead of 2"
assert_contains 'the forced cleanup exited with status 1' "$fixture/zap.err"
assert_contains 'did not complete' "$fixture/zap.err"
assert_count 2 'pinned-brew <bundle> <cleanup> <--all> <--zap> <--file=' "$log_file"
assert_not_contains 'sudo' "$log_file"

# Only the prefix owner removes packages, never root or another user.
foreign_prefix=/
if [[ -O / ]]; then
  foreign_prefix="$fixture/foreign-prefix"
  mkdir "$foreign_prefix"
  chown 65534 "$foreign_prefix" 2>/dev/null || foreign_prefix="$fixture/not-the-prefix"
fi
for prefix in "$fixture/not-the-prefix" "$foreign_prefix"; do
  reset
  if NIX_CONFIG_TEST_HOMEBREW_PREFIX=$prefix FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
    "$apply" --accept-zap "$approval" >/dev/null 2>"$fixture/zap.err"; then
    fail 'cleanup ran without owning the Homebrew prefix'
  fi
  assert_contains 'owner of' "$fixture/zap.err"
  assert_not_contains '<--force>' "$log_file"
  assert_not_contains 'sudo' "$log_file"
done

reset
if FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$(printf '%064d' 0)" >/dev/null 2>&1; then
  fail 'wrong cleanup token unexpectedly applied'
fi
assert_not_contains 'sudo' "$log_file"
assert_not_contains '<--force>' "$log_file"

# Previously approved removals do not authorize a different list or source.
reset
if FAKE_CLEANUP_ITEM=another-app FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null 2>&1; then
  fail 'changed cleanup list reused an old approval'
fi
assert_not_contains 'sudo' "$log_file"
assert_not_contains '<--force>' "$log_file"
touch "$fake_repo/mutated"
if FAKE_BREW_CLEANUP_STATUS=1 NIX_CONFIG_TEST_SYSTEM=Darwin \
  "$apply" --accept-zap "$approval" >/dev/null 2>&1; then
  fail 'changed snapshot reused an old approval'
fi
rm "$fake_repo/mutated"
assert_not_contains 'sudo' "$log_file"
assert_not_contains '<--force>' "$log_file"

# One captured source is used even if the checkout changes during preflight.
reset
FAKE_MUTATE_REPO=1 NIX_CONFIG_TEST_SYSTEM=Linux \
  "$apply" --gc >/dev/null
assert_contains "<$fake_flake_ref#home-manager>" "$log_file"
assert_contains 'nix-collect-garbage' "$log_file"
[[ $(grep -c '<prefetch>' "$log_file") == 1 ]] || fail 'apply captured more than one source'
assert_contains "<$fake_git_ref>" "$log_file"
rm "$fake_repo/mutated"

# A clean checkout labels the snapshot with its commit; junk is rejected.
clean_rev=$(printf '%040d' 1)
reset
FAKE_SNAPSHOT_REV=$clean_rev NIX_CONFIG_TEST_SYSTEM=Linux \
  "$apply" >/dev/null
assert_contains "nix <flake> <check> <--no-update-lock-file> <$fake_flake_ref?rev=$clean_rev>" "$log_file"
assert_contains "nix <run> <$fake_flake_ref?rev=$clean_rev#home-manager> <--> <switch> <--flake> <$fake_flake_ref?rev=$clean_rev#default>" "$log_file"
reset
if FAKE_SNAPSHOT_REV=not-a-commit NIX_CONFIG_TEST_SYSTEM=Linux \
  "$apply" >/dev/null 2>&1; then
  fail 'malformed snapshot revision unexpectedly accepted'
fi
assert_not_contains '<check>' "$log_file"
assert_not_contains '<run>' "$log_file"

printf 'nix-config helper tests passed\n'
