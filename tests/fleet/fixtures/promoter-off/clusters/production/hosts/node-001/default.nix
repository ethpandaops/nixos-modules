{
  system.stateVersion = "26.05";
  ethpandaops.network = {
    mac = "00:00:5e:00:53:01";
    ipv4.address = "192.0.2.10";
    ipv4.gateway = "192.0.2.1";
  };
  ethpandaops.raid1.disks = [
    "/dev/disk/by-id/disk-a"
    "/dev/disk/by-id/disk-b"
  ];
}
