import ../base.nix
// {
  environments = [
    {
      name = "staging";
      enable = true;
      deploy = "promoter";
    }
    {
      name = "production";
      enable = true;
      deploy = "promoter";
    }
  ];
}
