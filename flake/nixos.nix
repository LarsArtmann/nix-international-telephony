# The flake-level (system-independent) outputs, imported by flake.nix:
# `flake.lib`, `flake.nixosModules`, `flake.nixosConfigurations`.
{
  self,
  inputs,
  nixpkgs,
  telephonyModule,
}:
{
  # The FreeSWITCH XML generator as a plain library output:
  # `flake.lib.telephony.mkFreeSwitchConfig { lib, pkgs }` returns
  # the settings -> configDir-overlay function from
  # modules/freeswitch.nix, evaluable without instantiating a whole
  # nixosSystem (the dialplan-sim check rides this; consumers like
  # documentation tooling or future stack reusers can inspect the
  # generated XML directly).
  lib.telephony.mkFreeSwitchConfig = import ../modules/freeswitch.nix;

  nixosModules = {
    telephony = telephonyModule;
    default = telephonyModule;
  };

  nixosConfigurations.pbx = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      self.nixosModules.telephony
      inputs.nix-ssh-config.nixosModules.ssh
      {
        services.ssh-server = {
          enable = true;
          authorizedKeys = builtins.attrValues inputs.nix-ssh-config.sshKeys;
          # Demo convenience (the VM root console autologs in anyway):
          # reach the VM as root with a tracked key. Password auth stays
          # off — drop this line on real deployments. Keys-only (incl.
          # keyboard-interactive) is the module default since upstream
          # v0.1.2; tests/ssh.nix asserts the effective config.
          allowRootLogin = true;
        };
      }
      ../hosts/pbx
    ];
  };

  # Production host template: file-based secrets, ACME TLS, CDR, real
  # disk layout (disko, hosts/pbx-prod/disk.nix). Install with
  # (runbook: docs/deploy.md §4):
  #   nix run github:numtide/nixos-anywhere -- \
  #     --flake .#pbx-prod --target-host root@<server-ip>
  # `nix flake check` evaluates this toplevel, so the template cannot
  # rot silently; checks.telephony-metal-boot boots its kernel and
  # initrd in CI (kexec into a scratch disk), a full install does not.
  nixosConfigurations.pbx-prod = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      self.nixosModules.telephony
      inputs.nix-ssh-config.nixosModules.ssh
      inputs.disko.nixosModules.disko
      ../hosts/pbx-prod
      ../hosts/pbx-prod/disk.nix
      {
        services.ssh-server = {
          enable = true;
          authorizedKeys = builtins.attrValues inputs.nix-ssh-config.sshKeys;
          # Keys-only is the module default since upstream v0.1.2:
          # passwordAuthentication and the PAM-serviced
          # keyboard-interactive door are both off, asserted in
          # tests/ssh.nix. Root login stays keys-only by the same
          # defaults — PermitRootLogin "yes" here is therefore the
          # prohibit-password posture, which the ops runbook needs
          # (docs/deploy.md: nixos-rebuild --target-host root@<host>).
          allowRootLogin = true;
          allowUsers = [ "root" ];
        };
      }
    ];
  };
}
