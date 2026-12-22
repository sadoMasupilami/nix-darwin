{ pkgs, ... }:
let
  # Claude Code against the FULLSTACKS endpoint. Only the two FULLSTACKS
  # values are read from ~/secrets.env, so the other secrets stay out of the
  # environment.
  fs-claude = pkgs.writeShellApplication {
    name = "fs-claude";
    text = builtins.readFile ../config/claude/fs-claude.sh;
  };
in
{
  # Global instructions Claude Code loads in every session.
  home.file.".claude/CLAUDE.md".source = ../config/claude/CLAUDE.md;

  home.packages = [ fs-claude ];
}
