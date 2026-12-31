# Every environment off, so no host yet.
import ../base.nix
// {
  environments = [
    {
      name = "staging";
      enable = false;
      deploy = "auto";
    }
    {
      name = "production";
      enable = false;
      deploy = "manual";
    }
  ];
}
