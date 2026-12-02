d: {
  ssh = if d.allowedSignersFile == null then null else builtins.readFile d.allowedSignersFile;
  gpg = map builtins.readFile (d.gpgPublicKeyFiles or [ ]);
}
