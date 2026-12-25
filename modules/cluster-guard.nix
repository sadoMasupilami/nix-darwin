{ config, lib, ... }:
let
  # Unmanaged and unpublished, because the patterns name customers.
  patterns = "${config.xdg.configHome}/cluster-guard/production.conf";
in
{
  # Asks before kubectl, helm, terraform, terragrunt and talosctl change
  # anything in a context that matches a pattern. Without the file nothing is
  # loaded. After p10k.zsh, whose context classes the script extends.
  programs.zsh.initContent = lib.mkAfter ''
    if [[ -r ${lib.escapeShellArg patterns} ]]; then
      source ${../config/cluster-guard/cluster-guard.zsh}
    fi
  '';
}
