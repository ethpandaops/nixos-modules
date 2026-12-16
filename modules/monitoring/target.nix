# What every place a host ships to has besides its address: basic auth and
# TLS. Each file goes to the target's own service as a systemd credential,
# so it can be readable by root alone. TLS always verifies the endpoint.
{ lib }:
let
  inherit (lib) mkOption types;
  file = types.nullOr types.str;
  inherit (import ../../lib/credentials.nix { inherit lib; }) outsideStore allowInsecureHttp;
in
{
  options = {
    inherit allowInsecureHttp;
    user = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The basic auth user; null sends none.";
    };
    passwordFile = mkOption {
      type = file;
      default = null;
      example = lib.literalExpression "config.sops.secrets.otlp-password.path";
      description = "A file holding the basic auth password.";
    };
    tls = {
      caFile = mkOption {
        type = file;
        default = null;
        description = "CA certificates to verify the endpoint with, instead of the system's.";
      };
      certFile = mkOption {
        type = file;
        default = null;
        description = "A client certificate to present, for an endpoint that asks for one.";
      };
      keyFile = mkOption {
        type = file;
        default = null;
        description = "The client certificate's private key.";
      };
    };
  };

  # The files a target's service loads, by the credential name it reads
  # each under ($CREDENTIALS_DIRECTORY/<name>).
  credentials =
    t:
    lib.mapAttrsToList (name: path: "${name}:${path}") (
      lib.filterAttrs (_: path: path != null) {
        password = t.passwordFile;
        ca = t.tls.caFile;
        cert = t.tls.certFile;
        key = t.tls.keyFile;
      }
    );

  # What a target can't be: `where` is its option path, `https` whether its
  # address is https.
  assertions = where: https: name: t: [
    {
      assertion = builtins.match "[a-z0-9][a-z0-9-]*" name != null;
      message = "${where}: a target's name is lower case letters, digits and dashes, not ${name}: it names the target's service and label.";
    }
    {
      assertion = (t.user == null) == (t.passwordFile == null);
      message = "${where}: user and passwordFile go together.";
    }
    (outsideStore "${where}.passwordFile" "password" t.passwordFile)
    (outsideStore "${where}.tls.keyFile" "key" t.tls.keyFile)
    {
      assertion = https || t.user == null || t.allowInsecureHttp;
      message = "${where}: basic auth needs HTTPS unless allowInsecureHttp is set.";
    }
    {
      assertion = (t.tls.certFile == null) == (t.tls.keyFile == null);
      message = "${where}: tls.certFile and tls.keyFile go together.";
    }
    {
      assertion = https || lib.all (f: f == null) (lib.attrValues t.tls);
      message = "${where}: tls settings need an https:// address.";
    }
  ];
}
