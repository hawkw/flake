# VM tests for the post-quantum host identity kinds of `profiles.age`
# (./age.nix).
#
# These tests boot a VM several times from the same disk image (and, for
# "pq-tpm", the same swtpm state directory), and check how the identity is
# generated, how agenix decrypts a secret with it, and what happens when the
# identity cannot be used.
#
# They do not use the NixOS test framework, because its driver is a Python
# program, and so is the virtiofsd wrapper that `qemu-vm.nix` uses for shared
# directories on Linux hosts. Instead:
#
# - The VM has no shared directories. Its Nix store is an erofs image that the
#   VM's run script builds on the host, with `tar` and `mkfs.erofs`.
# - The checks run inside the VM, in `age-test.service`, which is ordered after
#   `multi-user.target`. The service counts boots in a file on the VM's disk,
#   runs that boot's checks, prints each result to the serial console with an
#   `AGE-TEST[<boot>]:` prefix, and powers the VM off.
# - The derivation boots the VM once per phase, and fails unless each boot
#   printed `PHASE OK`. Every boot's serial console log is kept in `$out`.
#
# The `pq-tpm` phases are:
#
# 1. First boot: `agenix-install-secrets` runs before the credential exists;
#    `age-host-identity` generates it; the plaintext identity is not on any
#    disk. The test then encrypts a secret to the new recipient, and restarts
#    `agenix-install-secrets` to decrypt it.
# 2. Second boot (after a full VM and swtpm restart): the secret is decrypted
#    at boot. Then PCR 7 is extended, and restarting `agenix-install-secrets`
#    no longer decrypts the secret, but the system stays up.
# 3. Third boot: PCR 7 is back to its boot-time value, so the secret is
#    decrypted again. The test deletes the credential, and restarts
#    `agenix-install-secrets` without it.
# 4. Fourth boot: `agenix-install-secrets` runs without the credential, and
#    `age-host-identity` generates a new identity, with a new recipient.
#
# The `pq-file` phases are:
#
# 1. First boot: `age-host-identity` generates the identity file and its
#    recipient. The test encrypts a secret to the recipient.
# 2. Second boot: agenix's activation script decrypts the secret, and the
#    identity was not regenerated.
{ nixpkgs, agenix, agenix-rekey, pkgs }:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;

  # The content of the test secret. It is encrypted at runtime, because the
  # recipient only exists once the VM has generated its identity.
  secretText = "post-quantum test secret";

  # Shell functions shared by every phase script. `$phase` is the number of the
  # current boot.
  prelude = ''
    cred=/etc/credstore.encrypted/age-host-identity
    pub=/etc/age/host-identity.pub
    identity=/etc/age/host-identity.txt
    state=/var/lib/age-test
    expected=${lib.escapeShellArg secretText}

    mkdir -p "$state"
    phase=$(( $(cat "$state/phase" 2>/dev/null || echo 0) + 1 ))
    echo "$phase" > "$state/phase"
    sync

    failures=0
    log() { echo "AGE-TEST[$phase]: $*"; }
    pass() { log "PASS: $*"; }
    fail() { log "FAIL: $*"; failures=$((failures + 1)); }
    note() { log "NOTE: $*"; }
    check() {
      local desc=$1
      shift
      if "$@"; then pass "$desc"; else fail "$desc"; fi
    }
    not() { ! "$@"; }

    finish() {
      local rc=$?
      if [ "$rc" -ne 0 ]; then fail "phase script exited with status $rc"; fi
      if [ "$failures" -eq 0 ]; then log "PHASE OK"; else log "PHASE FAILED ($failures failures)"; fi
      sync
      systemctl poweroff --no-block
    }
    trap finish EXIT

    system_up() { systemctl is-active --quiet multi-user.target; }
    unit_succeeded() {
      [ "$(systemctl show -P ActiveState "$1")" = active ] \
        && [ "$(systemctl show -P Result "$1")" = success ]
    }
    unit_skipped() { [ "$(systemctl show -P ConditionResult "$1")" = no ]; }
    secret_is() { [ "$(cat /run/agenix/test 2>/dev/null)" = "$1" ]; }
    no_secret() { not test -e /run/agenix/test; }
    no_tmp_files() { [ -z "$(find "$(dirname "$pub")" "$(dirname "$cred")" -name '*.tmp' 2>/dev/null)" ]; }

    # Records a unit's state, and its log lines from this boot (which include
    # PID 1's messages about it), in the serial console log.
    record_unit() {
      note "$1: ActiveState=$(systemctl show -P ActiveState "$1") Result=$(systemctl show -P Result "$1") ExecMainStatus=$(systemctl show -P ExecMainStatus "$1")"
      journalctl -b -o cat -u "$1" --no-pager | sed "s/^/AGE-TEST[$phase]:   | /"
    }

    restart_agenix() {
      local rc=0
      systemctl restart agenix-install-secrets.service || rc=$?
      note "systemctl restart agenix-install-secrets.service exited with status $rc"
    }

    encrypt_test_secret() {
      printf '%s' "$expected" | age -R "$pub" -o "$state/test.age"
    }

    # Every block device that could hold persistent data.
    disks() {
      local d
      for d in /sys/block/*; do
        case ''${d##*/} in loop* | ram* | zram* | sr*) continue ;; esac
        echo "/dev/''${d##*/}"
      done
    }

    # Searches the raw contents of every disk for a string, so that file
    # system metadata, deleted files, and the journal are all included.
    on_some_disk() {
      local dev found=1
      sync
      echo 3 > /proc/sys/vm/drop_caches
      for dev in $(disks); do
        if grep -qaF -e "$1" "$dev"; then
          note "found the searched-for string on $dev"
          found=0
        fi
      done
      return "$found"
    }
  '';

  # Evaluates a VM that runs `phases` (a shell `case` body, in which `$phase`
  # selects the boot) in `age-test.service`.
  mkVM = { name, module, phases }: (nixpkgs.lib.nixosSystem {
    modules = [
      "${nixpkgs}/nixos/modules/virtualisation/qemu-vm.nix"
      agenix.nixosModules.default
      agenix-rekey.nixosModules.default
      ./age.nix
      module
      ({ config, pkgs, lib, ... }: {
        # Stands in for the option declared by ./yubikey.nix, which ./age.nix
        # reads.
        options.profiles.yubikey.enable = lib.mkEnableOption "YubiKey profile";
        config = {
          nixpkgs.hostPlatform = system;
          system.stateVersion = lib.trivial.release;
          networking.hostName = name;
          # The NixOS manual is built with Python.
          documentation.enable = false;

          virtualisation = {
            graphics = false;
            sharedDirectories = lib.mkForce { };
            mountHostNixStore = false;
            useNixStoreImage = true;
            # Otherwise `register-nix-paths.service` fails, and the system is
            # degraded for reasons unrelated to these tests.
            writableStore = true;
          };

          profiles.age.enable = true;
          # Never used: the test secret below sets `file` directly, rather
          # than being rekeyed. Setting this only silences agenix-rekey's
          # warning about a missing host public key.
          age.rekey.hostPubkey = "age130jw7ru2mdt7fzvvut8c0u9e4vqtvg55j452tl8mvxfnu4g0z59q7ychqa";
          age.secrets.test.file = "/var/lib/age-test/test.age";

          environment.systemPackages = [ pkgs.age ];

          systemd.services.age-test = {
            wantedBy = [ "multi-user.target" ];
            after = [ "multi-user.target" "age-host-identity.service" ];
            serviceConfig = {
              Type = "oneshot";
              StandardOutput = "journal+console";
              StandardError = "journal+console";
              ExecStart = lib.getExe (pkgs.writeShellApplication {
                name = "age-test";
                runtimeInputs = with pkgs; [
                  age
                  config.systemd.package
                  coreutils
                  diffutils
                  findutils
                  gnugrep
                  gnused
                  tpm2-tools
                ];
                text = ''
                  ${prelude}
                  case "$phase" in
                  ${phases}
                    *) fail "unexpected boot $phase" ;;
                  esac
                '';
              });
            };
          };
        };
      })
    ];
  }).config.system.build.vm;

  # Boots `vm` once per phase, and fails unless every boot printed `PHASE OK`.
  mkCheck = { name, vm, bootCount }: pkgs.runCommand "age-host-identity-${name}"
    {
      requiredSystemFeatures = [ "kvm" "nixos-test" ];
    }
    ''
      set -o pipefail
      export NIX_DISK_IMAGE="$PWD/disk.qcow2"
      export NIX_SWTPM_DIR="$PWD/swtpm"
      export TMPDIR="$PWD/vm-tmp"
      export USE_TMPDIR=1
      mkdir -p "$TMPDIR" "$out"

      failed=0
      for boot in $(seq 1 ${toString bootCount}); do
        echo "=== boot $boot ==="
        timeout 600 ${vm}/bin/run-${name}-vm < /dev/null 2>&1 | tee "$out/boot-$boot.log" \
          || echo "the VM exited with status $? on boot $boot"
        # The VM's run script starts a new swtpm on each boot, on the same
        # socket; wait for the previous one to stop.
        if [ -e "$NIX_SWTPM_DIR/pid" ]; then
          for _ in $(seq 1 50); do
            kill -0 "$(cat "$NIX_SWTPM_DIR/pid")" 2>/dev/null || break
            sleep 0.1
          done
        fi
        if ! grep -q "AGE-TEST\[$boot\]: PHASE OK" "$out/boot-$boot.log"; then
          echo "boot $boot did not pass"
          failed=1
        fi
      done

      echo "=== summary ==="
      grep -h 'AGE-TEST\[[0-9]*\]: \(PASS\|FAIL\|NOTE\|PHASE\)' "$out"/boot-*.log | tr -d '\r' | tee "$out/summary" || true
      exit "$failed"
    '';

  pqTpm = mkVM {
    name = "age-pq-tpm";
    module = {
      virtualisation.tpm.enable = true;
      services.userborn.enable = true;
      # The fleet sets this globally; check that userborn works with it.
      users.mutableUsers = true;
      profiles.age.hostIdentity.kind = "pq-tpm";
    };
    phases = ''
      1)
        check "boot reached multi-user.target" system_up
        record_unit agenix-install-secrets.service
        check "agenix-install-secrets.service did not fail without the credential" \
          not systemctl is-failed --quiet agenix-install-secrets.service
        record_unit age-host-identity.service
        check "age-host-identity.service succeeded" unit_succeeded age-host-identity.service
        check "the credential exists" test -s "$cred"
        check "no temporary files were left behind" no_tmp_files
        check "there is no plaintext identity file" not test -e "$identity"
        check "the recipient is post-quantum" grep -q '^age1pq1' "$pub"
        note "recipient length: $(wc -c < "$pub") bytes"
        check "the credential holds the identity for the recipient" \
          cmp -s "$pub" <(systemd-creds decrypt --name=age-host-identity "$cred" - | age-keygen -y)

        # A positive control for the search below: a string just written to a
        # file must be found on disk.
        canary="AGE-TEST-CANARY-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
        echo "$canary" > "$state/canary"
        check "the disk search finds a string written to a file" on_some_disk "$canary"
        key=$(systemd-creds decrypt --name=age-host-identity "$cred" - | grep '^AGE-SECRET-KEY-PQ-1')
        check "the credential holds a post-quantum identity" test -n "$key"
        check "the plaintext identity is not on any disk" not on_some_disk "$key"
        unset key

        encrypt_test_secret
        restart_agenix
        record_unit agenix-install-secrets.service
        check "the secret is decrypted after restarting agenix-install-secrets" secret_is "$expected"
        ;;
      2)
        check "boot reached multi-user.target" system_up
        check "age-host-identity.service was skipped" unit_skipped age-host-identity.service
        record_unit agenix-install-secrets.service
        check "the secret is decrypted at boot, after the VM and swtpm restarted" secret_is "$expected"

        export TPM2TOOLS_TCTI=device:/dev/tpmrm0
        before=$(tpm2_pcrread sha1:7+sha256:7 | tr -s ' \n' ' ')
        note "PCR 7 before extending: $before"
        for bank in sha1:40 sha256:64; do
          tpm2_pcrextend "7:''${bank%%:*}=$(printf "%0''${bank##*:}d" 0 | tr 0 a)" \
            || note "extending the ''${bank%%:*} bank of PCR 7 failed"
        done
        after=$(tpm2_pcrread sha1:7+sha256:7 | tr -s ' \n' ' ')
        note "PCR 7 after extending: $after"
        check "PCR 7 changed" test "$before" != "$after"

        restart_agenix
        record_unit agenix-install-secrets.service
        check "the secret is not decrypted after PCR 7 changed" no_secret
        check "multi-user.target is still active" system_up
        note "systemctl is-system-running: $(systemctl is-system-running || true)"
        ;;
      3)
        check "boot reached multi-user.target" system_up
        check "the secret is decrypted at boot, after PCR 7 was reset" secret_is "$expected"
        cp "$pub" "$state/old.pub"
        rm "$cred"
        restart_agenix
        record_unit agenix-install-secrets.service
        check "agenix-install-secrets.service did not fail without the credential" \
          not systemctl is-failed --quiet agenix-install-secrets.service
        check "the secret is not decrypted without the credential" no_secret
        check "multi-user.target is still active" system_up
        ;;
      4)
        check "boot reached multi-user.target" system_up
        record_unit agenix-install-secrets.service
        check "agenix-install-secrets.service did not fail without the credential" \
          not systemctl is-failed --quiet agenix-install-secrets.service
        check "age-host-identity.service generated a new identity" unit_succeeded age-host-identity.service
        check "the new credential exists" test -s "$cred"
        check "the new recipient differs from the old one" not cmp -s "$pub" "$state/old.pub"
        check "the secret encrypted to the old recipient is not decrypted" no_secret
        ;;
    '';
  };

  pqFile = mkVM {
    name = "age-pq-file";
    module = {
      profiles.age.hostIdentity.kind = "pq-file";
    };
    phases = ''
      1)
        check "boot reached multi-user.target" system_up
        record_unit age-host-identity.service
        check "age-host-identity.service succeeded" unit_succeeded age-host-identity.service
        check "the identity is a post-quantum identity" grep -q '^AGE-SECRET-KEY-PQ-1' "$identity"
        check "the identity is only readable by root" test "$(stat -c '%a %U' "$identity")" = "600 root"
        check "the recipient is post-quantum" grep -q '^age1pq1' "$pub"
        check "the recipient matches the identity" cmp -s "$pub" <(age-keygen -y "$identity")
        check "no temporary files were left behind" no_tmp_files
        cp "$pub" "$state/old.pub"
        encrypt_test_secret
        ;;
      2)
        check "boot reached multi-user.target" system_up
        check "age-host-identity.service was skipped" unit_skipped age-host-identity.service
        check "the identity was not regenerated" cmp -s "$pub" "$state/old.pub"
        check "the secret is decrypted at boot" secret_is "$expected"
        ;;
    '';
  };
in
{
  age-host-identity-pq-tpm = mkCheck { name = "age-pq-tpm"; vm = pqTpm; bootCount = 4; };
  age-host-identity-pq-file = mkCheck { name = "age-pq-file"; vm = pqFile; bootCount = 2; };
}
