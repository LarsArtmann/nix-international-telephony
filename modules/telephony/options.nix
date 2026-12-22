# Interface of services.telephony: an import list over options/, one file
# per option group (the vocabulary types and shared defaults live in
# options/types.nix; wiring lives in the sibling files, see default.nix).
{
  imports = [
    ./options/core.nix
    ./options/extensions.nix
    ./options/gateways.nix
    ./options/voicemail.nix
    ./options/recording.nix
    ./options/agent.nix
    ./options/textagent.nix
    ./options/messaging.nix
    ./options/ringhook.nix
    ./options/monitoring.nix
    ./options/webphone.nix
    ./options/ops.nix
  ];
}
