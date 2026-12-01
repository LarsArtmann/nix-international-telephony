# Interface of services.telephony: the extensions options. Part of the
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
    extensionType
    ringGroupType
    ;
in
{
  options.services.telephony = {

    extensions = lib.mkOption {
      type = lib.types.attrsOf extensionType;
      default = { };
      example = {
        "1000" = {
          password = "s3cret";
          displayName = "Alice";
        };
      };
      description = "SIP extensions (directory users), keyed by number.";
    };

    ringGroups = lib.mkOption {
      type = lib.types.attrsOf ringGroupType;
      default = { };
      example = {
        "2000" = {
          members = [
            "1000"
            "1001"
          ];
          timeoutSec = 25;
        };
      };
      description = "Virtual numbers that ring several extensions simultaneously.";
    };
  };
}
