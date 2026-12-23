{ config, pkgs, lib, ... }:
let
  cfg = config.profiles.age;
  kind = cfg.hostIdentity.kind;
  isPq = kind == "pq-file" || kind == "pq-tpm";

  # The `age-plugin-tpm` identity stub of the "tpm-p256" kind. Hosts that
  # used that kind still have this file after moving to a post-quantum kind,
  # so the post-quantum kinds must never write to this path: the first-boot
  # unit's `ConditionPathExists=!` guard would find the stub and never
  # generate the new identity.
  legacyIdentityPath = "/etc/age/host-identity.txt";
  # Where the "pq-file" kind stores its identity.
  pqIdentityPath = "/etc/age/host-identity-pq.txt";
  # Where the post-quantum kinds write the identity's recipient.
  pqPubPath = "/etc/age/host-identity-pq.pub";

  # Whether this host still decrypts with the "tpm-p256" identity: either it
  # uses that kind, or it is moving off it (see `legacyTpm.keep`).
  keepLegacy = isPq && cfg.hostIdentity.legacyTpm.keep;
  needsTpmPlugin = kind == "tpm-p256" || keepLegacy;

  # Whether agenix decrypts in `agenix-install-secrets.service` (at sysinit)
  # rather than in an activation script. This is the condition agenix's own
  # module uses.
  agenixUsesService = config.systemd.sysusers.enable || config.services.userborn.enable;

  docPath = "docs/tpm-host-identity.md";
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
            The kind of age identity this host uses to decrypt its agenix secrets.

            - `"ssh"`: the host's SSH host keys. This is agenix's default host
              identity when OpenSSH is enabled. If "ssh" is selected for a given
              host, it will use the default agenix behavior.

            - `"tpm-p256"`: a P-256 identity that never leaves the TPM, used
              through `age-plugin-tpm`. See
              {option}`profiles.age.tpmHostIdentity.enable`.

            - `"pq-file"`: a post-quantum hybrid ML-KEM-768 + X25519 native age
              identity (`age-keygen -pq`), stored unencrypted (mode 0600) at
              `/etc/age/host-identity-pq.txt`. This protects the encrypted
              secrets in the repository against "harvest now, decrypt later"
              attacks, but not against anyone who can read the host's root file
              system.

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
            (`age1pq1...`) to `/etc/age/host-identity-pq.pub` and prints it
            to the journal. Set it as `age.rekey.hostPubkey`, run
            `agenix rekey`, and redeploy. Until then, services that need
            secrets fail to start, but the host still boots. To move a host
            from `"tpm-p256"` to a post-quantum kind without that window,
            see {option}`profiles.age.hostIdentity.legacyTpm.keep`.

            The post-quantum kinds never touch `/etc/age/host-identity.txt`,
            which is where `"tpm-p256"` keeps its identity.

            `${docPath}` in this repository describes what each host's
            identity is bound to, and how to recover it.
          '';
        };

        legacyTpm.keep = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Whether to keep decrypting with this host's `"tpm-p256"` identity
            (`/etc/age/host-identity.txt`, through `age-plugin-tpm`) while it
            moves to a post-quantum {option}`profiles.age.hostIdentity.kind`.
            Only valid with `"pq-file"` and `"pq-tpm"`.

            When `true`, the legacy identity is the last entry of
            `age.identityPaths`, after the new one, and `age-plugin-tpm` is
            on the PATH of the `age` that agenix runs and in
            `age.rekey.agePlugins`. Secrets that are still encrypted to the
            old `age1tpm1...` recipient keep decrypting, so the host can
            boot the new configuration, generate its new identity, and be
            rekeyed to it without a window in which its services have no
            secrets. `age` only runs the plugin for files that the new
            identity cannot decrypt.

            With `"pq-tpm"`, agenix decrypts in
            `agenix-install-secrets.service` at sysinit, before stage 2 udev
            has started. `age-plugin-tpm` opens `/dev/tpmrm0` directly (not
            through `tpm2-abrmd`), and the initrd's TPM driver has created
            that node by then.

            The sequence is: deploy with this set; read the new recipient
            from `/etc/age/host-identity-pq.pub`; set it as
            `age.rekey.hostPubkey`; `agenix rekey`; deploy; set this to
            `false`; deploy; delete `/etc/age/host-identity.txt`. Evaluation
            fails if this is `false` while `age.rekey.hostPubkey` is still an
            `age1tpm1...` recipient, because the host could then decrypt none
            of its secrets.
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

            The PCR values are captured when the identity is generated, and
            when `age-host-identity-reseal` re-binds it. Changing this option
            does not affect an existing identity; to apply it, run
            `age-host-identity-reseal --rebind`, or regenerate the identity
            as described below.

            PCR 7 records the Secure Boot policy: whether Secure Boot is
            enabled, and the PK, KEK, db, and dbx contents. Binding to it is
            only meaningful when Secure Boot is enforced. Without Secure
            Boot, any operating system booted on this machine sees the same
            PCR 7 value, and can unseal the identity.

            When a bound PCR changes, for example after a firmware or dbx
            update, or a change to the Secure Boot keys or enforcement, the
            TPM refuses to unseal the identity and agenix can no longer
            decrypt this host's secrets.

            For a planned change, run `age-host-identity-reseal --unbind`
            (or `--predict`) before the reboot that changes the PCR. It
            re-encrypts the same identity without a PCR policy, and
            `age-host-identity-rebind.service` binds it to the new PCR values
            on the next boot. The recipient does not change, so nothing has
            to be rekeyed.

            After an unplanned change:

            1. Delete `/etc/credstore.encrypted/age-host-identity` and run
               `systemctl restart age-host-identity.service` (or reboot) to
               generate a new identity bound to the current PCR values.
            2. Set `age.rekey.hostPubkey` to the new recipient from
               `/etc/age/host-identity-pq.pub`.
            3. Run `agenix rekey`, and redeploy.

            `${docPath}` in this repository lists the events that change
            PCR 7, and describes both procedures in detail.
          '';
        };
      };
    };

  config = mkIf cfg.enable (
    mkMerge [
      {
        environment.systemPackages = with pkgs;
          [ rage ] ++ optional needsTpmPlugin age-plugin-tpm;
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
          #
          # `age-plugin-tpm` is only here on hosts that still decrypt with a
          # "tpm-p256" identity. `agenix rekey` encrypts with one wrapper whose
          # PATH holds the union of every host's `agePlugins`, and it needs
          # this plugin to encrypt to an `age1tpm1` recipient (encryption is
          # pure software, so it needs no TPM on the rekeying machine). The
          # `age1tpm1` assertion below guarantees that any host whose
          # `hostPubkey` is such a recipient has `needsTpmPlugin` set, so the
          # union contains the plugin for as long as any host needs it.
          #
          # This assignment also replaces agenix-rekey's default
          # (`age-plugin-yubikey`), which ./yubikey.nix adds back below where
          # it is used.
          agePlugins = optional needsTpmPlugin pkgs.age-plugin-tpm;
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
          {
            assertion = cfg.hostIdentity.legacyTpm.keep -> isPq;
            message = ''
              `profiles.age.hostIdentity.legacyTpm.keep` only applies while moving from "tpm-p256" to
              "pq-file" or "pq-tpm", but `profiles.age.hostIdentity.kind` is "${kind}".
            '';
          }
          {
            # Secrets are encrypted to `hostPubkey`. If that is still the
            # legacy recipient, only the legacy identity can decrypt them.
            assertion = isPq && hasPrefix "age1tpm1" config.age.rekey.hostPubkey -> keepLegacy;
            message = ''
              `age.rekey.hostPubkey` is still an age1tpm1 ("tpm-p256") recipient, but
              `profiles.age.hostIdentity.kind` is "${kind}" and `profiles.age.hostIdentity.legacyTpm.keep`
              is false, so this host could not decrypt any of its secrets. Either set
              `legacyTpm.keep = true` until the host has been rekeyed to its new recipient
              (${pqPubPath} on the host), or set `hostPubkey` to that recipient and run `agenix rekey`.
            '';
          }
          {
            # With agenix's service mode, the plugin runs at sysinit, so the
            # TPM driver has to come from the initrd. See the `"pq-tpm"`
            # assertion of the same option below for why.
            assertion = keepLegacy && agenixUsesService -> config.boot.initrd.systemd.tpm2.enable;
            message = ''
              `profiles.age.hostIdentity.legacyTpm.keep` with `services.userborn` or `systemd.sysusers`
              requires `boot.initrd.systemd.tpm2.enable = true`: `agenix-install-secrets.service` runs
              `age-plugin-tpm` before stage 2 udev, so the initrd has to load the TPM driver.
            '';
          }
        ];
        warnings = optional (keepLegacy && !hasPrefix "age1tpm1" config.age.rekey.hostPubkey) ''
          `profiles.age.hostIdentity.legacyTpm.keep` is true, but `age.rekey.hostPubkey` is no longer an
          age1tpm1 recipient. Once this configuration (with secrets rekeyed to the new recipient) has been
          deployed, set `legacyTpm.keep = false`, deploy again, and delete ${legacyIdentityPath}.
        '';
      }
      # Keep the legacy identity during a move to a post-quantum kind. It goes
      # last, so that `age` tries the new identity first and only runs the
      # plugin for files that the new identity cannot decrypt.
      (mkIf keepLegacy {
        age.identityPaths = mkAfter [ legacyIdentityPath ];
      })
      # TPM-sealed *age* host identity.
      (mkIf (cfg.hostIdentity.kind == "tpm-p256") (
        let hostidPath = legacyIdentityPath; in {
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
        let hostidPath = pqIdentityPath; in {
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

          # State of `age-host-identity-reseal`. While `markerPath` exists, the
          # credential is sealed without a PCR policy (see `reseal` below).
          stateDir = "/var/lib/age-host-identity";
          markerPath = "${stateDir}/unbound";
          # This boot's Secure Boot variables, as a systemd-pcrlock component.
          # On /run, so it always describes the current boot.
          snapshotPath = "/run/age-host-identity/booted-secureboot-policy.pcrlock";
          bindsPcr7 = elem 7 cfg.hostIdentity.tpm.pcrs;
          pcrlock = "${config.systemd.package}/lib/systemd/systemd-pcrlock";

          # Re-seals the existing identity, so that a planned change to a
          # bound PCR does not lock this host out of its secrets. The identity,
          # and so the recipient, never changes, so nothing has to be rekeyed.
          #
          # The only way to do this with `systemd-creds` 262 is through a
          # window without a PCR policy: `systemd-creds encrypt` seals to the
          # PCRs' *current* values, and rejects literal values in
          # `--tpm2-pcrs=` ("Not expecting hash value specification in PCR mask
          # value"; it parses the argument with
          # `tpm2_parse_pcr_argument_to_mask`, unlike `systemd-cryptenroll`).
          # So `--unbind` re-seals it to the TPM alone and leaves a marker, and
          # `--boot` (from `age-host-identity-rebind.service`) binds it to the
          # configured PCRs on the next boot. `--predict` is `--unbind` plus a
          # check: it predicts the next boot's PCR 7 with systemd-pcrlock, and
          # the next boot only re-binds if PCR 7 matches the prediction.
          #
          # Invariants:
          # - The plaintext identity only passes through pipes.
          # - The marker is written before the credential loses its PCR
          #   policy, and removed only after the re-bound credential has
          #   replaced it. So a credential without a PCR policy always has a
          #   marker, and every boot with a marker logs a warning.
          # - The credential is only replaced by one that the TPM has just
          #   unsealed to the same recipient (except with `--predict`, whose
          #   result cannot be unsealed until the next boot; see below).
          reseal = pkgs.writeShellApplication {
            name = "age-host-identity-reseal";
            runtimeInputs = with pkgs; [
              age
              config.systemd.package
              coreutils
              gawk
              gnused
              jq
              tpm2-tools
            ];
            text = ''
              # Generated by profiles.age (modules/nixos/profiles/age.nix).
              # See ${docPath} in the flake for when to use this.
              CRED=${escapeShellArg credPath}
              CRED_NAME=${escapeShellArg credName}
              PUB=${escapeShellArg pqPubPath}
              PCRS=${escapeShellArg pcrs}
              STATE_DIR=${escapeShellArg stateDir}
              MARKER=${escapeShellArg markerPath}
              SNAPSHOT=${escapeShellArg snapshotPath}
              PCRLOCK=${escapeShellArg pcrlock}
              PCRLOCK_STATIC=${escapeShellArg "${config.systemd.package}/lib/pcrlock.d"}
              DOC=${escapeShellArg docPath}
              export TPM2TOOLS_TCTI=device:/dev/tpmrm0

              usage() {
                cat <<EOF
              Usage: age-host-identity-reseal COMMAND

              Re-seals this host's TPM-sealed age identity ($CRED) across a
              planned change to the PCRs it is bound to ([$PCRS]). The identity
              and its recipient do not change. See $DOC in the flake.

              Commands (run as root, before the reboot that changes PCR 7):
                --unbind            Seal the identity WITHOUT a PCR policy now, and
                                    re-bind it to the configured PCRs on the next boot.
                --unbind --manual   Same, but leave it unbound until --rebind (for
                                    changes that take several boots).
                --predict           Like --unbind, but only re-bind on the next boot if
                                    PCR 7 is the value predicted from the Secure Boot
                                    variables as they are now. Run it after writing
                                    the new variables (e.g. after a dbx update).
                --rebind            Bind the identity to the current PCR values now.
                --status            Show whether the identity is unbound.
              EOF
              }

              # When stderr is the journal (as in a unit), journald takes the
              # <N> prefix as the priority. Otherwise, messages go to stderr,
              # and warnings and errors also go to the journal, so that they
              # outlive the terminal.
              log() {
                local prio=$1
                shift
                if [ -n "''${JOURNAL_STREAM:-}" ]; then
                  echo "<$prio>$*"
                else
                  echo "$*" >&2
                  if [ "$prio" -le 4 ]; then
                    printf '%s\n' "$*" | systemd-cat --identifier=age-host-identity-reseal --priority="$prio"
                  fi
                fi
              }
              die() {
                log 3 "error: $*"
                exit 1
              }

              # The SHA-256 bank value of PCR 7, lowercase hex.
              pcr7() {
                tpm2_pcrread sha256:7 | awk '$1 == 7 && $2 == ":" { print tolower(substr($3, 3)) }'
              }

              # Unseals credential $1 and prints its identity's recipient.
              recipient_of() {
                systemd-creds decrypt --name="$CRED_NAME" "$1" - | age-keygen -y
              }

              marker_get() {
                sed -n "s/^$1=//p" "$MARKER"
              }

              # Re-encrypts the identity in $CRED with --tpm2-pcrs=$1, checks that
              # the TPM unseals the result to the same recipient, and replaces
              # $CRED with it. Leaves $CRED alone on failure.
              reencrypt() {
                local tmp="$CRED.reseal.tmp" got
                rm -f "$tmp"
                if ! systemd-creds decrypt --name="$CRED_NAME" "$CRED" - \
                  | systemd-creds encrypt --name="$CRED_NAME" --with-key=tpm2 --tpm2-pcrs="$1" - "$tmp"; then
                  rm -f "$tmp"
                  log 3 "could not re-encrypt $CRED with --tpm2-pcrs='$1'"
                  return 1
                fi
                if ! got=$(recipient_of "$tmp") || [ "$got" != "$(cat "$PUB")" ]; then
                  rm -f "$tmp"
                  log 3 "the re-encrypted credential does not unseal to the recipient in $PUB"
                  return 1
                fi
                mv "$tmp" "$CRED"
              }

              # Seals the identity without a PCR policy, after recording
              # mode $1 (auto, manual, or predicted) and, for "predicted", the
              # expected PCR 7 value $2 in the marker.
              unbind() {
                [ -n "$PCRS" ] || die "the identity is not bound to any PCRs, so there is nothing to unbind"
                [ -s "$CRED" ] || die "$CRED does not exist"
                recipient_of "$CRED" > /dev/null \
                  || die "the TPM no longer unseals $CRED, so it cannot be re-sealed; follow the unplanned procedure in $DOC"
                mkdir -p "$STATE_DIR"
                {
                  echo "mode=$1"
                  echo "expected_pcr7_sha256=$2"
                  echo "pcr7_sha256_at_unbind=$(pcr7)"
                  echo "since=$(date --iso-8601=seconds)"
                } > "$MARKER.tmp"
                mv "$MARKER.tmp" "$MARKER"
                if ! reencrypt ""; then
                  rm -f "$MARKER"
                  die "$CRED is unchanged (still bound to PCRs [$PCRS])"
                fi
                log 4 "WARNING: the age host identity in $CRED is now sealed to this TPM WITHOUT a PCR policy. Until it is re-bound, any operating system booted on this machine can unseal it."
              }

              rebind() {
                [ -s "$CRED" ] || die "$CRED does not exist"
                reencrypt "$PCRS" \
                  || die "could not bind $CRED to PCRs [$PCRS]; it is unchanged, and $MARKER (if any) stays"
                rm -f "$MARKER"
                log 5 "bound the age host identity in $CRED to PCRs [$PCRS] (PCR 7 sha256: $(pcr7))"
              }

              predict() {
                [[ "+$PCRS+" == *+7+* ]] || die "--predict only applies to an identity bound to PCR 7 (PCRs: [$PCRS])"
                [ -s "$SNAPSHOT" ] \
                  || die "$SNAPSHOT is missing (see age-host-identity-secureboot-snapshot.service), so PCR 7 cannot be predicted; use --unbind"
                local tmp current
                local -a predicted others
                tmp=$(mktemp -d /run/age-host-identity-reseal.XXXXXX)
                # shellcheck disable=SC2064 # $tmp is fixed from here on.
                trap "rm -rf '$tmp'" EXIT

                # The components for PCR 7: the Secure Boot variables as this
                # boot measured them and as they are now (two variants), the
                # separator, and the authority records from this boot's event
                # log (absent without Secure Boot).
                mkdir -p "$tmp/c/240-secureboot-policy.pcrlock.d" \
                  "$tmp/c/400-secureboot-separator.pcrlock.d" \
                  "$tmp/c/620-secureboot-authority.pcrlock.d"
                cp "$SNAPSHOT" "$tmp/c/240-secureboot-policy.pcrlock.d/booted.pcrlock"
                "$PCRLOCK" lock-secureboot-policy --pcrlock="$tmp/c/240-secureboot-policy.pcrlock.d/next.pcrlock" \
                  || die "systemd-pcrlock lock-secureboot-policy failed"
                # Without Secure Boot there are no authority records. Any
                # failure here that matters makes the check below fail.
                if ! "$PCRLOCK" lock-secureboot-authority --pcrlock="$tmp/c/620-secureboot-authority.pcrlock.d/generated.pcrlock"; then
                  log 5 "systemd-pcrlock lock-secureboot-authority failed; predicting without authority records"
                  rm -rf "$tmp/c/620-secureboot-authority.pcrlock.d"
                fi
                ln -s "$PCRLOCK_STATIC/400-secureboot-separator.pcrlock.d/300-0x00000000.pcrlock" \
                  "$tmp/c/400-secureboot-separator.pcrlock.d/"
                if ! "$PCRLOCK" predict --pcr=7 --components="$tmp/c" --json=short \
                  > "$tmp/predict.json" 2> "$tmp/predict.err"; then
                  cat "$tmp/predict.err" >&2
                  die "systemd-pcrlock predict failed"
                fi
                mapfile -t predicted < <(jq -r '.sha256[]? | select(.pcr == 7) | .values[] | ascii_downcase' "$tmp/predict.json" | sort -u)
                current=$(pcr7)
                log 6 "PCR 7 (sha256) is $current; predicted values: ''${predicted[*]:-none}"

                # The model has to reproduce this boot before it is trusted
                # with the next one.
                local v found=0
                for v in "''${predicted[@]}"; do
                  if [ "$v" = "$current" ]; then found=1; else others+=("$v"); fi
                done
                if [ "$found" -ne 1 ]; then
                  sed 's/^/  systemd-pcrlock: /' "$tmp/predict.err" >&2
                  die "the prediction does not reproduce this boot's PCR 7, so this firmware measures something into PCR 7 that systemd-pcrlock's Secure Boot components do not describe; use --unbind"
                fi
                case ''${#others[@]} in
                  0) die "the Secure Boot variables are the same as at boot, so PCR 7 should not change. Run --predict after writing the new variables, or use --unbind for changes made by firmware" ;;
                  1) ;;
                  *) die "the prediction is ambiguous (''${others[*]}); use --unbind" ;;
                esac
                unbind predicted "''${others[0]}"
                log 4 "the next boot re-binds it only if PCR 7 (sha256) is ''${others[0]}"
              }

              # Run by age-host-identity-rebind.service on every boot with a
              # marker.
              boot() {
                local mode expected since current
                mode=$(marker_get mode)
                expected=$(marker_get expected_pcr7_sha256)
                since=$(marker_get since)
                current=$(pcr7)
                log 4 "the age host identity in $CRED has been sealed WITHOUT a PCR policy since $since (mode: $mode)"
                case $mode in
                  auto) ;;
                  manual)
                    log 4 "it stays unbound until 'age-host-identity-reseal --rebind'"
                    return 0
                    ;;
                  predicted)
                    if [ "$current" != "$expected" ]; then
                      die "PCR 7 (sha256) is $current, but --predict expected $expected, so the identity is NOT re-bound and stays unbound. Find out why PCR 7 differs (see $DOC), then run 'age-host-identity-reseal --rebind'"
                    fi
                    ;;
                  *) die "unknown mode '$mode' in $MARKER" ;;
                esac
                rebind
              }

              status() {
                if [ -e "$MARKER" ]; then
                  echo "UNBOUND: $CRED has no PCR policy. Marker $MARKER:"
                  sed 's/^/  /' "$MARKER"
                else
                  echo "bound to PCRs [$PCRS] (no marker at $MARKER)"
                fi
              }

              [ "$(id -u)" -eq 0 ] || die "must be run as root"
              case "''${1:-} ''${2:-}" in
                "--unbind ") unbind auto "" ;;
                "--unbind --manual") unbind manual "" ;;
                "--predict ") predict ;;
                "--rebind ") rebind ;;
                "--boot ") boot ;;
                "--status ") status ;;
                "-h " | "--help ") usage ;;
                *)
                  usage >&2
                  exit 2
                  ;;
              esac
            '';
          };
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
          #
          # Where `/etc` is its own file system (hekate, tranquility),
          # `RequiresMountsFor=` orders this unit after `etc.mount`. This unit
          # runs before `local-fs-pre.target` (through
          # `systemd-sysusers.service` and
          # `systemd-tmpfiles-setup-dev.service`), so an ordinary local mount,
          # which systemd orders after `local-fs-pre.target`, would make an
          # ordering cycle. `etc.mount` is not ordinary: systemd treats `/etc`,
          # and every `x-initrd.mount` outside the initrd, as "extrinsic"
          # (`fstab_is_extrinsic`), and gives such mounts no default
          # dependencies. The only other ordering on hekate's `etc.mount` is
          # its `x-systemd.after=disko-zfs.service`, and `disko-zfs.service`
          # is only ordered after `zfs-import.target`. A future edge from
          # either of those to anything after sysinit would close a cycle.
          # The `age-host-identity-transition-pq-tpm` check boots with `/etc`
          # on its own file system, and checks for cycles.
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
              # A marker left by `age-host-identity-reseal` described the old
              # credential; the new one is bound to the configured PCRs.
              rm -f ${escapeShellArg markerPath}
              echo "generated a new post-quantum age identity, sealed to the TPM with PCRs [${pcrs}], at $CRED_PATH"
              echo "its recipient (also written to $PUB_PATH) is:"
              cat "$PUB_PATH"
            '';
          };

          environment.systemPackages = [ reseal ];

          # Finishes `age-host-identity-reseal --unbind` and `--predict` on the
          # boot after them (see `reseal` above). It runs after
          # `agenix-install-secrets` has used the unbound credential, and on
          # every boot while the marker exists: if it fails, or the marker
          # asks for a manual re-bind, it logs a warning each boot until
          # someone runs `age-host-identity-reseal --rebind`.
          systemd.services.age-host-identity-rebind = {
            description = "Re-bind the TPM-sealed age host identity to the current PCR values";
            wantedBy = [ "multi-user.target" ];
            wants = [ "tpm2.target" ];
            after = [ "tpm2.target" "agenix-install-secrets.service" "age-host-identity.service" ];
            unitConfig = {
              ConditionPathExists = markerPath;
              RequiresMountsFor = "/etc ${stateDir}";
            };
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              UMask = "0077";
              ExecStart = "${getExe reseal} --boot";
            };
          };

          # Records the Secure Boot variables that this boot measured into
          # PCR 7, for `age-host-identity-reseal --predict`. A dbx or db
          # update rewrites them before the reboot, so `--predict` cannot
          # read them back then. It runs once per boot (the file is on /run),
          # and is never restarted by a switch, which could run after such an
          # update and record the new variables instead.
          systemd.services.age-host-identity-secureboot-snapshot = mkIf bindsPcr7 {
            description = "Record this boot's Secure Boot variables for age-host-identity-reseal";
            wantedBy = [ "multi-user.target" ];
            restartIfChanged = false;
            unitConfig.ConditionPathExists = "!${snapshotPath}";
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              RuntimeDirectory = "age-host-identity";
              RuntimeDirectoryPreserve = true;
            };
            script = ''
              if ! ${pcrlock} lock-secureboot-policy --pcrlock=${escapeShellArg snapshotPath}; then
                rm -f ${escapeShellArg snapshotPath}
                echo "<4>could not record this boot's Secure Boot variables; age-host-identity-reseal --predict will not work until the next boot, but --unbind will"
              fi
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
