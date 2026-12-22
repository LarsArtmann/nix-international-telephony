# telephony.fax.feed: forward rxfax TIFFs to the webphone /hooks/fax
# webhook as PDFs (the webphone Fax tab renders PDFs, not TIFFs).
#
# Shape: a oneshot service sweeps the fax directory, converts each TIFF
# with tiff2pdf and POSTs it as pdf_base64 (Bearer-secret
# authenticated). A systemd path unit sweeps on every directory change
# and the timer is the retry policy: a file that fails conversion or
# posting waits in pending/ and is retried on the next sweep, so
# nothing is ever lost to a transient webphone outage.
#
# Race posture: a reception runs for seconds to minutes and rxfax keeps
# appending pages the whole time, so the sweep only ever works files
# that are AT REST. It ignores *.part (the in-flight name rxfax is
# pointed at) and any TIFF whose mtime is younger than the settle age
# below; a settled file is renamed into pending/ before any conversion
# work starts. A path-unit fire that lands mid-reception therefore
# leaves the partial file untouched, and a just-finished fax is picked
# up by the next fire or timer sweep.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.telephony;
  # One home for the fax dir: shared.nix derives it from the recordings
  # root that the generator and the tmpfiles rule also read.
  inherit ((import ./shared.nix { inherit config lib; })) faxDir;

  # A TIFF is worked only once its mtime has been quiet this long:
  # rxfax appends page after page during reception, so a young mtime
  # means the file is still being written (compared against date +%s).
  settleSeconds = 10;

  poster = pkgs.writers.writePython3 "telephony-fax-feed-post" { } ''
    import base64
    import hashlib
    import json
    import os
    import sys
    import urllib.request

    tif_path, pdf_path = sys.argv[1], sys.argv[2]
    secret = open(
        os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "webphone-hook-secret")
    ).read().strip()
    url = os.environ["FAX_FEED_URL"].rstrip("/") + "/hooks/fax"
    pdf = open(pdf_path, "rb").read()
    # The key hashes the SOURCE TIFF, not the PDF: tiff2pdf stamps the
    # current time into the PDF, so only the TIFF digest is stable
    # across retry sweeps.
    idempotency_key = hashlib.sha256(open(tif_path, "rb").read()).hexdigest()
    body = json.dumps(
        {
            "owner": os.environ["FAX_FEED_OWNER"],
            "from": os.environ["FAX_FEED_FROM"],
            "pdf_base64": base64.b64encode(pdf).decode(),
        }
    ).encode()
    req = urllib.request.Request(
        url,
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + secret,
            # A POST that timed out after webphone already processed it
            # must not grow a second Fax tab entry on the retry sweep.
            "Idempotency-Key": idempotency_key,
        },
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        if resp.status != 202:
            sys.exit(f"webphone answered {resp.status}, want 202")
    print(f"fax-feed: posted {tif_path} (key {idempotency_key})")
  '';

  feedScript = pkgs.writeShellScript "telephony-fax-feed" ''
    set -euo pipefail
    shopt -s nullglob
    pending_dir="${faxDir}/pending"
    done_dir="${faxDir}/fed"
    # tmpfiles pre-creates both (2770 root:telephony); mkdir is the
    # fallback for the first sweep on a host where it has not run yet.
    mkdir -p -- "$pending_dir" "$done_dir"

    # The path unit also fires mid-reception; a .part name is rxfax's
    # write target and is never a finished fax, so it is only reported,
    # never worked (the dialplan rename that runs after rxfax completes
    # is what turns it into a real TIFF).
    now="$(date +%s)"
    for part in "${faxDir}"/*.part; do
      # A .part older than an hour belongs to a reception that died
      # (the call hung up before the rename): it is parked in fed/ so a
      # failed fax cannot accumulate in the receive dir forever.
      if [ "$((now - $(stat -c %Y "$part")))" -lt 3600 ]; then
        echo "fax-feed: skipping in-progress reception $(basename "$part")"
      else
        mv -- "$part" "$done_dir/$(basename "$part").abandoned"
        echo "fax-feed: parked an abandoned reception $(basename "$part")"
      fi
    done


    # Stage every at-rest file into pending/ (same-filesystem rename)
    # BEFORE touching any of them: the conversion loop below only ever
    # sees finished files, and a sweep that dies mid-loop leaves the
    # unstaged rest in the receive dir and the staged rest in pending/,
    # both picked up by the next run.
    for tif in "${faxDir}"/*.tif "${faxDir}"/*.tiff; do
      base="$(basename "$tif")"
      mtime="$(stat -c %Y "$tif")"
      if [ "$((now - mtime))" -lt ${toString settleSeconds} ]; then
        echo "fax-feed: $base still settling (age $((now - mtime))s, left for the next sweep)"
        continue
      fi
      mv -- "$tif" "$pending_dir/$base"
    done

    for tif in "$pending_dir"/*.tif "$pending_dir"/*.tiff; do
      base="$(basename "$tif")"
      pdf="$(mktemp)"
      if ! ${pkgs.libtiff}/bin/tiff2pdf -o "$pdf" "$tif"; then
        rm -f "$pdf"
        echo "fax-feed: tiff2pdf failed for $base (left for retry)" >&2
        continue
      fi
      if ${poster} "$tif" "$pdf"; then
        mv -- "$tif" "$done_dir/$base"
      else
        echo "fax-feed: webphone rejected $base (left for retry)" >&2
      fi
      rm -f "$pdf"
    done
  '';
in
{
  config = lib.mkIf (cfg.enable && cfg.fax.feed.enable) {
    assertions = [
      {
        assertion = cfg.fax.enable;
        message = "services.telephony.fax.feed.enable requires fax.enable (there are no rxfax TIFFs otherwise)";
      }
      {
        assertion = cfg.webphone.enable;
        message = "services.telephony.fax.feed.enable requires webphone.enable (the feed exists to serve the webphone Fax tab)";
      }
      {
        assertion = cfg.fax.feed.secretFile != null;
        message = "services.telephony.fax.feed.secretFile is required when feed.enable is true (webphone hooks fail closed without the secret)";
      }
    ];

    # The sweep stages through these two subdirs. 2770 root:telephony
    # like the fax dir itself: the feed's DynamicUser reaches them via
    # the telephony group, and tmpfiles re-asserts mode and ownership on
    # every boot so a stray dynamically-owned dir can never wedge a
    # later sweep.
    systemd.tmpfiles.rules = [
      "d ${faxDir}/pending 2770 root telephony -"
      "d ${faxDir}/fed 2770 root telephony -"
    ];

    systemd.services.telephony-fax-feed = {
      description = "Feed rxfax TIFFs to the webphone fax webhook as PDFs";
      serviceConfig = {
        Type = "oneshot";
        # tiff2pdf and the poster run as a transient unprivileged user,
        # not root; the telephony supplementary group is what shares the
        # 0770 root:telephony fax dir with rxfax (the house pattern every
        # unit below the shared tree follows).
        DynamicUser = true;
        SupplementaryGroups = [ "telephony" ];
        LoadCredential = "webphone-hook-secret:${cfg.fax.feed.secretFile}";
        Environment = [
          "FAX_FEED_URL=${cfg.fax.feed.webphoneUrl}"
          "FAX_FEED_OWNER=${cfg.fax.feed.owner}"
          "FAX_FEED_FROM=${cfg.fax.feed.from}"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ReadWritePaths = [ faxDir ];
        # The feed is an HTTP producer whose only destination is the
        # loopback webphone hook (webphoneUrl default 127.0.0.1:8080):
        # unix sockets for name lookups, and every off-loopback address
        # denied outright.
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
        IPAddressAllow = [ "localhost" ];
        IPAddressDeny = [ "any" ];
      };
      script = "${feedScript}";
    };

    systemd.paths.telephony-fax-feed = {
      description = "Watch the fax receive directory for new rxfax TIFFs";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        PathModified = faxDir;
        Unit = "telephony-fax-feed.service";
      };
    };

    systemd.timers.telephony-fax-feed = {
      description = "Periodic retry sweep for unconverted fax TIFFs";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*:0/${toString cfg.fax.feed.sweepInterval}";
        Persistent = true;
        Unit = "telephony-fax-feed.service";
      };
    };
  };
}
