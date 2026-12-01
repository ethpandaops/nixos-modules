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
      enable = true;
      deploy = "auto";
    }
  ];
}
