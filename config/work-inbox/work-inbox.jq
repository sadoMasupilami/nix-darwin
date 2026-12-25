# Turns the answers of glab, gh and git into one ranked list. The functions
# gitlab, github and clones read one source each and return
#   { items: [...], failures: [{ source, message }], notes: [string] }
# and everything below "Output" works on the merged result.

# Lower ranks are more urgent: somebody else is blocked by a missing review,
# then come own requests that cannot move on without a fix.
def kinds:
  [
    { kind: "review", heading: "Review requested" },
    { kind: "fix", heading: "Own requests that need work" },
    { kind: "merge", heading: "Ready to merge" },
    { kind: "draft", heading: "Own drafts" },
    { kind: "issue", heading: "Assigned issues" },
    { kind: "local", heading: "Local clones" },
    { kind: "waiting", heading: "Waiting on others" }
  ];
def rank: .kind as $kind | [kinds[].kind] | index($kind);

# Titles and names come from other people. Without this they could move the
# cursor, fake lines or, with the bidi characters, reorder the text.
def clean: tostring | gsub("[\\p{Cc}\\x{202a}-\\x{202e}\\x{2066}-\\x{2069}]+"; " ");
def web_url: if type == "string" and test("^https?://[^[:space:][:cntrl:]]+$") then . else null end;

# GitLab's REST API returns fractions and, depending on the instance's time
# zone, an offset instead of Z. fromdateiso8601 accepts neither.
def epoch:
  if . == null then null
  else
    (capture("^(?<time>\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d)(\\.\\d+)?(Z|(?<sign>[+-])(?<hours>\\d\\d):?(?<minutes>\\d\\d))$")
      // null)
    | if . == null then null
      else
        (.time + "Z" | fromdateiso8601)
        - (if .sign == null then 0
           else (if .sign == "-" then -1 else 1 end) * ((.hours | tonumber) * 3600 + (.minutes | tonumber) * 60)
           end)
      end
  end;
def utc: epoch | if . == null then null else todateiso8601 end;

def count($n; $noun): "\($n) \($noun)\(if $n == 1 then "" else "s" end)";

# The CLIs print errors with colors, blank lines and an ERROR banner.
def error_text:
  gsub("\u001b\\[[0-9;]*m"; "")
  | [splits("[\r\n]+") | gsub("^\\s+|\\s+$"; "") | select(. != "" and . != "ERROR")]
  | join(" ") | clean | .[0:200];

# At most one failure for one call. A GraphQL answer can carry both errors and
# data, e.g. when one organization demands a fresh SSO login; its data is used.
def call_failure($source; $call):
  ([$call.docs[] | objects | .errors? // empty | arrays[] | .message? // empty] | unique | join("; ")) as $errors
  | if $call.status == 0 and $errors == "" and ($call.docs | length) > 0 then empty
    else
      {
        source: $source,
        message: (
          if $call.status == 124 then "no answer in time"
          elif $errors != "" then $errors | clean | .[0:200]
          elif $call.status != 0 then $call.err | error_text | if . == "" then "exit status \($call.status)" else . end
          else "unreadable answer"
          end
        )
      }
    end;

# One entry of the list from what GitLab and GitHub have in common. $problems
# is work for the owner; $waiting says why an own request rests otherwise.
def request($roles; $problems; $ready; $waiting):
  (($roles | index("own")) != null) as $own
  | (($roles | index("review")) != null) as $review
  | . + (
      if $review and (.draft | not) then { kind: "review", reasons: (if $own then $problems else [] end) }
      elif $own and ($problems | length) > 0 then { kind: "fix", reasons: $problems }
      elif $own and .draft then { kind: "draft", reasons: [] }
      elif $own and $ready then { kind: "merge", reasons: [] }
      elif $review then { kind: "waiting", reasons: ["still a draft"] }
      else { kind: "waiting", reasons: [$waiting] }
      end
    );

# Input: the connections as { role: connection }. A request can be in several.
def by_url(url):
  [to_entries[] | .key as $role | .value.nodes[]? | select(. != null and url != null) | { role: $role, node: . }]
  | group_by(.node | url)[]
  | { roles: (map(.role) | unique), node: .[0].node };

def truncated($source):
  [.[] | select(.pageInfo.hasNextPage == true)]
  | if length > 0 then ["\($source): more than 50 results in one list, the rest is missing"] else [] end;

# --- GitLab -----------------------------------------------------------------

def gitlab_request($host; $me):
  .roles as $roles
  | .node
  | [.reviewers.nodes[]? | select(. != null)] as $reviewers
  | [$reviewers[] | { me: (.username == $me), state: (.mergeRequestInteraction.reviewState // "UNREVIEWED"), approved: (.mergeRequestInteraction.approved == true) }] as $reviews
  | [$reviews[] | select((.approved | not) and (.state | IN("UNREVIEWED", "REVIEW_STARTED", "UNAPPROVED")))] as $pending
  | ([(.resolvableDiscussionsCount // 0) - (.resolvedDiscussionsCount // 0), 0] | max) as $open
  | .detailedMergeStatus as $status
  | .headPipeline.status as $pipeline
  | (.userPermissions.canMerge == true) as $can_merge
  # GitLab keeps reviewers after they are done, so only an open review of this
  # user counts as requested.
  | ([$roles[] | if . == "review" then select(any($pending[]; .me)) else "own" end] | unique) as $roles
  | [
      (if $pipeline == "FAILED" then "pipeline failed"
       elif $status == "CI_MUST_PASS" and ($pipeline | IN("CANCELED", "SKIPPED", "MANUAL")) then "pipeline \($pipeline | ascii_downcase)"
       elif $status == "CI_MUST_PASS" and $pipeline == null then "pipeline missing"
       else empty end),
      (if .conflicts == true or $status == "CONFLICT" then "conflicts" else empty end),
      (if $status == "NEED_REBASE" then "needs a rebase" else empty end),
      (if $status == "REQUESTED_CHANGES" or any($reviews[]; .state == "REQUESTED_CHANGES") then "changes requested" else empty end),
      (if $open > 0 then count($open; "open thread")
       elif $status == "DISCUSSIONS_NOT_RESOLVED" then "open threads"
       else empty end),
      (if $status == "NOT_APPROVED" and ($reviewers | length) == 0 then "needs approval, but has no reviewer" else empty end),
      ({
         JIRA_ASSOCIATION: "Jira issue missing",
         MISSING_LINKED_WORK_ITEM: "linked work item missing",
         TITLE_NOT_MATCHING: "title breaks the project's rule"
       }[$status // ""] // empty)
    ] as $problems
  | any($pending[]; .me | not) as $awaits_review
  | (.autoMergeEnabled == true) as $auto
  | select($roles | length > 0)
  | {
      source: $host,
      type: "merge_request",
      ref: (.reference | clean),
      title: (.title | clean),
      url: (.webUrl | web_url),
      author: (.author.username // null),
      updated_at: (.updatedAt | utc),
      draft: (.draft == true)
    }
  | request(
      $roles;
      $problems;
      $status == "MERGEABLE" and $can_merge and ($auto or $awaits_review | not);
      if $auto then "merges automatically"
      elif $awaits_review then "review pending"
      elif $status == "MERGEABLE" then "someone else has to merge"
      else $status // "unknown" | ascii_downcase | gsub("_"; " ")
      end
    );

def gitlab_issue($host):
  {
    source: $host,
    type: "issue",
    ref: (.references.full | clean),
    title: (.title | clean),
    url: (.web_url | web_url),
    author: (.author.username // null),
    updated_at: (.updated_at | utc),
    due: (.due_date // null),
    kind: "issue",
    reasons: [.due_date // empty | "due \(.)"]
  };

def gitlab($host; $mrs; $issues):
  ([$mrs.docs[] | objects | .data.currentUser? // empty] | first // null) as $me
  | {
      review: $me.reviewRequestedMergeRequests,
      authored: $me.authoredMergeRequests,
      assigned: $me.assignedMergeRequests
    } as $lists
  | {
      items: (
        [$lists | by_url(.webUrl) | select(.node.project.archived != true) | gitlab_request($host; $me.username)]
        + [$issues.docs[] | arrays[] | gitlab_issue($host)]
      ),
      failures: [
        (call_failure($host; $mrs)
         // (if $me == null then { source: $host, message: "not logged in, run: glab auth login --hostname \($host)" } else empty end)),
        # Without an answer to the first call the second one is never made.
        (if $me != null then call_failure($host; $issues) else empty end)
      ],
      notes: ($lists | truncated($host))
    };

# --- GitHub -----------------------------------------------------------------

def github_base($host; $type):
  {
    source: $host,
    type: $type,
    ref: "\(.repository.nameWithOwner)#\(.number)",
    title: (.title | clean),
    url: (.url | web_url),
    author: (.author.login // null),
    updated_at: (.updatedAt | utc)
  };

def github_request($host; $me):
  .roles as $roles
  | .node
  | ([$roles[] | if . == "review" then . else "own" end] | unique) as $roles
  | .commits.nodes[0].commit.statusCheckRollup.state as $checks
  | .mergeStateStatus as $status
  | ([.reviewThreads.nodes[]? | select(.isResolved == false)] | length) as $open
  # Teams, bots and unreadable reviewers have no login here and count as others.
  | ([.reviewRequests.nodes[]? | select(.requestedReviewer.login? != $me)] | length > 0) as $awaits_review
  | [
      (if $checks | IN("FAILURE", "ERROR") then "checks failed" else empty end),
      (if .mergeable == "CONFLICTING" then "conflicts" else empty end),
      (if $status == "BEHIND" then "branch is behind" else empty end),
      # latestReviews leaves out reviewers who were asked again.
      (if any(.latestReviews.nodes[]?; .state == "CHANGES_REQUESTED") then "changes requested" else empty end),
      (if $open > 0 then count($open; "open thread") else empty end),
      (if .reviewDecision == "REVIEW_REQUIRED" and (.isDraft | not)
          and (.reviewRequests.nodes | length) == 0 and (.latestReviews.nodes | length) == 0
       then "needs approval, but has no reviewer" else empty end)
    ] as $problems
  | (.autoMergeRequest != null or .isInMergeQueue == true) as $auto
  | (.repository.viewerPermission | IN("ADMIN", "MAINTAIN", "WRITE")) as $can_merge
  | .isDraft as $draft
  | github_base($host; "pull_request") + { draft: $draft }
  | request(
      $roles;
      $problems;
      ($status | IN("CLEAN", "HAS_HOOKS")) and $can_merge and ($auto or $awaits_review | not);
      if $auto then "merges automatically"
      elif $awaits_review then "review pending"
      elif $checks | IN("PENDING", "EXPECTED") then "checks running"
      elif $status | IN("CLEAN", "HAS_HOOKS") then "someone else has to merge"
      else "merge state: \($status // "unknown" | ascii_downcase)"
      end
    );

def github($host; $answer):
  ([$answer.docs[] | objects | .data? // empty] | first // null) as $data
  | ($data // {} | { review, authored, assigned }) as $lists
  | {
      items: (
        [$lists | by_url(.url) | github_request($host; $data.viewer.login)]
        + [$data.issues.nodes[]? | select(.url?) | github_base($host; "issue") + { due: null, kind: "issue", reasons: [] }]
      ),
      failures: [call_failure($host; $answer)],
      notes: ($lists + { issues: $data.issues } | truncated($host))
    };

# --- Local clones -----------------------------------------------------------

# Input: records from inspect_clones, fields separated by US, records by RS.
def clones($home):
  [split("\u001e")[] | select(. != "") | split("\u001f")] as $records
  | {
      items: [
        $records | map(select(.[0] == "clone") | { path: .[1], common: .[2], branch: .[3], changed: (.[4] | tonumber), unpushed: .[5] })
        # Linked worktrees share their branches, so only the main one, or the
        # first one found, reports unpushed commits.
        | group_by(.common)[]
        | sort_by(.path != (.common | rtrimstr("/.git")), .path)
        | to_entries[]
        | .key as $n
        | .value
        | [
            (if .changed > 0 then count(.changed; "uncommitted file") else empty end),
            (if $n == 0 and .unpushed != "" then .unpushed else empty end)
          ] as $reasons
        | select($reasons | length > 0)
        | {
            source: "local",
            type: "clone",
            ref: (.path | if startswith($home + "/") then "~" + .[$home | length:] else . end | clean),
            title: (.branch | clean),
            url: null,
            path,
            author: null,
            updated_at: null,
            kind: "local",
            reasons: $reasons
          }
      ],
      failures: [$records[] | select(.[0] == "error") | { source: .[1], message: (.[2] | error_text) }],
      notes: []
    };

# --- Output -----------------------------------------------------------------

# Input: all sources as an array. What waits longest comes first, except for
# issues: there a due date counts, then recent activity.
def merge($all):
  (map(.items) | add // []) as $items
  | {
      items: (
        $items
        | map(select($all or .kind != "waiting"))
        | sort_by(
            rank,
            .due // "9999",
            (.updated_at | epoch // 0) * (if .kind == "issue" then -1 else 1 end),
            .ref
          )
      ),
      waiting_on_others: ($items | map(select(.kind == "waiting")) | length),
      failures: (map(.failures) | add // []),
      notes: (map(.notes) | add // [])
    };

def age($now):
  if .updated_at == null then empty
  else
    ([$now - (.updated_at | epoch), 0] | max)
    | if . < 3600 then "\(. / 60 | floor)m"
      elif . < 86400 then "\(. / 3600 | floor)h"
      else "\(. / 86400 | floor)d"
      end
  end;

def paint($color; $code): if $color and . != "" then "\u001b[\($code)m\(.)\u001b[0m" else . end;
def pad($width): if length < $width then . + (" " * ($width - length)) else . end;
def shorten($width): if length > $width then .[0:$width - 1] + "…" else . end;

# One line without the URL. $link makes the reference clickable (OSC 8).
def line($width; $now; $color; $link):
  (.ref | pad($width)) as $padded
  | (if $link and .url != null then "\u001b]8;;\(.url)\u001b\\\(.ref)\u001b]8;;\u001b\\" + $padded[(.ref | length):] else $padded end)
    + "  " + (.title | shorten(60))
    + (.reasons | join(", ") | if . == "" then "" else "  " + paint($color; "33") end)
    + ([(if .source == "local" then empty else .source end), (.author // empty | clean), age($now)] | join(" · ")
       | if . == "" then "" else "  " + paint($color; "2") end);

def ref_width: [.items[].ref | length | select(. <= 40)] | max // 0;

# $tty colors the list and links the references; otherwise URLs are printed.
def listing($now; $tty; $color):
  . as $result
  | ref_width as $width
  | [
      (.items | group_by(rank)[]
       | (.[0].kind as $kind | kinds[] | select(.kind == $kind).heading + " (\($result.items | map(select(.kind == $kind)) | length))" | paint($color; "1")),
         (.[] | "  " + line($width; $now; $color; $tty) + (if $tty or .url == null then "" else "  " + .url end)),
         ""),
      (if (.items | length) == 0 then "Nothing is waiting for you." else empty end),
      (if .waiting_on_others > 0 and all(.items[]; .kind != "waiting")
       then "\(.waiting_on_others) more waiting on others, -a shows them" else empty end)
    ]
  | if .[-1] == "" then .[:-1] else . end
  | .[];

# Lines for fzf: the index of the item, a tab, the visible text.
def choices($now; $color):
  ref_width as $width
  | .items | to_entries[]
  | "\(.key)\t\(.value | (.kind | pad(7) | paint($color; "36")) + "  " + line($width; $now; $color; false))";
