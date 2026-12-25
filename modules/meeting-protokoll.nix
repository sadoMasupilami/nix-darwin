# macOS only, like qwen-meeting, whose transcripts it reads: flake.nix imports
# this module just for the nix-darwin Home Manager user.
{ pkgs, ... }:
{
  # The script only needs the standard library. -I keeps PYTHONPATH and the
  # current directory out of it. The NAS is the one from modules/pi.nix and is
  # used only with --nas.
  home.file.".bin/meeting-protokoll" = {
    executable = true;
    text = ''
      #!/bin/sh
      export MEETING_PROTOKOLL_NAS=nas.mklug.at:11434
      export MEETING_PROTOKOLL_NAS_MODEL=qwen4-open:35b-a3b-q4_k_m
      exec ${pkgs.python313}/bin/python3 -I ${../config/meeting-protokoll/meeting_protokoll.py} "$@"
    '';
  };
}
