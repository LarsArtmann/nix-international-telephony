{
  fetchurl,
  lib,
  stdenv,
}:

let
  callie = fetchurl {
    url = "https://files.freeswitch.org/releases/sounds/freeswitch-sounds-en-us-callie-8000-1.0.53.tar.gz";
    # 1.0.52 vanished upstream on 2027-01-01 (HTTP 404); 1.0.53 is a superset
    # (the same 1,224 prompt files plus seven IVR prompts, nothing removed).
    hash = "sha256-V0A/V4h+mtC2GoyUCoHqyKhN6gdaI2wD4MxkBvLtDDY=";
  };
  music = fetchurl {
    url = "https://files.freeswitch.org/releases/sounds/freeswitch-sounds-music-8000-1.0.52.tar.gz";
    hash = "sha256-bL9xR/ULuFXEyyASZp88T6ieYM+AqRzoCAEh/oo0/d4=";
  };
in
stdenv.mkDerivation {
  pname = "freeswitch-sounds";
  version = "callie-1.0.53-music-1.0.52";

  sourceRoot = ".";
  buildCommand = ''
    mkdir -p $out/sounds
    tar -xzf ${callie} -C $out/sounds
    tar -xzf ${music} -C $out/sounds
  '';

  meta = {
    description = "FreeSWITCH sound prompts (en/us/callie) and music on hold, 8kHz";
    homepage = "https://files.freeswitch.org/releases/sounds/";
    license = lib.licenses.mpl11;
    # The prompt pack (en/us/callie) is MPL-1.1 like FreeSWITCH itself.
    # The music-on-hold pack ships no license file; upstream documents it
    # as CC-BY — check attribution requirements before redistribution.
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    maintainers = [
      {
        name = "Lars Artmann";
        github = "LarsArtmann";
      }
    ];
  };
}
