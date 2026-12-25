# For `nix eval --apply` on a nix-darwin or Home Manager configuration: the
# declared packages, without their dependencies. nix-config-changes and the
# weekly input update use it to pick these out of all changed versions.
config:
let
  packages =
    (config.environment.systemPackages or [ ])
    ++ (config.home.packages or [ ])
    ++ builtins.concatMap (user: user.home.packages) (
      builtins.attrValues (config.home-manager.users or { })
    );
  # meta.changelog is a URL or a list of them.
  changelogOf =
    package:
    let
      changelog = package.meta.changelog or null;
    in
    if !builtins.isList changelog then
      changelog
    else if changelog == [ ] then
      null
    else
      builtins.head changelog;
in
map (
  package:
  let
    parsed = builtins.parseDrvName package.name;
  in
  {
    name = package.pname or parsed.name;
    version = package.version or parsed.version;
    changelog = changelogOf package;
  }
) packages
