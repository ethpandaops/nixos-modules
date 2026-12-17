let
  base = import ../base.nix;
in
base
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
  ci = base.ci // {
    runners = base.ci.runners // {
      check = ''["shared", "large"]'';
    };
  };
}
