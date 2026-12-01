{
  system.stateVersion = "26.05";
  ethpandaops.network = {
    mac = "00:00:5e:00:53:01";
    ipv4.address = "198.51.100.10";
    ipv4.gateway = "198.51.100.1";
  };
  ethpandaops.raid1.disks = [
    "/dev/disk/by-id/disk-a"
    "/dev/disk/by-id/disk-b"
  ];
}
