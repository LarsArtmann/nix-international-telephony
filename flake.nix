{
  description = "NixOS telephony stack: FreeSWITCH PBX with WebRTC webphone, STUN/TURN, recording, ITSP gateway";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Hardened, post-quantum-ready SSH server for the example host
    # (services.ssh-server) and the tracked operator keys (sshKeys).
    # Tracks main; the exact revision lives in flake.lock only.
    nix-ssh-config = {
      url = "github:LarsArtmann/nix-ssh-config";
      inputs.nixpkgs.follows = "nixpkgs";
      # Lock dedup: ride OUR flake-parts / treefmt-nix pins instead of
      # letting each sibling vendor private copies (flake.lock once held
      # 5x flake-parts / 4x treefmt-nix; one `nix flake update` now
      # moves a single node per family).
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };

    # The webphone UI lives in its own repo (extracted 2026-09-17): a
    # single Go binary (v2) whose NixOS module (services.webphone) this
    # flake imports through nixosModules.telephony. Tracks main; the
    # exact revision lives in flake.lock only.
    webphone = {
      url = "github:LarsArtmann/webphone";
      inputs.nixpkgs.follows = "nixpkgs";
      # Same lock dedup as nix-ssh-config above; webphone's copies were
      # already rev-identical to ours — this keeps them from diverging.
      inputs.flake-parts.follows = "flake-parts";
      inputs.treefmt-nix.follows = "treefmt-nix";
    };

    # The pbx-lens call-history index (extracted 2026-10-11): a single Go
    # binary reading the stack's CDR CSV, webhook JSONL and transcripts;
    # its deploy surface lives in modules/telephony/lens.nix. Tracks main;
    # the exact revision lives in flake.lock only.
    pbx-lens = {
      url = "github:LarsArtmann/pbx-lens";
      inputs.nixpkgs.follows = "nixpkgs";
      # Same lock dedup as nix-ssh-config above; git-hooks rides OUR
      # git-hooks-nix (which also merges its flake-compat copy), and the
      # go-nix-helpers nesting dedups pbx-lens's transitive copies.
      inputs.flake-parts.follows = "flake-parts";
      inputs.git-hooks.follows = "git-hooks-nix";
      inputs.go-nix-helpers.inputs.flake-parts.follows = "flake-parts";
      inputs.go-nix-helpers.inputs.treefmt-nix.follows = "treefmt-nix";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    git-hooks-nix = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Declarative partitioning for the production host (hosts/pbx-prod/
    # disk.nix); nixos-anywhere executes it during install.
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      ...
    }:
    let
      telephonyModuleRaw = import ./modules/telephony;
      # Self-contained by default: consumers of nixosModules.telephony get
      # the webphone package from this flake's webphone input unless they
      # set services.telephony.webphone.package themselves, plus the
      # webphone repo's own services.webphone module (the service unit the
      # stack's nginx vhost reverse-proxies; see modules/telephony/web.nix).
      telephonyModule =
        { pkgs, lib, ... }:
        {
          imports = [
            telephonyModuleRaw
            inputs.webphone.nixosModules.default
          ];
          services.telephony.webphone.package =
            lib.mkDefault
              inputs.webphone.packages.${pkgs.stdenv.hostPlatform.system}.webphone;
          services.telephony.pbx-lens.package =
            lib.mkDefault
              inputs.pbx-lens.packages.${pkgs.stdenv.hostPlatform.system}.default;
        };
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      imports = [
        inputs.treefmt-nix.flakeModule
        inputs.git-hooks-nix.flakeModule
      ];

      flake = import ./flake/nixos.nix {
        inherit
          inputs
          nixpkgs
          self
          telephonyModule
          ;
      };

      perSystem =
        {
          config,
          pkgs,
          self',
          inputs',
          ...
        }:
        let
          webphonePackage = inputs'.webphone.packages.webphone;
          pkgOutputs = import ./flake/pkgs.nix {
            inherit
              pkgs
              self'
              self
              inputs
              telephonyModule
              webphonePackage
              ;
          };
          devshellOutputs = import ./flake/devshell.nix {
            inherit pkgs config;
          };
        in
        {
          inherit (pkgOutputs) packages apps legacyPackages;
          checks = import ./flake/checks.nix {
            inherit
              pkgs
              self'
              self
              inputs
              config
              nixpkgs
              telephonyModule
              webphonePackage
              ;
          };
          inherit (devshellOutputs) pre-commit treefmt devShells;
        };
    };
}
