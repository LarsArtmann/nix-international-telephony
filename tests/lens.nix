# NixOS VM test: the pbx-lens call-history index against the REAL stack.
#
# The lens is the daily driver's History surface: it must ingest the
# FreeSWITCH CDR through the DynamicUser-crossing read path (ro bind +
# telephony-fs ACLs), re-ingest on its poll
# cadence, and stage a verified snapshot for the stack backups. Proven
# here end to end: a real sofia leg writes a Master.csv row, the poller
# (2s cadence) carries it into /api/export.jsonl, and pbx-lens-backup
# produces a snapshot that passes sqlite integrity_check.
#
# The operator surfaces the Python operator API used to serve live here
# since its retirement: the PBX health cards (/api/pbx-health), the
# dialplan simulator (/simulate) and the recordings browser (/recordings).
#
# Eval-level twins live in tests/eval.nix (access wiring + state.*
# registration); this suite proves the runtime behavior.
{
  telephonyModule,
  webphonePackage,
}:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };

  lensConfig =
    { pkgs, ... }:
    {
      services.telephony = {
        cdr.enable = true;
        pbx-lens = {
          enable = true;
          # The ro-bind path (the module binds /var/lib/private/freeswitch
          # there): the convention the webphone's phone API shares.
          cdrFile = "/var/lib/telephony/freeswitch-ro/cdr-csv/Master.csv";
          # The bridge's PUBLIC JSONL path: when webhookLog points here
          # with the bridge on, the module itself renders the whole
          # three-layer read path (messaging bind + telephony-fs ACL +
          # arg rewrite to the bound path) — the hand-wired hosts-side
          # override this suite used to carry is gone, proving the
          # module's render instead of replicating it.
          webhookLog = "/var/lib/telnyx-webhooks/inbound.jsonl";
          transcriptsDir = "/var/lib/telephony/recordings/transcripts";
          pollEvery = "2s";
          # Freshness check over the /metrics gauge: pollEvery "2s" is a
          # simple span, so the threshold derives (3x = 6s). Asserted
          # green below after the poller demonstrably passed.
          monitoring.freshness.enable = true;
          # The PBX health cards: the stack's rendered event-socket password
          # as a credential, the watched units, the self-signed certificate.
          health.enable = true;
        };
        # The bridge (writes inbound.jsonl); with webhookLog on its public
        # path the lens is what runs telephony-sms-store-acl, whose
        # telephony-fs ACLs make the bridge files readable.
        messaging = {
          enable = true;
          ownerExtension = "1000";
          did = "+15550001111";
          gatewaySecretFile = "/etc/bridge-secrets/webphone_gateway_secret";
          telnyxApiKeyFile = "/etc/bridge-secrets/telnyx_api_key";
          webhookTokenFile = "/etc/bridge-secrets/telephony_webhook_token";
        };
      };
      environment.etc."bridge-secrets/webphone_gateway_secret".text = "test-gw-secret-4d5e6f\n";
      environment.etc."bridge-secrets/telnyx_api_key".text = "KEYtest-not-real\n";
      environment.etc."bridge-secrets/telephony_webhook_token".text = "test-receiver-token-4d5e6f\n";
      environment.systemPackages = [ pkgs.sqlite ];
    };
in
{
  name = "telephony-lens";

  nodes.machine =
    { ... }:
    {
      imports = common.baseNode ++ [ lensConfig ];
    };

  testScript = ''
    ${common.bootWait}
    ${common.helpers}

    import json

    start_all()
    wait_for_freeswitch(machine, "test-es-4d5e6f")

    # Service up, loopback-only listener, and the module's access wiring
    # actually rendered into the unit (bind + group + ACL ordering).
    machine.wait_for_unit("pbx-lens.service")
    machine.succeed("ss -ltn | grep -q '127.0.0.1:8300'")
    machine.succeed("systemctl cat pbx-lens | grep -F '/var/lib/private/freeswitch:/var/lib/telephony/freeswitch-ro'")
    machine.succeed("systemctl cat pbx-lens | grep -F 'telephony-fs'")
    # The module's source-access render (the grown three-layer paths): the
    # messaging bind + the telephony group for the recordings tree — what
    # the live host used to hand-wire hosts-side.
    machine.succeed(
        "systemctl cat pbx-lens | grep -F '/var/lib/private/telnyx-webhooks:/var/lib/telephony/telnyx-webhooks-ro'"
    )
    machine.succeed("systemctl cat pbx-lens | grep -F 'telephony'")
    # The arg rewrite: the unit reads the BOUND path, not the public one.
    machine.succeed(
        "systemctl cat pbx-lens | grep -F -- '-webhook-log /var/lib/telephony/telnyx-webhooks-ro/inbound.jsonl'"
    )
    # The restart policy, rendered into the unit: without a Restart= a
    # crashed or watchdog-killed lens stays dead (a 502 on the vhost)
    # until a human switches. on-failure, not always, so a clean stop
    # stays stopped.
    machine.succeed("systemctl cat pbx-lens | grep -Fx 'Restart=on-failure'")
    machine.succeed("systemctl cat pbx-lens | grep -Fx 'RestartSec=5s'")
    # is-active on a finished Type=oneshot reports "inactive" (exit 3),
    # so this reads the state string instead of requiring exit 0.
    acl_state = machine.execute(
        "systemctl is-active telephony-fs-state-acl.service"
    )[1].strip()
    assert acl_state == "inactive", f"ACL oneshot should have run cleanly, got {acl_state}"

    # A real sofia leg (loopback channels never reach mod_cdr_csv) — the
    # missed-call failover shape from tests/cdr-visibility.nix, chosen so
    # the CDR row lands deterministically without registered endpoints.
    es_password = "test-es-4d5e6f"
    fs_cli = f"fs_cli -p {es_password} -x"
    sip_ip = sip_server(machine)
    out = machine.succeed(
        f"{fs_cli} 'originate {{originate_timeout=5}}sofia/internal/2000@{sip_ip}:5060 &park()'"
    )
    print("ORIGINATE:", out)
    machine.wait_until_succeeds(
        f"{fs_cli} 'show channels' | grep '^0 total'", timeout=60
    )
    machine.succeed("sleep 2")
    rows = machine.execute(
        "cat /var/lib/private/freeswitch/cdr-csv/Master.csv 2>&1 || true"
    )
    print("MASTER-CSV:", rows)
    assert rows[1] != "" and '"2000"' in rows[1], rows

    # The cdr-csv dir may have been created by FS on first write, AFTER
    # the boot-time ACL pass — the same caveat a live host has. Re-run
    # the oneshot so the tree (and its default ACLs) cover the new dir,
    # then let the poller's 2s cadence carry the row into the index.
    machine.succeed("systemctl start telephony-fs-state-acl.service")

    machine.wait_until_succeeds(
        "curl -sf http://127.0.0.1:8300/api/export.jsonl | grep -F '2000'",
        timeout=60,
    )
    # Poller health surfaces: the cdr source counters and freshness.
    ops = machine.succeed("curl -sf http://127.0.0.1:8300/api/ops")
    print("OPS:", ops)
    assert "cdr" in ops.lower(), ops
    machine.succeed("curl -sf http://127.0.0.1:8300/api/freshness")
    # The freshness CHECK unit (module-rendered): the poller demonstrably
    # passed above, so the gauge check must exit green. Run it directly —
    # the timer's first fire is minutes out — and prove it FAILS the
    # honest way too: with the service stopped the gauge keeps aging past
    # the 6s threshold, but that wait is slow; the green leg plus the
    # eval arms (threshold derivation, missing-gauge branch) carry the
    # contract.
    machine.succeed("systemctl start pbx-lens-freshness.service")

    # Snapshot staging: the oneshot must produce a verified copy of the
    # index (VACUUM INTO + integrity_check inside the binary).
    machine.succeed("systemctl start pbx-lens-backup.service")
    staged = machine.succeed(
        "test -s /var/lib/pbx-lens/backups/index.db && echo staged"
    ).strip()
    assert staged == "staged", "no staged index snapshot"
    check = machine.succeed(
        "sqlite3 /var/lib/pbx-lens/backups/index.db 'PRAGMA integrity_check'"
    ).strip()
    assert check == "ok", f"staged snapshot failed integrity_check: {check}"

    # ---- webhookLog read path (bridge JSONL through the ro-bind) ------
    # A REAL receiver write (the bridge logs every event) — not a file
    # dropped from outside — so the asserted chain is: bridge writes →
    # telephony-sms-store-acl ACLs → bind + group → poller ingests.
    machine.wait_for_unit("telnyx-webhooks.service")
    # Diagnostics for the webhook read path (bind + perms), printed so a
    # failure names the broken layer instead of a bare ingest timeout.
    unit_cat = machine.execute("systemctl cat pbx-lens")[1]
    print("LENS-UNIT:", unit_cat)
    probe = machine.execute(
        "ls -la /var/lib/telephony/ /var/lib/telephony/telnyx-webhooks-ro/ 2>&1; "
        "ls -la /var/lib/private/telnyx-webhooks/ 2>&1 || true"
    )
    print("WEBHOOK-PATHS:", probe)
    # CALL-CONTROL shaped (what the lens folds: events without
    # call_control_id + occurred_at are skipped BY DESIGN — messages
    # reach the lens through the Telnyx conversations poller, not the
    # webhook source). The api-dial-test app's webhooks land here in
    # production with exactly this shape.
    event = json.dumps(
        {
            "data": {
                "event_type": "call.initiated",
                "occurred_at": "2026-10-13T12:00:00Z",
                "payload": {
                    "call_control_id": "lens-e2e-ccid",
                    "call_session_id": "lens-e2e-csid",
                    "direction": "incoming",
                    "from": "+15550009999",
                    "to": "+15550001111",
                },
            }
        }
    )
    machine.succeed(
        "curl -sf -X POST -H 'Content-Type: application/json' --data-binary '"
        + event
        + "' http://127.0.0.1:8069/telnyx/webhooks"
    )
    machine.succeed(
        "test -s /var/lib/private/telnyx-webhooks/inbound.jsonl"
    )
    # The bridge created inbound.jsonl on first write, AFTER the boot-time
    # ACL pass — the exact caveat the CDR leg has above. Re-run the
    # oneshot so the file carries the telephony-fs read ACLs, then let
    # the 2s poller carry the event into the index.
    machine.succeed("systemctl start telephony-sms-store-acl.service")
    machine.wait_until_succeeds(
        "curl -sf http://127.0.0.1:8300/api/export.jsonl | grep -F '+15550009999'",
        timeout=60,
    )

    # ---- transcriptsDir read path (agent JSONL through the group) -----
    # The tree the voice agent's tmpfiles would own (2770 root
    # telephony); a transcript without a matching CDR still becomes its
    # own observation (DefaultDirection), keyed by the file name uuid.
    machine.succeed(
        "install -d -m 2770 -o root -g telephony /var/lib/telephony/recordings/transcripts"
    )
    transcript = "\n".join(
        [
            json.dumps({"type": "start", "ts": 1760000000, "uuid": "lens-e2e-uuid", "models": ["m"]}),
            json.dumps({"type": "turn", "role": "caller", "text": "lens transcript ingest probe"}),
            json.dumps({"type": "end", "reason": "agent_end"}),
        ]
    )
    machine.succeed(
        f"printf '%s\\n' '{transcript}' | install -m 0640 -o root -g telephony /dev/stdin /var/lib/telephony/recordings/transcripts/lens-e2e-uuid.jsonl"
    )
    machine.wait_until_succeeds(
        "curl -sf http://127.0.0.1:8300/api/export.jsonl | grep -F 'lens transcript ingest probe'",
        timeout=60,
    )

    # ---- PBX health cards (the operator API's health view, re-homed) ---
    # FreeSWITCH's sofia profiles over the event socket (the rendered
    # password arrives as a systemd credential), the watched units via
    # systemctl from the lens's dynamic user, the certificate's expiry.
    # sofia status lists the internal profile once per binding (SIP and
    # TLS) under one name: the report carries it once, as valid JSON.
    health = json.loads(
        machine.wait_until_succeeds(
            "curl -sf http://127.0.0.1:8300/api/pbx-health",
            timeout=30,
        )
    )
    checks = health["checks"]
    assert checks["units"]["units"]["freeswitch.service"] == "active", health
    assert checks["units"]["units"]["nginx.service"] == "active", health
    assert checks["certificate"]["days_remaining"] > 0, health
    profiles = checks["sofia_profiles"]["profiles"]
    assert any(
        name.startswith("internal") and state == "RUNNING"
        for name, state in profiles.items()
    ), health
    assert profiles.get("external") == "RUNNING", health

    # ---- dialplan simulator (the operator window's, re-homed) ----------
    # The generated dialplan as FreeSWITCH loads it: the echo test
    # extension routes to echo. The page carries the report in its result
    # card: as JSON under json=on (the dashboard's form) and as the
    # simulate verb's own text otherwise.
    import html
    import re

    def simulate_report(query):
        page = machine.succeed(f"curl -sf 'http://127.0.0.1:8300/simulate?{query}'")
        card = re.search(r"<pre[^>]*><code[^>]*>(.*?)</code></pre>", page, re.S)
        assert card, page[:300]
        return html.unescape(card.group(1))

    sim = json.loads(simulate_report("dest=9196&json=on"))
    assert sim["destination"] == "9196", sim
    assert "echo_test" in sim["matched_extensions"], sim
    assert sim["outcome"]["type"] == "echo", sim
    sim_text = simulate_report("dest=9196")
    assert "9196" in sim_text, sim_text[:300]
    assert "echo" in sim_text.lower(), sim_text[:300]

    # ---- recordings browser (the recordings view's, re-homed) ---------
    # The tree listing names the transcripts directory created above; the
    # file route answers a Range request with 206 and the first bytes.
    listing = machine.succeed("curl -sf http://127.0.0.1:8300/recordings")
    assert "transcripts" in listing, listing[:300]
    ranged_headers = machine.succeed(
        "curl -s -D - -o /dev/null -H 'Range: bytes=0-3'"
        " http://127.0.0.1:8300/recordings/file/transcripts/lens-e2e-uuid.jsonl"
    ).lower()
    assert " 206 " in ranged_headers, ranged_headers
    assert "content-range: bytes 0-3/" in ranged_headers, ranged_headers
  '';
}
