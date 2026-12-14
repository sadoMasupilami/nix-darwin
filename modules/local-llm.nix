# macOS only: flake.nix imports this module just for the nix-darwin Home
# Manager user. Qwen4-35B-A3B on this Mac through llama.cpp (Metal); the
# `qwen4` command downloads the pinned weights and starts and stops the server.
# Weights live outside the Nix store in ~/.local/share/qwen4. README, "Lokales
# Qwen4".
{ pkgs, ... }:

{
  home = {
    # llama-server, llama-cli, llama-bench etc. for experiments by hand.
    packages = [ pkgs.llama-cpp ];

    file.".bin/qwen4" = {
      executable = true;
      text = ''
        #!${pkgs.bash}/bin/bash
        export QWEN4_LLAMA_SERVER=${pkgs.llama-cpp}/bin/llama-server
        export QWEN4_ARIA2C=${pkgs.aria2}/bin/aria2c
        exec ${pkgs.bash}/bin/bash ${../config/local-llm/qwen4} "$@"
      '';
    };
  };
}
