# Interface of services.telephony: the ops tooling options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  lib,
  ...
}:

{
  options.services.telephony = {

    opsTools.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Put the operator tooling baseline on the host shell: system
        monitors (btop, htop), network and SIP diagnostics (dig,
        tcpdump, lsof), JSON and database inspection (jq, sqlite), an
        editor (vim), tmux and openssl. Also enables the flake nix CLI
        (nix-command + flakes) and pins the nixpkgs registry entry to
        the exact nixpkgs source this system was built from, so
        `nix run nixpkgs#<tool>` works on the host for ad-hoc tools.
        Disable for a truly minimal appliance image.
      '';
    };

    opsTools.embedNixpkgsRegistry = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Pin the nixpkgs flake-registry entry to the exact store source
        this system was evaluated from, so `nix run nixpkgs#<tool>`
        resolves purely locally on the host (no channels, no drift, no
        network). Cost: the nixpkgs SOURCE tree (~200 MiB) becomes part
        of the system closure via /etc/nix/registry.json. Disable to
        slim the closure — `nixpkgs` flake refs then FAIL on the host
        (the eager global registry download is disabled regardless, so
        nothing floats); the ops-runbook's `nixpkgs#` one-liners assume
        this stays on. Disabling also turns off nixpkgs' own
        nixpkgs.flake.setFlakeRegistry/setNixPath pins — without that
        the built-in default keeps the source in the closure no matter
        what this option says. Guarded by an eval-time assertion in
        both directions.
      '';
    };

  };
}
