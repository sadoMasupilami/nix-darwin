# pre-commit without its test suite on macOS. Its tests need the .NET 8 SDK
# built from source (dotnetCorePackages.sdk_8_0-source), which cache.nixos.org
# does not reliably serve for aarch64-darwin, so without this some nixpkgs
# updates compile all of .NET locally only to run its dotnet hook tests. The
# stub SDK has no platforms, so the package's availableOn check drops the SDK
# from both the check inputs and DOTNET_ROOT. Linux keeps the cached build.
#
# Whether the cache has pre-commit for macOS changes from one nixpkgs revision
# to the next: of four locked between October and December 2026 it served three
# and missed 5845f988, so a single `nix build --dry-run nixpkgs#pre-commit` that
# fetches it is no reason to drop this. The overlay costs a build of a few
# seconds, a miss compiles .NET. Drop it once pre-commit no longer needs
# sdk_8_0-source.
_final: prev:
prev.lib.optionalAttrs prev.stdenv.hostPlatform.isDarwin {
  pre-commit =
    (prev.pre-commit.override {
      dotnetCorePackages = prev.dotnetCorePackages // {
        sdk_8_0-source = {
          meta.platforms = [ ];
        };
      };
    }).overridePythonAttrs
      { doCheck = false; };
}
