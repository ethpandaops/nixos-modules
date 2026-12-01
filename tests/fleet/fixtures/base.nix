# The fleet.nix every fixture starts from; each case changes one thing.
{
  layout = 1;
  repository = "example/nixos-example";
  name = "example";
  naming = "env-node";
  environments = [
    {
      name = "staging";
      enable = true;
      deploy = "auto";
    }
    {
      name = "production";
      enable = true;
      deploy = "manual";
    }
  ];
  modules = [
    "default"
    "static-network"
    "raid1-disks"
  ];
  deployKey = "sops";
  admins = [
    {
      login = "example";
      pgp = "0000000000000000000000000000000000000000";
    }
  ];
  webhooks = {
    ci = "example ci";
    admin = env: "example-${env} admin";
  };
  tailnet = {
    loginServer = "https://login.example.org";
    tags = [ "tag:example" ];
  };
  logs = {
    endpoint = "https://logs.example.org";
    userPrefix = "host-";
  };
  vulnix = false;
  ci = {
    mode = "pr";
    minAgeHours = 24;
    jobs = {
      updateNixpkgs = true;
      refreshKeys = true;
      bumpModules = true;
      cveScan = true;
      kernelSeries = false;
      nixosRelease = true;
    };
    kernelSeriesAutoMerge = false;
    runners = {
      small = "ubuntu-latest";
      large = ''["self-hosted", "large"]'';
    };
  };
}
