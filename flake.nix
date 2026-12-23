{
  description = "Eliza's NixOS and Home-Manager configuration flake";

  ############################################################################
  #### NIX CONFIG ############################################################
  nixConfig = {
    extra-substituters = [
      "https://nix-community.cachix.org"
      "https://cosmic.cachix.org/"
      "https://nixos-raspberrypi.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "cosmic.cachix.org-1:Dya9IyXD4xdBehWjrkPv6rtxpmMdRel02smYzA85dPE="
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
    ];
  };

  ############################################################################
  #### INPUTS ################################################################
  inputs =
    {

      ### nixpkgs selection ##################################################
      # currently, i'm using nixpkgs-weekly to try to reduce exposure to
      # supply-chain attacks.

      # nixpkgs-stable.url = "github:NixOS/nixpkgs?ref=nixos-24.11";
      # nixpkgs.url = "github:NixOS/nixpkgs?ref=nixos-unstable";
      nixpkgs.url = "https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1";

      flake-utils.url = "github:numtide/flake-utils";
      flake-parts.url = "github:hercules-ci/flake-parts";

      # agenix and agenix-rekey
      agenix = {
        url = "github:ryantm/agenix";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          # don't download nix-darwin deps as this flake only contains Linux
          # configurations.
          ### NOTE: remove this line to enable nix-darwin support!!! ###
          # darwin.follows = "";
        };
      };
      agenix-rekey = {
        url = "github:oddlama/agenix-rekey";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          flake-parts.follows = "flake-parts";
        };
      };

      # for building Rust packages
      rust-overlay = {
        url = "github:oxalica/rust-overlay";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      # deploy-rs: for remote deployments
      deploy-rs = {
        url = "github:serokell/deploy-rs";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      # declarative disk partitioning
      disko = {
        url = "github:nix-community/disko/latest";
        inputs.nixpkgs.follows = "nixpkgs";
      };

      # declarative, non-destructive ZFS dataset management for Disko.
      disko-zfs = {
        url = "github:numtide/disko-zfs";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          flake-parts.follows = "flake-parts";
          disko.follows = "disko";
        };
      };

      home = {
        url = "github:nix-community/home-manager";
        inputs.nixpkgs.follows = "nixpkgs";
      };

      nixos-hardware.url = "github:nixos/nixos-hardware/master";

      nixos-raspberrypi = {
        url = "github:nvmd/nixos-raspberrypi";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      utils = {
        url = "github:gytis-ivaskevicius/flake-utils-plus/v1.4.0";
        inputs.flake-utils.follows = "flake-utils";
      };

      vu-server = {
        url = "github:hawkw/vu-server-flake";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      vupdaters = {
        url = "https://flakehub.com/f/mycoliza/vupdaters/0.1.121.tar.gz";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          vu-server.follows = "vu-server";
          rust-overlay.follows = "rust-overlay";
        };
      };

      # UEFI Secure Boot support (theseus, tranquility)
      lanzaboote = {
        url = "github:nix-community/lanzaboote/v1.1.0";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          rust-overlay.follows = "rust-overlay";
        };
      };


      # fw ectool as configured for FW13 7040 AMD (until patch is upstreamed)
      fw-ectool = {
        url = "github:tlvince/ectool.nix";
        inputs.nixpkgs.follows = "nixpkgs";
      };

      # # depend on the latest `atuin` in order to enable daemon mode
      # atuin = {
      #   url = "github:atuin-sh/atuin/main";
      #   inputs = {
      #     nixpkgs.follows = "nixpkgs";
      #     flake-utils.follows = "flake-utils";
      #   };
      # };

      eclssd = {
        # url = "github:hawkw/eclssd/6de42a256f547bba72bda5274b3d42dc574676e8";
        url = "https://flakehub.com/f/mycoliza/eclssd/0.1.127.tar.gz";
        inputs = {
          nixpkgs.follows = "nixpkgs";
          rust-overlay.follows = "rust-overlay";
          flake-utils.follows = "flake-utils";
        };
      };

      ghostty = {
        url = "github:ghostty-org/ghostty";
        inputs = {
          # nixpkgs.follows = "nixpkgs";
          home-manager.follows = "home";
        };
      };

      # Nix formatter in Rust
      alejandra = {
        url = "github:kamadorueda/alejandra/3.1.0";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      smfc = {
        url = "github:hawkw/smfc-flake";
        inputs.nixpkgs.follows = "nixpkgs";
      };

      claude-code = {
        url = "github:sadjow/claude-code-nix";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

      # TPM2.0-backed SSH host keys using ssh-tpm-agent.
      ssh-tpm-hostkeys = {
        url = "github:visualphoenix/ssh-tpm-hostkeys";
        inputs = {
          nixpkgs.follows = "nixpkgs";
        };
      };

    };

  ############################################################################
  #### OUTPUTS ###############################################################
  outputs =
    { self
    , nixpkgs
    , nixos-hardware
    , nixos-raspberrypi
    , home
    , utils
    , rust-overlay
    , deploy-rs
    , flake-parts
    , ...
    }@inputs:
    let
      config = {
        allowUnfree = true;
        input-fonts.acceptLicense = true;
        # needed for Obsidian 1.4.16; this version of Electron is EOL but the nixpkgs
        # package for Obsidian hasn't been updated to a newer electron yet.
        #
        # TODO: remove this once https://github.com/NixOS/nixpkgs/issues/263764
        # is resolved...
        permittedInsecurePackages = [ "electron-26.3.0" ];
      };
      overlays = [
        (import ./pkgs/overlay.nix)
        rust-overlay.overlays.default
        # lix overlay
        (final: prev: {
          inherit (prev.lixPackageSets.stable)
            nixpkgs-review
            nix-eval-jobs
            nix-fast-build
            colmena;
        })
        # inputs.atuin.overlays.default
        # add alejandra package
        (_: prev: { alejandra = inputs.alejandra.defaultPackage.${prev.stdenv.hostPlatform.system}; })
        # add ghostty package
        (_: prev: { ghostty = inputs.ghostty.packages.${prev.stdenv.hostPlatform.system}.ghostty; })
        # add ECLSSD
        (_: prev: { eclssd = inputs.eclssd.packages.${prev.stdenv.hostPlatform.system}.eclssd; })
        # add fw-ectool package
        # TODO(eliza): it would be nice if this was only added for the framework
        # system config...
        (_: prev: { fw-ectool = inputs.fw-ectool.packages.${prev.stdenv.hostPlatform.system}.ectool; })
        inputs.claude-code.overlays.default
      ];

      lib = import ./lib;
    in
    flake-parts.lib.mkFlake { inherit inputs; }
      {
        imports = [
          inputs.agenix-rekey.flakeModule
        ];

        perSystem = { config, pkgs, system, ... }: with pkgs; with lib; {
          # agenix-rekey defaults to rage, which (as of 0.12.1) cannot encrypt
          # to the post-quantum `age1pq1...` recipients generated by
          # `profiles.age.hostIdentity.kind = "pq-file"` and `"pq-tpm"` by
          # itself. Instead, rage looks for an `age-plugin-pq` on PATH, and
          # fails if it can't find one. On the other hand, age (1.3+) supports
          # PQ recipients natively.
          agenix-rekey.agePackage = pkgs.age;

          devShells.default = mkShell {
            buildInputs = [
              deploy-rs.packages.${system}.default
              inputs.disko.packages.${system}.disko
            ];
            nativeBuildInputs = [
              # Add `agenix-rekey` to the dev shell so that the `agenix` command is
              # always avaialable.
              config.agenix-rekey.package
              # config.programs._1password.package
            ];
          };

          checks = import ./modules/nixos/profiles/zfs/checks.nix
            {
              inherit pkgs;
              inherit (inputs) nixpkgs disko disko-zfs;
            }
          # The age checks boot VMs with KVM, and are only wired up for
          # x86_64-linux.
          // pkgs.lib.optionalAttrs (system == "x86_64-linux") (import ./modules/nixos/profiles/age-checks.nix {
            inherit pkgs;
            inherit (inputs) nixpkgs agenix agenix-rekey;
          });
        };

        flake = {
          ##########################
          ## NixOS configurations ##
          ##########################
          nixosConfigurations = lib.genNixOSHosts {
            inherit inputs config overlays self;

            # include the home-manager configuration for the `eliza` user as
            # part of the NixOS configuration for each host.
            homeManager = {
              user = "eliza";
              baseModules = [ self.homeModules.default ];
            };

            baseModules = [
              utils.nixosModules.autoGenFromInputs
              self.nixosModules.default
              home.nixosModules.home-manager
              inputs.vu-server.nixosModules.default
              inputs.vupdaters.nixosModules.default
              inputs.eclssd.nixosModules.default
              inputs.disko.nixosModules.disko
              inputs.disko-zfs.nixosModules.default
              inputs.smfc.nixosModules.default
              inputs.ssh-tpm-hostkeys.nixosModules.default
              # agenix
              inputs.agenix.nixosModules.default
              inputs.agenix-rekey.nixosModules.default

            ];
          };

          ####################
          ## NixOS modules ###
          ####################
          nixosModules.default = import ./modules/nixos;

          ##########################
          ## Home Manager modules ##
          ##########################
          # home-manager configurations are built as part of each host's
          # `nixosConfigurations` entry (see above) rather than as standalone
          # `homeConfigurations`. however, we must include the home-manager
          # *modules* as a flake output so they can be referenced by the HM
          # configs.
          homeModules.default = import ./modules/home;

          ####################
          ## NixOS (images) ##
          ####################
          images =
            let
              mkPiImage = { hostname, imageKind ? "sd-image-rpi3" }:
                (self.nixosConfigurations.${hostname}.extendModules {
                  modules = [
                    nixos-raspberrypi.nixosModules.${imageKind}
                  ];
                }).config.system.build.sdImage;
            in
            {
              clavius = mkPiImage { hostname = "clavius"; };
              tycho = mkPiImage { hostname = "tycho"; };
            };

          #####################
          ## deploy-rs nodes ##
          #####################
          deploy = {
            # enable SSH agent forwarding when deploying. this is needed to auth
            # using a yubikey SSH key for sudo.
            sshOpts = [ "-A" ];

            nodes =
              let
                mkNode = { hostname, domain ? ".sys.home.elizas.website", system ? "x86_64-linux", extraOpts ? { } }: {
                  hostname = "${hostname}${domain}";
                  profiles.system = ({
                    sshUser = "eliza";
                    path = deploy-rs.lib.${system}.activate.nixos self.nixosConfigurations.${hostname};
                    user = "root";
                  } // extraOpts);
                };
              in
              {
                # clavius = mkNode {
                #   hostname = "clavius";
                #   system = "aarch64-linux";
                #   extraOpts = { sshOpts = [ "-t" ]; };
                # };

                # tycho = mkNode {
                #   hostname = "tycho";
                #   system = "aarch64-linux";
                #   extraOpts = { sshOpts = [ "-t" ]; };
                # };

                # noctis = mkNode { hostname = "noctis"; };

                tereshkova = mkNode { hostname = "tereshkova"; };

                hekate = mkNode {
                  hostname = "hekate";
                  extraOpts = {
                    # this system has more, faster cores than my laptop, so
                    # always do the build on the deploy target.
                    remoteBuild = true;
                  };
                };

                tranquility = mkNode { hostname = "tranquility"; };
              };
          };

          ################
          ## checks ######
          ################
          checks = builtins.mapAttrs (system: deployLib: deployLib.deployChecks self.deploy) deploy-rs.lib;
        };

        systems = [ "x86_64-linux" "aarch64-linux" ];
      };
}
