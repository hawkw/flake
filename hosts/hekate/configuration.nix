{ config, pkgs, ... }:

{

  imports = [ ./hardware-configuration.nix ./disko-config.nix ];

  age.rekey.hostPubkey = "age1tpm1qtkumjnaswjrhznsvnqz66y3z2atl88tr3ss5hxvcg3heqpsaejakyhvj35";

  profiles = {
    age = {
      enable = true;
      hostIdentity = {
        kind = "pq-file";
        legacyTpm.keep = true;
      };
    };
    docs.enable = true;
    server = {
      enable = true;
      # Suspend to idle when not in use. Remote access over SSH will wake the
      # system via wake-on-LAN, and active SSH sessions keep the system awake.
      idleSuspend.enable = true;
    };
    wakeOnLan.target = {
      enable = true;
      # A USB RTL8153 adapter used only for waking. The existence of this thing
      # bums me out: this system has a pair of Broadcom 10GbE NICs which
      # theoretically support wake-on-lan magic packets (and indeed, WoL
      # works...in S5). Sadly, the Linux `bnxt_en` driver seems to consistently
      # command them to take down the link in s2idle, so they can't receive
      # WoL packets when the system suspends to RAM. Sigh.
      mac = "a0:ce:c8:82:5d:c4";
      dedicatedNic = true;
      subnet = "10.0.8.0/21";
    };
    desktop = {
      gnome3.enable = true;
    };
    observability = {
      enable = true;
      # snmp.enable = true;
      vmagent.enable = true;
    };
    # enable the correct perf tools for this kernel version
    perftools.enable = true;
    vu-dials.enable = false;
    zfs.enable = true;

    arm-cross-dev.enable = true;
    nix-ld.enable = true;
    yubikey.ssh.enable = true;
  };

  hardware = {
    tpm.enable = true;
    probes = {
      cmsis-dap.enable = true;
      espressif.enable = true;
      st-link.enable = true;
    };
  };

  #### System configuration ####
  networking =
    let
      primaryNic = "eno1np0";
      gatewayIpv4 = "10.0.8.1";

      # EXTREMELY IMPORTANT WARNING: HEY DIPSHIT, IF YOU CHANGE THIS HOST'S
      # DHCP RESERVATION ON THE ROUTER, REMEMBER TO ALSO CHANGE THE IP HERE!!
      # YES, I KNOW WILL PROBABLY FORGET ABOUT THIS!!!! SO DONT!!!!1
      primaryIpv4 = "10.0.10.77";
    in
    {
      # machine's hostname
      hostName = "hekate";
      # this has to be a unique 32-bit number. ZFS requires us to define this.
      hostId = "4ECA7E00";

      # The global useDHCP flag is deprecated, therefore explicitly set to false
      # here. Per-interface useDHCP will be mandatory in the future, so this
      # generated config replicates the default behaviour.
      useDHCP = false;

      # Configure the primary 10GbE NIC statically, rather than with DHCP. This
      # mostly saves time when resuming from suspend. NetworkManager takes down
      # the interface when suspending, and the DHCP exchange when bringing it
      # back up takes several seconds.
      networkmanager.ensureProfiles.profiles.${primaryNic} = {
        connection = {
          id = "${primaryNic}";
          type = "ethernet";
          autoconnect = true;
          autoconnect-priority = 10;
        };
        ethernet.mac-address = "7c:c2:55:6a:76:08";
        ipv4 = {
          method = "manual";
          address1 = "${primaryIpv4}/21,${gatewayIpv4}";
          dns = "${gatewayIpv4};";
          dns-search = "home.elizas.website;";
        };
        ipv6.method = "auto";
      };
    };


  #### Boot configuration ####
  boot = {
    loader = {
      # Use the systemd-boot EFI boot loader.
      systemd-boot = {
        enable = true;
        configurationLimit = 16;
      };
      efi.canTouchEfiVariables = true;
    };

    initrd.supportedFilesystems = [ "zfs" ];
    # Root zpool is not encrypted.
    zfs.requestEncryptionCredentials = false;
    # Force-import the root pool at boot (`zpool import -f`). This is fine to do
    # for the root zpool, as it is not shared over the network.
    zfs.forceImportRoot = false;

    kernelModules = [ "bnxt_en" "e1000e" "alx" "r8169" "igb" "cdc_ether" "r8152" ];
    # TODO(eliza): this could be a static IP so that we don't depend on DHCP
    # working to boot...
    kernelParams = [
      "ip=dhcp"
    ];
    initrd.systemd = {
      # Allow a root rescue shell in the initrd emergency target. Without this,
      # a failed pool import (or any stage-1 failure) drops to emergency mode
      # with root locked, which strands a headless box. This is reachable only
      # *before* the pool is unlocked, so it exposes no decrypted data. It's
      # just for debugging, and manually unlocking the pool if necessary.
      emergencyAccess = true;
    };
  };

  # This is a desktop machine. Use the high-performance frequency profile rather
  # than the low-power one.
  powerManagement.cpuFreqGovernor = "performance";

  # enable ssh early
  systemd.services.sshd.wantedBy = pkgs.lib.mkForce [ "multi-user.target" ];

  # `/etc` is its own ZFS dataset (see disko-config.nix), and
  # `switch-to-configuration` restarts (unmounts + remounts) a changed
  # `etc.mount` rather than reloading it in place as it does for `/` and `/nix`.
  # This can blip the `/etc` filesystem in and out of existence for a moment,
  # causing systemd services which read/write files that should exist in `/etc`
  # to transiently fail when the configuration is reloaded. Therefore, bind them
  # to requiring the mount for `/etc` so that they don't restart until it has
  # been re-mounted.
  #
  # TODO(eliza): i should probably get around to opening an upstream issue for
  # actually fixing this...
  systemd.services.systemd-tpm2-setup.unitConfig.RequiresMountsFor = "/etc";
  systemd.services.accounts-daemon.unitConfig.RequiresMountsFor = "/etc";


  # i have 48 threads
  nix.settings.max-jobs = 48;

  users.motd = ''
    ┌┬────────────────┐
    ││ ELIZA NETWORKS │
    └┴────────────────┘
    ${config.networking.hostName}: engineering
  '';

  # services.smfc = {
  #   enable = false;
  #   smartmontools.enable = true;
  #   nvidia-smi.enable = false;
  #   logLevel = "info";
  #   zones.hd = {
  #     enabled = true;
  #     ipmi_zone = [ 1 ];
  #     temp_calc = 1;
  #     steps = 4;
  #     polling = 10;
  #     sensitivity = 2.0;
  #     min_temp = 32.0;
  #     max_temp = 46.0;
  #     min_level = 35;
  #     max_level = 100;
  #     hd_names = [
  #       "/dev/disk/by-id/ata-Samsung_SSD_850_EVO_250GB_S3PZNF0JA28518H"
  #       "/dev/disk/by-id/nvme-WUS4C6432DSP3X3_A079DDAA"
  #       "/dev/disk/by-id/nvme-WUS4C6432DSP3X3_A079E3F9"
  #       "/dev/disk/by-id/nvme-WUS4C6432DSP3X3_A079E4D6"
  #       "/dev/disk/by-id/nvme-WUS4C6432DSP3X3_A084A645"
  #     ];
  #   };
  # };

  environment.systemPackages = with pkgs; [
    fwupd
    lsscsi
  ];

  # fwupd: firmware update
  services.fwupd.enable = true;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system - see https://nixos.org/manual/nixos/stable/#sec-upgrading for how
  # to actually do that.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "25.05"; # Did you read the comment?
}
