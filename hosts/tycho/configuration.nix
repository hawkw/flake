{ ... }: {

  age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHdQIWK+nhrz+m9EmI0kX0NOUMuRbw5yjRwwuoeqBxI7";
  system.stateVersion = "23.11";
  profiles = {
    eclss-node.enable = true;
    server.enable = true;
  };
  services.eclssd = {
    location = "bedroom";
    onlySensors = [ "SCD41" "BME680" "SEN55" ];
  };

  fileSystems = {
    "/boot/firmware" = {
      device = "/dev/disk/by-label/FIRMWARE";
      fsType = "vfat";
      options = [
        "noatime"
        "noauto"
        "x-systemd.automount"
        "x-systemd.idle-timeout=1min"
      ];
    };
    "/" = {
      device = "/dev/disk/by-label/NIXOS_SD";
      fsType = "ext4";
      options = [ "noatime" ];
    };
  };

  # TODO(eliza): should change the dt stuff to use something like
  # https://github.com/nvmd/nixos-raspberrypi-demo/blob/main/pi02-configtxt.nix
}
