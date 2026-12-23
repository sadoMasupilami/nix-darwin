{
  lib,
  pkgs,
  hashicorpTap,
  ...
}:
let
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;

  # macOS only lacks telnet. All of inetutils would shadow Apple's ifconfig,
  # ping, traceroute, hostname, whois and logger; unixtools.ifconfig and
  # unixtools.netstat would do the same with an older network_cmds build, so
  # they are Linux-only too.
  inetutilsTelnet = pkgs.runCommandLocal "inetutils-telnet" { } ''
    mkdir -p "$out/bin"
    ln -s ${pkgs.inetutils}/bin/telnet "$out/bin/telnet"
  '';
in
{
  home.packages =
    with pkgs;
    [
      awscli2
      yq-go
      jq
      argo-workflows
      k9s
      eza
      go
      kubectl
      kubernetes-helm
      wget
      tilt
      terragrunt
      pre-commit
      # On macOS, Rancher Desktop provides the daemon and links the compose and
      # buildx plugins into ~/.docker/cli-plugins.
      docker-client
      skopeo
      tree
      nmap
      glab
      gh
      bat
      fd
      rar
      talosctl
      kcat
      openshift
      nixd
      nixfmt
      uv
      devenv
      istioctl
      dive
      kind
      ripgrep
    ]
    ++ lib.optionals isDarwin [
      ffmpeg
      inetutilsTelnet
    ]
    # HashiCorp's prebuilt terraform: from Homebrew on macOS
    # (modules/homebrew.nix), on Linux from the same tap formula. nixpkgs only
    # builds this unfree package from source.
    ++ lib.optionals (!isDarwin) [
      (callPackage ../packages/terraform-bin { formula = "${hashicorpTap}/Formula/terraform.rb"; })
      # Without ffplay, which would pull in SDL and a graphics stack.
      ffmpeg-headless
      inetutils
      unixtools.ifconfig
      unixtools.netstat
    ];
}
