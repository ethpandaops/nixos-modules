# The nixos-modules commit the deploy module stamps into
# /etc/nixhost/modules.json, the same in every check. The real stamp changes
# with every commit, and with it the derivation of every check of a system
# with deploy, so CI (check.yaml) couldn't tell a check that already passed
# from one a change touched. No check reads the stamp: the deploy lag check
# only reports it as metrics, and fingerprint-revision sets its own.
{ lib, options, ... }:
{
  config = lib.mkIf (options ? ethpandaops.deploy) {
    environment.etc."nixhost/modules.json".text = lib.mkForce (
      builtins.toJSON {
        rev = "0123456789abcdef0123456789abcdef01234567";
        lastModified = 1767225600;
      }
    );
  };
}
