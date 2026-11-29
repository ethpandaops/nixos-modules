# False matches vulnix reports against packages as nixpkgs builds them, so
# every host with the package has them. Each is pinned to the exact version
# (a version bump makes vulnix report the CVE again) and expires on its
# until date: recheck the evidence before moving the date, don't just move
# it. ci/cve-evidence.sh finds the same evidence (tests/default.nix,
# cve-evidence).
{ lib, ... }:
{
  ethpandaops.monitoring.vulnix.triage = lib.mapAttrs (_: lib.mkDefault) {
    "brotli-1.2.1" = {
      cve = [ "CVE-2026-111497" ];
      justification = "vulnerable_code_not_present";
      comment = "Fixed in Google brotli 1.2.1, the release nixpkgs builds (tag v1.2.1). vulnix matches other vendors' brotli CPEs too, such as Go's andybalholm/brotli before 1.2.7.";
      until = "2027-02-27";
    };
    "glibc-2.42-103" = {
      cve = [ "CVE-2026-5450" ];
      justification = "vulnerable_code_not_present";
      comment = "The fix (stdio-common: scanf %mc, BZ #34008) is in nixpkgs' 2.42-master.patch. NVD's range covers every release from 2.7 to 2.43.";
      until = "2027-02-27";
    };
    "perl-5.42.3" = {
      cve = [
        "CVE-2026-8376"
        "CVE-2026-13221"
      ];
      justification = "vulnerable_code_not_present";
      comment = "Both are fixed in 5.42.3-RC1, so in the 5.42.3 source nixpkgs builds (regcomp_study.c); NVD's ranges run into 5.43.x. CVE-2026-8376 also needs a 32-bit perl.";
      until = "2027-02-27";
    };
    "perl-5.42.3-env" = {
      cve = [
        "CVE-2026-8376"
        "CVE-2026-13221"
      ];
      justification = "vulnerable_code_not_present";
      comment = "perl 5.42.3 wrapped with modules: see perl-5.42.3.";
      until = "2027-02-27";
    };
    "zlib-1.3.2" = {
      cve = [ "CVE-2026-27820" ];
      justification = "component_not_present";
      comment = "The CVE is in Ruby's zlib gem (Zlib::GzipReader, NVD's ruby-lang:zlib), not the zlib C library vulnix matches it to.";
      until = "2027-02-27";
    };
  };
}
