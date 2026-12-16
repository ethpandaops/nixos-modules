{ lib }:
{
  # A secret's file on the host (what: its option; noun: what it holds), as
  # systemd loads it: never a Nix path or a path in the store, which every
  # user on the host can read.
  outsideStore = what: noun: path: {
    assertion = path == null || (!builtins.isPath path && !lib.hasPrefix "${builtins.storeDir}/" path);
    message = "${what} is ${
      if builtins.isPath path then "a Nix path, which goes to the store" else "in the Nix store"
    }, where every user on the host can read it. Give the ${noun}'s path on the host, such as a sops secret's.";
  };

  allowInsecureHttp = lib.mkEnableOption "sending basic auth over HTTP on a separately protected connection";
}
