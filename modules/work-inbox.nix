{ lib, pkgs, ... }:
let
  work-inbox =
    pkgs.runCommand "work-inbox"
      {
        nativeBuildInputs = [ pkgs.makeWrapper ];
      }
      ''
        mkdir -p "$out/bin" "$out/libexec"
        cp ${../config/work-inbox}/* "$out/libexec/"
        chmod +x "$out/libexec/work-inbox"
        substituteInPlace "$out/libexec/work-inbox" \
          --replace-fail '#!/usr/bin/env bash' '#!${pkgs.bash}/bin/bash'
        makeWrapper "$out/libexec/work-inbox" "$out/bin/work-inbox" \
          --prefix PATH : ${
            lib.makeBinPath [
              # `timeout` is missing on macOS.
              pkgs.coreutils
              pkgs.fzf
              pkgs.gh
              pkgs.git
              pkgs.glab
              pkgs.jq
              pkgs.yq-go
            ]
          }
      '';
in
{
  home.packages = [ work-inbox ];
}
