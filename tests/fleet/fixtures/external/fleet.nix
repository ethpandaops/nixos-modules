# The example fleet, with its deploy branches and daily updates moved from
# outside GitHub Actions.
{
  imports = [ ../base.nix ];
  ci.writer = "external";
}
