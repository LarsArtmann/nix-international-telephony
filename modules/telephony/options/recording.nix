# Interface of services.telephony: the recording options. Part of the
# options/ split (types and shared defaults live in types.nix; the
# wiring lives one level up, see default.nix).
{
  lib,
  ...
}:

{
  options.services.telephony = {

    recording = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Record dialled calls (extensions and PSTN) as WAV under
          /var/lib/telephony/recordings. Both parties hear no announcement;
          check your local recording-consent law before enabling. The
          pbx-lens recordings browser (services.telephony.pbx-lens) is
          the stack's way to browse and play them.
        '';
      };
      retentionDays = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        example = 90;
        description = ''
          Days to keep recorded calls; a daily timer deletes WAV files
          older than this. null (default) keeps recordings forever.
          Requires recording.enable.
        '';
      };
    };
  };
}
