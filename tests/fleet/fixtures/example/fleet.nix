# The base fleet, its journal shipped to two targets (the first keeping the
# password one endpoint had) and its metrics pushed to one.
import ../base.nix
// {
  logs = {
    main = {
      endpoint = "https://logs.example.org";
      userPrefix = "host-";
      passwordSecret = "otlp-password";
    };
    archive = {
      endpoint = "https://archive.example.org:4318";
      userPrefix = "archive-";
    };
  };
  metrics.main = {
    url = "https://metrics.example.org/api/v1/write";
    userPrefix = "host-";
  };
}
