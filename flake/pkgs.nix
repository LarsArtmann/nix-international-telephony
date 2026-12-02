# The per-system package-ish outputs, imported by flake.nix: `packages`,
# `apps` (vm, check-vm) and the on-demand `legacyPackages` VM lanes.
{
  self,
  self',
  pkgs,
  inputs,
  telephonyModule,
  webphonePackage,
}:
{
  packages = {
    default = self'.packages.webphone;
    webphone = webphonePackage;
    telephony-operator = pkgs.callPackage ../packages/telephony-operator { };
    freeswitch-sounds = pkgs.callPackage ../packages/sounds.nix { };
    initrd-audit = pkgs.callPackage ../packages/initrd-audit { };
  };

  apps.vm = {
    type = "app";
    # Ephemeral demo VM: nix run .#vm
    program = "${self.nixosConfigurations.pbx.config.system.build.vm}/bin/run-pbx-vm";
    meta.description = "Run the example PBX host as a throwaway QEMU VM";
  };

  apps.check-vm = {
    type = "app";
    # Sequential VM-suite driver: `nix flake check` builds every
    # check concurrently, and ~10 concurrent VM boots saturated
    # one host badly enough to break a suite's pipe mid-run (the
    # 2026-10-12 messaging broken-pipe flake; green on solo
    # rerun) — and on a 7 GB hosted CI runner it KILLED the
    # runner outright ("hosted runner lost communication",
    # twin 1h deaths 42408682023 / 42409757572, both mid
    # flake-check with every VM suite building at once). This app
    # runs the same VM suites ONE at a time, each bounded by its
    # own budget (CHECK_VM_TIMEOUT seconds, default 45 min) so a
    # wedged suite fails loudly instead of starving the job:
    #   nix run .#check-vm                        # all VM suites
    #   nix run .#check-vm -- telephony-webphone  # a subset
    # VM suites are the derivations named vm-test-run-*, discovered
    # at eval so the list never drifts from checks.
    meta.description = "Run every VM suite sequentially (local flake-check driver; avoids concurrent-VM host pressure)";
    program = pkgs.lib.getExe (
      pkgs.writeShellScriptBin "check-vm" ''
        set -euo pipefail
        system=${pkgs.stdenv.hostPlatform.system}
        if [ "''${1:-}" = "--system" ]; then system="$2"; shift 2; fi
        if [ "$#" -gt 0 ]; then
          suites="$*"
        else
          suites=$(nix eval ".#checks.$system" --raw --apply '
            checks:
            builtins.concatStringsSep " " (
              builtins.filter
                (
                  n:
                  builtins.match "vm-test-run-.*" (checks.''${n}.name or "") != null
                )
                (builtins.attrNames checks)
            )
          ')
        fi
        if [ -z "$suites" ]; then
          echo "check-vm: no VM suites found in .#checks.$system" >&2
          exit 1
        fi
        rc=0
        for suite in $suites; do
          echo "=== $suite ==="
          if ! timeout "''${CHECK_VM_TIMEOUT:-2700}" nix build -L ".#checks.$system.$suite" --no-link; then
            echo "FAILED: $suite"
            rc=1
          fi
        done
        exit $rc
      ''
    );
  };

  # Deliberately outside `checks` (chromium closures / the
  # solo-browser rule / full-demo boot cost): the on-demand VM
  # lanes as one table, comments at their rows. The plain rows
  # ride the same one-line shape as checks.plainSuites;
  # demo-wallclock's extra ssh args stay explicit. A/B-proven
  # drvPath-stable against the pre-table wiring (2026-11-08).
  legacyPackages =
    let
      legacySuite =
        file:
        pkgs.testers.nixosTest (
          import file {
            inherit telephonyModule webphonePackage;
          }
        );
    in
    {
      # The browser E2E suite adds ~1-2 GB of chromium closure and
      # is debugged separately; run it explicitly with
      #   nix build -L .#telephony-browser
      telephony-browser = legacySuite ../tests/browser.nix;
      # Boots the FULL demo host (agent, lens, messaging, backups)
      # as a wall-clock smoke. Run:
      #   nix build -L .#telephony-demo-wallclock
      telephony-demo-wallclock = pkgs.testers.nixosTest (
        import ../tests/demo-wallclock.nix {
          inherit telephonyModule webphonePackage;
          sshModule = inputs.nix-ssh-config.nixosModules.ssh;
          sshKeys = builtins.attrValues inputs.nix-ssh-config.sshKeys;
        }
      );
      # The passkey ceremony E2E carries a chromium closure and
      # runs SOLO (browser rule).
      #   nix build -L .#telephony-passkey
      telephony-passkey = legacySuite ../tests/passkey.nix;
      # The theme-ONLY slice of the browser E2E (THEME_ONLY=1 gates
      # browser-e2e.py's main): the fast relock-ritual lane for
      # markup/theme deltas — one browser, no call, minutes. Run:
      #   nix build -L .#telephony-theme
      # Its green never substitutes for the full suite's.
      telephony-theme = legacySuite ../tests/theme-e2e.nix;
    };
}
