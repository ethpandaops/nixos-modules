let
  fleet = import ../promoter/fleet.nix;
in
fleet
// {
  ci = fleet.ci // {
    jobs = fleet.ci.jobs // {
      promote = false;
    };
  };
}
