# Interface of services.telephony: the ringhook options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  types = import ./types.nix { inherit config lib pkgs; };
  inherit (types)
    shared
    ;
in
{
  options.services.telephony = {

    ringhook.enable = lib.mkEnableOption "the ring-while-closed hook shim: a loopback stdlib service that receives FreeSWITCH's mod_curl ring/end facts (POST /ring, compact JSON the dialplan renders with percent-encoded quotes) and forwards them Bearer-signed to the webphone /hooks/ring lane — the dialplan itself carries NO secret (the XML is store-rendered) and every well-formed fact answers 202 fire-and-forget, because the dialplan must never depend on push health";

    ringhook.port = lib.mkOption {
      type = lib.types.port;
      # Every loopback listener in the stack keeps a default port of its
      # own: two on one port crash-loop the second to start.
      default = 8073;
      description = ''
        Loopback port the shim listens on. FreeSWITCH's dialplan posts to
        it (the module derives the ringHookUrl from this port); nothing
        external needs to reach it.
      '';
    };

    ringhook.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      description = "Base URL of the webphone service receiving the forwarded ring facts (/hooks/ring).";
    };

    ringhook.webhookSecretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/webphone-gateway-secret";
      description = ''
        Runtime file containing the shared webphone webhook secret (single
        line) — the same value as webphone's
        WEBPHONE_GATEWAY__WEBHOOK_SECRET. Required when ringhook.enable is
        true; mounted via LoadCredential. Defaults to the messaging
        bridge's gatewaySecretFile when that lane is on (one secret, one
        home); set it explicitly when ringhook runs without messaging.
      '';
    };

  };
}
