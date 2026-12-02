# False matches vulnix reports against packages as nixpkgs builds them, so
# every host with the package has them. Each is pinned to the exact version
# (a version bump makes vulnix report the CVE again) and expires on its
# until date: recheck the evidence before moving the date, don't just move
# it. ci/cve-evidence.sh finds the vendor and version evidence for most
# (tests/default.nix, cve-evidence); each comment gives the rest.
{ lib, ... }:
{
  ethpandaops.monitoring.vulnix.triage = lib.mapAttrs (_: lib.mkDefault) {
    "brotli-1.2.1" = {
      cve = [ "CVE-2026-111497" ];
      justification = "vulnerable_code_not_present";
      comment = "Fixed in Google brotli 1.2.1, the release nixpkgs builds (tag v1.2.1). vulnix matches other vendors' brotli CPEs too, such as Go's andybalholm/brotli before 1.2.7.";
      until = "2027-02-27";
    };
    "dbus-1" = {
      cve = [
        "CVE-2022-42010"
        "CVE-2022-42011"
        "CVE-2022-42012"
      ];
      justification = "component_not_present";
      comment = "dbus-1 is the D-Bus configuration directory NixOS generates (makeDBusConf, /etc/dbus-1), which vulnix reads as dbus version 1. The dbus the system runs is a release past the fixes (1.12.24, 1.14.4, 1.15.2): 1.16.4 in nixpkgs 26.11.";
      until = "2027-03-02";
    };
    "gcc-16.2.0" = {
      cve = [ "CVE-2023-4039" ];
      justification = "vulnerable_code_not_present";
      comment = "Fixed on GCC's trunk in September 2023, so in every release from GCC 14, and only ever affected code compiled for AArch64. NVD's upper bound is a date (2023-09-12), which vulnix compares as a version.";
      until = "2027-03-02";
    };
    "git-2.56.1" = {
      cve = [
        "CVE-2018-1000110"
        "CVE-2018-1000182"
        "CVE-2019-1003010"
        "CVE-2020-2136"
        "CVE-2021-21684"
        "CVE-2022-30947"
        "CVE-2022-36882"
        "CVE-2022-36883"
        "CVE-2022-36884"
        "CVE-2022-38663"
      ];
      justification = "component_not_present";
      comment = "All are in the Jenkins Git plugin (NVD's jenkins:git, versions up to 4.x), not Git, which nixpkgs builds from kernel.org.";
      until = "2027-03-02";
    };
    "glibc-2.42-103" = {
      cve = [ "CVE-2026-5450" ];
      justification = "vulnerable_code_not_present";
      comment = "The fix (stdio-common: scanf %mc, BZ #34008) is in nixpkgs' 2.42-master.patch. NVD's range covers every release from 2.7 to 2.43.";
      until = "2027-02-27";
    };
    "glibc-2.44-57" = {
      cve = [
        "CVE-2026-5435"
        "CVE-2026-6238"
      ];
      justification = "vulnerable_code_not_present";
      comment = "Both are in the deprecated ns_sprintrrf, ns_sprintrr and fp_nquery, fixed on glibc's master in June 2026 (ca44a660 prints TSIG, TKEY and CERT records as unknown, a7b60d23 bounds A6 and LOC), so in 2.44: its resolv/ns_print.c has no TSIG case. glibc's records give 2.0.1 to 2.43; NVD's range for CVE-2026-5435 is still open-ended.";
      until = "2027-03-02";
    };
    "jq-1.8.2" = {
      cve = [ "CVE-2026-44777" ];
      justification = "vulnerable_code_not_present";
      comment = "Fixed in jq 1.8.2 (f58787c4, circular module imports detected; GHSA-rmpv-jgvr-wpr9 gives 1.8.2 as patched). The CVE says 1.8.2rc1 and earlier; NVD's range includes 1.8.2.";
      until = "2027-03-02";
    };
    "libssh2-1.11.1" = {
      cve = [
        "CVE-2025-15661"
        "CVE-2026-7598"
        "CVE-2026-55199"
        "CVE-2026-55200"
        "CVE-2026-58050"
        "CVE-2026-58051"
        "CVE-2026-66032"
        "CVE-2026-66033"
        "CVE-2026-66034"
        "CVE-2026-66035"
      ];
      justification = "vulnerable_code_not_present";
      comment = "nixpkgs 26.05 and 26.11 apply a patch named after each, the upstream fix: 2dae302 (CVE-2025-15661), 256d04b (CVE-2026-7598), 1762685 (CVE-2026-55199), 97acf3d (CVE-2026-55200), 3449752 (CVE-2026-58050), a9758da (CVE-2026-58051), 5e47761 (CVE-2026-66032), a2ed82d (CVE-2026-66033), a13bb6c (CVE-2026-66034), 42e33d8 (CVE-2026-66035). A libssh2 1.11.1 built without them is affected.";
      until = "2027-03-02";
    };
    "perl-5.42.3" = {
      cve = [
        "CVE-2026-8376"
        "CVE-2026-13221"
        "CVE-2026-57432"
      ];
      justification = "vulnerable_code_not_present";
      comment = "All three are fixed in 5.42.3-RC1, so in the 5.42.3 source nixpkgs builds: regcomp_study.c for the first two, pp_pack.c's structure-size overflow checks for CVE-2026-57432. NVD's ranges run into 5.43.x. CVE-2026-8376 also needs a 32-bit perl.";
      until = "2027-02-27";
    };
    "perl-5.42.3-env" = {
      cve = [
        "CVE-2026-8376"
        "CVE-2026-13221"
        "CVE-2026-57432"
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
    "zlib-1.4" = {
      cve = [
        "CVE-2023-6992"
        "CVE-2026-27820"
      ];
      justification = "component_not_present";
      comment = "Neither is in the zlib C library nixpkgs builds (madler/zlib): CVE-2026-27820 is Ruby's zlib gem (NVD's ruby-lang:zlib), CVE-2023-6992 Cloudflare's zlib fork (cloudflare:zlib).";
      until = "2027-03-02";
    };
  };
}
