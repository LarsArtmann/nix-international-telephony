# Network-edge wiring: coturn (STUN/TURN relay for WebRTC media behind
# NAT) and the firewall exposure of SIP/RTP/HTTPS/TURN ports.
{
  config,
  lib,
  ...
}:

let
  cfg = config.services.telephony;
  shared = import ./shared.nix { inherit config lib; };
  inherit (shared) turnPlainPort turnRelayMinPort turnRelayMaxPort;
  # The carrier-facing SIP ports the firewall treats alike: 5080 always,
  # the dedicated outbound trunk profile's port when the split is on
  # (its in-dialog carrier traffic arrives there too).
  carrierSipPorts = [ 5080 ] ++ lib.optional (cfg.trunkProfilePort != null) cfg.trunkProfilePort;
in
{
  config = lib.mkIf cfg.enable {
    services.coturn = lib.mkIf cfg.turn.enable {
      enable = true;
      realm = cfg.domain;
      use-auth-secret = true;
      # File mode feeds coturn's native static-auth-secret-file (spliced
      # into its runtime config by the upstream unit's preStart), so the
      # secret never lands in the store. The two options are mutually
      # exclusive upstream.
      static-auth-secret = if cfg.turn.authSecretFile == null then cfg.turn.authSecret else null;
      static-auth-secret-file = cfg.turn.authSecretFile;
      no-cli = true;
      min-port = turnRelayMinPort;
      max-port = turnRelayMaxPort;
      tls-listening-port = lib.mkIf cfg.turn.tls.enable cfg.turn.tls.port;
      cert = lib.mkIf cfg.turn.tls.enable cfg.turn.tls.certificate;
      pkey = lib.mkIf cfg.turn.tls.enable cfg.turn.tls.key;
    };

    networking.firewall = lib.mkIf cfg.openFirewall {
      # ACME's HTTP-01 challenge is served on TCP 80; without it first-boot
      # certificate issuance times out on a default-firewalled host and
      # nginx/wss/webphone stay down (open only in acme mode).
      allowedTCPPorts = [
        443
        5060
        5061
      ]
      ++ lib.optionals (cfg.tls.mode == "acme") [ 80 ]
      ++ lib.optionals (cfg.firewall.restrictExternalTo == [ ]) carrierSipPorts
      ++ lib.optionals cfg.turn.enable (
        [ turnPlainPort ] ++ lib.optional cfg.turn.tls.enable cfg.turn.tls.port
      );
      allowedUDPPorts = [
        5060
      ]
      ++ lib.optionals (cfg.firewall.restrictExternalTo == [ ]) carrierSipPorts
      ++ lib.optionals cfg.turn.enable (
        [ turnPlainPort ] ++ (lib.range turnRelayMinPort turnRelayMaxPort)
      )
      ++ (lib.range cfg.rtp.startPort cfg.rtp.endPort);
      extraInputRules = lib.concatMapStrings (
        cidr:
        lib.concatMapStrings (port: ''
          ip saddr ${cidr} tcp dport ${toString port} accept
          ip saddr ${cidr} udp dport ${toString port} accept
        '') carrierSipPorts
      ) cfg.firewall.restrictExternalTo;
    };
  };
}
