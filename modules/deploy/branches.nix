# The branches comin applies by default: a host's deploy branch, which it
# switches to, and its testing branch, which it applies with `test`. The
# deploy module, lib.mkFleet's hosts (../fleet.nix) and the updater, which
# must never let a task treat one as a state branch or a proposal
# (../updater), share these spellings.
{
  # ethpandaops.deploy.branch.
  branch = "deploy";
  # A lib.mkFleet host's ethpandaops.deploy.branch.
  fleetBranch = host: "deploy/${host}";
  # ethpandaops.deploy.testingBranch.
  testingBranch = host: "testing-${host}";
}
