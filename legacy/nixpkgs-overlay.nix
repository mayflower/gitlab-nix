# Fixes to the pinned nixpkgs for this flake's own package set (legacyPackages,
# packages, checks). Not part of overlays.default: consumers bring their own nixpkgs.
final: prev: {
  # CVE-2026-111497: out-of-bounds write in the brotli decoder, fixed in 1.2.1.
  # Same source as brotli in nixos-26.05.
  brotli =
    if final.lib.versionOlder prev.brotli.version "1.2.1" then
      prev.brotli.overrideAttrs (
        finalAttrs: _: {
          version = "1.2.1";
          src = final.fetchFromGitHub {
            owner = "google";
            repo = "brotli";
            tag = "v${finalAttrs.version}";
            hash = "sha256-llY72cYffDv0ugsH0p89xIPEbElV4L8u7U/Fe8hT3gI=";
          };
        }
      )
    else
      prev.brotli;
}
