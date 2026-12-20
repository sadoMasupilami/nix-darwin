# HashiCorp's prebuilt Terraform for Linux. nixpkgs' terraform is unfree (BSL),
# so no public binary cache serves it and every update compiled it locally.
#
# Version, URL and SHA-256 come from the Homebrew formula in the locked
# hashicorp/homebrew-tap input, the same one macOS installs from
# (modules/homebrew.nix). So `nix-config-update homebrew` moves both platforms
# to the same release, and Nix checks the download against HashiCorp's hash.
{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
  formula,
}:
let
  lines = lib.splitString "\n" (builtins.readFile formula);
  # The arch suffix HashiCorp uses for each Linux system.
  arch =
    {
      x86_64-linux = "linux_amd64";
      aarch64-linux = "linux_arm64";
    }
    .${stdenvNoCC.hostPlatform.system}
      or (throw "terraform-bin: no HashiCorp build for ${stdenvNoCC.hostPlatform.system}");

  firstMatch =
    regex:
    let
      matches = lib.filter (m: m != null) (map (builtins.match regex) lines);
    in
    if matches == [ ] then
      throw "terraform-bin: ${formula} has no line matching ${regex}"
    else
      lib.head (lib.head matches);

  version = firstMatch ''[[:space:]]*version "([^"]+)"'';
  url = "https://releases.hashicorp.com/terraform/${version}/terraform_${version}_${arch}.zip";
  # Each sha256 line directly follows the url line of its platform.
  urlIndex = lib.lists.findFirstIndex (
    line: builtins.match ''[[:space:]]*url "${lib.escapeRegex url}"'' line != null
  ) (throw "terraform-bin: ${formula} has no url ${url}") lines;
  sha256 =
    let
      m = builtins.match ''[[:space:]]*sha256 "([0-9a-f]{64})"'' (lib.elemAt lines (urlIndex + 1));
    in
    if m == null then throw "terraform-bin: no sha256 after ${url} in ${formula}" else lib.head m;
in
stdenvNoCC.mkDerivation {
  pname = "terraform";
  inherit version;

  src = fetchurl { inherit url sha256; };

  nativeBuildInputs = [ unzip ];
  sourceRoot = ".";

  # A static Go binary: nothing to patch or strip.
  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 terraform "$out/bin/terraform"
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    CHECKPOINT_DISABLE=1 "$out/bin/terraform" version | grep -F "Terraform v${version}"
  '';

  meta = {
    description = "HashiCorp's prebuilt Terraform binary";
    homepage = "https://www.terraform.io/";
    license = lib.licenses.bsl11;
    mainProgram = "terraform";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
