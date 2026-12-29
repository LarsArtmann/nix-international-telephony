# Health-monitoring VM test (M16 of the live-PBX plan): the
# telephony-health unit passes when the stack is up, fails loudly when a
# sofia profile is down, fails when a register=true gateway cannot
# register (pointed at a port nothing listens on), and fails when the
# voice agent's greeting is not rendered: first against the real agent
# booting fail-closed, then against canned /health payloads.
{ telephonyModule, webphonePackage }:
let
  common = import ./common.nix { inherit telephonyModule webphonePackage; };
in
{
  name = "telephony-monitoring";

  nodes.machine =
    { ... }:
    {
      imports = common.baseNode;

      services.telephony = {
        monitoring.enable = true;
        # Nothing listens here: the gateway registration can never succeed.
        gateways.dead = {
          proxy = "127.0.0.1:9";
          username = "user";
          password = "gw-secret";
          did = "15550100777";
          didDestination = "1000";
        };
      };
    };

  nodes.healthy =
    { ... }:
    {
      imports = common.baseNode;

      # Stand-in for the agent's loopback /health once the real agent is
      # stopped: answers whatever /tmp/agent-health-body holds, so the
      # REAL check script runs against canned payloads. Payload shapes are
      # transcribed from the agent's own health() dict
      # (modules/telephony/voice-agent.py) and the 2026-12-29 production
      # journal leg; no wire capture exists for loopback health answers.
      environment.etc."agent-health-stub.py".text = ''
        import sys
        from http.server import BaseHTTPRequestHandler, HTTPServer


        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path != "/health":
                    self.send_response(404)
                    self.end_headers()
                    return
                with open("/tmp/agent-health-body", "rb") as handle:
                    body = handle.read()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass


        HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
      '';

      services.telephony = {
        monitoring.enable = true;
        # Exercise the health unit's webphone arm: /healthz is probed
        # only with the webphone enabled (the v2 UI is a service that
        # can die quietly — exactly what this arm makes loud).
        webphone.enable = true;
        # Exercise the health unit's agent arm with the REAL agent first:
        # on a PLACEHOLDER key it boots fail-closed and never calls Gemini
        # (the API base points at a closed loopback port regardless), so
        # its own /health answers esl true with the greeting never
        # rendered — the 2026-12-29 production shape this arm must fail on.
        recording.enable = true;
        agent = {
          enable = true;
          systemPromptFile = "/run/telephony-test/system-prompt";
          apiKeyFile = "/run/telephony-test/gemini-key";
          geminiApiBase = "http://127.0.0.1:9";
        };
      };

      # The agent's LoadCredential sources must exist before its unit
      # starts (a missing source fails the unit 243/CREDENTIALS).
      systemd.services.vm-agent-secrets = {
        description = "Seed telephony-agent credential files (VM test)";
        wantedBy = [ "multi-user.target" ];
        before = [ "telephony-agent.service" ];
        serviceConfig.Type = "oneshot";
        script = ''
          install -Dm600 /dev/null /run/telephony-test/gemini-key
          printf '%s' 'PLACEHOLDER-vm-test-key' > /run/telephony-test/gemini-key
          install -Dm600 /dev/null /run/telephony-test/system-prompt
          printf '%s' 'You are the VM-test agent.' > /run/telephony-test/system-prompt
        '';
      };
    };

  testScript = ''
    ${common.bootWait}

    wait_for_freeswitch(machine, "test-es-4d5e6f")
    fs_cli = "fs_cli -p test-es-4d5e6f -x"

    # --- Agent greeting gate: a fail-closed agent fails the unit ---
    # The real agent boots on a PLACEHOLDER key: esl true, greeting never
    # rendered. That payload answered 200 while every call got a tone and
    # a transfer (2026-12-29), and this unit used to report ok on it.
    wait_for_freeswitch(healthy, "test-es-4d5e6f")
    healthy.wait_for_unit("webphone.service")
    healthy.wait_for_unit("telephony-agent.service")
    healthy.wait_until_succeeds(
        "curl -fsS http://127.0.0.1:8070/health | grep -q '\"esl\": true'"
        " && curl -fsS http://127.0.0.1:8070/health | grep -q '\"greeting_rendered\": false'",
        timeout=datetime.timedelta(seconds=60),
    )
    healthy.wait_until_fails("systemctl start telephony-health.service")
    journal = healthy.succeed("journalctl -u telephony-health --no-pager | tail -5")
    # last_error is whatever the agent last recorded (an ESL connect
    # retry from before FreeSWITCH listened), so only the stable prefix
    # of the verdict is pinned here; the canned payloads pin the rest.
    assert "agent greeting not rendered (last_error: " in journal, journal
    assert "read journalctl -u telephony-agent for the greeting render line" in journal, journal

    # A stand-in now answers /health with a RENDERED agent, so the rest of
    # this node's checks see a healthy stack (and the gate's pass arm).
    rendered = '{"agent": "telephony-agent", "esl": true, "calls_active": 0, "calls_total": 0, "key": "present", "greeting_rendered": true, "last_error": null}'
    healthy.succeed("systemctl stop telephony-agent.service")
    healthy.succeed(f"printf '%s' '{rendered}' > /tmp/agent-health-body")
    healthy.succeed(
        "systemd-run --unit=agent-health-stub --collect"
        " python3 /etc/agent-health-stub.py 8070")
    healthy.wait_for_unit("agent-health-stub.service")

    # --- Healthy stack: the check unit passes ---
    healthy.succeed("systemctl start telephony-health.service")
    healthy.succeed("journalctl -u telephony-health --no-pager | grep -q 'telephony-health: ok'")

    # --- Webphone probe: a dead webphone service fails the unit ---
    healthy.succeed("systemctl stop webphone.service")
    healthy.wait_until_fails("systemctl start telephony-health.service")
    journal = healthy.succeed("journalctl -u telephony-health --no-pager | tail -5")
    assert "webphone /healthz probe failed" in journal, journal
    # ... and recovers once the service is back.
    healthy.succeed("systemctl start webphone.service")
    healthy.wait_until_succeeds("systemctl start telephony-health.service")

    # --- Agent greeting gate, canned payloads: only a rendered agent passes ---
    # The unrendered payload is the 2026-12-29 production leg; the
    # truncated answer still carries the esl literal the ESL gate greps
    # for, so it reaches the greeting gate and proves a parse error never
    # reads as rendered (a body without the literal already dies at the
    # ESL gate as "down or ESL-disconnected").
    mute = '{"agent": "telephony-agent", "esl": true, "calls_active": 0, "calls_total": 0, "key": "present", "greeting_rendered": false, "last_error": "greeting render: HTTP 503 upstream unavailable"}'
    fieldless = '{"agent": "telephony-agent", "esl": true, "calls_active": 0, "calls_total": 0, "key": "present", "last_error": null}'
    not_json = '{"agent": "telephony-agent", "esl": true, "calls_active": 0, "calls_total": 0, "key": "present", "greeting_rendered": tr'

    def fails_with(body, message):
        healthy.succeed(f"printf '%s' '{body}' > /tmp/agent-health-body")
        # Three starts in a row would trip systemd's start limit; the
        # counter is reset so each canned payload gets its own verdict.
        healthy.succeed("systemctl reset-failed telephony-health.service")
        healthy.wait_until_fails("systemctl start telephony-health.service")
        journal = healthy.succeed("journalctl -u telephony-health --no-pager | tail -5")
        assert message in journal, journal

    fails_with(mute, "agent greeting not rendered (last_error: greeting render: HTTP 503 upstream unavailable)")
    fails_with(fieldless, "agent greeting state unknown: the payload carries no boolean greeting_rendered")
    fails_with(not_json, "agent greeting state unknown: the payload is not JSON")

    # --- Gateway REG check: dead gateway fails the unit ---
    # (give sofia a moment to attempt registration and settle on a bad state)
    machine.sleep(5)
    machine.wait_until_fails("systemctl start telephony-health.service")
    journal = machine.succeed("journalctl -u telephony-health --no-pager | tail -5")
    assert "dead is not REGED" in journal, journal

    # --- Profile check: stopping a profile fails the unit too ---
    machine.succeed("systemctl stop telephony-health.service || true")
    machine.succeed(f"{fs_cli} 'sofia profile internal stop'")
    machine.wait_until_fails("systemctl start telephony-health.service")
    journal = machine.succeed("journalctl -u telephony-health --no-pager | tail -5")
    assert "profile internal is not RUNNING" in journal, journal

    # --- Timer wiring: both hosts run the check automatically ---
    machine.succeed("systemctl list-timers telephony-health.timer --no-legend | grep -q telephony-health")
    healthy.succeed("systemctl is-enabled telephony-health.timer")
  '';
}
