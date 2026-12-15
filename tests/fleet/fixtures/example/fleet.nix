# The base fleet, its journal shipped to two targets (default, with the
# password key one endpoint had, and archive) and its metrics pushed to one,
# also named default but with a password key of its own. Its ban list is
# fetched with the log target default's endpoint and credentials.
import ../base.nix
// {
  logs = {
    default = {
      endpoint = "https://logs.example.org";
      userPrefix = "host-";
    };
    archive = {
      endpoint = "https://archive.example.org:4318";
      userPrefix = "archive-";
    };
  };
  banlist.logTarget = "default";
  metrics.default = {
    url = "https://metrics.example.org/api/v1/write";
    userPrefix = "host-";
  };
}
