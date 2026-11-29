# NixOS VM test for the inbound fax feed (modules/telephony/fax-feed.nix):
#   * a rxfax TIFF seeded into the fax receive directory is converted with
#     tiff2pdf and POSTed to the REAL webphone /hooks/fax webhook (Bearer
#     secret over loopback): the original moves through pending/ into fed/
#     and a received fax row lands in webphone's SQLite database for the
#     owner extension
#   * a file that is not a TIFF moves into pending/ and stays there for
#     the next sweep with the failure journaled: nothing is ever
#     silently dropped
#   * the mid-reception race: a .part reception and a TIFF whose last
#     write is seconds old are both left untouched by a sweep triggered
#     immediately after the write; once the file has been quiet past the
#     settle age the next sweep posts it, the journaled Idempotency-Key
#     matches the sha256 of the archived TIFF, and a second sweep posts
#     nothing new
#
# The suite runs the feed against the real webphone service (not a stub
# sink): the 202 answer, the secret check and the database row are all
# production behavior.
{
  telephonyModule,
  webphonePackage,
  kvm ? true,
  slowBoot ? false,
}:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };

  # 8x8 white TIFF, depth 8 (322 bytes), small enough to inline, real
  # enough that tiff2pdf accepts it (depth 16 from stock ImageMagick
  # defaults is the conversion failure this fixture class guards against).
  goodTiffB64 = "SUkqAEgAAAD/////////////////////////////////////////////////////////////////////////////////////DwAAAQMAAQAAAAgAAAABAQMAAQAAAAgAAAACAQMAAQAAAAgAAAADAQMAAQAAAAEAAAAGAQMAAQAAAAEAAAAKAQMAAQAAAAEAAAARAQQAAQAAAAgAAAASAQMAAQAAAAEAAAAVAQMAAQAAAAEAAAAWAQMAAQAAAAgAAAAXAQQAAQAAAEAAAAAcAQMAAQAAAAEAAAApAQMAAgAAAAAAAQA+AQUAAgAAADIBAAA/AQUABgAAAAIBAAAAAAAAhetRAAAAgADD9agAAAAAAs3MTAAAAAABzcxMAAAAgADNzEwAAAAAAo/C9QAAAAAQNxqgAAAAAAIrhwoAAAAgAA==";

  bootTimeouts = if slowBoot then ", port_timeout=900, unit_timeout=900" else "";

  # The received-fax row count assertion in webphone's event-sourced
  # store, scoped to the owner extension (default = fax.extension).
  # Emits a QUOTED python string literal, so call sites read
  # machine.succeed(faxRowCount "1"). The backslash quotes survive the
  # indented string literally and escape the SQL quotes for python.
  faxRowCount =
    n:
    ''"sqlite3 /var/lib/webphone/system.db \"select count(*) from meta_planned_faxes where json_extract(value,'$.owner')='1000' and json_extract(value,'$.status')='received'\" | grep -q '^${n}$'"'';
in
{
  name = if kvm then "telephony-fax-feed" else "telephony-fax-feed-tcg";

  requiredFeatures.kvm = kvm;

  nodes.machine =
    { pkgs, ... }:
    {
      imports = common.baseNode;
      environment.systemPackages = [ pkgs.sqlite ];
      environment.etc."webphone-hook-secret".text = "test-hook-secret-4d5e6f\n";
      services.telephony.fax = {
        enable = true;
        feed = {
          enable = true;
          # The rxfax receiver stays at its default (6000, colliding with
          # nothing); the fed faxes are owned by the REAL extension 1000,
          # whose Fax tab is what this pipeline exists to serve.
          owner = "1000";
          from = "15550001111";
          secretFile = "/etc/webphone-hook-secret";
        };
      };
      # The same secret webphone's hook gate expects: the feed posts with
      # it, and a mismatch would fail the run at the 401, not silently.
      # File form: upstream rejects inline secret strings in settings
      # (guard), and both sides reading ONE file is the messaging-suite
      # pattern (tests/messaging.nix).
      services.webphone.settings.gateway.webhook_secret_file = "/etc/webphone-hook-secret";
    };

  testScript = ''
    ${common.bootWait}
    ${common.helpers}

    # Only the web half matters here: no sofia wait, no calls, the feed
    # is an HTTP producer and webphone is the consumer.
    wait_webphone(machine${bootTimeouts})

    fax_dir = "/var/lib/telephony/recordings/fax"

    # Seed one real TIFF and one malformed file into the receive
    # directory (created by fax.enable's tmpfiles rule, 0770
    # root:telephony).
    machine.succeed("printf %s '${goodTiffB64}' | base64 -d > " + fax_dir + "/good.tif")
    machine.succeed("echo 'definitely not a tiff' > " + fax_dir + "/bad.tif")
    # The sweep only works files at rest (settle age 10s): these two are
    # complete fixtures, so aging them past the settle window stands in
    # for the end of a reception.
    machine.succeed(f"touch -d '20 seconds ago' {fax_dir}/good.tif {fax_dir}/bad.tif")

    # Deterministic sweep: start the oneshot directly (the path unit and
    # retry timer exist too, but the test asserts outcomes, not scheduler
    # timing).
    machine.succeed("systemctl start telephony-fax-feed.service")

    # The good TIFF is converted, posted and archived.
    machine.wait_until_succeeds("test -f " + fax_dir + "/fed/good.tif", timeout=60)
    machine.succeed("journalctl -u telephony-fax-feed | grep -q 'fax-feed: posted'")

    # The malformed file moved into pending/ and stays there for the
    # next sweep, with the conversion failure journaled.
    machine.succeed("test -f " + fax_dir + "/pending/bad.tif")
    machine.succeed(
        "journalctl -u telephony-fax-feed | grep -q 'tiff2pdf failed for bad.tif'"
    )

    # End to end: the webhook accepted the PDF, so webphone holds a
    # received fax row for the owner extension (default = fax.extension).
    # The fax truth lives in ONE journal world since webphone's P7
    # (2026-11-09): the faxes aggregate is command/event-sourced into
    # system.db, and the collection is a PLANNED projection (filter/sort
    # declared), so its rows land in system.db's meta_planned_faxes
    # table (the full FaxView json rides the value column), while the
    # old readmodels.db stopped opening at boot (an inert orphan). The
    # retired SQL fax_jobs table stays empty by design after the
    # one-time legacy import. json_extract keeps the assertion honest
    # even if the plan stops materializing a column.
    machine.wait_until_succeeds(${faxRowCount "1"}, timeout=30)

    # --- the mid-reception race: a sweep must only ever work files at rest ---
    # Half a real TIFF: a reception would still be appending pages.
    # One shell invocation, so the write and the trigger really race (a
    # young file that ages past the settle window before the sweep
    # starts would legitimately be posted).
    machine.succeed("printf %s '${goodTiffB64}' | base64 -d > /tmp/full-fax.tif")
    machine.succeed(
        "head -c 200 /tmp/full-fax.tif > " + fax_dir + "/growing.tif"
        " && echo reception-in-flight > " + fax_dir + "/fax_inflight.tif.part"
        " && systemctl start telephony-fax-feed.service"
    )

    # The sweep reported both and left them alone: the young TIFF waits
    # in the receive dir, the .part reception is never touched, and
    # nothing was posted (still exactly one received row).
    machine.succeed(
        "journalctl -u telephony-fax-feed | grep -q 'growing.tif still settling'"
    )
    machine.succeed(
        "journalctl -u telephony-fax-feed | grep -q"
        " 'skipping in-progress reception fax_inflight.tif.part'"
    )
    machine.succeed("test -f " + fax_dir + "/growing.tif")
    machine.succeed("test -f " + fax_dir + "/fax_inflight.tif.part")
    machine.succeed("test ! -e " + fax_dir + "/pending/growing.tif")
    machine.succeed("test ! -e " + fax_dir + "/fed/growing.tif")
    machine.succeed(${faxRowCount "1"})

    # Reception completes: the remaining bytes land and the file goes
    # quiet. Once the settle age has passed the next sweep posts it.
    machine.succeed("tail -c +201 /tmp/full-fax.tif >> " + fax_dir + "/growing.tif")
    machine.succeed("sleep 11")
    machine.succeed("systemctl start telephony-fax-feed.service")
    machine.wait_until_succeeds("test -f " + fax_dir + "/fed/growing.tif", timeout=60)

    # The POST carried the feed's idempotency contract: the journaled
    # Idempotency-Key equals the sha256 of the source TIFF, re-derived
    # here from the archived file.
    file_key = machine.succeed(
        "sha256sum " + fax_dir + "/fed/growing.tif | cut -d' ' -f1"
    ).strip()
    machine.succeed(
        "journalctl -u telephony-fax-feed | grep -q"
        f" 'posted {fax_dir}/pending/growing.tif (key {file_key})'"
    )

    # Both faxes are now received rows in webphone's database.
    machine.wait_until_succeeds(${faxRowCount "2"}, timeout=30)

    # A second sweep posts NOTHING: the settled file already moved out of
    # the receive dir and pending/ (except the unconvertible file), so no duplicate Fax tab entry
    # can appear and both archived files stay put.
    machine.succeed("systemctl start telephony-fax-feed.service")
    posted = machine.succeed(
        "journalctl -u telephony-fax-feed | grep -c 'fax-feed: posted'"
    ).strip()
    assert posted == "2", f"re-sweep posted again: {posted} posted lines"
    # pending/ holds only the file that cannot convert (it is retried
    # every sweep); everything convertible reached fed/.
    machine.succeed(f"test \"$(ls -A {fax_dir}/pending)\" = bad.tif")
    machine.succeed("test -f " + fax_dir + "/fed/good.tif")
    machine.succeed("test -f " + fax_dir + "/fed/growing.tif")
  '';
}
