# Operator window + phone API end-to-end:
#   * telephony-operator service comes up after FreeSWITCH, reads its
#     read-only bind of FreeSWITCH's private state
#   * voicemail deposit (scripted RTP caller) → /phone-api summary shows
#     unread → messages list → token-authed audio fetch (RIFF bytes,
#     including HTTP Range slices) → mark read/unread (via mod_voicemail's
#     vm_read, verified against vm_boxcount) → DELETE (via mod_voicemail's
#     vm_delete) → summary back to zero
#   * per-extension auth: the extension's SIP credentials are the API
#     credentials; anything else gets 401 (probed on the operator's
#     loopback listener — over HTTPS the webphone serves /phone-api
#     itself, from FreeSWITCH, gated by its session, exercised at the
#     end of this suite)
#   * brute-force damper: five wrong passwords lock the extension (429,
#     even for correct credentials)
#   * CDR pagination (offset/more), CSV export, and the voicemail-DB
#     healthz probe
#   * CDR row from the deposit call shows up in /phone-api history (own
#     accountcode only) and in the operator /operator-api/cdr viewer
#   * operator surface sits behind nginx basic auth (shared htpasswd):
#     no creds → 401, operator creds → health/cdr/sms/simulate + the
#     static dashboard
#   * dialplan simulator answers "what happens to 3000 / 9196"
{ telephonyModule, webphonePackage }:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };
  # The capture maker runs inside the VM as the store copy of its source.
  eslCaptureMake = builtins.path {
    path = ../tests/esl_capture_make.py;
    name = "esl-capture-make.py";
  };

  operatorPass = "test-operator-pass";
  auth1000 = "MTAwMDp0ZXN0LTEwMDAteDl5OHo3"; # 1000:test-1000-x9y8z7
  auth1001 = "MTAwMTp0ZXN0LTEwMDEtdTZ0NXM0"; # 1001:test-1001-u6t5s4
  # One bridge-envelope WhatsApp row + one SMS row: the SMS tab must
  # flatten both and carry the channel so the window can render the
  # WhatsApp lane distinctly (packages/telephony-operator/api.py).
  smsFixture = builtins.toJSON {
    received_at = "2026-09-30T12:00:00+00:00";
    remote = "127.0.0.1";
    body.data = {
      event_type = "message.received";
      payload = {
        from = {
          phone_number = "+15550003333";
        };
        to = "+15550002222";
        type = "WHATSAPP";
        body.text.body = "fixture wa hello";
      };
    };
  };
  smsFixtureSms = builtins.toJSON {
    received_at = "2026-09-30T12:01:00+00:00";
    remote = "127.0.0.1";
    body.data = {
      event_type = "message.received";
      payload = {
        from = {
          phone_number = "+15550001111";
        };
        to = [ { phone_number = "+15550002222"; } ];
        text = "fixture sms";
        type = "SMS";
      };
    };
  };
in
{
  name = "telephony-operator";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = common.baseNode;

      environment.etc."vmclient.py".source = ./vmclient.py;

      # Two envelope rows (WhatsApp + SMS) planted where the operator's
      # read-only store points; the API serves them newest-first.
      environment.etc."operator-sms-fixture/inbound.jsonl".text =
        smsFixture + "\n" + smsFixtureSms + "\n";

      # Least-privilege assertions below read the live ACL state.
      environment.systemPackages = [ pkgs.acl ];

      services.telephony = {
        # Short-timeout group so the deposit reaches voicemail quickly.
        ringGroups."3000" = {
          members = [ "1000" ];
          timeoutSec = 6;
          voicemailMember = "1000";
        };
        cdr.enable = true;
        webphone.phoneApi.enable = true;
        operator = {
          enable = true;
          apiUser = "admin";
          # Test fixture: store-rendered, like every other test secret.
          apiPasswordFile = "${pkgs.writeText "operator-pass" operatorPass}";
          # Envelope-shaped fixture rows (see smsFixture above): exercises
          # the SMS-tab flattening + channel lane against the real service.
          smsMessageStore = "/etc/operator-sms-fixture/inbound.jsonl";
        };
      };
    };

  testScript = ''
    ${common.bootWait}

    wait_for_freeswitch(machine, "test-es-4d5e6f")

    machine.wait_for_unit("telephony-operator.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(443)

    fs_cli = "fs_cli -p test-es-4d5e6f -x"
    auth1000 = "${auth1000}"
    auth1001 = "${auth1001}"
    op_auth = "-u admin:${operatorPass}"

    # --- least-privilege groups: nginx keeps `telephony` (htpasswd,
    # recordings) but must not hold FS-state read; telephony-fs exists and
    # lists no static members (its only member is the operator API's
    # dynamic user) ---
    nginx_groups = machine.succeed("id -nG nginx").split()
    assert "telephony" in nginx_groups, f"nginx must keep the shared group: {nginx_groups}"
    assert "telephony-fs" not in nginx_groups, f"nginx must not read FS state: {nginx_groups}"
    machine.succeed("getent group telephony-fs")
    db_acl = machine.succeed("getfacl -p /var/lib/private/freeswitch/db")
    assert "group:telephony-fs:r-x" in db_acl, db_acl

    # --- stream-token secret: rendered per boot (no option set), owned by
    # the operator-only group, unreadable by nginx even though it shares
    # the parent directory's group ---
    secret_meta = machine.succeed(
        "stat -c '%a %G' /var/lib/telephony/operator/stream-token-secret"
    ).strip()
    assert secret_meta == "640 telephony-fs", f"stream secret must be 0640 root:telephony-fs, got {secret_meta}"
    machine.succeed("test -s /var/lib/telephony/operator/stream-token-secret")
    machine.fail(
        "runuser -u nginx -- cat /var/lib/telephony/operator/stream-token-secret"
    )

    # The API is alive on loopback; the webphone serves /phone-api
    # itself, from FreeSWITCH (exercised at the end of this suite
    # through a real session).
    # Early boot: the voicemail DB may not exist yet, so healthz may
    # legitimately answer 503 here; the strict probe runs post-deposit.
    code = machine.succeed(
      "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8071/healthz"
    ).strip()
    assert code in ("200", "503"), f"healthz must answer, got {code}"
    machine.wait_for_unit("webphone.service")

    # --- deposit: ring group times out, voicemail answers ---
    sip_ip = sip_server(machine)
    vmclient = "python3 /etc/vmclient.py --server " + sip_ip + " --domain pbx.test "
    out = machine.succeed(
        vmclient + "--user 1001 --password test-1001-u6t5s4 deposit --to 3000 --seconds 25"
    )
    assert "VM-DEPOSIT-ANSWERED" in out, out
    assert "VM-DEPOSIT-BYE" in out, out

    # --- per-extension auth: wrong credentials never list a mailbox ---
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        " -H 'Authorization: Basic MTAwMDp3cm9uZw=='"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/summary"
    ).strip()
    assert code == "401", f"wrong extension password must be 401, got {code}"
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        f" -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1001/summary"
    ).strip()
    assert code == "401", f"cross-mailbox access must be 401, got {code}"

    # --- healthz: the voicemail DB probe is green once a deposit ran ---
    machine.succeed(
        "curl -sf http://127.0.0.1:8071/healthz"
        " | grep -q '\"voicemail_db\": {\"ok\": true'"
    )

    # --- summary: the deposit is unread for 1000 ---
    summary_status, summary_body = machine.execute(
        f"curl -s -H 'Authorization: Basic {auth1000}'"
        " -w '\\n%{http_code}' http://127.0.0.1:8071/phone-api/voicemail/1000/summary"
    )
    summary_lines = summary_body.rsplit("\n", 1)
    summary_code = summary_lines[-1].strip()
    summary = summary_lines[0] if len(summary_lines) > 1 else ""
    if summary_code != "200" or '"new": 1' not in summary:
        # Dump-first failure evidence: unit journal, the ACL unit's state,
        # what the voicemail DB actually contains, and the CDR of the
        # deposit call (hangup cause + timestamps).
        _, debug_dump = machine.execute(
            "echo OPJOURNAL:; journalctl -u telephony-operator --no-pager -n 30;"
            " echo ACLUNIT:; systemctl status telephony-fs-state-acl --no-pager -n 10 2>&1 | head -15;"
            " echo FSACL:; getfacl -p /var/lib/private/freeswitch/db 2>&1 | head -8;"
            " echo VMDB:; python3 -c \"import sqlite3; c=sqlite3.connect('file:/var/lib/private/freeswitch/db/voicemail_default.db?mode=ro', uri=True); print(c.execute('select username, in_folder, read_flags, read_epoch, message_len, uuid from voicemail_msgs').fetchall())\" 2>&1;"
            " echo VMSTORE:; find /var/lib/private/freeswitch/storage/voicemail -type f 2>&1 | head -10;"
            " echo CDR:; cat /var/lib/private/freeswitch/cdr-csv/Master.csv 2>&1"
        )
        print(
            f"OPERATOR-DEBUG: code={summary_code} body={summary}\n"
            f"OPERATOR-DEBUG-DUMP:\n{debug_dump}",
            flush=True,
        )
    assert summary_code == "200", f"summary must be 200, got {summary_code}: {summary}"
    assert '"new": 1' in summary, summary

    # --- messages list + token-authed audio playback ---
    listing = machine.succeed(
        f"curl -sf -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/messages"
    )
    assert '"uuid"' in listing and '"seconds"' in listing, listing
    # The listing JSON only ever contains double quotes, so single-quoting
    # it for the shell is safe; the earlier r'''-triple-quote trick had its
    # inner double quotes eaten by the shell (SyntaxError -> empty URL ->
    # the SPA's HTML served for "/" instead of the audio stream).
    audio_url = machine.succeed(
        "printf '%s' '"
        + listing
        + "' | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"messages\"][0][\"audio_url\"])'"
    ).strip()
    audio_status, audio_body = machine.execute(
        f"curl -s -H 'Authorization: Basic {auth1000}'"
        f" -w '\\n%{{http_code}}' 'http://127.0.0.1:8071{audio_url}'"
    )
    audio_lines = audio_body.rsplit("\n", 1)
    audio_code = audio_lines[-1].strip()
    audio_head = audio_lines[0][:4] if len(audio_lines) > 1 else ""
    if audio_code != "200" or audio_head != "RIFF":
        # Deliberate failure evidence (same dump-first pattern as the
        # summary block above): the print is the only channel that
        # surfaces VM-internal state in the build log — keep, do not
        # "clean up".
        _, audio_journal = machine.execute(
            "journalctl -u telephony-operator --no-pager -n 25"
        )
        print(
            f"AUDIO-DEBUG-TEST: code={audio_code} head={audio_head!r}\n"
            f"AUDIO-DEBUG-JOURNAL:\n{audio_journal}",
            flush=True,
        )
    assert audio_code == "200", f"audio fetch must be 200, got {audio_code}: {audio_body[:200]}"
    assert audio_head == "RIFF", f"audio stream must be WAV bytes, got {audio_head!r}"

    # --- HTTP Range: browser seek asks for byte slices (206 + slice,
    # unsatisfiable ranges get 416, never a mangled 200) ---
    ranged = machine.succeed(
        f"curl -s -H 'Authorization: Basic {auth1000}'"
        " -H 'Range: bytes=0-3'"
        " -w '\\n%{http_code}'"
        f" 'http://127.0.0.1:8071{audio_url}'"
    )
    ranged_lines = ranged.rsplit("\n", 1)
    assert ranged_lines[-1].strip() == "206", ranged_lines[-1]
    assert ranged_lines[0] == "RIFF", repr(ranged_lines[0])
    unsat = machine.succeed(
        f"curl -s -H 'Authorization: Basic {auth1000}'"
        " -H 'Range: bytes=999999999-'"
        " -w '\\n%{http_code}'"
        f" 'http://127.0.0.1:8071{audio_url}'"
    )
    assert unsat.rsplit("\n", 1)[-1].strip() == "416", unsat

    # --- through-vhost Range seek: the browser's audio element seeks by
    # byte ranges against the webphone's /phone-api serving, so the
    # webphone must honour Range and pass through Content-Range and
    # Accept-Ranges. The direct-8071 half is asserted above; this is
    # the full chain the browser rides: nginx vhost -> webphone
    # (reading FreeSWITCH, session as the door).
    # Runs BEFORE the suite's delete drill empties the mailbox (that
    # drill ends with vm_boxcount 0:0:0:0, and an empty box serves no
    # audio_url to range against).
    shell1000 = machine.succeed("curl -k -s -c /tmp/wp-cookies-1000 https://localhost/login")
    assert 'name="csrf-token"' in shell1000, shell1000[:200]
    csrf1000 = shell1000.split('name="csrf-token" content="', 1)[1].split('"', 1)[0]
    login1000 = machine.succeed(
        "curl -k -s -b /tmp/wp-cookies-1000 -c /tmp/wp-cookies-1000 -o /dev/null -w '%{http_code}'"
        " -H 'Content-Type: application/json'"
        f" -H 'X-CSRF-Token: {csrf1000}'"
        " -d '{\"extension\": \"1000\", \"password\": \"test-1000-x9y8z7\"}'"
        " https://localhost/api/session"
    ).strip()
    assert login1000 == "201", f"webphone session login as 1000 must be 201, got {login1000}"
    island_listing = machine.succeed(
        "curl -k -sf -b /tmp/wp-cookies-1000"
        " https://localhost/phone-api/voicemail/1000/messages"
    )
    island_audio_url = machine.succeed(
        "printf '%s' '"
        + island_listing
        + "' | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"messages\"][0][\"audio_url\"])'"
    ).strip()
    ranged_raw = machine.succeed(
        "curl -k -s -i -b /tmp/wp-cookies-1000"
        " -H 'Range: bytes=0-3'"
        " -w '\\n%{http_code}'"
        f" 'https://localhost{island_audio_url}'"
    )
    ranged_parts = ranged_raw.rsplit("\n", 1)
    ranged_code = ranged_parts[-1].strip()
    ranged = ranged_parts[0]
    ranged_lower = ranged.lower()
    assert ranged_code == "206", f"ranged fetch through the vhost must be 206, got {ranged_code}"
    assert "content-range: bytes 0-3/" in ranged_lower, ranged
    assert "accept-ranges: bytes" in ranged_lower, ranged
    body = ranged
    for sep in ("\r\n\r\n", "\n\n"):
        if sep in ranged:
            body = ranged.split(sep, 1)[1]
            break
    assert body[:4] == "RIFF", ranged
    unsat_vhost = machine.succeed(
        "curl -k -s -o /dev/null -w '%{http_code}' -b /tmp/wp-cookies-1000"
        " -H 'Range: bytes=999999999-'"
        f" 'https://localhost{island_audio_url}'"
    ).strip()
    assert unsat_vhost == "416", f"unsatisfiable range through the vhost must be 416, got {unsat_vhost}"

    # --- history: the depositing caller (1001) has a CDR row; 1000 does not ---
    machine.wait_until_succeeds(
        "grep -q '1001' /var/lib/private/freeswitch/cdr-csv/Master.csv",
        timeout=datetime.timedelta(seconds=60),
    )
    history = machine.succeed(
        f"curl -sf -H 'Authorization: Basic {auth1001}'"
        " http://127.0.0.1:8071/phone-api/history?limit=20"
    )
    assert '"accountcode": "1001"' in history, history
    own_only = machine.succeed(
        f"curl -sf -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/history?limit=20"
    )
    assert '"entries": []' in own_only, own_only

    # --- mark read/unread through the API (mod_voicemail does the work) ---
    uuid = machine.succeed(
        "printf '%s' '"
        + listing
        + "' | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"messages\"][0][\"uuid\"])'"
    ).strip()

    # --- captured wire for the webphone's native phone API: the greeting,
    # the auth, the directory password proof, one idempotent vm_read (the
    # message is still unread) and the two missing-uuid writes, straight
    # off the event socket. A real FreeSWITCH answers +OK to both
    # missing-uuid writes (captured 2026-12-19), so the caller's mailbox
    # membership check is the only guard and these shapes pin that fact.
    # The document is cut out of the test log between the
    # ESL-PHONE-API-CAPTURE markers and kept in tests/fixtures. ---
    fs_store = machine.succeed("readlink -f /proc/$(pidof freeswitch)/exe").strip()
    fs_name = fs_store.split("/nix/store/", 1)[1].split("/bin/", 1)[0]
    fs_version = fs_name.split("freeswitch-", 1)[1]
    capture_common = (
        "python3 ${eslCaptureMake} --host 127.0.0.1 --port 8021"
        " --password test-es-4d5e6f --date $(date +%F)"
        f" --capture 'FreeSWITCH {fs_version} (nixpkgs, {fs_name}) event socket, loopback 127.0.0.1:8021'"
        " --method 'NixOS VM test tests/operator.nix, taken with tests/esl_capture_make.py: one raw TCP connection per capture run, no event subscription, commands verbatim, frames stored as sent; the event-socket password and the directory password are replaced by <PASSWORD>, the message uuid by <UUID>'"
        " --replace 'test-es-4d5e6f=<PASSWORD>' --replace 'test-1000-x9y8z7=<PASSWORD>'"
        " --replace '00000000-0000-0000-0000-000000000000=<NIL-UUID>'"
        " --out /tmp/esl-phone-api-capture.json"
    )
    machine.succeed(
        capture_common
        + f" --replace '{uuid}=<UUID>'"
        + " 'api user_data 1000@pbx.test param password'"
        + f" 'api vm_read 1000@pbx.test unread {uuid}'"
        + " 'api vm_read 1000@pbx.test read 00000000-0000-0000-0000-000000000000'"
        + " 'api vm_delete 1000@pbx.test 00000000-0000-0000-0000-000000000000'"
    )
    marked = machine.succeed(
        f"curl -sf -X POST -H 'Authorization: Basic {auth1000}'"
        f" http://127.0.0.1:8071/phone-api/voicemail/1000/messages/{uuid}/read"
    )
    assert '"read": true' in marked and '"saved": 1' in marked, marked
    # vm_boxcount prints new:saved:new-urgent:saved-urgent for |all: the
    # flip must be real in FreeSWITCH's DB, not just this API's view.
    counts = machine.succeed(f"{fs_cli} 'vm_boxcount 1000@pbx.test|all'")
    assert "0:1:0:0" in counts, counts
    unmarked = machine.succeed(
        f"curl -sf -X POST -H 'Authorization: Basic {auth1000}'"
        f" http://127.0.0.1:8071/phone-api/voicemail/1000/messages/{uuid}/unread"
    )
    assert '"read": false' in unmarked and '"new": 1' in unmarked, unmarked
    # A foreign mailbox may not flip someone else's message, and a
    # plausible-but-missing uuid is rejected before vm_read runs.
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        f" -X POST -H 'Authorization: Basic {auth1001}'"
        f" http://127.0.0.1:8071/phone-api/voicemail/1000/messages/{uuid}/read"
    ).strip()
    assert code == "401", f"cross-mailbox mark-read must be 401, got {code}"
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        f" -X POST -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/messages/nosuchmessage00/read"
    ).strip()
    assert code == "404", f"mark-read of a missing uuid must be 404, got {code}"

    # --- delete the message through the API (mod_voicemail does the work) ---
    deleted = machine.succeed(
        f"curl -sf -X DELETE -H 'Authorization: Basic {auth1000}'"
        f" http://127.0.0.1:8071/phone-api/voicemail/1000/messages/{uuid}"
    )
    assert '"deleted"' in deleted, deleted
    summary = machine.succeed(
        f"curl -sf -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/summary"
    )
    assert '"new": 0' in summary, summary
    # vm_delete scopes its SQL by uuid only (mod_voicemail.c); the API
    # must refuse to delegate a uuid outside the authenticated mailbox.
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        f" -X DELETE -H 'Authorization: Basic {auth1000}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/messages/nosuchmessage00"
    ).strip()
    assert code == "404", f"delete of a missing uuid must be 404, got {code}"
    # vm_boxcount prints a BARE count for its default "new" query
    # (boxcount_api_function: write_function "%d"); the |all form prints
    # new:saved:new-urgent:saved-urgent, so assert the all-empty tuple.
    gone = machine.succeed(f"{fs_cli} 'vm_boxcount 1000@pbx.test|all'")
    assert "0:0:0:0" in gone, gone

    # --- the webphone gates /phone-api on its session: fetch the shell
    # first (sets the CSRF cookie; the page's csrf-token meta is exactly
    # what the island reads), login as 1001 via the island's POST
    # /api/session, then the session cookie is the door to /phone-api —
    # the path the browser island takes ---
    shell = machine.succeed("curl -k -s -c /tmp/wp-cookies https://localhost/login")
    assert 'name="csrf-token"' in shell, shell[:200]
    csrf = shell.split('name="csrf-token" content="', 1)[1].split('"', 1)[0]
    login_code = machine.succeed(
        "curl -k -s -b /tmp/wp-cookies -c /tmp/wp-cookies -o /dev/null -w '%{http_code}'"
        " -H 'Content-Type: application/json'"
        f" -H 'X-CSRF-Token: {csrf}'"
        " -d '{\"extension\": \"1001\", \"password\": \"test-1001-u6t5s4\"}'"
        " https://localhost/api/session"
    ).strip()
    assert login_code == "201", f"webphone session login must be 201, got {login_code}"
    island_history = machine.succeed(
        "curl -k -sf -b /tmp/wp-cookies https://localhost/phone-api/history?limit=20"
    )
    # The native phone API serialises compactly (no space after the
    # colon, unlike the Python API it replaced), so the rows are read
    # as JSON, never matched as formatted text.
    island_accountcodes = machine.succeed(
        "printf '%s' '"
        + island_history
        + "' | python3 -c 'import json,sys; print(sorted({e[\"accountcode\"] for e in json.load(sys.stdin)[\"entries\"]}))'"
    ).strip()
    assert island_accountcodes == "['1001']", island_history
    no_session = machine.succeed(
        "curl -k -s -o /dev/null -w '%{http_code}'"
        " https://localhost/phone-api/history"
    ).strip()
    assert no_session == "401", f"phone-api without a session must be 401, got {no_session}"

    # --- operator surface: basic-auth gated by nginx (shared htpasswd) ---
    code = machine.succeed(
        "curl -k -s -o /dev/null -w '%{http_code}' https://localhost/operator-api/cdr"
    ).strip()
    assert code == "401", f"operator API without creds must be 401, got {code}"
    page = machine.succeed(f"curl -k -sf {op_auth} https://localhost/operator/")
    assert "PBX Operator" in page, page[:200]
    health = machine.succeed(f"curl -k -sf {op_auth} https://localhost/operator-api/health")
    assert '"internal"' in health and "RUNNING" in health, health
    cdr = machine.succeed(f"curl -k -sf {op_auth} 'https://localhost/operator-api/cdr?limit=20'")
    assert '"destination_number"' in cdr, cdr
    sms = machine.succeed(f"curl -k -sf {op_auth} https://localhost/operator-api/sms")
    # The store fixture carries two envelope rows (WhatsApp newest): the
    # tab's API must flatten both and expose the channel lane so the
    # window can render WhatsApp distinctly from SMS.
    assert '"channel": "WHATSAPP"' in sms, sms
    assert '"channel": "SMS"' in sms, sms
    assert "fixture wa hello" in sms, sms
    assert "fixture sms" in sms, sms

    # --- pagination + CSV export: pages walk past the limit, the export
    # carries the same rows as CSV (two originate calls pad the log so
    # there is more than one page to walk) ---
    for _ in range(2):
        out = machine.succeed(f"{fs_cli} 'originate loopback/9196 &park()'")
        assert out.startswith("+OK"), out
    machine.succeed(f"{fs_cli} 'hupall'")
    machine.wait_until_succeeds(
        "test \"$(grep -c . /var/lib/private/freeswitch/cdr-csv/Master.csv)\" -ge 3",
        timeout=datetime.timedelta(seconds=30),
    )
    all_rows = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/cdr?limit=500'"
    )
    total = int(
        machine.succeed(
            "printf '%s' '"
            + all_rows
            + "' | python3 -c 'import json,sys; print(len(json.load(sys.stdin)[\"entries\"]))'"
        ).strip()
    )
    assert total >= 3, f"expected at least 3 CDR rows, got {total}"
    page1 = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/cdr?limit=2&offset=0'"
    )
    assert '"more": true' in page1, page1
    n1 = machine.succeed(
        "printf '%s' '"
        + page1
        + "' | python3 -c 'import json,sys; print(len(json.load(sys.stdin)[\"entries\"]))'"
    ).strip()
    assert n1 == "2", f"page 1 must carry 2 rows, got {n1}"
    last_page = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/cdr?limit=2&offset={total - 1}'"
    )
    assert '"more": false' in last_page, last_page
    n_last = machine.succeed(
        "printf '%s' '"
        + last_page
        + "' | python3 -c 'import json,sys; print(len(json.load(sys.stdin)[\"entries\"]))'"
    ).strip()
    assert n_last == "1", f"the final page must carry exactly 1 row, got {n_last}"
    ctype = machine.succeed(
        f"curl -k -sf -o /dev/null -w '%{{content_type}}'"
        f" {op_auth} 'https://localhost/operator-api/cdr.csv'"
    ).strip()
    assert ctype.startswith("text/csv"), ctype
    exported = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/cdr.csv'"
    )
    assert exported.startswith("start,caller_id_number"), exported[:100]
    csv_lines = exported.strip().splitlines()
    assert len(csv_lines) == total + 1, f"CSV must be header + {total} rows"

    # --- dialplan simulator: group routing, echo, fax posture ---
    sim_group = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/simulate?dest=3000'"
    )
    assert '"type": "bridge"' in sim_group and '"1000"' in sim_group, sim_group
    sim_echo = machine.succeed(
        f"curl -k -sf {op_auth} 'https://localhost/operator-api/simulate?dest=9196'"
    )
    assert '"type": "echo"' in sim_echo, sim_echo
    code = machine.succeed(
        "curl -k -s -o /dev/null -w '%{http_code}'"
        f" {op_auth} 'https://localhost/operator-api/simulate?dest=DROP%3Btable'"
    ).strip()
    assert code == "400", f"non-dialable simulator input must be 400, got {code}"

    # --- brute-force damper: five wrong passwords lock the extension;
    # the lock holds even for CORRECT credentials (a lockout that
    # correct credentials bypass is no lockout) ---
    for i in range(5):
        machine.succeed(
            "curl -s -o /dev/null -w '%{http_code}'"
            " -H 'Authorization: Basic MTAwMTp3cm9uZw=='"
            " http://127.0.0.1:8071/phone-api/voicemail/1001/summary"
        )
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        " -H 'Authorization: Basic MTAwMTp3cm9uZw=='"
        " http://127.0.0.1:8071/phone-api/voicemail/1001/summary"
    ).strip()
    assert code == "429", f"wrong password past the limit must be 429, got {code}"
    code = machine.succeed(
        "curl -s -o /dev/null -w '%{http_code}'"
        f" -H 'Authorization: Basic {auth1001}'"
        " http://127.0.0.1:8071/phone-api/voicemail/1001/summary"
    ).strip()
    assert code == "429", f"lockout must hold for correct credentials too, got {code}"

    # --- the delete success reply needs a message nobody needs: a second
    # deposit, vm_delete straight off the event socket, the document
    # printed between the markers, and the box empty again ---
    out = machine.succeed(
        vmclient + "--user 1001 --password test-1001-u6t5s4 deposit --to 3000 --seconds 25"
    )
    assert "VM-DEPOSIT-ANSWERED" in out and "VM-DEPOSIT-BYE" in out, out
    second = machine.succeed(
        "curl -sf -H 'Authorization: Basic " + auth1000 + "'"
        " http://127.0.0.1:8071/phone-api/voicemail/1000/messages"
        " | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"messages\"][0][\"uuid\"])'"
    ).strip()
    machine.succeed(
        capture_common
        + f" --replace '{second}=<UUID>'"
        + f" 'api vm_delete 1000@pbx.test {second}'"
    )
    captured = machine.succeed("cat /tmp/esl-phone-api-capture.json")
    print("ESL-PHONE-API-CAPTURE-BEGIN")
    print(captured)
    print("ESL-PHONE-API-CAPTURE-END")
    gone = machine.succeed(f"{fs_cli} 'vm_boxcount 1000@pbx.test|all'")
    assert gone.strip().split(":") == ["0", "0", "0", "0"], gone
  '';
}
