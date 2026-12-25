# Shared by nix-config-changes (local preflight) and the weekly input update.
# A step is {name, old, new, changelog}; old is null for a new package.

# These follow a version skew policy or change behavior in minor releases, so a
# minor step counts as much as a major step of any other tool.
def minor_matters:
  IN("go", "istioctl", "kind", "kubectl", "openshift", "talosctl", "terraform", "terragrunt");

# Tools without a meta.changelog in nixpkgs, and the declared Homebrew formulae.
def release_notes:
  (.new | sub("_[0-9]+$"; "")) as $version
  | ($version | split(".")[0:2] | join(".")) as $minor
  | {
      "azure-dev": "https://github.com/Azure/azure-dev/releases/tag/azure-dev-cli_\($version)",
      "istioctl": "https://github.com/istio/istio/releases/tag/\($version)",
      "kind": "https://github.com/kubernetes-sigs/kind/releases/tag/v\($version)",
      "kubectl": "https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-\($minor).md",
      "kubernetes-helm": "https://github.com/helm/helm/releases/tag/v\($version)",
      "ollama": "https://github.com/ollama/ollama/releases/tag/v\($version)",
      "talosctl": "https://github.com/siderolabs/talos/releases/tag/v\($version)",
      "terraform": "https://github.com/hashicorp/terraform/releases/tag/v\($version)",
      "tilt": "https://github.com/tilt-dev/tilt/releases/tag/v\($version)"
    }[.name];

# Whether a step deserves a look at the release notes. Years in date versions
# are no major versions, and many casks raise theirs with every release.
def big_step:
  def components: [scan("[0-9]+") | tonumber];
  (if .name | minor_matters then 2 else 1 end) as $depth
  | if .old == null or .cask then false
    else
      (.old | components) as $old
      | (.new | components) as $new
      | ($old[0] // 0) < 1900 and $old[:$depth] != $new[:$depth]
    end;

# Big steps first, each with its release notes.
def ranked:
  map(. + {big: big_step, changelog: (.changelog // release_notes)})
  | sort_by((.big | not), .name);

# nix eval lists a package once per place that declares it.
def declared_by_name: map({key: .name, value: .}) | from_entries;

# input: `dix diff --output json`; $declared: output of declared-tools.nix
def steps_from_dix($declared):
  ($declared | declared_by_name) as $tools
  # dix appends the output name to the version.
  | def plain: sub("-(bin|dev|doc|info|lib|man|out)$"; "");
  [
    .diffs[]
    | $tools[.name] as $tool
    | select($tool)
    | .status as $status
    | [
        .versions[]
        | if .kind == "changed" then {old: .old.name, new: .new.name}
          elif .kind == "added" and $status == "Added" then {old: null, new: .version.name}
          else empty end
        | select(.new != null)
        | {old: (.old // null | if . then plain else . end), new: (.new | plain)}
        | select(.old != .new)
      ]
    # Other packages may keep further versions of the same tool in the closure.
    | (map(select(.new == $tool.version)) | if . == [] then null else . end) // .
    | unique[]
    | {name: $tool.name, changelog: $tool.changelog} + .
  ];

# input and $before: output of declared-tools.nix
def steps_from_declared($before):
  ($before | declared_by_name) as $old
  | [
      declared_by_name[]
      | select((.version // "") != "" and .version != $old[.name].version)
      | {name, changelog, old: $old[.name].version, new: .version}
    ];

# input: `brew outdated --json=v2`; $brewfile: text of the generated Brewfile
def homebrew_steps($brewfile):
  def bare: split("/") | last;
  [$brewfile | split("\n")[] | capture("^(?:brew|cask) \"(?<name>[^\"]+)\"").name | bare] as $declared
  | [(.formulae[] | .cask = false), (.casks[] | .cask = true)]
  | map({
      name: (.name | bare),
      old: (.installed_versions | join(", ")),
      new: .current_version,
      cask,
      group: (
        if .pinned then "pinned"
        elif .name | bare | IN($declared[]) then "declared"
        else "dependency" end
      )
    });

# $mark and $reset wrap a big step, for terminals.
def text($mark; $reset):
  (map(.name | length) | max) as $width
  | .[]
  | (.name + " " * ($width - (.name | length))) as $name
  | "\($name)  \(if .old then "\(.old) -> \(.new)" else "\(.new) (new)" end)" as $line
  | if .big then "\($mark)! \($line)\($reset)", (.changelog // empty | "    \(.)")
    else "  \($line)" end;

def markdown:
  "| | Tool | Old | New |",
  "| --- | --- | --- | --- |",
  (.[]
    | "| \(if .big then "⚠️" else "" end) | \(if .changelog then "[\(.name)](\(.changelog))" else .name end)"
      + " | \(.old // "new") | \(.new) |");
