# Interface of services.telephony: the gateways options. Part of the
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
    cfg
    shared
    digitString
    gatewayType
    ;
in
{
  options.services.telephony = {

    gateways = lib.mkOption {
      type = lib.types.attrsOf gatewayType;
      default = { };
      description = ''
        SIP trunks to ITSPs for inbound and outbound international/PSTN
        calls, keyed by gateway name. Outbound calls fail over across
        gateways in ascending priority; inbound calls route per-gateway
        DID. With no gateways, dialling PSTN numbers answers 503.
      '';
    };

    gateway = lib.mkOption {
      type = lib.types.nullOr gatewayType;
      default = null;
      description = ''
        Deprecated single-trunk form; equivalent to
        gateways.''${name}. Prefer services.telephony.gateways.
      '';
    };

    cdr.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Write CSV call detail records (one row per call leg, appended to
        Master.csv) under /var/lib/freeswitch/cdr-csv.
      '';
    };

    fax.enable = lib.mkEnableOption "inbound fax receive (mod_spandsp rxfax): calls to fax.extension render the caller's fax to a TIFF file under the recordings fax directory";

    fax.extension = lib.mkOption {
      type = digitString;
      default = "6000";
      description = ''
        Number that answers with rxfax when fax is enabled. Route calls
        here from a DID (gateway.<name>.faxDid) or any dialplan target.
      '';
    };

    fax.feed.enable = lib.mkEnableOption "inbound fax feed to webphone: convert rxfax TIFFs to PDF and POST them to the webphone /hooks/fax webhook so they appear in the Fax tab";

    fax.feed.owner = lib.mkOption {
      type = digitString;
      default = cfg.fax.extension;
      defaultText = lib.literalExpression "config.services.telephony.fax.extension";
      description = ''
        Webphone extension that owns the fed faxes (the Fax tab scopes by
        extension). Defaults to the fax extension itself.
      '';
    };

    fax.feed.from = lib.mkOption {
      type = digitString;
      default = "0000";
      description = ''
        Sender identity recorded for fed faxes (webphone validates it as
        a dialable number). Set it to the trunk's faxDid so the Fax tab
        shows the real sender instead of the 0000 placeholder.
      '';
    };

    fax.feed.webphoneUrl = lib.mkOption {
      type = lib.types.str;
      default = shared.webphoneUpstream;
      description = "Base URL of the webphone service receiving the hooks.";
    };

    fax.feed.secretFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/telephony-webphone-hook-secret";
      description = ''
        Runtime file containing the webphone gateway webhook secret
        (single line) — the same value as
        services.webphone.settings.gateway.webhook_secret. Required when
        feed.enable is true; mounted via LoadCredential.
      '';
    };

    fax.feed.sweepInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Minutes between retry sweeps of unconverted fax TIFFs.";
    };
  };
}
