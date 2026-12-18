# pre-commit without its test suite on macOS. Its tests need the .NET 8 SDK
# built from source (dotnetCorePackages.sdk_8_0-source), which cache.nixos.org
# does not serve for aarch64-darwin, so without this every nixpkgs update
# compiles all of .NET locally only to run pre-commit's dotnet hook tests. The
# stub SDK has no platforms, so the package's availableOn check drops the SDK
# from both the check inputs and DOTNET_ROOT. Linux keeps the cached build.
#
# Drop this once `nix build --dry-run nixpkgs#pre-commit` on macOS fetches
# pre-commit instead of building dotnet-sdk.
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
