# Phone API end-to-end, against the webphone's own service (the native
# phone API reads FreeSWITCH's voicemail database and CDR log through the
# stack's read-only mirror; the Python operator API it replaced is gone):
#   * voicemail deposit (scripted RTP caller) -> /phone-api summary shows
#     unread -> messages list -> audio fetch (RIFF bytes, including HTTP
#     Range slices and an unsatisfiable range) -> mark read/unread (via
#     mod_voicemail's vm_read, verified against vm_boxcount) -> DELETE
#     (via mod_voicemail's vm_delete) -> summary back to zero
#   * the webphone session is the door: no session -> 401, and a session
#     may not read or flip another extension's mailbox
#   * the CDR row of the deposit call shows in /phone-api history for
#     its own accountcode only
#   * the event-socket password file the API authenticates with is the
#     webphone's to read and nobody else's on the host
#   * everything rides the nginx vhost: the path the browser island takes
{ telephonyModule, webphonePackage }:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };
in
{
  name = "telephony-webphone-phone-api";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = common.baseNode;

      environment.etc."vmclient.py".source = ./vmclient.py;

      services.telephony = {
        # Short-timeout group so the deposit reaches voicemail quickly.
        ringGroups."3000" = {
          members = [ "1000" ];
          timeoutSec = 6;
          voicemailMember = "1000";
        };
        cdr.enable = true;
        webphone.phoneApi.enable = true;
      };
    };

  testScript = ''
    import json

    ${common.bootWait}

    wait_for_freeswitch(machine, "test-es-4d5e6f")
    machine.wait_for_unit("webphone.service")
    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(443)
    fs_cli = "fs_cli -p test-es-4d5e6f -x"

    # --- the event-socket password: one file, the webphone's group ---
    meta = machine.succeed("stat -c '%a %U %G' /var/lib/telephony/esl-password").strip()
    assert meta == "640 root webphone", f"esl-password must be 0640 root:webphone, got {meta}"
    machine.fail("runuser -u nginx -- cat /var/lib/telephony/esl-password")

    # --- deposit: ring group times out, voicemail answers ---
    sip_ip = sip_server(machine)
    vmclient = "python3 /etc/vmclient.py --server " + sip_ip + " --domain pbx.test "
    out = machine.succeed(
        vmclient + "--user 1001 --password test-1001-u6t5s4 deposit --to 3000 --seconds 25"
    )
    assert "VM-DEPOSIT-ANSWERED" in out, out
    assert "VM-DEPOSIT-BYE" in out, out

    # --- the session is the door ---
    code = machine.succeed(
        "curl -k -s -o /dev/null -w '%{http_code}'"
        " https://localhost/phone-api/voicemail/1000/summary"
    ).strip()
    assert code == "401", f"phone-api without a session must be 401, got {code}"

    def login(extension, password, jar):
        # The shell sets the CSRF cookie and carries the csrf-token meta
        # the island reads; the POST is the island's own login.
        shell = machine.succeed(f"curl -k -s -c {jar} https://localhost/login")
        assert 'name="csrf-token"' in shell, shell[:200]
        csrf = shell.split('name="csrf-token" content="', 1)[1].split('"', 1)[0]
        body = json.dumps({"extension": extension, "password": password})
        code = machine.succeed(
            f"curl -k -s -b {jar} -c {jar} -o /dev/null -w '%{{http_code}}'"
            " -H 'Content-Type: application/json'"
            f" -H 'X-CSRF-Token: {csrf}'"
            f" -d '{body}'"
            " https://localhost/api/session"
        ).strip()
        assert code == "201", f"webphone session login as {extension} must be 201, got {code}"

        # The login rotation deleted the CSRF cookie; the island fetches
        # the fresh masked token (paired with the new cookie) the same
        # way before its first write.
        fresh = machine.succeed(f"curl -k -s -b {jar} -c {jar} https://localhost/api/csrf")
        return json.loads(fresh)["token"]

    jar1000 = "/tmp/wp-cookies-1000"
    jar1001 = "/tmp/wp-cookies-1001"
    csrf1000 = login("1000", "test-1000-x9y8z7", jar1000)
    csrf1001 = login("1001", "test-1001-u6t5s4", jar1001)

    def get_json(jar, path):
        return json.loads(machine.succeed(f"curl -k -sf -b {jar} 'https://localhost{path}'"))

    def status(jar, method, path, csrf):
        return machine.succeed(
            f"curl -k -s -o /dev/null -w '%{{http_code}}' -X {method} -b {jar}"
            f" -H 'X-CSRF-Token: {csrf}'"
            f" 'https://localhost{path}'"
        ).strip()

    def write_json(jar, method, path, csrf):
        # A path carries only the route's own words and message uuids, so
        # single quotes are a safe shell fence for it.
        return json.loads(
            machine.succeed(
                f"curl -k -sf -X {method} -b {jar} -H 'X-CSRF-Token: {csrf}'"
                f" 'https://localhost{path}'"
            )
        )

    # --- summary: the deposit is unread for 1000 ---
    summary = get_json(jar1000, "/phone-api/voicemail/1000/summary")
    assert summary["new"] == 1, summary

    # --- messages list + the audio stream, whole and sliced ---
    listing = get_json(jar1000, "/phone-api/voicemail/1000/messages")
    assert len(listing["messages"]) == 1, listing
    message = listing["messages"][0]
    assert message["uuid"], message
    uuid = message["uuid"]
    audio_url = message["audio_url"]
    audio = machine.succeed(
        f"curl -k -s -b {jar1000} -w '\\n%{{http_code}}' 'https://localhost{audio_url}'"
    )
    audio_code = audio.rsplit("\n", 1)[-1].strip()
    assert audio_code == "200", f"audio fetch must be 200, got {audio_code}"
    assert audio[:4] == "RIFF", f"audio stream must be WAV bytes, got {audio[:4]!r}"

    # The browser's audio element seeks by byte ranges: 206 plus the
    # slice, Content-Range and Accept-Ranges, never a mangled 200; an
    # unsatisfiable range is 416.
    ranged = machine.succeed(
        f"curl -k -s -i -b {jar1000} -H 'Range: bytes=0-3'"
        " -w '\\n%{http_code}'"
        f" 'https://localhost{audio_url}'"
    )
    ranged_code = ranged.rsplit("\n", 1)[-1].strip()
    ranged = ranged.rsplit("\n", 1)[0]
    ranged_lower = ranged.lower()
    assert ranged_code == "206", f"ranged fetch must be 206, got {ranged_code}"
    assert "content-range: bytes 0-3/" in ranged_lower, ranged
    assert "accept-ranges: bytes" in ranged_lower, ranged
    body = ranged
    for sep in ("\r\n\r\n", "\n\n"):
        if sep in ranged:
            body = ranged.split(sep, 1)[1]
            break
    assert body[:4] == "RIFF", ranged
    code = machine.succeed(
        f"curl -k -s -o /dev/null -w '%{{http_code}}' -b {jar1000}"
        " -H 'Range: bytes=999999999-'"
        f" 'https://localhost{audio_url}'"
    ).strip()
    assert code == "416", f"unsatisfiable range must be 416, got {code}"

    # --- another extension's mailbox is closed to this session ---
    code = status(jar1001, "GET", "/phone-api/voicemail/1000/summary", csrf1001)
    assert code == "401", f"another extension's mailbox must be 401, got {code}"
    code = status(
        jar1001, "POST", f"/phone-api/voicemail/1000/messages/{uuid}/read", csrf1001
    )
    assert code == "401", f"another extension's message must be 401, got {code}"

    # --- mark read/unread through the API (mod_voicemail does the work) ---
    marked = write_json(
        jar1000, "POST", f"/phone-api/voicemail/1000/messages/{uuid}/read", csrf1000
    )
    assert marked["read"] is True and marked["saved"] == 1, marked
    # vm_boxcount prints new:saved:new-urgent:saved-urgent for |all: the
    # flip must be real in FreeSWITCH's DB, not just this API's view.
    counts = machine.succeed(f"{fs_cli} 'vm_boxcount 1000@pbx.test|all'")
    assert "0:1:0:0" in counts, counts
    unmarked = write_json(
        jar1000, "POST", f"/phone-api/voicemail/1000/messages/{uuid}/unread", csrf1000
    )
    assert unmarked["read"] is False and unmarked["new"] == 1, unmarked
    # A plausible-but-missing uuid is rejected before vm_read runs.
    code = status(
        jar1000, "POST", "/phone-api/voicemail/1000/messages/nosuchmessage00/read", csrf1000
    )
    assert code == "404", f"mark-read of a missing uuid must be 404, got {code}"

    # --- history: the depositing caller (1001) has a CDR row; 1000 does not ---
    machine.wait_until_succeeds(
        "grep -q '1001' /var/lib/private/freeswitch/cdr-csv/Master.csv",
        timeout=datetime.timedelta(seconds=60),
    )
    history = get_json(jar1001, "/phone-api/history?limit=20")
    assert {entry["accountcode"] for entry in history["entries"]} == {"1001"}, history
    own = get_json(jar1000, "/phone-api/history?limit=20")
    assert own["entries"] == [], own

    # --- delete the message through the API (mod_voicemail does the work) ---
    deleted = write_json(
        jar1000, "DELETE", f"/phone-api/voicemail/1000/messages/{uuid}", csrf1000
    )
    assert deleted["deleted"] == uuid, deleted
    summary = get_json(jar1000, "/phone-api/voicemail/1000/summary")
    assert summary["new"] == 0, summary
    # vm_delete scopes its SQL by uuid only; the API must refuse a uuid
    # outside the session's mailbox.
    code = status(
        jar1000, "DELETE", "/phone-api/voicemail/1000/messages/nosuchmessage00", csrf1000
    )
    assert code == "404", f"delete of a missing uuid must be 404, got {code}"
    gone = machine.succeed(f"{fs_cli} 'vm_boxcount 1000@pbx.test|all'")
    assert gone.strip().split(":") == ["0", "0", "0", "0"], gone
  '';
}
