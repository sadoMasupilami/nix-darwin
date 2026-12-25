#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/work-inbox-tests.XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
fixture=$(cd -- "$fixture" && pwd -P)

fake_bin="$fixture/bin"
log_file="$fixture/commands.log"
answers="$fixture/answers"
export HOME="$fixture/home"
glab_config="$HOME/.config/glab-cli/config.yml"
gh_config="$HOME/.config/gh/hosts.yml"
mkdir -p "$fake_bin" "$answers" "$(dirname "$glab_config")" "$(dirname "$gh_config")"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local needle=$1
  local file=$2
  grep -Fq -- "$needle" "$file" || fail "missing '$needle' in $file: $(cat "$file")"
}

assert_not_contains() {
  local needle=$1
  local file=$2
  if grep -Fq -- "$needle" "$file"; then
    fail "unexpected '$needle' in $file: $(cat "$file")"
  fi
}

assert_equals() {
  [[ "$1" == "$2" ]] || fail "$3: expected '$1', got '$2'"
}

# Fakes are created at runtime, after any patchShebangs, and the Linux sandbox
# has no /usr/bin/env, so they use the interpreter running this test.
write_fake() {
  { printf '#!%s\n' "$BASH"; cat; } >"$1"
  chmod +x "$1"
}

# glab and gh answer from $FAKE_ANSWERS/HOST.CALL.json, where CALL is graphql or
# issues. HOST.CALL.sh, if present, runs instead. Nothing goes over the network.
for tool in glab gh; do
  write_fake "$fake_bin/$tool" <<'EOS'
tool=${0##*/}
[[ "$1" == api ]] || exit 64
host='' call='' previous=''
for arg in "$@"; do
  [[ "$previous" == --hostname ]] && host=$arg
  case "$arg" in
    graphql) call=graphql ;;
    issues\?*) call=issues ;;
  esac
  previous=$arg
done
printf '%s %s %s token=%s dir=%s\n' "$tool" "$host" "$call" "${GITLAB_TOKEN:-}" "$PWD" >>"$FAKE_COMMAND_LOG"
answer="$FAKE_ANSWERS/$host.$call"
if [[ -f "$answer.sh" ]]; then source "$answer.sh"; exit; fi
cat "$answer.json"
EOS
done

# Stands in for yq-go: the fixture configs are JSON, which is valid YAML, and
# the script only uses expressions that jq understands as well.
write_fake "$fake_bin/yq" <<'EOS'
[[ "$1" == -o=json ]] || exit 64
exec jq "$2" "$3"
EOS

write_fake "$fake_bin/browser" <<'EOS'
printf '%s\n' "$1" >>"$FAKE_BROWSER_LOG"
EOS

# Picks the lines that contain $FAKE_PICK, like a user of fzf would.
write_fake "$fake_bin/fzf" <<'EOS'
grep -E -- "$FAKE_PICK" || exit 130
EOS

# Isolated Git: no user or system config, a fixed identity for the fixtures.
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL="$fixture/gitconfig"
git config --global user.name 'work-inbox test'
git config --global user.email 'work-inbox@example.test'
git config --global init.defaultBranch main
export PATH="$fake_bin:$PATH"
export BROWSER="$fake_bin/browser"
export FAKE_COMMAND_LOG=$log_file
export FAKE_ANSWERS=$answers
export FAKE_BROWSER_LOG="$fixture/browser.log"
export WORK_INBOX_RETRY_DELAY=0
unset GITLAB_HOST GLAB_CONFIG_DIR GH_CONFIG_DIR XDG_CONFIG_HOME GH_TOKEN GITHUB_TOKEN NO_COLOR

# Invoke through $BASH: the script's own shebang may not be patched here.
work_inbox() {
  "$BASH" "$repo_root/config/work-inbox/work-inbox" "$@"
}

# Prints "KIND REF: REASONS" for every item of the JSON in $fixture/out.
summary() {
  jq -r '.items[] | "\(.kind) \(.ref): \(.reasons | join(", "))"' "$fixture/out"
}

# Removes the scripted answers, so the JSON files answer again.
reset_answers() {
  rm -- "${answers:?}"/*.sh
}

# --- Fixtures ---------------------------------------------------------------

cat >"$glab_config" <<'EOF'
{
  "hosts": {
    "gitlab.com": { "token": null, "api_protocol": "https" },
    "one.example.test": { "token": "x", "user": "me" },
    "two.example.test": { "token": "x", "user": "me", "is_oauth2": "true" },
    "three.example.test": { "token": "x", "user": "me", "is_oauth2": "true" }
  }
}
EOF
echo '{ "github.com": { "user": "me" } }' >"$gh_config"

# Merge requests are given as differences from one that is ready to merge.
gitlab_answer() {
  jq '
    def mr: {
      title: "Title \(.iid)", webUrl: "https://one.example.test/g/p/-/merge_requests/\(.iid)",
      updatedAt: "2026-12-0\(.iid % 9 + 1)T10:00:00Z", draft: false, conflicts: false,
      detailedMergeStatus: "MERGEABLE", autoMergeEnabled: false, reference: "g/p!\(.iid)",
      resolvableDiscussionsCount: 0, resolvedDiscussionsCount: 0, project: { archived: false },
      author: { username: "me" }, headPipeline: { status: "SUCCESS" },
      userPermissions: { canMerge: true }, reviewers: { nodes: [] }
    } + .;
    def list: { pageInfo: { hasNextPage: false }, nodes: map(mr) };
    { data: { currentUser: {
      username: "me",
      reviewRequestedMergeRequests: (.review // [] | list),
      authoredMergeRequests: (.authored // [] | list),
      assignedMergeRequests: (.assigned // [] | list)
    } } }'
}
reviewer() {
  printf '{ "username": "%s", "mergeRequestInteraction": { "reviewState": "%s", "approved": %s } }' "$@"
}

gitlab_answer >"$answers/one.example.test.graphql.json" <<EOF
{
  "review": [
    { "iid": 1, "author": { "username": "anna" }, "reviewers": { "nodes": [$(reviewer me UNREVIEWED false)] } },
    { "iid": 2, "author": { "username": "anna" }, "reviewers": { "nodes": [$(reviewer me APPROVED true)] } },
    { "iid": 3, "author": { "username": "anna" }, "reviewers": { "nodes": [$(reviewer me REVIEWED false)] } },
    { "iid": 4, "author": { "username": "anna" }, "draft": true, "reviewers": { "nodes": [$(reviewer me UNREVIEWED false)] } },
    { "iid": 5, "author": { "username": "anna" }, "project": { "archived": true }, "reviewers": { "nodes": [$(reviewer me UNREVIEWED false)] } }
  ],
  "authored": [
    { "iid": 10, "headPipeline": { "status": "FAILED" }, "detailedMergeStatus": "CI_MUST_PASS" },
    { "iid": 11, "conflicts": true, "detailedMergeStatus": "CONFLICT", "resolvableDiscussionsCount": 3, "resolvedDiscussionsCount": 1 },
    { "iid": 12 },
    { "iid": 13, "reviewers": { "nodes": [$(reviewer bert UNREVIEWED false)] } },
    { "iid": 14, "autoMergeEnabled": true, "detailedMergeStatus": "CI_STILL_RUNNING", "headPipeline": { "status": "RUNNING" } },
    { "iid": 15, "draft": true, "detailedMergeStatus": "DRAFT_STATUS" },
    { "iid": 16, "detailedMergeStatus": "NOT_APPROVED", "headPipeline": null },
    { "iid": 17, "userPermissions": { "canMerge": false } },
    { "iid": 18, "reviewers": { "nodes": [$(reviewer bert REQUESTED_CHANGES false)] } }
  ],
  "assigned": [
    { "iid": 12 },
    { "iid": 19, "author": { "username": "renovate" }, "title": "Update \u001b[31mred\u001b]8;; \u202etxt\nnext" }
  ]
}
EOF
cat >"$answers/one.example.test.issues.json" <<'EOF'
[
  { "title": "Later", "web_url": "https://one.example.test/g/p/-/issues/1", "references": { "full": "g/p#1" }, "updated_at": "2026-12-20T12:00:00.123+02:00", "due_date": null, "author": { "username": "anna" } },
  { "title": "Older", "web_url": "https://one.example.test/g/p/-/issues/2", "references": { "full": "g/p#2" }, "updated_at": "2026-11-01T12:00:00.123Z", "due_date": null, "author": { "username": "anna" } }
]
[
  { "title": "Due", "web_url": "https://one.example.test/g/p/-/issues/3", "references": { "full": "g/p#3" }, "updated_at": "2026-10-01T12:00:00.123Z", "due_date": "2026-12-31", "author": { "username": "anna" } }
]
EOF
for host in two three; do
  echo '{}' | gitlab_answer >"$answers/$host.example.test.graphql.json"
  echo '[]' >"$answers/$host.example.test.issues.json"
done

github_answer() {
  jq '
    def base: {
      title: "Title \(.number)", url: "https://github.com/o/r/pull/\(.number)", updatedAt: "2026-12-01T09:00:00Z",
      author: { login: "me" }, repository: { nameWithOwner: "o/r", viewerPermission: "ADMIN" }
    };
    def pr: base + {
      isDraft: false, isInMergeQueue: false, mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: null,
      autoMergeRequest: null, commits: { nodes: [{ commit: { statusCheckRollup: { state: "SUCCESS" } } }] },
      latestReviews: { nodes: [] }, reviewRequests: { nodes: [] }, reviewThreads: { nodes: [] }
    } + .;
    def list(f): { pageInfo: { hasNextPage: false }, nodes: map(if . == null then . else f end) };
    { data: {
      viewer: { login: "me" },
      review: (.review // [] | list(pr)),
      authored: (.authored // [] | list(pr)),
      assigned: (.assigned // [] | list(pr)),
      issues: (.issues // [] | list(base + .))
    } }'
}
dependabot_pr='{
  "number": 1, "author": { "login": "dependabot" }, "mergeStateStatus": "UNSTABLE",
  "commits": { "nodes": [{ "commit": { "statusCheckRollup": { "state": "FAILURE" } } }] },
  "reviewRequests": { "nodes": [{ "requestedReviewer": { "login": "me" } }] }
}'
github_answer >"$fixture/github.json" <<EOF
{
  "review": [$dependabot_pr, null],
  "authored": [
    { "number": 2, "commits": { "nodes": [{ "commit": { "statusCheckRollup": null } }] } },
    { "number": 3, "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY", "reviewThreads": { "nodes": [{ "isResolved": true }, { "isResolved": false }] } },
    { "number": 4, "latestReviews": { "nodes": [{ "state": "CHANGES_REQUESTED" }] }, "mergeStateStatus": "BLOCKED" },
    { "number": 5, "reviewRequests": { "nodes": [{ "requestedReviewer": {} }] } },
    { "number": 6, "mergeStateStatus": "BLOCKED", "reviewDecision": "REVIEW_REQUIRED" },
    { "number": 7, "repository": { "nameWithOwner": "up/stream", "viewerPermission": "READ" } }
  ],
  "assigned": [$dependabot_pr],
  "issues": [{ "number": 8, "url": "https://github.com/o/r/issues/8" }]
}
EOF
cp "$fixture/github.json" "$answers/github.com.graphql.json"

# --- Ranking and reasons ----------------------------------------------------

# A token in the environment belongs to one instance and must not reach others.
: >"$log_file"
GITLAB_TOKEN=secret work_inbox -a -j >"$fixture/out" 2>"$fixture/err" || fail "a complete run failed: $(cat "$fixture/err")"
[[ ! -s "$fixture/err" ]] || fail "unexpected warnings: $(cat "$fixture/err")"
summary | sed 's/: $//' >"$fixture/summary"
cat >"$fixture/expected" <<'EOF'
review o/r#1: checks failed
review g/p!1
fix o/r#3: conflicts, 1 open thread
fix o/r#4: changes requested
fix o/r#6: needs approval, but has no reviewer
fix g/p!18: changes requested
fix g/p!10: pipeline failed
fix g/p!11: conflicts, 2 open threads
fix g/p!16: needs approval, but has no reviewer
merge o/r#2
merge g/p!19
merge g/p!12
draft g/p!15
issue g/p#3: due 2026-12-31
issue g/p#1
issue o/r#8
issue g/p#2
waiting o/r#5: review pending
waiting up/stream#7: someone else has to merge
waiting g/p!13: review pending
waiting g/p!4: still a draft
waiting g/p!14: merges automatically
waiting g/p!17: someone else has to merge
EOF
diff -u "$fixture/expected" "$fixture/summary" || fail 'unexpected ranking'
assert_equals 6 "$(jq .waiting_on_others "$fixture/out")" 'requests waiting on others'
assert_equals 2026-12-20T10:00:00Z "$(jq -r '.items[] | select(.ref == "g/p#1").updated_at' "$fixture/out")" 'time with an offset'

assert_not_contains secret "$log_file"
assert_not_contains 'glab gitlab.com' "$log_file"
assert_not_contains "dir=$PWD" "$log_file"
assert_contains 'glab one.example.test issues' "$log_file"
assert_contains 'gh github.com graphql' "$log_file"

# Titles come from other people: no escape sequence, newline or bidi override
# may reach the terminal.
assert_equals 'Update  [31mred ]8;;  txt next' "$(jq -r '.items[] | select(.ref == "g/p!19").title' "$fixture/out")" 'cleaned title'

# The plain list prints URLs and hides what waits on others.
work_inbox >"$fixture/out" 2>"$fixture/err"
assert_contains 'Review requested (2)' "$fixture/out"
assert_contains 'https://one.example.test/g/p/-/merge_requests/1' "$fixture/out"
assert_not_contains 'g/p!13' "$fixture/out"
assert_contains '6 more waiting on others, -a shows them' "$fixture/out"
if grep -q $'\x1b' "$fixture/out"; then fail 'escape sequences in piped output'; fi

# --- Hosts with OAuth logins take turns --------------------------------------

# glab rewrites its config when it refreshes such a token. A lock directory
# shows whether two of these hosts were ever asked at the same time.
for host in two three; do
  for call in graphql issues; do
    cat >"$answers/$host.example.test.$call.sh" <<'EOS'
mkdir "$FAKE_ANSWERS/lock" || { echo overlap >>"$FAKE_COMMAND_LOG"; exit 1; }
sleep 0.2
rmdir "$FAKE_ANSWERS/lock"
cat "$answer.json"
EOS
  done
done
: >"$log_file"
work_inbox -j >"$fixture/out" 2>"$fixture/err" || fail "OAuth hosts failed: $(cat "$fixture/err")"
assert_not_contains overlap "$log_file"
assert_contains 'glab two.example.test issues' "$log_file"
assert_contains 'glab three.example.test issues' "$log_file"
reset_answers

# --- Failures leave the rest intact -----------------------------------------

expect_failure() {
  local status=0
  work_inbox "$@" >"$fixture/out" 2>"$fixture/err" || status=$?
  assert_equals 1 "$status" 'exit status with a failed source'
}

# One host hangs, one rejects the token, one is not logged in.
echo 'exec sleep 30' >"$answers/one.example.test.graphql.sh"
cat >"$answers/two.example.test.graphql.sh" <<'EOS'
printf '\n   \e[31mERROR\e[0m  \n\n  401 Unauthorized\n\n' >&2
exit 1
EOS
echo '{ "data": { "currentUser": null } }' >"$answers/three.example.test.graphql.json"
: >"$log_file"
WORK_INBOX_TIMEOUT=1 expect_failure
assert_contains '⚠ one.example.test: no answer in time' "$fixture/err"
assert_contains '⚠ two.example.test: 401 Unauthorized' "$fixture/err"
assert_contains '⚠ three.example.test: not logged in, run: glab auth login --hostname three.example.test' "$fixture/err"
assert_contains 'o/r#1' "$fixture/out"
# The second call would only repeat the failure.
assert_not_contains issues "$log_file"
WORK_INBOX_TIMEOUT=1 expect_failure -j
assert_equals 3 "$(jq '.failures | length' "$fixture/out")" 'failures in the JSON'
reset_answers

# A login page instead of JSON, and issues that fail after the merge requests
# worked: those are still listed.
echo '<html>Sign in</html>' >"$answers/three.example.test.graphql.json"
echo 'echo "502 Bad Gateway" >&2; exit 1' >"$answers/one.example.test.issues.sh"
expect_failure
assert_contains '⚠ three.example.test: unreadable answer' "$fixture/err"
assert_contains '⚠ one.example.test: 502 Bad Gateway' "$fixture/err"
assert_contains 'g/p!12' "$fixture/out"
reset_answers
echo '{}' | gitlab_answer >"$answers/three.example.test.graphql.json"

# GitHub reports an organization that wants a new SSO login next to the data,
# and gh then exits with 1. A list with more pages is mentioned.
jq '. + { errors: [{ message: "Resource protected by organization SAML enforcement." }] }
  | .data.authored.pageInfo.hasNextPage = true' "$fixture/github.json" >"$answers/github.com.graphql.json"
# shellcheck disable=SC2016 # expands in the fake
echo 'cat "$answer.json"; echo "gh: Resource protected" >&2; exit 1' >"$answers/github.com.graphql.sh"
expect_failure
assert_contains '⚠ github.com: Resource protected by organization SAML enforcement.' "$fixture/err"
assert_contains '⚠ github.com: more than 50 results in one list' "$fixture/err"
assert_contains 'o/r#2' "$fixture/out"
reset_answers

# GitHub is asked again while it still computes whether requests can be merged.
jq '.data.authored.nodes[0] += { mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN" }' \
  "$fixture/github.json" >"$answers/github.com.graphql.json"
cat >"$answers/github.com.graphql.sh" <<EOF
if [[ -e "$fixture/asked" ]]; then cat "$fixture/github.json"; else cat "\$answer.json"; fi
touch "$fixture/asked"
EOF
work_inbox -j >"$fixture/out" 2>"$fixture/err" || fail 'the second question to GitHub failed'
summary >"$fixture/summary"
assert_contains 'merge o/r#2' "$fixture/summary"
reset_answers
cp "$fixture/github.json" "$answers/github.com.graphql.json"

# Without any login both services are named.
mv "$HOME/.config" "$fixture/config-backup"
expect_failure
assert_contains '⚠ GitLab: not logged in, run: glab auth login' "$fixture/err"
assert_contains '⚠ GitHub: not logged in, run: gh auth login' "$fixture/err"
assert_contains 'Nothing is waiting for you.' "$fixture/out"
mv "$fixture/config-backup" "$HOME/.config"

# --- Local clones -----------------------------------------------------------

make_clone() {
  git init --quiet --bare "$fixture/remotes/$1.git"
  git clone --quiet "$fixture/remotes/$1.git" "$HOME/$1" 2>/dev/null
  echo tracked >"$HOME/$1/tracked"
  git -C "$HOME/$1" add tracked
  git -C "$HOME/$1" commit --quiet -m initial
  git -C "$HOME/$1" push --quiet origin HEAD
}
make_clone work/clean
make_clone work/group/dirty
echo change >"$HOME/work/group/dirty/new file"
make_clone work/group/ahead
git -C "$HOME/work/group/ahead" commit --quiet --allow-empty -m second
git -C "$HOME/work/group/ahead" switch --quiet -c topic
git -C "$HOME/work/group/ahead" commit --quiet --allow-empty -m third
# A worktree shares the branches of its clone: only its files are its own.
git -C "$HOME/work/group/ahead" worktree add --quiet "$HOME/work/a-worktree" -b tree
echo change >"$HOME/work/a-worktree/file"
# A branch deleted on the remote after its merge is not unpushed work.
make_clone work/merged
git -C "$HOME/work/merged" switch --quiet -c shipped
git -C "$HOME/work/merged" commit --quiet --allow-empty -m feature
git -C "$HOME/work/merged" push --quiet -u origin shipped
git -C "$HOME/work/merged" push --quiet origin --delete shipped
# Without a remote nothing can be pushed; clones inside clones are not searched.
git init --quiet "$HOME/work/no-remote"
git -C "$HOME/work/no-remote" commit --quiet --allow-empty -m initial
make_clone work/clean/vendor/nested
echo change >"$HOME/work/clean/vendor/nested/file"
echo vendor >"$HOME/work/clean/.git/info/exclude"
make_clone .config/tool
echo change >"$HOME/.config/tool/file"
make_clone Library/ignored
echo change >"$HOME/Library/ignored/file"

# A stale time stamp makes a plain `git status` rewrite the index.
touch -t 202001010000 "$HOME/work/clean/tracked"
index_before=$(cksum "$HOME/work/clean/.git/index")
work_inbox -j >"$fixture/out" 2>"$fixture/err" || fail "local clones failed: $(cat "$fixture/err")"
jq -r '.items[] | select(.kind == "local") | "\(.ref) [\(.title)] \(.reasons | join(", "))"' "$fixture/out" >"$fixture/summary"
cat >"$fixture/expected" <<'EOF'
~/.config/tool [main] 1 uncommitted file
~/work/a-worktree [tree] 1 uncommitted file
~/work/group/ahead [topic] 2 unpushed commits on main, topic, tree
~/work/group/dirty [main] 1 uncommitted file
EOF
diff -u "$fixture/expected" "$fixture/summary" || fail 'unexpected local clones'
assert_equals "$index_before" "$(cksum "$HOME/work/clean/.git/index")" 'the index of a clone'

# -d replaces the default folders; a broken clone is named.
mkdir -p "$fixture/elsewhere/broken"
echo 'gitdir: /nowhere' >"$fixture/elsewhere/broken/.git"
expect_failure -j -d "$fixture/elsewhere" -d "$HOME/work/group/dirty"
# shellcheck disable=SC2088 # the literal text of the reference
assert_equals '~/work/group/dirty' "$(jq -r '.items[] | select(.kind == "local").ref' "$fixture/out")" 'clones below -d'
assert_contains "⚠ $fixture/elsewhere/broken: fatal: not a git repository" "$fixture/err"

# --- Picking ----------------------------------------------------------------

: >"$FAKE_BROWSER_LOG"
FAKE_PICK='g/p!1 |g/p!12 |group/dirty' work_inbox -i >"$fixture/out" 2>"$fixture/err" || fail 'picking failed'
assert_equals $'https://one.example.test/g/p/-/merge_requests/1\nhttps://one.example.test/g/p/-/merge_requests/12' \
  "$(cat "$FAKE_BROWSER_LOG")" 'opened pages'
assert_equals "$HOME/work/group/dirty" "$(cat "$fixture/out")" 'printed path'

# Leaving fzf without a choice is not an error.
: >"$FAKE_BROWSER_LOG"
FAKE_PICK='no such entry' work_inbox -i >"$fixture/out" 2>"$fixture/err" || fail 'cancelling fzf failed'
[[ ! -s "$FAKE_BROWSER_LOG" ]] || fail 'something was opened without a choice'

# --- Usage ------------------------------------------------------------------

for arguments in '-i -j' '-x' 'argument' "-d $fixture/missing"; do
  status=0
  # shellcheck disable=SC2086 # split into several arguments on purpose
  work_inbox $arguments >"$fixture/out" 2>"$fixture/err" || status=$?
  assert_equals 2 "$status" "exit status of work-inbox $arguments"
done

printf 'work-inbox tests passed\n'
