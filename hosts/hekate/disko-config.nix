let
  rpool = "hekate-rpool";
  userDataset = "user";
  homeDataset = "${userDataset}/home";
  sn840ids = [ "A079DDAA" "A079E3F9" "A079E4D6" "A084A645" ];
  mkSn840 = (id: {
    name = "sn840-${id}";
    value = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-WUS4C6432DSP3X3_${id}";
      content = {
        type = "gpt";
        partitions = {
          zfs = {
            size = "100%";
            content = {
              type = "zfs";
              pool = rpool;
            };
          };
        };
      };
    };
  }
  );
in
{
  disko.devices.disk =
    let
      sn840s = builtins.listToAttrs (map mkSn840 sn840ids);
    in
    {
      boot = {
        type = "disk";
        device = "/dev/disk/by-id/ata-Samsung_SSD_850_EVO_250GB_S3PZNF0JA28518H";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              label = "EFI";
              # lanzaboote stores a full signed UKI (kernel + initrd) per
              # generation; with `configurationLimit = 8` and this host's large
              # ZFS + clevis initrd, 4G leaves comfortable headroom.
              size = "4G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" "nofail" ];
              };
            };
          };
        };
      };
    } // sn840s;

  profiles.zfs.pools.${rpool} =
    let
      cryptDataset = "crypt";
      localDataset = "${cryptDataset}/local";
      systemDataset = "${cryptDataset}/system";
      optSystemd = "org.openzfs.systemd";
    in
    {
      disko = {
        type = "zpool";
        options = {
          ashift = "12";
          autotrim = "on";
        };
        mode = {
          topology = {
            type = "topology";
            vdev = [
              {
                mode = "mirror";
                members = [
                  "sn840-A079DDAA"
                  "sn840-A079E3F9"
                ];
              }
              {
                mode = "mirror";
                members = [
                  "sn840-A079E4D6"
                  "sn840-A084A645"
                ];
              }
            ];
          };
        };
      };
      properties = {
        # Using "compression = on" instead of explicitly specifiying
        # compression allows ZFS to pick the best one.
        compression = "on";
        # Nix doesn’t use atime, so atime=off on the /nix dataset is fine.
        atime = false;
        acltype = "posixacl";
        xattr = "sa";
        mountpoint = "none";
      };
      # Dataset layout based on https://grahamc.com/blog/nixos-on-zfs/
      datasets = {
        ${cryptDataset} = {
          # This dataset is unlocked in the initrd, by clevis/passphrase entry.
          encryption = {
            external = true;
            keyFormat = "passphrase";
          };
          properties = {
            mountpoint = "none";
            dnodesize = "auto";
          };
        };
        ${localDataset}.properties = {
          mountpoint = "none";
          dnodesize = "auto";
        };
        # `canmount = "on"` (the ZFS default) is declared explicitly on the
        # mounted system datasets here, because they were received
        # `canmount=noauto` set temporarily while migrating to an encrypted root
        # pool. Unfortunately, `canmount` cannot be inherited without
        # re-mounting the dataset, so explicitly declaring `canmount=on` rather
        # than letting it be set by default stops disko-zfs from logging a
        # warning at every boot because it can't inherit it. Sigh.
        "${localDataset}/nix".properties = {
          mountpoint = "/nix";
          canmount = "on";
          autoSnapshot = false;
        };
        "${localDataset}/tmp".properties = {
          mountpoint = "/tmp";
          canmount = "on";
          autoSnapshot = false;
        };
        "${localDataset}/root-cache".properties = {
          mountpoint = "/root/.cache";
          canmount = "on";
          autoSnapshot = false;
        };
        "${localDataset}/reserved".properties = {
          mountpoint = "none";
          canmount = "off";
          refreservation = "50G";
          autoSnapshot = false;
        };
        ${systemDataset}.properties.mountpoint = "none";
        "${systemDataset}/root" = {
          properties = {
            mountpoint = "/";
            canmount = "on";
            autoSnapshot = true;
            dnodesize = "auto";
          };
          disko.postCreateHook = "zfs list -t snapshot -H -o name | grep -E '^${rpool}/${systemDataset}/root@blank$' || zfs snapshot ${rpool}/${systemDataset}/root@blank";
        };
        "${systemDataset}/var".properties = {
          mountpoint = "/var";
          canmount = "on";
          # Disable autosnapshot for `/var`.
          autoSnapshot = false;
          dnodesize = "auto";
        };
        "${systemDataset}/etc".properties = {
          mountpoint = "/etc";
          canmount = "on";
          # Disable autosnapshot for `/etc` --- this should all come
          # from the nix store!
          autoSnapshot = false;
          dnodesize = "auto";
        };
        ${userDataset}.properties = {
          # Systemd should not mount encrypted datasets on boot.
          canmount = "off";
          "${optSystemd}:ignore" = "on";
          mountpoint = "none";
          dnodesize = "auto";
          # Snapshot all user datasets.
          autoSnapshot = true;
        };
        # The home datasets are mounted by `pam_zfs_key` at login (see
        # `security.pam.zfs` below), not at boot, so they are
        # `mountedBy = "explicit"`. That implies `canmount=noauto` and
        # `org.openzfs.systemd:ignore=on` unless `canmount` is declared.
        ${homeDataset} = {
          mountedBy = "explicit";
          properties.mountpoint = "/home";
        };
        "${homeDataset}/eliza" = {
          mountedBy = "explicit";
          # Unlocked with the login passphrase by `pam_zfs_key`, rather than in
          # the initrd. `external` makes the datasets module leave its key alone
          # and refuse to let disko-zfs create it unencrypted. Disko still
          # creates it with `keylocation=prompt` at install time.
          encryption = {
            external = true;
            keyFormat = "passphrase";
          };
          properties = {
            mountpoint = "/home/eliza";
            # `canmount=on` allows `pam_zfs_key` to mount the dataset at login,
            # while `zfs mount -a` at boot skips it, since its key isn't loaded
            # yet.
            canmount = "on";
          };
        };
        "${homeDataset}/eliza/cache" = {
          # This child is mounted by PAM with its encrypted parent.
          mountedBy = "explicit";
          properties = {
            mountpoint = "/home/eliza/.cache";
            canmount = "on";
            autoSnapshot = false;
          };
        };
      };
    };

  # Unlock user datasets on user login, rather than on boot..
  security.pam = {
    # mount.enable = true;
    zfs = {
      enable = true;
      homes = "${rpool}/${homeDataset}";
      mountRecursively = true;
    };
  };

  # Ensure that sshd always asks for a password.
  services.openssh.settings = {
    PubkeyAuthentication = true;
    PasswordAuthentication = true;

    # Always authenticate using the public key, but additionally, ask for the
    # password, so that the password is available to PAM to unlock encrypted ZFS
    # datasets.
    AuthenticationMethods = "password,publickey";
  };
}
