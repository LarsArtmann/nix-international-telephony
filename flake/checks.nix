# The per-system `checks` gate set, imported by flake.nix: the eval-only
# regressions, the plainSuites VM table, the hermetic doc/gate checks and
# the per-arch extras.
{
  self,
  self',
  inputs,
  nixpkgs,
  pkgs,
  config,
  telephonyModule,
  webphonePackage,
}:
let
  # One row per VM suite taking the plain closure. The row
  # names the tester (nixosTest vs runNixOSTest is
  # load-bearing: runNixOSTest accepts the KVM-less TCG
  # arguments, legacy nixosTest rejects them) and the suite
  # file; every comment stays at its row. Adding a plain
  # suite is one row here. A/B-proven byte-identical
  # drvPaths against the pre-table wiring (2026-11-08: the
  # vm-test-run derivations are value-level, so they are
  # stable under flake.nix edits — only checks embedding
  # ${self}, like format/doc-counts, move).
  plainSuite =
    tester: file:
    tester (
      import file {
        inherit telephonyModule webphonePackage;
      }
    );
  plainSuites = {
    # Multi-node integration: recordings serving, ITSP gateway,
    # escape hatch (see tests/pbx.nix).
    telephony = plainSuite pkgs.testers.nixosTest ../tests/pbx.nix;
    # Single-node suites for fast bisect (tests/common.nix fixtures).
    telephony-dialplan = plainSuite pkgs.testers.nixosTest ../tests/dialplan.nix;
    # CDR visibility for the missed-call failover shape: the
    # voicemail-failover leg must leave Master.csv rows (the
    # caller leg is a real sofia self-INVITE — loopback
    # channels never reach mod_cdr_csv). See
    # tests/cdr-visibility.nix.
    telephony-cdr-visibility = plainSuite pkgs.testers.nixosTest ../tests/cdr-visibility.nix;
    telephony-webphone = plainSuite pkgs.testers.runNixOSTest ../tests/webphone.nix;
    # Dashboard-on leg: the page renders through the vhost
    # loopback fence, probe aliases ride the same probe, and a
    # non-loopback source is denied (tests/webphone-dashboard.nix).
    telephony-webphone-dashboard = plainSuite pkgs.testers.runNixOSTest ../tests/webphone-dashboard.nix;
    # Dynamic SIP directory (credential brokering): derived
    # credentials register, wrong/revoked ones do not, the
    # static fallback still does (tests/webphone-dynamic-directory.nix).
    telephony-webphone-dynamic-directory = plainSuite pkgs.testers.runNixOSTest ../tests/webphone-dynamic-directory.nix;
    # The EMPTY-secret-file honest rejection (config-load
    # crash-loop with the journal signature): the contract that
    # would have caught the 2026-10-01 production outage (see
    # tests/webphone-empty-secret.nix).
    telephony-webphone-empty-secret = plainSuite pkgs.testers.runNixOSTest ../tests/webphone-empty-secret.nix;
    # SSO-only identity resolution end-to-end: oauth2 on,
    # passkey off, a loopback https stub IdP (discovery +
    # authorize + token + JWKS, RS256 ID tokens) — the suite
    # proves the typed SSO lane renders a config the app
    # BOOTS (the derived relying party; its first run found
    # the lane unbootable) and that the login dance resolves
    # the mapped identity through the front all the way to
    # GET /api/session (tests/webphone-sso-only.nix).
    telephony-webphone-sso-only = plainSuite pkgs.testers.runNixOSTest ../tests/webphone-sso-only.nix;
    # Phone API against the webphone's own service: voicemail
    # deposit -> summary, messages, ranged audio, read state,
    # delete; the session as the door; own-accountcode CDR
    # history (tests/webphone-phone-api.nix).
    telephony-webphone-phone-api = plainSuite pkgs.testers.runNixOSTest ../tests/webphone-phone-api.nix;
    # File-based secrets (*File options): store purity, runtime
    # splicing, mixed plain/file modes (see tests/secrets.nix).
    telephony-secrets = plainSuite pkgs.testers.nixosTest ../tests/secrets.nix;
    # Voicemail deposit/retrieval with real RTP and DTMF
    # (see tests/voicemail.nix + tests/vmclient.py).
    telephony-voicemail = plainSuite pkgs.testers.nixosTest ../tests/voicemail.nix;
    # Health monitoring: timer unit fails on profile/gateway loss
    # (see tests/monitoring.nix).
    telephony-monitoring = plainSuite pkgs.testers.nixosTest ../tests/monitoring.nix;
    # Backups + failure alerting: restic round-trip, OnFailure
    # webhook routing through a real HTTP sink (tests/backup.nix).
    telephony-backup = plainSuite pkgs.testers.nixosTest ../tests/backup.nix;
    # fail2ban SIP jail: repeated auth failures get banned
    # (see tests/fail2ban.nix).
    telephony-fail2ban = plainSuite pkgs.testers.nixosTest ../tests/fail2ban.nix;
    # Declarative IVR menus: dial, press key, land at destination
    # (see tests/ivr.nix).
    telephony-ivr = plainSuite pkgs.testers.nixosTest ../tests/ivr.nix;
    # AI voice agent end to end against a loopback stub:
    # park, greet, one turn, [ACTION: end] hangup, transcript +
    # recording evidence (see tests/agent.nix).
    telephony-agent = plainSuite pkgs.testers.nixosTest ../tests/agent.nix;
    # The pbx-lens call-history index against the REAL stack:
    # CDR ingest through the ro-bind/ACL read path, the 2s poll
    # cadence carrying a fresh Master.csv row into
    # /api/export.jsonl, and a verified snapshot staged
    # (see tests/lens.nix; access wiring + state.* registration
    # are asserted eval-only in tests/eval.nix).
    telephony-lens = plainSuite pkgs.testers.nixosTest ../tests/lens.nix;
    # Register=false trunk shape: NOREG state, zero REGISTERs,
    # and per-call digest auth on outbound INVITEs through a
    # scripted fake ITSP (see tests/noreg-gateway.nix).
    telephony-noreg-gateway = plainSuite pkgs.testers.nixosTest ../tests/noreg-gateway.nix;
    # TCP trunk shape: host:port;transport=tcp passes the
    # gateway-challenge anti-spoof check that a bare
    # ";transport=tcp" suffix fails (see tests/noreg-gateway-tcp.nix).
    telephony-noreg-gateway-tcp = plainSuite pkgs.testers.nixosTest ../tests/noreg-gateway-tcp.nix;
    # Runtime password-splice pin: a gateway keyed unlike its default
    # name, on passwordFile, with the ITSP accepting the digest (issue
    # #5; see tests/noreg-gateway-splice.nix).
    telephony-noreg-gateway-splice = plainSuite pkgs.testers.nixosTest ../tests/noreg-gateway-splice.nix;
    # Split trunk profile: trunkProfilePort moves every gateway
    # to a dedicated outbound sofia profile and the fake ITSP
    # pins the INVITE's SOURCE PORT to it — the 2026-11-18
    # source-port root cause (Telnyx FQDN-connection tuple
    # match) as a machine proof (see
    # tests/noreg-gateway-split.nix).
    telephony-noreg-gateway-split = plainSuite pkgs.testers.nixosTest ../tests/noreg-gateway-split.nix;
    # FS TLS provisioning: boot render, DynamicUser ownership,
    # hash-guarded redundant fires, and the renewal path —
    # PathChanged -> re-render -> freeswitch restart (see
    # tests/fs-cert-renewal.nix).
    telephony-fs-cert-renewal = plainSuite pkgs.testers.nixosTest ../tests/fs-cert-renewal.nix;
    # Conference rooms: two legs join, the mix streams to both
    # (see tests/conference.nix).
    telephony-conference = plainSuite pkgs.testers.nixosTest ../tests/conference.nix;
    # Operator window + phone API: voicemail list/play/delete over
    # HTTP, CDR viewer, health cards, dialplan simulator
    # (see tests/operator.nix).
    telephony-operator = plainSuite pkgs.testers.nixosTest ../tests/operator.nix;
    # Forward-auth mode RETIRED (2026-10-29, native-OAuth phase 1:
    # the oauth2-proxy gates are deleted from the only consumer
    # deployment, authMode "oidc" is the native path — the mode,
    # its options and this VM test died together; the shape is
    # preserved in git history).
    # Native-OAuth recordings mode: the telephony-recordings-view
    # app owns its own OIDC login (PKCE + signed sessions) behind
    # a dumb nginx proxy — the whole browser dance driven from the
    # client node against a loopback stub IdP, group gate
    # fail-closed (see tests/native-oidc-recordings.nix).
    telephony-native-oidc-recordings = plainSuite pkgs.testers.nixosTest ../tests/native-oidc-recordings.nix;
    # Inbound fax: spandsp loaded, the fax extension answers a
    # G.711 call and runs rxfax with T.38 disabled
    # (see tests/fax.nix).
    telephony-fax = plainSuite pkgs.testers.nixosTest ../tests/fax.nix;
    # Inbound fax feed: rxfax TIFF -> PDF -> the real webphone
    # /hooks/fax webhook, malformed files stay for retry
    # (see tests/fax-feed.nix).
    telephony-fax-feed = plainSuite pkgs.testers.runNixOSTest ../tests/fax-feed.nix;
    # Telnyx messaging bridge: receiver logging, inbound
    # message.received -> real webphone row, the 503 retry
    # contract across a webphone restart, the /recent token
    # gate (see tests/messaging.nix).
    telephony-messaging = plainSuite pkgs.testers.runNixOSTest ../tests/messaging.nix;
    # Webhook signature gate end to end: the fourth credential
    # mounts, an unsigned delivery is 403 and never logged, a
    # signed one passes through nginx with its headers intact,
    # and the edge names the public client (see
    # tests/messaging-signature.nix).
    telephony-messaging-signature = plainSuite pkgs.testers.runNixOSTest ../tests/messaging-signature.nix;
    # Supervised text agent: receiver JSONL -> tailer (through
    # the ro bind + ACL path) -> Gemini-stub draft -> review
    # approve over the REAL outbound gateway into the stub
    # Telnyx; STOP suppression gate (see tests/textagent.nix).
    telephony-textagent = plainSuite pkgs.testers.runNixOSTest ../tests/textagent.nix;
    # Time-based ring-group routing: in-window rings, after-hours
    # transfers (see tests/time-routing.nix).
    telephony-time-routing = plainSuite pkgs.testers.nixosTest ../tests/time-routing.nix;
    # Minimal boot proof, parametrized for KVM-less runners
    # (see tests/boot.nix).
    telephony-boot = plainSuite pkgs.testers.runNixOSTest ../tests/boot.nix;
    # NAT advertisement runtime proof: two-NIC topology (router
    # with a 5060 port-forward + PBX behind it); a real call from
    # the OUTER network completes and asserts natAddress lands in
    # Via/Contact/SDP (see tests/nat.nix).
    telephony-nat = plainSuite pkgs.testers.nixosTest ../tests/nat.nix;
  };
in
# Eval-only regressions (TLS modes, dial-string escaping) —
# cheap, no VM boot (see tests/eval.nix).
(import ../tests/eval.nix {
  inherit nixpkgs pkgs telephonyModule;
})
// plainSuites
// {
  # Manual-TLS + TURN proof: needs pkgs for the cert tooling
  # (see tests/tls-turn.nix).
  telephony-tls-turn = pkgs.testers.nixosTest (
    import ../tests/tls-turn.nix {
      inherit telephonyModule webphonePackage pkgs;
    }
  );
  # Doc drift alarm: TODO_LIST rows duplicating
  # FULLY_FUNCTIONAL FEATURES rows, citing docs/status or
  # docs/planning snapshots, or citing paths missing from
  # the tree fail the gate (see tests/drift_alarm.py; the
  # self-test negative-tests every arm first).
  docs-drift =
    pkgs.runCommand "docs-drift-alarm"
      {
        meta.description = "Doc drift alarm: TODO rows must agree with FEATURES.md, cite live docs only, and cite existing paths";
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${../tests/drift_alarm.py} --self-test | tee $out
        python3 ${../tests/drift_alarm.py} ${../TODO_LIST.md} ${../FEATURES.md} ${self} | tee -a $out
      '';
  # Live-corpus cadence tripwire. The docs-gates `cadence` gate counts
  # the unarchived status snapshots; no native check here covered that
  # rule, so on 2026-12-11 the corpus reached 16 against a threshold of
  # 15 and only a full host battery saw it. The check interpolates the
  # status dir (not ${self}), so its drvPath moves with the corpus, not
  # on every tree edit. The age arm is off by default: a result that
  # moves with the wall clock is not reproducible.
  docs-cadence =
    pkgs.runCommand "docs-cadence"
      {
        meta.description = "Live status-report cadence: at most 15 unarchived reports under docs/status";
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${../scripts/live_reports.py} --self-test | tee $out
        python3 ${../scripts/live_reports.py} ${../docs/status} | tee -a $out
      '';
  # Caddy scanner failregex proof (L1-09, decision D4): the
  # telephony-caddy-scanner filter must MATCH caddy JSON
  # scanner lines (4xx + scanner path) and REFUSE the
  # near-miss shapes (200 scanner path, 4xx normal path) —
  # proven with the REAL fail2ban-regex binary, not eyeball.
  caddy-failregex =
    pkgs.runCommand "telephony-caddy-failregex"
      {
        meta.description = "fail2ban-regex proof: the caddy JSON scanner filter matches scanner probes and refuses near-misses";
        nativeBuildInputs = [ pkgs.fail2ban ];
        inherit ((import ../tests/caddy-filter-fixture.nix)) filter;
        inherit ((import ../tests/caddy-filter-fixture.nix)) hits;
        inherit ((import ../tests/caddy-filter-fixture.nix)) misses;
      }
      ''
        echo "$filter" > "$PWD/filter.conf"
        echo "$hits" > "$PWD/hits.log"
        echo "$misses" > "$PWD/misses.log"
        # NB: fail2ban-regex resolves a RELATIVE filter arg
        # against its filter.d dir, not the cwd — absolute
        # paths or it reads the wrong thing and answers
        # "No failure-id group".
        fail2ban-regex "$PWD/hits.log" "$PWD/filter.conf" 2>&1 | tee $out | grep -q "3 matched" \
          || { cat $out >&2; echo "FAIL: expected all 3 scanner lines to match"; exit 1; }
        fail2ban-regex "$PWD/misses.log" "$PWD/filter.conf" 2>&1 | tee -a $out | grep -q "0 matched" \
          || { cat $out >&2; echo "FAIL: expected the near-miss lines to be refused"; exit 1; }
      '';
  # Lock-move guard: a tracked flake input (webphone and
  # pbx-lens, the inputs riding moving upstreams) whose locked rev is
  # never mentioned in CHANGELOG.md fails the gate. Lock
  # moves landed via the auto-commit daemon twice in one
  # week with no attribution anywhere (the 2026-09-24
  # stale-vendorHash breakage class); this makes them loud.
  # Hermetic over two committed files — the sandboxed check
  # cannot read git history, so it compares flake.lock
  # against CHANGELOG.md the same way docs-drift compares
  # TODO_LIST against FEATURES (see scripts/lock_guard.py;
  # the self-test plants all six failure shapes first).
  lock-guard =
    pkgs.runCommand "lock-move-guard"
      {
        meta.description = "Lock-move guard: tracked flake inputs must carry a CHANGELOG attribution for their locked rev";
        # git rides along because lock_move_hook.py's self-test
        # builds a synthetic repo (its arms are real git
        # plumbing operations).
        nativeBuildInputs = [
          pkgs.python3
          pkgs.git
        ];
        # tracked_inputs.py is the single TRACKED_INPUTS home
        # (scripts/lock_guard.py imports it; the commit-msg
        # hook resolves it via its own directory).
        PYTHONPATH = "${../scripts}";
      }
      ''
        python3 ${../scripts/lock_guard.py} --self-test | tee $out
        python3 ${../scripts/lock_guard.py} ${../flake.lock} ${../CHANGELOG.md} | tee -a $out
        # The commit-msg stage's own arms ride the same check
        # (2026-11-07): the hook lane ran lock_move_hook.py's
        # self-test while the check lane only ran lock_guard's
        # — a hook regression would have been invisible to
        # CI until a real lock move slipped through.
        python3 ${../scripts/lock_move_hook.py} --self-test | tee -a $out
      '';
  # Doc-counts: the living docs' count literals (the flake
  # `checks` count in FEATURES.md, the stdlib test count in
  # AGENTS.md) re-derive from the tree — count drift fails the gate instead of rotting
  # the numbers (the docs-health BUILD rule, wired 2026-11-07).
  # The check counts its sibling checks NATIVELY (attrNames
  # forces keys, not values — no recursion with this member)
  # because a sandboxed check cannot run `nix eval`; the
  # stdlib count re-derives via unittest discovery over the
  # flake's own clean source (${self}) — the test modules
  # import repo-relative context at module level, so the
  # whole source tree is the only honest repo-root.
  doc-counts =
    pkgs.runCommand "doc-counts"
      {
        meta.description = "Doc count claims must match the derived tree counts";
        nativeBuildInputs = [ pkgs.python3 ];
        checkCount = builtins.length (builtins.attrNames self'.checks);
        src = self;
      }
      ''
        python3 ${../scripts/doc_counts.py} \
          --repo-root "$src" \
          --check-count "$checkCount" \
          | tee $out
      '';
  # Keep-a-Changelog decay as a hermetic check: the pre-commit
  # hook only runs on machines with a healed hook battery (the
  # 2026-09-29 silent-hook-loss class), so the one pure-Python
  # lint over a tracked file also runs in CI (see
  # tests/changelog_headings.py; the self-test plants the
  # duplicate-heading decay first).
  changelog-headings =
    pkgs.runCommand "changelog-headings-check"
      {
        meta.description = "CHANGELOG must not repeat a section heading inside one version";
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${../tests/changelog_headings.py} --self-test | tee $out
        python3 ${../tests/changelog_headings.py} ${../CHANGELOG.md} | tee -a $out
      '';
  # Archive-marker gate: every scoped item (open-work sections
  # b/c/f/g plus plan Step-2 M-rows) in an ARCHIVED snapshot
  # must carry an inline resolution marker; Step-3 fine rows
  # inherit their parent verdict by convention (see
  # scripts/markers_check.py; self-test plants the misses).
  # The self-test also proves the git-history monotonicity arm
  # (verdict counts may never permanently decrease across a
  # snapshot's history) on a synthetic repo — hence git here;
  # the live sweep part runs without .git and auto-skips it.
  markers-check =
    pkgs.runCommand "markers-check"
      {
        meta.description = "Archive-marker gate: scoped items in archived status/planning snapshots must carry inline resolution markers";
        nativeBuildInputs = [
          pkgs.git
          pkgs.python3
        ];
      }
      ''
        python3 ${../scripts/markers_check.py} --self-test | tee $out
        python3 ${../scripts/markers_check.py} ${../docs/status/archived} ${../docs/planning/archived} | tee -a $out
      '';
  # Two lanes, on purpose: `markers-check` embeds only the two
  # archived snapshot dirs, so there its stub-provenance arm finds no
  # tests/ and prints `stub-provenance arm: skipped`; the live sweep
  # over this tree rides `markers-test` below (GATE_REPO_ROOT=${self})
  # and the python-tests CI job. A red stub finding can therefore only
  # come from those two.
  # Marker-gate REGRESSION suite: the pytest module ports the
  # load-bearing arms into a second lane (the scripts' own
  # --self-test arms run above), including the ID-header
  # regression, the count-preserving evasion class in
  # pure-function form, exit-code/docstring parity, and the
  # incident triangle (CHANGELOG <-> lesson <-> AGENTS.md).
  markers-test =
    pkgs.runCommand "markers-test"
      {
        meta.description = "Marker-gate regression suite: markers_check + rendering_audit arms and the incident triangle";
        nativeBuildInputs = [
          pkgs.git
          pkgs.python3
        ];
      }
      ''
        GATE_REPO_ROOT=${self} python3 ${../tests/test_markers_check.py} | tee $out
      '';
  # Rendering audit: the damage class the marker gates cannot
  # see (line-start ~~~ fences, unclosed fences, strikes open
  # at paragraph boundaries, odd ** parity in table rows);
  # --repo-root points the incident triangle at the source
  # tree (cwd is the empty build dir in the sandbox).
  rendering-audit =
    pkgs.runCommand "rendering-audit"
      {
        meta.description = "Rendering audit over archived snapshots plus the incident-triangle and split-brain assertions";
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${../scripts/rendering_audit.py} --self-test | tee $out
        python3 ${../scripts/rendering_audit.py} --repo-root ${self} ${../docs/status/archived} ${../docs/planning/archived} | tee -a $out
      '';
  # Archive-time checklist: the annotate -> gate -> move
  # ordering as the only path (content gate BEFORE git mv,
  # post-move gates after); the self-test proves both the
  # refusal arm (unmarked snapshot never moves) and the
  # green path on a synthetic repo — hence git.
  archive-checklist =
    pkgs.runCommand "archive-checklist"
      {
        meta.description = "Archive-time checklist: annotate, gate, then move — mechanically ordered";
        nativeBuildInputs = [
          pkgs.git
          pkgs.python3
        ];
      }
      ''
        GATE_SCRIPTS_DIR=${../scripts} python3 ${../scripts/archive_snapshot.py} --self-test | tee $out
      '';
  # Syntax gate for the browser E2E driver: the suite itself
  # stays outside checks (see legacyPackages.telephony-browser),
  # so a python slip in tests/browser-e2e.py would otherwise
  # only surface ~6 minutes into the VM run.
  browser-e2e-pycompile =
    pkgs.runCommand "browser-e2e-pycompile"
      {
        meta.description = "Browser E2E driver must py_compile: syntax slips fail in seconds, not a 6-minute VM run";
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 -m py_compile ${../tests/browser-e2e.py}
        touch $out
      '';
  # Operator dashboard logic under Node: the real operator.js
  # runs in a vm context over a fake document/fetch/timers
  # (tests/operator_js_harness.mjs). Pins the three race and
  # error-surface fixes that landed without a test: latest
  # request wins, banner + Retry, stale render kept.
  operator-js-harness =
    pkgs.runCommand "operator-js-harness"
      {
        meta.description = "operator.js: latest-request-wins, error banner with Retry, stale data kept";
        nativeBuildInputs = [ pkgs.nodejs ];
      }
      ''
        OPERATOR_JS=${../packages/telephony-operator/webroot/operator.js} \
          node --test ${../tests/operator_js_harness.mjs}
        touch $out
      '';
  # EventCatalog exporter golden selftest: the exporter's
  # output contract (determinism, idempotence, isolated
  # refs, --plain parity) ran only on authoring machines
  # until this wiring — the renderer stays stdlib-Python by
  # hub contract (the hub runner has no nix), so Nix owns
  # the regression lane, not the rendering
  # (see scripts/export-catalog.py).
  catalog-export =
    pkgs.runCommand "catalog-export-selftest"
      {
        meta.description = "EventCatalog exporter golden selftest: deterministic, idempotent, isolated refs";
        nativeBuildInputs = [ pkgs.python3 ];
        PYTHONPATH = "${../scripts}";
      }
      ''
        python3 ${../scripts/export-catalog.py} --selftest | tee $out
      '';
  # Hermetic dialplan dry-run: the lens VM suite proves the
  # simulator page against a booted stack in minutes; this
  # check renders the SAME generated dialplan XML through
  # flake.lib.telephony.mkFreeSwitchConfig (the pure
  # generator behind modules/telephony/pbx.nix) and
  # dry-runs the routing semantics through the pbx-lens
  # input's `simulate` verb in build-seconds. The fixture
  # spells out every gateway/IVR/conference field with the
  # option defaults' values, so the XML matches what an
  # equivalently configured host serves. Proven red on
  # 2026-12-19, the day it moved onto the lens: with the IVR
  # lane's fed digit removed the menu reports "input: none"
  # and the build fails on that assertion.
  dialplan-sim =
    let
      mkFsConfig = import ../modules/freeswitch.nix {
        inherit (pkgs) lib;
        inherit pkgs;
      };
      simFixture = mkFsConfig {
        domain = "sim.test";
        eventSocketPassword = "sim-es-fixture";
        extensions = {
          "1000" = {
            password = "sim-ext-1000";
            displayName = "Alice";
            allowInternational = false;
            vmPassword = "1000";
          };
          "1001" = {
            password = "sim-ext-1001";
            displayName = "Bob";
            allowInternational = true;
            vmPassword = "1001";
          };
        };
        ringGroups."2000" = {
          members = [
            "1000"
            "1001"
          ];
          timeoutSec = 25;
          voicemailMember = "1000";
          timeWindow = {
            days = [
              "mon"
              "tue"
              "wed"
              "thu"
              "fri"
            ];
            startHour = 9;
            endHour = 17;
            afterHoursDestination = "9196";
          };
        };
        gateways.demo = {
          proxy = "sip.example.org";
          realm = "sip.example.org";
          username = "simuser";
          password = "sim-gw-fixture";
          register = false;
          retrySeconds = null;
          priority = 10;
          allowedCidrs = [ "203.0.113.0/24" ];
          callerIdNumber = "441632960961";
          dialPrefix = "+";
          did = "441632960961";
          didDestination = "2000";
          fromUser = null;
          fromDomain = null;
          gwAuthAcl = null;
          inviteIdentityHeader = false;
          extraInviteHeaders = { };
          faxDid = null;
        };
        ivrs.main = {
          extension = "4000";
          greetingSound = "custom/ivr/greeting.wav";
          invalidSound = "custom/ivr/invalid.wav";
          timeoutSec = 5;
          maxTries = 3;
          entries = {
            "1".destination = "1000";
            "2".destination = "2000";
          };
          fallbackDestination = "9196";
        };
        conferences.room = {
          extension = "3000";
          profile = "default";
          pin = "1234";
        };
        # Two overlapping routes so the chain lanes also pin
        # the most-specific-wins ordering (shortest prefix
        # first in document order; the +49 route must beat
        # the bare +4 one for a German destination).
        callerIdRoutes = [
          {
            destinationPrefix = "+49";
            callerId = "496920085788";
          }
          {
            destinationPrefix = "+4";
            callerId = "441632960000";
          }
        ];
      };
    in
    pkgs.runCommand "dialplan-sim"
      {
        meta.description = "Dialplan dry-run: routing semantics of the generated XML prove in build-seconds, not VM-minutes";
        nativeBuildInputs = [
          inputs.pbx-lens.packages.${pkgs.stdenv.hostPlatform.system}.default
        ];
        dialplanDefault = simFixture."dialplan/default.xml";
        dialplanPublic = simFixture."dialplan/public.xml";
      }
      ''
        mkdir -p dialplan lanes
        ln -s "$dialplanDefault" dialplan/default.xml
        ln -s "$dialplanPublic" dialplan/public.xml

        # Tuesdays: FreeSWITCH's wday 3, inside and outside
        # the 9-17 window.
        pbx-lens simulate -dest 2000 -when 2026-11-10T09:30 \
          dialplan > lanes/in-window.txt
        pbx-lens simulate -dest 9196 dialplan > lanes/echo.txt
        pbx-lens simulate -dest 2000 -when 2026-11-10T21:30 \
          dialplan > lanes/after-hours.txt
        # Inbound DID: the public context transfers to the
        # ring group, which rings in-window.
        pbx-lens simulate -dest 441632960961 -when 2026-11-10T09:30 \
          dialplan > lanes/did.txt
        # International gate: default directory vars carry
        # international toll_allow -> the LCR bridge fires;
        # a domestic-only caller hits the denial leg.
        pbx-lens simulate -dest 4915112345678 dialplan \
          > lanes/pstn-allowed.txt
        pbx-lens simulate -no-default-vars \
          -var toll_allow=domestic,local \
          -dest 4915112345678 dialplan > lanes/pstn-denied.txt
        # IVR menu: the menu app answers with the fed digit
        # (menu-entry routing lives in ivr.conf.xml, runtime
        # territory — the sim records the input honestly).
        pbx-lens simulate -dest 4000 -ivr-input 2 dialplan > lanes/ivr.txt
        # Conference room join.
        pbx-lens simulate -dest 3000 dialplan > lanes/conference.txt
        # Caller-id chain: a German destination overrides the
        # presented number with the +49 route (the +4 route
        # also matches but the more specific one applied
        # last), a Swiss destination takes the +4 route, a US
        # destination keeps the directory default (seeded via
        # -var; the simulator does not expand dollar-brace
        # references in set data, so pstn_defaults carries
        # the value verbatim).
        pbx-lens simulate -json \
          -var outbound_caller_id_number=441632960961 \
          -dest 4915112345678 dialplan > lanes/route-de.json
        pbx-lens simulate -json \
          -var outbound_caller_id_number=441632960961 \
          -dest 41441234567 dialplan > lanes/route-ch.json
        pbx-lens simulate -json \
          -var outbound_caller_id_number=441632960961 \
          -dest 12125550100 dialplan > lanes/route-us.json

        cat lanes/*.txt lanes/*.json | tee $out

        # In-window: the group bridge rings BOTH members (the
        # human trace records transfers only; the outcome
        # lines carry the bridge targets).
        grep -q '=> ring 1000' lanes/in-window.txt
        grep -q '=> ring 1001' lanes/in-window.txt
        # Echo test answers with the echo application.
        grep -q '=> echo test' lanes/echo.txt
        # After-hours: the time condition fails and the call
        # transfers to the echo-test destination.
        grep -q -- '- transfer 9196 XML default' lanes/after-hours.txt
        grep -q '=> echo test' lanes/after-hours.txt
        # DID: public context -> ring group, ringing in-window.
        grep -q -- '- transfer 2000 XML default' lanes/did.txt
        grep -q '=> ring 1001' lanes/did.txt
        # International allowed by default toll_allow: the
        # call bridges out through the gateway (LCR).
        grep -q '=> PSTN <dialed> via demo' lanes/pstn-allowed.txt
        # Domestic-only toll_allow: the denial leg hangs up.
        grep -q '=> hangup (call_rejected)' lanes/pstn-denied.txt
        # IVR: the menu app answers with the fed digit.
        grep -q '=> IVR menu main (input: 2)' lanes/ivr.txt
        # Conference: the named room.
        grep -q '=> conference room' lanes/conference.txt
        # Caller-id chain (execution order = hunt order in
        # matched_extensions; the route extension's set ran
        # BEFORE the bridge's default, most specific prefix
        # last). The variables object is a Go map, so its
        # key order varies between runs: match keys, never
        # line order.
        grep -q '"effective_caller_id_number": "496920085788"' lanes/route-de.json
        grep -q '"caller_id_route_49"' lanes/route-de.json
        grep -q '"caller_id_route_4"' lanes/route-de.json
        grep -q '"number": "<dialed>"' lanes/route-de.json
        grep -q '"effective_caller_id_number": "441632960000"' lanes/route-ch.json
        grep -q '"caller_id_route_4"' lanes/route-ch.json
        if grep -q 'caller_id_route_49' lanes/route-ch.json; then
          echo "unexpected +49 route match for Swiss destination" >&2
          exit 1
        fi
        grep -q '"number": "<dialed>"' lanes/route-us.json
        if grep -q 'caller_id_route' lanes/route-us.json; then
          echo "unexpected route match for US destination" >&2
          exit 1
        fi
        grep -q '"effective_caller_id_number": "441632960961"' lanes/route-us.json
      '';
  # Production-shape boot smoke (hosts/pbx-prod template with
  # stubbed secrets and self-signed TLS; see tests/prod-boot.nix).
  telephony-prod-boot = pkgs.testers.runNixOSTest (
    import ../tests/prod-boot.nix {
      inherit telephonyModule webphonePackage;
      sshServerModule = inputs.nix-ssh-config.nixosModules.ssh;
    }
  );
  # Hardened SSH server integration (nix-ssh-config input).
  telephony-ssh = pkgs.testers.nixosTest (
    import ../tests/ssh.nix {
      inherit telephonyModule webphonePackage;
      sshServerModule = inputs.nix-ssh-config.nixosModules.ssh;
    }
  );
  webphone = self'.packages.webphone;
  format = config.treefmt.build.check self;
}
# Initrd driver gate (packages/initrd-audit): the artifact that
# actually ships to metal is pbx-prod's toplevel initrd (the
# demo host only boots as a VM, where qemu-vm.nix injects the
# virtio modules itself). x86_64-only like the host it audits.
# This is the check that would have caught the 2026-09-14
# unbootable-first-install (zero virtio drivers in the initrd
# while every VM suite stayed green).
// pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
  initrd-audit =
    pkgs.runCommand "initrd-audit-pbx-prod"
      {
        nativeBuildInputs = [ self'.packages.initrd-audit ];
        meta.description = "pbx-prod initrd carries the cloud platform's storage bus drivers";
      }
      ''
        initrd-audit --platform cloud ${self.nixosConfigurations.pbx-prod.config.system.build.initialRamdisk}/initrd | tee $out
      '';
  # End-to-end companion to initrd-audit: boots the REAL
  # pbx-prod kernel+initrd against a GPT disk-main-root behind
  # a virtio-scsi-pci HBA (Hetzner's bus) via kexec — proves
  # the by-partlabel root mounts instead of hanging at the
  # 2026-09-14-style root wait (tests/metal-boot.nix).
  telephony-metal-boot = pkgs.testers.runNixOSTest (
    import ../tests/metal-boot.nix {
      inherit pkgs;
      prod.toplevel = self.nixosConfigurations.pbx-prod.config.system.build.toplevel;
      prod.kernel = "${self.nixosConfigurations.pbx-prod.config.system.build.toplevel}/kernel";
      prod.initrd = "${self.nixosConfigurations.pbx-prod.config.system.build.initialRamdisk}/initrd";
      prod.params = pkgs.lib.concatStringsSep " " self.nixosConfigurations.pbx-prod.config.boot.kernelParams;
    }
  );
  # Driver type-check gate (2026-11-08, the CI 42500794001
  # lesson): builds every VM suite's test driver WITHOUT
  # booting any VM. A driver build runs the test script's
  # python type check — the "wait_webphone used when not
  # defined" splice class is invisible to `nix flake check
  # --no-build` because drivers only build inside the VM
  # run. Interpolating the driver paths into $out wires them
  # as build inputs, so this one check builds them all in
  # seconds, on every arch's own suites (the aarch64 TCG
  # boot suite included, where it exists).
  driver-typecheck =
    let
      # Every check that is a VM suite, taken from the check
      # set itself: a suite declared anywhere (the plainSuites
      # table or an extra-arg suite) is covered without a
      # second declaration that can drift. This member has no
      # `driver`, so it filters itself out.
      vmSuites = pkgs.lib.filterAttrs (_: v: pkgs.lib.isDerivation v && v ? driver) self'.checks;
    in
    pkgs.runCommand "driver-typecheck" { } ''
      printf '%s\n' ${
        pkgs.lib.concatStringsSep " " (pkgs.lib.mapAttrsToList (_: v: v.driver) vmSuites)
      } > $out
    '';
}
# aarch64 boot proof for KVM-less hosts (GitHub arm runners): the
# minimal boot suite without the kvm system feature, run under
# same-arch TCG. The full webphone suite cannot make it through
# the test driver's fixed 300s serial-shell connect window under
# TCG; only exists on aarch64 so the x86_64 gate never builds it.
// pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "aarch64-linux") {
  telephony-boot-tcg = pkgs.testers.runNixOSTest (
    import ../tests/boot.nix {
      inherit telephonyModule webphonePackage;
      kvm = false;
      slowBoot = true;
    }
  );
}
