{ config, pkgs, lib, ... }:
let
  cfg = config.profiles.age;
  # Where the post-quantum host identity kinds write the identity's recipient.
  pqPubPath = "/etc/age/host-identity.pub";
in
with lib;
{
  options.profiles.age =
    {
      enable = mkEnableOption "configuration for Age encryption";

      tpmHostIdentity = {
        enable = mkEnableOption ''
          decryption of this host's agenix secrets with a TPM-sealed age
          identity (via `age-plugin-tpm`), rather than with its SSH host key.

          This is suitable for use on hosts where the SSH host key is not usable
          by age (i.e. because it also lives in the TPM), or on hosts where the
          SSH host key would be stored in plaintext (i.e. systems with unencrypted
          root file systems).  With this setting enabled, secret decryption gets
          its own TPM-bound age identity at `/etc/age/host-identity.txt`, which
          keeps secrets decryptable only on this host's TPM.

          The identity file is generated automatically on first boot by the
          `age-host-identity` systemd service if it does not already exist. After
          it is generated you must read back its recipient and set it as
          `age.rekey.hostPubkey`, then `agenix rekey` and rebuild. The recipient
          cannot be derived at evaluation time because the key is sealed to the
          running host's TPM.

          Enabling this selects `profiles.age.hostIdentity.kind = "tpm-p256"`.'';
      };

      hostIdentity = {
        kind = mkOption {
          type = types.enum [ "ssh" "tpm-p256" "pq-file" "pq-tpm" ];
          default = if cfg.tpmHostIdentity.enable then "tpm-p256" else "ssh";
          defaultText = literalExpression
            ''if config.profiles.age.tpmHostIdentity.enable then "tpm-p256" else "ssh"'';
          description = ''
            The kind of age identity this host decrypts its agenix secrets with.

            - `"ssh"`: the host's SSH host keys, which agenix uses by default
              when OpenSSH is enabled. This profile configures nothing.
            - `"tpm-p256"`: a P-256 identity that never leaves the TPM, used
              through `age-plugin-tpm`. See
              {option}`profiles.age.tpmHostIdentity.enable`.
            - `"pq-file"`: a post-quantum hybrid ML-KEM-768 + X25519 native age
              identity (`age-keygen -pq`), stored unencrypted (mode 0600) at
              `/etc/age/host-identity.txt`. This protects the encrypted secrets
              in the repository against "harvest now, decrypt later" attacks,
              but not against anyone who can read the host's root file system.
            - `"pq-tpm"`: the same kind of post-quantum identity, encrypted
              with `systemd-creds` to this host's TPM and bound to the PCRs in
              {option}`profiles.age.hostIdentity.tpm.pcrs`. It is stored as the
              encrypted system credential
              `/etc/credstore.encrypted/age-host-identity`, which systemd
              decrypts into `agenix-install-secrets.service`'s credentials
              directory (on tmpfs) each time that unit starts. The plaintext
              identity is never written to disk, but unlike `"tpm-p256"` it
              is in memory while agenix runs. This requires agenix's
              systemd-service mode, so `systemd.sysusers.enable` or
              `services.userborn.enable` must be `true`.

            For every kind except `"ssh"`, the `age-host-identity` systemd
            service generates the identity on first boot, if it does not
            already exist: a TPM-bound key can only be created on the target,
            and no private key should pass through the Nix store. For the
            post-quantum kinds, the service also writes the recipient
            (`age1pq1...`) to `/etc/age/host-identity.pub` and prints it to
            the journal. Set it as `age.rekey.hostPubkey`, run
            `agenix rekey`, and redeploy. Until then, services that need
            secrets fail to start, but the host still boots.
          '';
        };

        tpm.pcrs = mkOption {
          type = types.listOf (types.ints.between 0 23);
          default = [ 7 ];
          example = [ ];
          description = ''
            The TPM PCRs that a `"pq-tpm"` host identity is bound to (the
            `--tpm2-pcrs=` argument to `systemd-creds encrypt`). The TPM only
            unseals the identity while these PCRs have the values they had
            when it was generated. An empty list binds the identity to this
            TPM without any PCR policy.

            The PCR values are captured when the identity is generated.
            Changing this option does not affect an existing identity; to
            apply it, regenerate the identity as described below.

            PCR 7 records the Secure Boot policy: whether Secure Boot is
            enabled, and the PK, KEK, db, and dbx contents. Binding to it is
            only meaningful when Secure Boot is enforced. Without Secure
            Boot, any operating system booted on this machine sees the same
            PCR 7 value, and can unseal the identity.

            When a bound PCR changes, for example after a firmware or dbx
            update, or a change to the Secure Boot keys or enforcement, the
            TPM refuses to unseal the identity and agenix can no longer
            decrypt this host's secrets. To recover:

            1. Delete `/etc/credstore.encrypted/age-host-identity` and run
               `systemctl restart age-host-identity.service` (or reboot) to
               generate a new identity bound to the current PCR values.
            2. Set `age.rekey.hostPubkey` to the new recipient from
               `/etc/age/host-identity.pub`.
            3. Run `agenix rekey`, and redeploy.
          '';
        };
      };
    };

  config = mkIf cfg.enable (
    mkMerge [
      {
        environment.systemPackages = with pkgs;
          [ rage age-plugin-tpm ];
        age.rekey = {
          # The path to the master identity used for decryption. See the
          # option's description for more information.
          masterIdentities = [{
            identity = ../../../secrets/master-identities/1password-ssh.pub;
            pubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICNWunZTkQnvkKi6gbeRfOXaIg4NL0OiE0SIXosxRP6s";
          }];
          storageMode = "local";
          # Choose a directory to store the rekeyed secrets for this host. This
          # cannot be shared with other hosts. Please refer to this path from
          # your flake's root directory and not by a direct path literal like
          # ./secrets
          localStorageDir = ../../.. + "/secrets/rekeyed/${config.networking.hostName}";

          # The path where all generated secrets should be stored by default. If
          # set, this automatically sets age.secrets.<name>.rekeyFile to a
          # default value in this directory, for any secret that defines a
          # generator.
          generatedSecretsDir = ../../.. + "/secrets/generated";
          # 1Password's plugins (`age-plugin-1p` + `_1password-cli`) are added
          # conditionally below, only on hosts where 1Password is enabled.
          agePlugins = with pkgs; [
            age-plugin-tpm
          ];
        };

        # The agenix activation script decrypts secrets with a minimal PATH that
        # excludes `environment.systemPackages`, so upstream `age` cannot find
        # plugin binaries when a host decrypts with a plugin-based identity,
        # such as `age-plugin-tpm`. Using `age.rekey.agePlugins` only puts
        # plugins on PATH for the rekeying step, not for host-side activation
        # (see oddlama/agenix-rekey#154 and #155). Wrap `age` so the configured
        # plugins are on its PATH at runtime too.
        age.ageBin = getExe (pkgs.writeShellApplication {
          name = "age-wrapped";
          runtimeInputs = with pkgs; [ age ] ++ config.age.rekey.agePlugins;
          text = ''
            exec age "$@"
          '';
        });
      }
      {
        assertions = [
          {
            assertion = cfg.tpmHostIdentity.enable -> cfg.hostIdentity.kind == "tpm-p256";
            message = ''
              `profiles.age.tpmHostIdentity.enable` selects the "tpm-p256" host identity, but
              `profiles.age.hostIdentity.kind` is set to "${cfg.hostIdentity.kind}". Remove one of the two settings.
            '';
          }
        ];
      }
      # TPM-sealed *age* host identity.
      (mkIf (cfg.hostIdentity.kind == "tpm-p256") (
        let hostidPath = "/etc/age/host-identity.txt"; in {
          assertions = [
            {
              assertion = config.security.tpm2.enable;
              message = "`security.tpm2.enable` must be `true` in order to use TPM-sealed age host identities.";
            }
          ];
          # Point decryption at the TPM identity stub. The stub only *references*
          # the TPM-sealed key (the secret never leaves the TPM); setting this,
          # rather than relying on the SSH-host-key default, also clears the
          # `age.identityPaths must be set` assertion.
          age.identityPaths = [ hostidPath ];

          # Generate the identity on first boot if the host does not already have
          # one. The key is sealed to this machine's TPM, so it cannot be
          # generated ahead of time on the build host; it must be created on the
          # target. The `ConditionPathExists` guard makes this a one-shot
          # bootstrap that never clobbers an existing identity.
          #
          # This only mints the identity. The admin still has to read back its
          # recipient, set it as `age.rekey.hostPubkey`, `agenix rekey`, and
          # rebuild. The recipient is build-time input and cannot be known
          # until the key exists. Until then, secret-dependent services fail to
          # start, but the host still boots.
          systemd.services.age-host-identity = {
            description = "Generate the TPM-sealed age host identity";
            wantedBy = [ "multi-user.target" ];
            unitConfig = {
              ConditionPathExists = "!${hostidPath}";
              # Bind this unit to the `/etc` mount. Where `/etc` is its own
              # filesystem, the mount can be torn down and rebuilt out from under
              # running services, such as by `switch-to-configuration` restarting
              # `etc.mount`. If this happens, the `ConditionPathExists` would
              # incorrectly re-run the service, since the host-identity file would
              # blip out of existence...and then it would try to write to a
              # filesystem that is unmounted and fail spuriously. This is not
              # actually that bad, because the host identity will actually have
              # existed all along and will come back when `/etc` is mounted, but
              # it causes a spurious failure, which makes me feel sad.
              RequiresMountsFor = "/etc";
            };
            path = [ pkgs.age-plugin-tpm ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
            };
            script = ''
              HOST_ID_PATH=${lib.escapeShellArg hostidPath}
              install -d -m 0700 /etc/age
              age-plugin-tpm --generate -o "$HOST_ID_PATH"
              chmod 0600 "$HOST_ID_PATH"
              echo "generated a new TPM-sealed age identity at $HOST_ID_PATH"
              echo "its recipient is:"
              # Use --tpm-recipient so the recipient carries the age1tpm1 prefix
              # rather than age1tag1; agenix-rekey resolves the plugin from the
              # prefix and there is no age-plugin-tag binary.
              age-plugin-tpm -y "$HOST_ID_PATH" --tpm-recipient
            '';
          };
        }
      ))
      # Post-quantum age host identity in a plain file.
      (mkIf (cfg.hostIdentity.kind == "pq-file") (
        let hostidPath = "/etc/age/host-identity.txt"; in {
          age.identityPaths = [ hostidPath ];

          # Generate the identity on first boot. The `tpm-p256` unit above
          # explains the `ConditionPathExists` guard and the `/etc` mount
          # binding. The identity is generated under a temporary name and moved
          # into place last, so that the guard only stops this unit from running
          # again once the recipient has also been written.
          systemd.services.age-host-identity = {
            description = "Generate the post-quantum age host identity";
            wantedBy = [ "multi-user.target" ];
            unitConfig = {
              ConditionPathExists = "!${hostidPath}";
              RequiresMountsFor = "/etc";
            };
            path = [ pkgs.age ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
            };
            script = ''
              HOST_ID_PATH=${escapeShellArg hostidPath}
              PUB_PATH=${escapeShellArg pqPubPath}
              install -d -m 0700 /etc/age
              rm -f "$HOST_ID_PATH.tmp" "$PUB_PATH.tmp"
              age-keygen -pq -o "$HOST_ID_PATH.tmp"
              age-keygen -y -o "$PUB_PATH.tmp" "$HOST_ID_PATH.tmp"
              chmod 0644 "$PUB_PATH.tmp"
              mv "$PUB_PATH.tmp" "$PUB_PATH"
              chmod 0600 "$HOST_ID_PATH.tmp"
              mv "$HOST_ID_PATH.tmp" "$HOST_ID_PATH"
              echo "generated a new post-quantum age identity at $HOST_ID_PATH"
              echo "its recipient (also written to $PUB_PATH) is:"
              cat "$PUB_PATH"
            '';
          };
        }
      ))
      # Post-quantum age host identity, sealed to the TPM as a systemd
      # credential.
      (mkIf (cfg.hostIdentity.kind == "pq-tpm") (
        let
          credName = "age-host-identity";
          credstoreDir = "/etc/credstore.encrypted";
          credPath = "${credstoreDir}/${credName}";
          pcrs = concatMapStringsSep "+" toString cfg.hostIdentity.tpm.pcrs;
        in
        {
          assertions = [
            {
              assertion = config.systemd.sysusers.enable || config.services.userborn.enable;
              message = ''
                profiles.age.hostIdentity.kind = "pq-tpm" requires `services.userborn.enable = true`
                (which works with `users.mutableUsers = true`) or `systemd.sysusers.enable = true`.
                Otherwise, agenix decrypts secrets in an activation script instead of in
                `agenix-install-secrets.service`, and systemd has no unit to pass the TPM-sealed
                identity credential to.
              '';
            }
            {
              assertion = config.boot.initrd.systemd.tpm2.enable;
              message = ''
                profiles.age.hostIdentity.kind = "pq-tpm" requires `boot.initrd.systemd.tpm2.enable = true`.
                `agenix-install-secrets.service` runs before stage 2 udev, so the initrd has to load the
                TPM driver for systemd to be able to unseal the host identity credential.
              '';
            }
          ];

          # systemd unseals the credential into the unit's credentials directory
          # when it starts the unit. agenix interpolates `age.identityPaths` into
          # its script at evaluation time, so this has to be the literal path
          # that systemd documents for system services, rather than
          # `$CREDENTIALS_DIRECTORY`.
          age.identityPaths = [ "/run/credentials/agenix-install-secrets.service/${credName}" ];

          # This unit only exists in agenix's systemd-service mode, which the
          # first assertion above requires.
          #
          # `ImportCredential=` skips a credential that is missing or cannot be
          # unsealed (systemd logs a warning, and agenix then warns that it has
          # no readable identity), whereas `LoadCredentialEncrypted=` fails the
          # unit. The credential is missing whenever this unit runs before
          # `age-host-identity` has generated it: on first boot, and during the
          # `switch-to-configuration` that first enables this kind. Failing the
          # unit there would fail the switch, and make deploy-rs roll back the
          # deployment that is supposed to create the identity. Either way, the
          # consequence is the same: no secrets are decrypted, and the services
          # that need them fail.
          #
          # `ImportCredential=` prefers credentials that the service manager
          # itself received (from a hypervisor, the initrd, or the kernel
          # command line), and `/etc/credstore`, over the encrypted credential
          # store. Another credential with this name could therefore replace
          # the identity, but it could not decrypt secrets encrypted to this
          # host's recipient.
          #
          # This unit must NOT be ordered after `tpm2.target`. That target is
          # ordered after the TPM's device units, which only appear once stage 2
          # `systemd-udevd` has started, and udevd is ordered after
          # `systemd-sysusers.service` (which userborn aliases), which this unit
          # is ordered before. There is no ordering cycle for systemd to break:
          # the device jobs just wait for their 90 second timeout on every
          # boot. Instead, the initrd loads the TPM driver (see the second
          # assertion above), so the TPM's device node already exists when
          # systemd starts this unit.
          systemd.services.agenix-install-secrets = {
            unitConfig.RequiresMountsFor = credstoreDir;
            serviceConfig.ImportCredential = credName;
          };

          # Generate the identity on first boot. The `tpm-p256` unit above
          # explains the `ConditionPathExists` guard and the `/etc` mount
          # binding.
          #
          # The plaintext identity only ever passes through pipes, so it is
          # never written to any file system. `systemd-creds` seals it to the
          # TPM with the current values of the configured PCRs. Then the unit
          # unseals the new credential once, which checks that the TPM releases
          # it, and derives the recipient from what it releases. The credential
          # is written under a temporary name and moved into place last, so
          # that the guard only stops this unit from running again once both
          # steps have succeeded.
          systemd.services.age-host-identity = {
            description = "Generate the TPM-sealed post-quantum age host identity";
            wantedBy = [ "multi-user.target" ];
            wants = [ "tpm2.target" ];
            after = [ "tpm2.target" ];
            unitConfig = {
              ConditionPathExists = "!${credPath}";
              RequiresMountsFor = "/etc";
            };
            path = [ pkgs.age ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
            };
            script = ''
              set -o pipefail
              CRED_PATH=${escapeShellArg credPath}
              PUB_PATH=${escapeShellArg pqPubPath}
              install -d -m 0700 /etc/age ${escapeShellArg credstoreDir}
              rm -f "$CRED_PATH.tmp" "$PUB_PATH.tmp"
              age-keygen -pq \
                | systemd-creds encrypt --name=${credName} --with-key=tpm2 \
                    --tpm2-pcrs=${escapeShellArg pcrs} - "$CRED_PATH.tmp"
              systemd-creds decrypt --name=${credName} "$CRED_PATH.tmp" - \
                | age-keygen -y -o "$PUB_PATH.tmp"
              chmod 0644 "$PUB_PATH.tmp"
              mv "$PUB_PATH.tmp" "$PUB_PATH"
              mv "$CRED_PATH.tmp" "$CRED_PATH"
              echo "generated a new post-quantum age identity, sealed to the TPM with PCRs [${pcrs}], at $CRED_PATH"
              echo "its recipient (also written to $PUB_PATH) is:"
              cat "$PUB_PATH"
            '';
          };
        }
      ))
      # If 1Password is enabled, add the 1Password age plugins. The master
      # identity lives in 1Password, so these are only needed where 1Password
      # is enabled (i.e. the host you run `agenix rekey` from).
      # Scoping them here keeps `_1password-cli` (and an aarch64 build of it)
      # out of the closures of hosts that never touch 1Password, e.g. the Pis.
      # `agenix rekey` still gets `_1password-cli` for decrypting the master
      # identity, because its aggregate ageWrapper unions every host's plugins
      # and picks it up from a 1Password-enabled host (the rekey controller).
      (mkIf config.programs._1password.enable {
        environment.systemPackages = [ pkgs.age-plugin-1p ];
        age.rekey.agePlugins = with pkgs; [ age-plugin-1p _1password-cli ];
      })
      # If the YubiKey profile is enabled, add the YubiKey age plugin, so
      # identities minted by `ykprovision` (see profiles/yubikey.nix) are
      # usable for decryption and as agenix-rekey master identities. Scoped
      # like the 1Password plugins above: only hosts that use YubiKeys need
      # it, and `agenix rekey`'s aggregate ageWrapper picks it up from any
      # YubiKey-enabled host.
      (mkIf config.profiles.yubikey.enable {
        environment.systemPackages = [ pkgs.age-plugin-yubikey ];
        age.rekey.agePlugins = with pkgs; [ age-plugin-yubikey ];
      })
    ]
  );
}
