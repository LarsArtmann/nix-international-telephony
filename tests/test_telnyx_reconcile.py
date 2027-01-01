"""Unit tests for the Telnyx reconciler (scripts/telnyx_reconcile.py).

Runs with the stdlib only:

    cd "$(git rev-parse --show-toplevel)" && python3 -m unittest tests.test_telnyx_reconcile

A scripted sender stands in for the Telnyx V2 API: every test plays canned
responses keyed by (method, path) and records mutations for assertions. No
network is touched (the DNS preflight is monkeypatched out where needed).
"""

import importlib.util
import json
import socket
import threading
import os
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

RECONCILER_PATH = Path(__file__).resolve().parents[1] / "scripts" / "telnyx_reconcile.py"

spec = importlib.util.spec_from_file_location("telnyx_reconcile", RECONCILER_PATH)
assert spec is not None and spec.loader is not None, RECONCILER_PATH
reconcile = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reconcile)

# The engine loads its desired state from the --desired JSON in production
# (load_desired); tests pin a neutral in-memory desired state instead.
reconcile.DESIRED = {  # type: ignore[attr-defined]
    "connection_name": "example-pbx-fqdn",
    "transport_protocol": "TCP",
    "fqdn": "pbx.example.test",
    "fqdn_port": 5080,
    "dns_record_type": "A",
    "phone_number": "+15550100000",
    "messaging_profile_name": "example-pbx-sms",
    "webhook_url": "https://pbx.example.test/telnyx/webhooks",
    "mms_transcoding": True,
    "outbound_authentication_method": "ip-authentication",
    "outbound_voice_profile_id": "1234567890123456789",
}

CREATED_CONNECTION_ID = "9001000000000000001"
NUMBER_ID = "3040070019414230591"
PROFILE_ID = "4001a061-b2aa-4a58-8f98-a0c7cb45acde"
CREDENTIAL_CONNECTION_ID = "3037275614705878285"


class FakeTelnyx:
    """Scripted API responses + a log of every mutation attempt.

    Capture: no wire capture (keyed cloud API) — answer shapes transcribed from the
    Telnyx API reference, docs/providers/telnyx.md; the real webhook SIGNATURE wire is
    pinned by tests/sign_webhook.py and the 40008 window shape by docs/providers/telnyx.md.
    The method set on /ai/assistants/{id} (GET, POST, DELETE; no PATCH route) is
    transcribed from team-telnyx/openapi openapi/spec3.json (fetched 2026-12-29)."""

    def __init__(self, connections, fqdns, number, profiles, whatsapp=None, fail_paths=None, numbers=None):
        self.fail_paths = fail_paths or {}
        self.log = []
        self.store = {
            "GET /connections?page[size]=100": {"data": connections},
            "GET /fqdns?page[size]=100": {"data": fqdns},
            "GET /phone_numbers?page[size]=100": {"data": numbers if numbers is not None else [number]},
            "GET /messaging_profiles?page[size]=100": {"data": profiles},
            "GET /whatsapp/phone_numbers?page[size]=100": {"data": whatsapp or []},
            # The retired-profile lane reads every pin-holding list; a test
            # that needs a pin overrides the entry it cares about.
            "GET /credential_connections?page[size]=100": {"data": []},
            "GET /call_control_applications?page[size]=100": {"data": []},
            "GET /fax_applications?page[size]=100": {"data": []},
            "GET /texml_applications?page[size]=100": {"data": []},
        }
        self.number = number
        self.profiles = profiles
        self.created_ids = iter([CREATED_CONNECTION_ID, "9002000000000000002", PROFILE_ID])
        for record in connections:
            if record.get("record_type") == "fqdn_connection":
                # The mixed /connections list is a summary view...
                record["transport_protocol"] = None
                # ...the dedicated endpoint returns the full record.
                self.store[f"GET /fqdn_connections/{record['id']}"] = {"data": dict(record, transport_protocol="TCP")}

    def __call__(self, method, path, body):
        key = f"{method} {path}"
        if key in self.fail_paths:
            status, payload = self.fail_paths[key]
            return status, payload
        if method == "GET" and key in self.store:
            return 200, self.store[key]
        if path.startswith(("/fqdn_connections/", "/fqdns/")):
            if method == "PATCH":
                self.log.append((method, path, body))
                return 200, {"data": {"id": "patched"}}
            raise AssertionError(f"unexpected {key}")
        if path.startswith("/ai/assistants/") and method == "PATCH":
            # No more permissive than the wire: the assistant endpoint
            # answers no PATCH, so a lane that writes one fails here.
            raise AssertionError(f"{key}: the assistant endpoint has no PATCH route")
        if method in ("POST", "PATCH"):
            self.log.append((method, path, body))
            if method == "POST":
                return 200, {"data": {"id": next(self.created_ids), **body}}
            return 200, {"data": {"id": "patched"}}
        if key in self.store:
            return 200, self.store[key]
        raise AssertionError(f"unscripted request: {key}")


def credential_connection():
    return {
        "id": CREDENTIAL_CONNECTION_ID,
        "record_type": "credential_connection",
        "connection_name": "example-pbx-trial",
        "active": True,
    }


def number_record(connection_id=CREDENTIAL_CONNECTION_ID, profile_id=PROFILE_ID):
    return {
        "id": NUMBER_ID,
        "record_type": "phone_number",
        "phone_number": reconcile.DESIRED["phone_number"],
        "connection_id": connection_id,
        "messaging_profile_id": profile_id,
        "status": "active",
        # Converged: an owned number carries its deletion lock (the lock
        # lane plans a PATCH for anything but an explicit true).
        "deletion_lock_enabled": True,
    }


def fqdn_connection_record(outbound=None):
    # Models the REAL API: connection ids are strings here...
    return {
        "id": CREATED_CONNECTION_ID,
        "record_type": "fqdn_connection",
        "connection_name": reconcile.DESIRED["connection_name"],
        "transport_protocol": reconcile.DESIRED["transport_protocol"],
        "active": True,
        # Converged outbound origination (nested, exactly as the API returns
        # it) unless a test overrides it to plant drift.
        "outbound": (
            outbound
            if outbound is not None
            else {
                "fqdn_authentication_method": reconcile.DESIRED["outbound_authentication_method"],
                "outbound_voice_profile_id": reconcile.DESIRED["outbound_voice_profile_id"],
            }
        ),
    }


def fqdn_record(port=None):
    # ...while /fqdns returns connection_id as an INT and dns_record_type
    # lowercase — the type skew the reconciler must survive (2026-09-21).
    return {
        "id": "9003000000000000003",
        "fqdn": reconcile.DESIRED["fqdn"],
        "port": port if port is not None else reconcile.DESIRED["fqdn_port"],
        "dns_record_type": reconcile.DESIRED["dns_record_type"].lower(),
        "connection_id": int(CREATED_CONNECTION_ID),
    }


def messaging_profile(webhook_url=None, enabled=True, mms_transcoding=True):
    return {
        "id": PROFILE_ID,
        "record_type": "messaging_profile",
        "name": reconcile.DESIRED["messaging_profile_name"],
        "webhook_url": webhook_url,
        "webhook_api_version": "2",
        "enabled": enabled,
        "mms_transcoding": mms_transcoding,
    }


class ReconcilerTests(unittest.TestCase):
    def run_plan(self, fake):
        client = reconcile.TelnyxClient("test-key", sender=fake)
        state = reconcile.discover(client)
        steps = reconcile.build_plan(state)
        for step in steps:
            step.apply(client, state)
        return steps

    def whatsapp_test(self, fake, whatsapp_dids):
        reconcile.DESIRED["whatsapp_dids"] = whatsapp_dids
        self.addCleanup(reconcile.DESIRED.pop, "whatsapp_dids", None)
        client = reconcile.TelnyxClient("test-key", sender=fake)
        state = reconcile.discover(client)
        return state, reconcile.build_plan(state)

    def whatsapp_host(self, whatsapp, numbers=None):
        return FakeTelnyx(
            connections=[
                credential_connection(),
                fqdn_connection_record(),
            ],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
            whatsapp=whatsapp,
            numbers=numbers,
        )

    @staticmethod
    def whatsapp_phone(number, enabled=True, status="connected"):
        return {
            "record_type": "whatsapp_phone",
            "phone_number": number,
            "phone_number_id": "771100000000000",
            "waba_id": "106540352242922",
            "status": status,
            "enabled": enabled,
        }

    def test_whatsapp_registered_and_enabled_plans_nothing(self):
        # Spec-verified WhatsappPhoneResponse shape (openapi spec3.json,
        # fetched 2026-09-30): the E164 phone_number + enabled flag.
        # An extra account number rides the phone_numbers routing lane
        # (a real PATCH step, not this lane's business), so each test
        # judges only the VERIFY steps.
        fake = self.whatsapp_host(
            [self.whatsapp_phone("+15550100001")],
            numbers=[number_record(), dict(number_record(), phone_number="+15550100001")],
        )
        _, steps = self.whatsapp_test(fake, ["+15550100001"])
        self.assertEqual(self.verify_steps(steps), [])

    @staticmethod
    def verify_steps(steps):
        return [step for step in steps if step.verb == "VERIFY whatsapp"]

    def test_whatsapp_unregistered_reports_verify_not_drift(self):
        fake = self.whatsapp_host([])
        _, steps = self.whatsapp_test(fake, ["+15550100001"])
        self.assertEqual(len(steps), 1)
        step = steps[0]
        self.assertTrue(step.report_only)
        self.assertEqual(step.verb, "VERIFY whatsapp")
        self.assertIn("embedded signup", step.detail)
        self.assertIn("VOICE OTP", step.detail)
        # Report-only steps must NOT trip the CI drift gate: no API call
        # converges a Meta signup.
        self.assertFalse(any(not s.report_only for s in steps))

    def test_whatsapp_registered_but_disabled_reports_verify(self):
        fake = self.whatsapp_host([self.whatsapp_phone("+15550100001", enabled=False, status="pending")])
        _, steps = self.whatsapp_test(fake, ["+15550100001"])
        self.assertEqual([s.verb for s in steps], ["VERIFY whatsapp"])
        self.assertIn("NOT enabled", steps[0].detail)

    def test_whatsapp_off_profile_number_reports_verify(self):
        # Registered + enabled, but attached to no messaging profile: its
        # inbound WhatsApp never reaches this stack's webhook.
        other = "+15550100002"
        fake = self.whatsapp_host(
            [self.whatsapp_phone(other)],
            numbers=[number_record(), dict(number_record(), phone_number=other, messaging_profile_id=None)],
        )
        _, steps = self.whatsapp_test(fake, [other])
        verify = self.verify_steps(steps)
        self.assertEqual(len(verify), 1)
        self.assertTrue(verify[0].report_only)
        self.assertIn(other, verify[0].detail)
        self.assertIn("messaging profile", verify[0].detail)

    def test_whatsapp_on_desired_profile_plans_nothing(self):
        other = "+15550100002"
        fake = self.whatsapp_host(
            [self.whatsapp_phone(other)],
            numbers=[number_record(), dict(number_record(), phone_number=other)],
        )
        _, steps = self.whatsapp_test(fake, [other])
        self.assertEqual(self.verify_steps(steps), [])

    def test_whatsapp_number_missing_from_account_list_reports_verify(self):
        # Registered + enabled but absent from the phone_numbers list: its
        # profile attachment cannot be proven, so the lane says so rather
        # than guessing (a report-only step, never a drift).
        other = "+15550100009"
        fake = self.whatsapp_host([self.whatsapp_phone(other)])
        _, steps = self.whatsapp_test(fake, [other])
        verify = self.verify_steps(steps)
        self.assertEqual(len(verify), 1)
        self.assertTrue(verify[0].report_only)
        self.assertIn("messaging profile", verify[0].detail)

    def test_whatsapp_set_reports_one_step_per_unready_number(self):
        unready = "+15550100002"
        fake = self.whatsapp_host(
            [self.whatsapp_phone("+15550100001"), self.whatsapp_phone(unready, enabled=False)],
            numbers=[
                number_record(),
                dict(number_record(), phone_number=unready),
                dict(number_record(), phone_number="+15550100001"),
            ],
        )
        _, steps = self.whatsapp_test(fake, ["+15550100001", unready, "+15550100003"])
        verify = self.verify_steps(steps)
        self.assertEqual([s.verb for s in verify], ["VERIFY whatsapp", "VERIFY whatsapp"])
        self.assertEqual([("NOT enabled" in s.detail) for s in verify], [True, False])
        self.assertIn("NOT registered", verify[1].detail)
        self.assertTrue(all(s.report_only for s in verify))

    def test_whatsapp_skips_the_api_read_when_no_did_is_desired(self):
        fake = self.whatsapp_host([self.whatsapp_phone("+15550100001")])
        fake.store["GET /whatsapp/phone_numbers?page[size]=100"] = {"data": "unreachable-marker"}
        _, steps = self.whatsapp_test(fake, [])
        self.assertEqual(steps, [])

    def test_clean_state_plans_five_steps_in_order(self):
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(),
            profiles=[messaging_profile()],
        )
        client = reconcile.TelnyxClient("test-key", sender=fake)
        state = reconcile.discover(client)
        steps = reconcile.build_plan(state)
        verbs = [step.verb for step in steps]
        self.assertEqual(
            verbs,
            [
                "CREATE fqdn_connection",
                "PATCH fqdn_connection outbound",
                "CREATE fqdn",
                "PATCH phone_number",
                "PATCH messaging_profile",
            ],
        )
        self.assertIn("webhook_url: None ->", steps[4].detail)

    def test_outbound_drift_plans_two_ordered_patches(self):
        # 2026-09-21 burned twice by hand: the fields are nested under
        # `outbound`, and the OVP must be attached AFTER the auth method or
        # Telnyx 422s "must be fully configured".
        fake = FakeTelnyx(
            connections=[
                credential_connection(),
                fqdn_connection_record(outbound={}),
            ],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual([step.verb for step in steps], ["PATCH fqdn_connection outbound"])
        self.assertIn("outbound.fqdn_authentication_method", steps[0].detail)
        patches = [body for method, path, body in fake.log if method == "PATCH"]
        self.assertEqual(
            [body["outbound"] for body in patches],
            [
                {"fqdn_authentication_method": "ip-authentication"},
                {"outbound_voice_profile_id": "1234567890123456789"},
            ],
        )

    def test_fresh_connection_attaches_outbound_to_the_created_id(self):
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual(
            [step.verb for step in steps][:2],
            ["CREATE fqdn_connection", "PATCH fqdn_connection outbound"],
        )
        outbound_patches = [(path, body) for method, path, body in fake.log if method == "PATCH" and "outbound" in body]
        self.assertEqual(len(outbound_patches), 2)
        for path, _ in outbound_patches:
            self.assertIn(CREATED_CONNECTION_ID, path)

    def test_apply_wires_created_connection_into_followups(self):
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(),
            profiles=[messaging_profile()],
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 5)
        fqdn_create = next(b for m, p, b in fake.log if m == "POST" and p == "/fqdns")
        self.assertEqual(fqdn_create["connection_id"], CREATED_CONNECTION_ID)
        number_patch = next(b for m, p, b in fake.log if m == "PATCH" and "phone_numbers" in p)
        self.assertEqual(number_patch["connection_id"], CREATED_CONNECTION_ID)
        profile_patch = next(b for m, p, b in fake.log if m == "PATCH" and "messaging_profiles" in p)
        self.assertEqual(profile_patch["webhook_url"], reconcile.DESIRED["webhook_url"])

    def test_converged_state_is_a_no_op(self):
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])
        self.assertEqual(fake.log, [])

    def test_transcoding_disabled_plans_profile_patch(self):
        # 2026-09-21: the live profile shipped with mms_transcoding off —
        # outbound MMS with phone-camera images would hit carrier limits
        # (600 KB safe, 1 MB hard) instead of being auto-resized.
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[
                messaging_profile(
                    webhook_url=reconcile.DESIRED["webhook_url"],
                    mms_transcoding=False,
                )
            ],
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH messaging_profile")
        self.assertIn("mms_transcoding", steps[0].detail)
        method, _path, body = fake.log[0]
        self.assertEqual((method, body["mms_transcoding"]), ("PATCH", True))

    def test_wrong_port_fqdn_plans_patch(self):
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record(port=5060)],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH fqdn")
        method, _path, body = fake.log[0]
        self.assertEqual((method, body["port"]), ("PATCH", 5080))

    def test_missing_number_fails_discovery_without_mutations(self):
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number={
                "id": "123",
                "phone_number": "+15550000000",
                "connection_id": CREDENTIAL_CONNECTION_ID,
            },
            profiles=[messaging_profile()],
        )
        client = reconcile.TelnyxClient("test-key", sender=fake)
        with self.assertRaises(reconcile.ReconcileError):
            reconcile.discover(client)
        self.assertEqual(fake.log, [])

    def test_api_error_surfaces_status_and_body(self):
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(),
            profiles=[messaging_profile()],
            fail_paths={
                "GET /connections?page[size]=100": (
                    401,
                    {"errors": [{"detail": "invalid api token"}]},
                )
            },
        )
        client = reconcile.TelnyxClient("test-key", sender=fake)
        with self.assertRaises(reconcile.ReconcileError) as caught:
            reconcile.discover(client)
        self.assertIn("HTTP 401", str(caught.exception))

    def test_drift_exit_code_gates_ci(self):
        # --drift-exit-code turns a non-empty dry-run plan into exit 2
        # (0 = converged, 1 = fatal, 2 = drift) so CI can gate on drift
        # without parsing stdout.
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(),
            profiles=[messaging_profile()],  # webhook_url=None -> drift
        )
        backed = reconcile.TelnyxClient("test-key", sender=fake)
        originals = (
            reconcile.TelnyxClient,
            reconcile.load_api_key,
            reconcile.preflight,
        )
        try:
            reconcile.TelnyxClient = lambda key: backed
            reconcile.load_api_key = lambda path: ("test-key", path)
            reconcile.preflight = lambda client: []
            with tempfile.NamedTemporaryFile("w", suffix=".json") as desired_file:
                json.dump(reconcile.DESIRED, desired_file)
                desired_file.flush()
                self.assertEqual(
                    reconcile.main(["--desired", desired_file.name, "--drift-exit-code"]),
                    2,
                )
                self.assertEqual(reconcile.main(["--desired", desired_file.name]), 0)
        finally:
            (
                reconcile.TelnyxClient,
                reconcile.load_api_key,
                reconcile.preflight,
            ) = originals

    # --- optional families: ai_assistants / call_control_applications /
    # --- ovp_whitelisted_destinations

    def converged_host(self, **extra_endpoints):
        """A fully-converged account, optionally with extra GET endpoints."""
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        fake.store.update(extra_endpoints)
        return fake

    def test_optional_families_absent_discover_no_extra_calls(self):
        fake = self.converged_host()
        client = reconcile.TelnyxClient("test-key", sender=fake)
        state = reconcile.discover(client)
        for key in ("/ai/assistants?page[size]=100",):
            self.assertNotIn(f"GET {key}", fake.store)
        steps = reconcile.build_plan(state)
        self.assertEqual(steps, [])

    def test_ai_assistant_converged_plans_nothing(self):
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi"}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(
            **{"GET /ai/assistants?page[size]=100": {"data": [{"id": "a1", "name": "Woolly", "model": "kimi"}]}}
        )
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])

    def test_ai_assistant_model_drift_writes_post_update(self):
        # A model drift is written as a POST update of the stored assistant
        # carrying the drift key as its top-level `model` field: the
        # endpoint lists GET, POST and DELETE only (no PATCH route), the
        # same update the greeting-delay lane rides. The step keeps its
        # `PATCH ai_assistant` label (a planned write, not the HTTP verb).
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi"}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(
            **{"GET /ai/assistants?page[size]=100": {"data": [{"id": "a1", "name": "Woolly", "model": "gemini"}]}}
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH ai_assistant")
        self.assertEqual(steps[0].detail, "Woolly: model 'gemini' -> 'kimi'")
        self.assertFalse(steps[0].report_only)
        self.assertEqual(fake.log, [("POST", "/ai/assistants/a1", {"model": "kimi"})])

    def test_ai_assistant_lanes_never_patch(self):
        # Model drift AND a declared greeting delay on one assistant: two
        # planned writes, both POST to the assistant, and no PATCH on an
        # /ai/assistants path anywhere (the stub refuses one outright).
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi", "greeting_delay_ms": 1500}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(
            **{"GET /ai/assistants?page[size]=100": {"data": [{"id": "a1", "name": "Woolly", "model": "gemini"}]}}
        )
        steps = self.run_plan(fake)
        self.assertEqual(
            [step.detail for step in steps],
            [
                "Woolly: model 'gemini' -> 'kimi'",
                "Woolly: telephony_settings.greeting_delay_ms absent (platform default 250 ms) -> 1500",
            ],
        )
        self.assertEqual({step.verb for step in steps}, {"PATCH ai_assistant"})
        self.assertEqual(
            fake.log,
            [
                ("POST", "/ai/assistants/a1", {"model": "kimi"}),
                ("POST", "/ai/assistants/a1", {"telephony_settings": {"greeting_delay_ms": 1500}}),
            ],
        )
        self.assertNotIn("PATCH", [method for method, _path, _body in fake.log])

    def test_ai_assistant_missing_is_report_only(self):
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi"}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(**{"GET /ai/assistants?page[size]=100": {"data": []}})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(fake.log, [])

    def test_ai_assistant_greeting_delay_drift_plans_nested_write(self):
        # Declared 1500 against a live assistant carrying NO
        # telephony_settings.greeting_delay_ms: the absent field rides the
        # platform default (250), is reported as that state and is never
        # silently equal, so one write pins the explicit number. The write
        # is POST: the assistant update endpoint has no PATCH route.
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi", "greeting_delay_ms": 1500}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(
            **{"GET /ai/assistants?page[size]=100": {"data": [{"id": "a1", "name": "Woolly", "model": "kimi"}]}}
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH ai_assistant")
        self.assertFalse(steps[0].report_only)
        self.assertIn(
            "telephony_settings.greeting_delay_ms absent (platform default 250 ms) -> 1500",
            steps[0].detail,
        )
        self.assertEqual(
            fake.log,
            [("POST", "/ai/assistants/a1", {"telephony_settings": {"greeting_delay_ms": 1500}})],
        )

    def test_ai_assistant_undeclared_greeting_delay_writes_nothing(self):
        # An entry without the key never plans a greeting-delay step, even
        # when the live assistant carries a value: the lane is opt-in per
        # entry, so a deployment that pins only name+model is untouched.
        reconcile.DESIRED["ai_assistants"] = [{"name": "Woolly", "model": "kimi"}]
        self.addCleanup(reconcile.DESIRED.pop, "ai_assistants", None)
        fake = self.converged_host(
            **{
                "GET /ai/assistants?page[size]=100": {
                    "data": [
                        {
                            "id": "a1",
                            "name": "Woolly",
                            "model": "kimi",
                            "telephony_settings": {"greeting_delay_ms": 2000},
                        }
                    ]
                }
            }
        )
        self.assertEqual(self.run_plan(fake), [])

    def test_call_control_app_active_drift_plans_patch(self):
        app_id = "3048844541827221178"
        reconcile.DESIRED["call_control_applications"] = {app_id: {"active": True}}
        self.addCleanup(reconcile.DESIRED.pop, "call_control_applications", None)
        fake = self.converged_host(
            **{
                "GET /call_control_applications?page[size]=100": {
                    "data": [{"id": app_id, "first_name": None, "active": False}]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH call_control_application")
        self.assertEqual(
            fake.log,
            [("PATCH", f"/call_control_applications/{app_id}", {"active": True})],
        )

    def test_call_control_app_unknown_id_is_report_only(self):
        reconcile.DESIRED["call_control_applications"] = {"999": {"active": True}}
        self.addCleanup(reconcile.DESIRED.pop, "call_control_applications", None)
        fake = self.converged_host(**{"GET /call_control_applications?page[size]=100": {"data": []}})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)

    def test_ovp_whitelist_set_compared_and_patch_sorted(self):
        reconcile.DESIRED["ovp_whitelisted_destinations"] = {"test-outbound": ["US", "CA", "DE"]}
        self.addCleanup(reconcile.DESIRED.pop, "ovp_whitelisted_destinations", None)
        fake = self.converged_host(
            **{
                "GET /outbound_voice_profiles?page[size]=100": {
                    "data": [
                        {
                            "id": "304",
                            "name": "test-outbound",
                            # Same SET, shuffled order -> no step.
                            "whitelisted_destinations": ["DE", "US", "CA"],
                        }
                    ]
                }
            }
        )
        self.assertEqual(self.run_plan(fake), [])

        fake.store["GET /outbound_voice_profiles?page[size]=100"] = {
            "data": [
                {
                    "id": "304",
                    "name": "test-outbound",
                    "whitelisted_destinations": ["US", "CA"],
                }
            ]
        }
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH outbound_voice_profile")
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    "/outbound_voice_profiles/304",
                    {"whitelisted_destinations": ["CA", "DE", "US"]},
                )
            ],
        )

    def test_ovp_whitelist_unknown_profile_is_report_only(self):
        reconcile.DESIRED["ovp_whitelisted_destinations"] = {"no-such-ovp": ["US"]}
        self.addCleanup(reconcile.DESIRED.pop, "ovp_whitelisted_destinations", None)
        fake = self.converged_host(
            **{"GET /outbound_voice_profiles?page[size]=100": {"data": [{"id": "304", "name": "test-outbound"}]}}
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)

    # --- optional families: credential_connection_ovps /
    # --- messaging_profile_whitelisted_destinations /
    # --- messaging_profile_alpha_sender

    def test_credential_ovp_drift_plans_nested_patch(self):
        # The nested `outbound` PATCH shape is the live-proven 2026-10-26
        # repair procedure (a flat PATCH is accepted and silently ignored).
        reconcile.DESIRED["credential_connection_ovps"] = {"example-pbx-trial": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "credential_connection_ovps", None)
        fake = self.converged_host(
            **{
                "GET /credential_connections?page[size]=100": {
                    "data": [
                        dict(
                            credential_connection(),
                            outbound={"outbound_voice_profile_id": None},
                        )
                    ]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH credential_connection")
        self.assertFalse(steps[0].report_only)
        self.assertIn("outbound.outbound_voice_profile_id", steps[0].detail)
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/credential_connections/{CREDENTIAL_CONNECTION_ID}",
                    {"outbound": {"outbound_voice_profile_id": "1234567890123456789"}},
                )
            ],
        )

    def test_credential_ovp_converged_survives_flat_summary_shape(self):
        reconcile.DESIRED["credential_connection_ovps"] = {"example-pbx-trial": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "credential_connection_ovps", None)
        fake = self.converged_host(
            **{
                "GET /credential_connections?page[size]=100": {
                    "data": [
                        dict(
                            credential_connection(),
                            # The mixed /connections summary flattens the
                            # field; the defensive read must converge on it.
                            outbound={"outbound_voice_profile_id": None},
                            outbound_voice_profile_id="1234567890123456789",
                        )
                    ]
                }
            }
        )
        self.assertEqual(self.run_plan(fake), [])

    def test_credential_ovp_unknown_name_is_report_only(self):
        reconcile.DESIRED["credential_connection_ovps"] = {"no-such-conn": "304"}
        self.addCleanup(reconcile.DESIRED.pop, "credential_connection_ovps", None)
        fake = self.converged_host(**{"GET /credential_connections?page[size]=100": {"data": []}})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(fake.log, [])

    TEXML_ASSISTANT_ID = "assistant-1e5f37ad-8e57-401d-b5a6-b8ea8e749eeb"

    def texml_host(self, texml_apps, assistant_id=TEXML_ASSISTANT_ID):
        return self.converged_host(
            **{
                "GET /ai/assistants?page[size]=100": {
                    "data": [
                        {
                            "id": assistant_id,
                            "name": "ExampleAgent",
                            "telephony_settings": {
                                "default_texml_app_id": (texml_apps[0]["id"] if texml_apps else None)
                            },
                        }
                    ]
                },
                "GET /texml_applications?page[size]=100": {"data": texml_apps},
            }
        )

    def texml_app_record(self, ovp="1234567890123456789"):
        return {
            "id": "3081710673575544185",
            "friendly_name": "ai-assistant-1e5f37ad-8e57-401d-b5a6-b8ea8e749eeb",
            "outbound": {"outbound_voice_profile_id": ovp},
        }

    def test_texml_ovp_drift_plans_nested_patch(self):
        # The 2026-10-30 FR-lane burn class: the auto-minted app rode the
        # CA/US-only Default profile while every other surface converged.
        reconcile.DESIRED["assistant_texml_ovps"] = {"ExampleAgent": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "assistant_texml_ovps", None)
        fake = self.texml_host([self.texml_app_record(ovp="3067004914279384532")])
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH texml_application")
        self.assertFalse(steps[0].report_only)
        self.assertIn("outbound.outbound_voice_profile_id", steps[0].detail)
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    "/texml_applications/3081710673575544185",
                    {"outbound": {"outbound_voice_profile_id": "1234567890123456789"}},
                )
            ],
        )

    def test_texml_ovp_converged_plans_nothing(self):
        reconcile.DESIRED["assistant_texml_ovps"] = {"ExampleAgent": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "assistant_texml_ovps", None)
        fake = self.texml_host([self.texml_app_record()])
        self.assertEqual(self.run_plan(fake), [])

    def test_texml_ovp_unknown_assistant_is_report_only(self):
        reconcile.DESIRED["assistant_texml_ovps"] = {"Ghost": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "assistant_texml_ovps", None)
        fake = self.texml_host([self.texml_app_record()])
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(fake.log, [])

    def test_texml_ovp_mintless_assistant_notices(self):
        # An assistant that never ran a scheduled event has NO app yet —
        # the first dispatch MINTS one on the account Default OVP, the
        # exact hazard the NOTICE names (never a mutation).
        reconcile.DESIRED["assistant_texml_ovps"] = {"ExampleAgent": "1234567890123456789"}
        self.addCleanup(reconcile.DESIRED.pop, "assistant_texml_ovps", None)
        fake = self.texml_host([])
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "NOTICE assistant_texml_app")
        self.assertTrue(steps[0].report_only)
        self.assertIn("Default", steps[0].detail)
        self.assertEqual(fake.log, [])

    def messaging_host(self, profile_extra):
        return FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[
                dict(
                    messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"]),
                    **profile_extra,
                )
            ],
        )

    def test_messaging_allowlist_set_compared_and_patched_sorted(self):
        reconcile.DESIRED["messaging_profile_whitelisted_destinations"] = [
            "US",
            "CA",
            "DE",
        ]
        self.addCleanup(reconcile.DESIRED.pop, "messaging_profile_whitelisted_destinations", None)
        fake = self.messaging_host(
            # Same SET, shuffled order -> no step.
            {"whitelisted_destinations": ["DE", "US", "CA"]}
        )
        self.assertEqual(self.run_plan(fake), [])

        fake = self.messaging_host({"whitelisted_destinations": ["US", "CA"]})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH messaging_profile extras")
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/messaging_profiles/{PROFILE_ID}",
                    {"whitelisted_destinations": ["CA", "DE", "US"]},
                )
            ],
        )

    def test_messaging_alpha_sender_drift_plans_patch(self):
        reconcile.DESIRED["messaging_profile_alpha_sender"] = "Woolly"
        self.addCleanup(reconcile.DESIRED.pop, "messaging_profile_alpha_sender", None)
        fake = self.messaging_host({})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/messaging_profiles/{PROFILE_ID}",
                    {"alpha_sender": "Woolly"},
                )
            ],
        )

    def test_messaging_extras_ride_one_patch_when_both_drift(self):
        reconcile.DESIRED["messaging_profile_whitelisted_destinations"] = ["US", "DE"]
        reconcile.DESIRED["messaging_profile_alpha_sender"] = "Woolly"
        self.addCleanup(reconcile.DESIRED.pop, "messaging_profile_whitelisted_destinations", None)
        self.addCleanup(reconcile.DESIRED.pop, "messaging_profile_alpha_sender", None)
        fake = self.messaging_host({"whitelisted_destinations": ["US"], "alpha_sender": None})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/messaging_profiles/{PROFILE_ID}",
                    {
                        "whitelisted_destinations": ["DE", "US"],
                        "alpha_sender": "Woolly",
                    },
                )
            ],
        )

    # --- number-level inbound call recording (phone_number_recording)

    def recording_host(self, voices):
        """Converged core host + one scripted /voice read per number."""
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        for number_id, voice in voices.items():
            fake.store[f"GET /phone_numbers/{number_id}/voice"] = {"data": voice}
        return fake

    def with_recording(self, **overrides):
        wanted = {
            "inbound_call_recording_enabled": True,
            "inbound_call_recording_channels": "dual",
            "inbound_call_recording_format": "mp3",
        }
        wanted.update(overrides)
        reconcile.DESIRED["phone_number_recording"] = wanted
        self.addCleanup(reconcile.DESIRED.pop, "phone_number_recording", None)
        return wanted

    def test_recording_converged_plans_nothing(self):
        wanted = self.with_recording()
        fake = self.recording_host({NUMBER_ID: {"call_recording": dict(wanted)}})
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(fake.log, [])

    def test_recording_drift_patches_the_whole_triple(self):
        self.with_recording()
        fake = self.recording_host(
            {
                NUMBER_ID: {
                    "call_recording": {
                        "inbound_call_recording_enabled": False,
                        "inbound_call_recording_channels": "single",
                        "inbound_call_recording_format": "wav",
                    }
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual([step.verb for step in steps], ["PATCH phone_number recording"])
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/phone_numbers/{NUMBER_ID}/voice",
                    {
                        "call_recording": {
                            "inbound_call_recording_enabled": True,
                            "inbound_call_recording_channels": "dual",
                            "inbound_call_recording_format": "mp3",
                        }
                    },
                )
            ],
        )

    def test_recording_covers_every_number_on_the_account(self):
        # "ALL my numbers": the key names PROPERTIES, not DIDs, so a
        # second DID converges in the same run — the 2026-11-06 burn was
        # exactly one of five numbers carrying the setting.
        self.with_recording()
        second_id = "3040070019414230592"
        second = dict(
            number_record(connection_id=CREATED_CONNECTION_ID),
            id=second_id,
            phone_number="+15550100001",
        )
        fake = self.recording_host(
            {
                NUMBER_ID: {"call_recording": {"inbound_call_recording_channels": "single"}},
                second_id: {"call_recording": {"inbound_call_recording_channels": "single"}},
            }
        )
        fake.store["GET /phone_numbers?page[size]=100"] = {
            "data": [number_record(connection_id=CREATED_CONNECTION_ID), second]
        }
        steps = self.run_plan(fake)
        self.assertEqual(
            [step.verb for step in steps],
            ["PATCH phone_number recording", "PATCH phone_number recording"],
        )
        self.assertEqual(
            [entry[1] for entry in fake.log],
            [f"/phone_numbers/{NUMBER_ID}/voice", f"/phone_numbers/{second_id}/voice"],
        )

    def test_recording_rejects_out_of_enum_channels(self):
        self.with_recording(inbound_call_recording_channels="stereo")
        fake = self.recording_host({NUMBER_ID: {"call_recording": {}}})
        with self.assertRaises(reconcile.ReconcileError) as ctx:
            self.run_plan(fake)
        self.assertIn("inbound_call_recording_channels", str(ctx.exception))
        self.assertEqual(fake.log, [])

    def test_recording_rejects_unknown_key(self):
        # `inbound_call_recording_type` belongs to the OUTBOUND profile
        # lane; pasting it here would silently record every outbound call.
        self.with_recording(inbound_call_recording_type="all")
        fake = self.recording_host({NUMBER_ID: {"call_recording": {}}})
        with self.assertRaises(reconcile.ReconcileError) as ctx:
            self.run_plan(fake)
        self.assertIn("inbound_call_recording_type", str(ctx.exception))
        self.assertEqual(fake.log, [])

    def test_recording_absent_key_pays_no_voice_reads(self):
        # FakeTelnyx raises on any unscripted request, so a /voice read
        # here would blow up: the passing run IS the assertion.
        fake = self.recording_host({})
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(fake.log, [])

    # --- pagination (get_list)

    def test_get_list_follows_total_results_across_pages(self):
        requested = []

        def sender(method, path, body):
            requested.append(path)
            if path == "/things?page[size]=100":
                return 200, {
                    "data": [{"id": "1"}, {"id": "2"}],
                    "meta": {"total_results": 3},
                }
            assert path == "/things?page[size]=100&page[number]=2", path
            return 200, {"data": [{"id": "3"}], "meta": {"total_results": 3}}

        client = reconcile.TelnyxClient("test-key", sender=sender)
        records = client.get_list("/things")
        self.assertEqual([record["id"] for record in records], ["1", "2", "3"])
        self.assertEqual(
            requested,
            ["/things?page[size]=100", "/things?page[size]=100&page[number]=2"],
        )

    def test_get_list_short_page_without_meta_stops_after_one_request(self):
        requested = []

        def sender(method, path, body):
            requested.append(path)
            return 200, {"data": [{"id": "1"}]}

        client = reconcile.TelnyxClient("test-key", sender=sender)
        records = client.get_list("/things")
        self.assertEqual(len(records), 1)
        self.assertEqual(requested, ["/things?page[size]=100"])

    def test_get_list_gives_up_past_max_pages(self):
        original_max = reconcile.MAX_PAGES
        self.addCleanup(setattr, reconcile, "MAX_PAGES", original_max)
        reconcile.MAX_PAGES = 3

        def sender(method, path, body):
            return 200, {
                "data": [{"id": path}],
                "meta": {"total_results": 10**9},
            }

        client = reconcile.TelnyxClient("test-key", sender=sender)
        with self.assertRaises(reconcile.ReconcileError):
            client.get_list("/things")

    # --- phone_numbers map (extra managed DIDs)

    EXTRA_NUMBER_ID = "3053900000000000001"

    def phone_map_host(self, extra_number):
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[fqdn_record()],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        fake.store["GET /phone_numbers?page[size]=100"] = {
            "data": [
                number_record(connection_id=CREATED_CONNECTION_ID),
                extra_number,
            ]
        }
        return fake

    def phone_map_desired(self, row, number="+15550100099"):
        reconcile.DESIRED["phone_numbers"] = {number: row}
        self.addCleanup(reconcile.DESIRED.pop, "phone_numbers", None)

    def test_phone_numbers_map_plans_voice_and_profile_patch(self):
        self.phone_map_desired(
            {
                "connection": reconcile.DESIRED["connection_name"],
                "messaging_profile": reconcile.DESIRED["messaging_profile_name"],
            }
        )
        fake = self.phone_map_host(
            {
                "id": self.EXTRA_NUMBER_ID,
                "phone_number": "+15550100099",
                "connection_id": "3053900000000000009",
                "messaging_profile_id": None,
                "deletion_lock_enabled": True,
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH phone_number routing")
        self.assertFalse(steps[0].report_only)
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    f"/phone_numbers/{self.EXTRA_NUMBER_ID}",
                    {
                        "connection_id": CREATED_CONNECTION_ID,
                        "messaging_profile_id": PROFILE_ID,
                    },
                )
            ],
        )

    def test_phone_numbers_map_unknown_number_is_report_only(self):
        self.phone_map_desired(
            {"connection": reconcile.DESIRED["connection_name"]},
            number="+15559999999",
        )
        fake = self.phone_map_host({"id": self.EXTRA_NUMBER_ID, "phone_number": "+15550100099"})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(steps[0].verb, "VERIFY phone_number")
        self.assertEqual(fake.log, [])

    def test_phone_numbers_map_unknown_connection_is_report_only(self):
        self.phone_map_desired({"connection": "ghost-connection"})
        fake = self.phone_map_host(
            {"id": self.EXTRA_NUMBER_ID, "phone_number": "+15550100099", "deletion_lock_enabled": True}
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(steps[0].verb, "VERIFY connection")
        self.assertEqual(fake.log, [])

    def test_phone_numbers_map_converged_plans_nothing(self):
        self.phone_map_desired(
            {
                "connection": reconcile.DESIRED["connection_name"],
                "messaging_profile": reconcile.DESIRED["messaging_profile_name"],
            }
        )
        fake = self.phone_map_host(
            {
                "id": self.EXTRA_NUMBER_ID,
                "phone_number": "+15550100099",
                "connection_id": CREATED_CONNECTION_ID,
                "messaging_profile_id": PROFILE_ID,
                "deletion_lock_enabled": True,
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])

    # --- call_control_applications: webhook + nested OVP pins

    def call_app_desired(self):
        reconcile.DESIRED["call_control_applications"] = {
            "3048844541827221178": {
                "active": True,
                "webhook_event_url": "https://pbx.example.test/telnyx/webhooks",
                "outbound_voice_profile_id": "9999000000000000001",
            }
        }
        self.addCleanup(reconcile.DESIRED.pop, "call_control_applications", None)

    def test_call_control_app_webhook_and_ovp_drift_plans_one_nested_patch(self):
        self.call_app_desired()
        fake = self.converged_host(
            **{
                "GET /call_control_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "3048844541827221178",
                            "active": True,
                            "webhook_event_url": "https://old.example.test/hook",
                            "outbound": {"outbound_voice_profile_id": "8888000000000000002"},
                        }
                    ]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH call_control_application")
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    "/call_control_applications/3048844541827221178",
                    {
                        "webhook_event_url": "https://pbx.example.test/telnyx/webhooks",
                        "outbound": {"outbound_voice_profile_id": "9999000000000000001"},
                    },
                )
            ],
        )

    def test_call_control_app_converged_pins_plan_nothing(self):
        self.call_app_desired()
        fake = self.converged_host(
            **{
                "GET /call_control_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "3048844541827221178",
                            "active": True,
                            "webhook_event_url": ("https://pbx.example.test/telnyx/webhooks"),
                            "outbound": {"outbound_voice_profile_id": "9999000000000000001"},
                        }
                    ]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])

    # --- fax_applications (the Programmable Fax send vehicle)

    def fax_app_desired(self):
        reconcile.DESIRED["fax_applications"] = {
            "3089216291261646009": {
                "active": True,
                "webhook_event_url": "https://pbx.example.test/telnyx/webhooks",
                "outbound_voice_profile_id": "9999000000000000001",
            }
        }
        self.addCleanup(reconcile.DESIRED.pop, "fax_applications", None)

    def test_fax_app_drift_plans_one_nested_patch(self):
        self.fax_app_desired()
        fake = self.converged_host(
            **{
                "GET /fax_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "3089216291261646009",
                            "active": True,
                            "webhook_event_url": "https://old.example.test/hook",
                            "outbound": {"outbound_voice_profile_id": "8888000000000000002"},
                        }
                    ]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "PATCH fax_application")
        self.assertEqual(
            fake.log,
            [
                (
                    "PATCH",
                    "/fax_applications/3089216291261646009",
                    {
                        "webhook_event_url": "https://pbx.example.test/telnyx/webhooks",
                        "outbound": {"outbound_voice_profile_id": "9999000000000000001"},
                    },
                )
            ],
        )

    def test_fax_app_converged_pins_plan_nothing(self):
        self.fax_app_desired()
        fake = self.converged_host(
            **{
                "GET /fax_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "3089216291261646009",
                            "active": True,
                            "webhook_event_url": ("https://pbx.example.test/telnyx/webhooks"),
                            "outbound": {"outbound_voice_profile_id": "9999000000000000001"},
                        }
                    ]
                }
            }
        )
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])

    def test_fax_app_unknown_id_is_report_only(self):
        reconcile.DESIRED["fax_applications"] = {"999": {"active": True}}
        self.addCleanup(reconcile.DESIRED.pop, "fax_applications", None)
        fake = self.converged_host(**{"GET /fax_applications?page[size]=100": {"data": []}})
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertTrue(steps[0].report_only)
        self.assertEqual(steps[0].verb, "VERIFY fax_application")

    # --- retired_outbound_voice_profiles (retire lane)

    def retired_host(self, profiles):
        return self.converged_host(**{"GET /outbound_voice_profiles?page[size]=100": {"data": profiles}})

    def test_retired_ovp_survivor_notice_is_report_only(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["old-profile"]
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        fake = self.retired_host([{"id": "ovp1", "name": "old-profile", "whitelisted_destinations": []}])
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertEqual(steps[0].verb, "NOTICE retired_outbound_voice_profile")
        self.assertTrue(steps[0].report_only)
        self.assertIn("owner-gated", steps[0].detail)
        self.assertEqual(fake.log, [])

    def test_retired_ovp_referenced_by_id_names_the_conflict(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["old-profile"]
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        fake = self.retired_host(
            [
                {
                    "id": reconcile.DESIRED["outbound_voice_profile_id"],
                    "name": "old-profile",
                }
            ]
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertIn("still referenced", steps[0].detail)

    def test_retired_ovp_referenced_by_whitelist_name_names_the_conflict(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["old-profile"]
        reconcile.DESIRED["ovp_whitelisted_destinations"] = {"old-profile": ["US"]}
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        self.addCleanup(reconcile.DESIRED.pop, "ovp_whitelisted_destinations", None)
        fake = self.retired_host([{"id": "ovp1", "name": "old-profile"}])
        steps = self.run_plan(fake)
        verbs = [step.verb for step in steps]
        self.assertIn("NOTICE retired_outbound_voice_profile", verbs)
        notice = next(step for step in steps if step.verb.startswith("NOTICE"))
        self.assertIn("still referenced", notice.detail)

    def test_retired_ovp_absent_plans_nothing(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["ghost-profile"]
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        fake = self.retired_host([{"id": "ovp1", "name": "old-profile"}])
        steps = self.run_plan(fake)
        self.assertEqual(steps, [])


class ReconcilerSafetyTests(unittest.TestCase):
    """The account-mutating edges: key source, transport answers, record
    moves, first-run attachment and the retired-profile notice."""

    def test_a_missing_api_key_file_never_falls_back_to_the_environment(self):
        with mock.patch.dict(os.environ, {"TELNYX_API_KEY": "some-other-accounts-key"}):
            with self.assertRaises(reconcile.ReconcileError) as caught:
                reconcile.load_api_key("/nonexistent/telnyx-api-key")
            self.assertIn("--api-key-file /nonexistent/telnyx-api-key", str(caught.exception))
            self.assertEqual(reconcile.load_api_key(None), ("some-other-accounts-key", "$TELNYX_API_KEY"))

    def test_an_empty_api_key_file_is_refused(self):
        with tempfile.NamedTemporaryFile("w", suffix=".key") as handle:
            handle.write("  \n")
            handle.flush()
            with self.assertRaises(reconcile.ReconcileError) as caught:
                reconcile.load_api_key(handle.name)
        self.assertIn("is empty", str(caught.exception))

    def test_an_unreachable_api_is_one_readable_fatal_line(self):
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()
        client = reconcile.TelnyxClient("test-key", base=f"http://127.0.0.1:{port}/v2")
        with self.assertRaises(reconcile.ReconcileError) as caught:
            client.get("/connections")
        self.assertIn("no usable answer from the API", str(caught.exception))
        self.assertNotIn("test-key", str(caught.exception))

    def test_a_redirect_is_not_followed_with_the_key(self):
        seen = []

        class Target(BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"data": []}')

            def log_message(self, *args):
                pass

        target = ThreadingHTTPServer(("127.0.0.1", 0), Target)
        target_port = target.server_address[1]

        class Hopper(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{target_port}/v2/connections")
                self.end_headers()

            def log_message(self, *args):
                pass

        hopper = ThreadingHTTPServer(("127.0.0.1", 0), Hopper)
        for server in (target, hopper):
            thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
            thread.start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
        client = reconcile.TelnyxClient("secret-key", base=f"http://127.0.0.1:{hopper.server_address[1]}/v2")
        with self.assertRaises(reconcile.ReconcileError) as caught:
            client.get("/connections")
        self.assertIn("HTTP 302", str(caught.exception))
        self.assertEqual(seen, [])


class ReconcilerDriftTests(unittest.TestCase):
    run_plan = ReconcilerTests.run_plan
    converged_host = ReconcilerTests.converged_host
    retired_host = ReconcilerTests.retired_host

    def test_fqdn_record_on_a_foreign_connection_is_moved_not_duplicated(self):
        foreign = dict(fqdn_record(), id="9004000000000000004", connection_id=777)
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[foreign],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual([step.verb for step in steps], ["PATCH fqdn"])
        self.assertIn("connection_id: 777", steps[0].detail)
        self.assertEqual(fake.log, [("PATCH", "/fqdns/9004000000000000004", {"connection_id": CREATED_CONNECTION_ID})])

    def test_an_unattached_fqdn_record_is_attached(self):
        loose = dict(fqdn_record(), connection_id=None)
        fake = FakeTelnyx(
            connections=[credential_connection(), fqdn_connection_record()],
            fqdns=[loose],
            number=number_record(connection_id=CREATED_CONNECTION_ID),
            profiles=[messaging_profile(webhook_url=reconcile.DESIRED["webhook_url"])],
        )
        steps = self.run_plan(fake)
        self.assertEqual([step.verb for step in steps], ["PATCH fqdn"])
        self.assertEqual(fake.log[-1][2], {"connection_id": CREATED_CONNECTION_ID})

    def test_extra_did_attaches_to_the_core_connection_created_this_run(self):
        extra = dict(
            number_record(),
            id="3040070019414230599",
            phone_number="+15550100002",
            connection_id=None,
            messaging_profile_id=None,
        )
        reconcile.DESIRED["phone_numbers"] = {
            "+15550100002": {"connection": "example-pbx-fqdn", "messaging_profile": "example-pbx-sms"}
        }
        self.addCleanup(reconcile.DESIRED.pop, "phone_numbers", None)
        fake = FakeTelnyx(
            connections=[credential_connection()],
            fqdns=[],
            number=number_record(connection_id=None, profile_id=None),
            profiles=[],
        )
        fake.store["GET /phone_numbers?page[size]=100"] = {"data": [fake.number, extra]}
        steps = self.run_plan(fake)
        verbs = [step.verb for step in steps]
        self.assertNotIn("VERIFY connection", verbs)
        self.assertIn("PATCH phone_number routing", verbs)
        routing = next(step for step in steps if step.verb == "PATCH phone_number routing")
        self.assertIn("+15550100002", routing.detail)
        patch = next(entry for entry in fake.log if entry[1] == f"/phone_numbers/{extra['id']}")
        self.assertEqual(patch[2], {"connection_id": CREATED_CONNECTION_ID, "messaging_profile_id": PROFILE_ID})

    def test_retired_ovp_pinned_live_by_a_texml_app_names_the_holder(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["old-profile"]
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        fake = self.converged_host(
            **{
                "GET /outbound_voice_profiles?page[size]=100": {"data": [{"id": "ovp1", "name": "old-profile"}]},
                "GET /texml_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "texml-1",
                            "friendly_name": "ai-assistant-1e5f",
                            "outbound": {"outbound_voice_profile_id": "ovp1"},
                        }
                    ]
                },
            },
        )
        steps = self.run_plan(fake)
        self.assertEqual(len(steps), 1)
        self.assertIn("still pinned live by TeXML application 'ai-assistant-1e5f'", steps[0].detail)
        self.assertNotIn("delete it in the portal", steps[0].detail)
        self.assertEqual(fake.log, [])

    def test_retired_ovp_referenced_by_an_assistant_texml_pin_names_the_conflict(self):
        reconcile.DESIRED["retired_outbound_voice_profiles"] = ["old-profile"]
        reconcile.DESIRED["assistant_texml_ovps"] = {"Woolly": "ovp1"}
        self.addCleanup(reconcile.DESIRED.pop, "retired_outbound_voice_profiles", None)
        self.addCleanup(reconcile.DESIRED.pop, "assistant_texml_ovps", None)
        fake = self.converged_host(
            **{
                "GET /outbound_voice_profiles?page[size]=100": {"data": [{"id": "ovp1", "name": "old-profile"}]},
                "GET /ai/assistants?page[size]=100": {
                    "data": [{"id": "assistant-pending", "name": "Woolly", "model": "m"}]
                },
                "GET /texml_applications?page[size]=100": {
                    "data": [
                        {
                            "id": "texml-1",
                            "friendly_name": "ai-assistant-pending",
                            "outbound": {"outbound_voice_profile_id": "ovp1"},
                        }
                    ]
                },
            },
        )
        steps = self.run_plan(fake)
        notice = next(step for step in steps if step.verb == "NOTICE retired_outbound_voice_profile")
        self.assertIn("still referenced by the desired state", notice.detail)


class ReconcilerDeletionLockTests(unittest.TestCase):
    """Family 14, the number deletion lock: every OWNED number converges to
    deletion_lock_enabled = true. Owned = named by the desired state (core
    number, phone_numbers row, whatsapp_dids entry) or attached to the
    desired connection or messaging profile; anything else on the account
    is somebody else's number and stays untouched.

    Field provenance (no wire capture, keyed cloud API): transcribed from
    the Telnyx API reference, phone-number configurations, read
    2026-12-28. "Update a phone number" (PATCH /phone_numbers/{id}) takes
    deletion_lock_enabled (boolean, default false); the list endpoint's
    PhoneNumberDetailed carries it as a REQUIRED response property, so the
    lane needs no extra discovery read."""

    run_plan = ReconcilerTests.run_plan
    converged_host = ReconcilerTests.converged_host
    LOCK_VERB = "PATCH number deletion lock"
    LOCK_BODY = {"deletion_lock_enabled": True}
    FOREIGN_CONNECTION_ID = "3053900000000000009"
    FOREIGN_PROFILE_ID = "5f0e8d6a-1111-4a58-8f98-a0c7cb45acde"

    @staticmethod
    def other_record(number, record_id, lock=False, connection_id=None, profile_id=None):
        """A second account number in the list endpoint's shape."""
        return {
            "id": record_id,
            "record_type": "phone_number",
            "phone_number": number,
            "connection_id": connection_id,
            "messaging_profile_id": profile_id,
            "status": "active",
            "deletion_lock_enabled": lock,
        }

    def lock_host(self, primary_lock, *others):
        """A converged account whose primary number carries `primary_lock`
        (None removes the field: a record without it reads as unlocked),
        followed by `others` (full number records)."""
        fake = self.converged_host()
        primary = number_record(connection_id=CREATED_CONNECTION_ID)
        if primary_lock is None:
            del primary["deletion_lock_enabled"]
        else:
            primary["deletion_lock_enabled"] = primary_lock
        fake.store["GET /phone_numbers?page[size]=100"] = {"data": [primary, *others]}
        return fake

    def main_against(self, fake, *flags):
        """main() over the scripted sender: the real argparse and
        exit-code path (mirrors test_drift_exit_code_gates_ci). DESIRED is
        restored because load_desired rebinds the module global."""
        backed = reconcile.TelnyxClient("test-key", sender=fake)
        originals = (
            reconcile.TelnyxClient,
            reconcile.load_api_key,
            reconcile.preflight,
            reconcile.DESIRED,
        )
        try:
            reconcile.TelnyxClient = lambda key: backed
            reconcile.load_api_key = lambda path: ("test-key", path)
            reconcile.preflight = lambda client: []
            with tempfile.NamedTemporaryFile("w", suffix=".json") as desired_file:
                json.dump(reconcile.DESIRED, desired_file)
                desired_file.flush()
                return reconcile.main(["--desired", desired_file.name, *flags])
        finally:
            (
                reconcile.TelnyxClient,
                reconcile.load_api_key,
                reconcile.preflight,
                reconcile.DESIRED,
            ) = originals

    def lock_details(self, steps):
        return [step.detail for step in steps if step.verb == self.LOCK_VERB]

    def test_unlocked_owned_number_plans_the_lock_and_fails_the_drift_gate(self):
        # A fresh purchase or port-in arrives unlocked. The step is NOT
        # report-only, so the nightly canary (dry-run + --drift-exit-code)
        # exits 2 instead of shipping the gap invisibly.
        fake = self.lock_host(False)
        client = reconcile.TelnyxClient("test-key", sender=fake)
        steps = reconcile.build_plan(reconcile.discover(client))
        self.assertEqual(self.lock_details(steps), ["+15550100000: deletion_lock_enabled False -> True"])
        self.assertEqual([step.verb for step in steps], [self.LOCK_VERB])
        self.assertFalse(steps[0].report_only)
        self.assertEqual(self.main_against(fake, "--drift-exit-code"), 2)
        self.assertEqual(fake.log, [])  # a dry run mutates nothing

    def test_locked_owned_number_plans_nothing_and_the_drift_gate_stays_green(self):
        fake = self.lock_host(True)
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(self.main_against(fake, "--drift-exit-code"), 0)

    def test_apply_patches_exactly_the_lock_body(self):
        # FakeTelnyx raises on any unscripted request, so a DELETE (or a
        # second write) would fail the run: the passing run IS the
        # lane-never-deletes proof.
        fake = self.lock_host(False)
        self.assertEqual(self.main_against(fake, "--apply"), 0)
        self.assertEqual(fake.log, [("PATCH", f"/phone_numbers/{NUMBER_ID}", self.LOCK_BODY)])

    def test_unowned_number_is_left_alone_even_when_unlocked(self):
        # Not named by the desired state and attached to nothing of ours:
        # a foreign connection, a foreign profile, or nothing at all.
        foreign = (
            self.other_record("+15550100001", "3053900000000000001", connection_id=self.FOREIGN_CONNECTION_ID),
            self.other_record("+15550100002", "3053900000000000002", profile_id=self.FOREIGN_PROFILE_ID),
            self.other_record("+15550100003", "3053900000000000003"),
        )
        fake = self.lock_host(True, *foreign)
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(fake.log, [])
        self.assertEqual(self.main_against(fake, "--drift-exit-code"), 0)

    def test_number_attached_to_the_desired_connection_or_profile_is_owned(self):
        # Unnamed by the desired state, but inbound voice (our connection)
        # or SMS (our messaging profile) lands on it: ours to lock.
        on_connection = self.other_record("+15550100001", "3053900000000000001", connection_id=CREATED_CONNECTION_ID)
        on_profile = self.other_record("+15550100002", "3053900000000000002", profile_id=PROFILE_ID)
        fake = self.lock_host(True, on_connection, on_profile)
        steps = self.run_plan(fake)
        self.assertEqual(
            self.lock_details(steps),
            [
                "+15550100001: deletion_lock_enabled False -> True",
                "+15550100002: deletion_lock_enabled False -> True",
            ],
        )
        self.assertEqual(
            fake.log,
            [
                ("PATCH", "/phone_numbers/3053900000000000001", self.LOCK_BODY),
                ("PATCH", "/phone_numbers/3053900000000000002", self.LOCK_BODY),
            ],
        )

    def test_number_named_by_the_desired_state_is_owned_before_it_is_routed(self):
        # A fresh order sits on the account attached to nothing of ours
        # yet: the phone_numbers row and the whatsapp_dids entry still
        # make it ours, so the lock lands together with the routing PATCH.
        extra = self.other_record("+15550100001", "3053900000000000001")
        whatsapp_did = "+15550100002"
        reconcile.DESIRED["phone_numbers"] = {
            extra["phone_number"]: {"connection": reconcile.DESIRED["connection_name"]}
        }
        reconcile.DESIRED["whatsapp_dids"] = [whatsapp_did]
        self.addCleanup(reconcile.DESIRED.pop, "phone_numbers", None)
        self.addCleanup(reconcile.DESIRED.pop, "whatsapp_dids", None)
        fake = self.lock_host(True, extra, self.other_record(whatsapp_did, "3053900000000000002"))
        steps = self.run_plan(fake)
        self.assertEqual(
            self.lock_details(steps),
            [
                "+15550100001: deletion_lock_enabled False -> True",
                f"{whatsapp_did}: deletion_lock_enabled False -> True",
            ],
        )
        # The routing lane's attach PATCH rides the same run; the lock
        # PATCHes target exactly the two named numbers.
        locks = [entry for entry in fake.log if entry[2] == self.LOCK_BODY]
        self.assertEqual(
            [entry[1] for entry in locks],
            ["/phone_numbers/3053900000000000001", "/phone_numbers/3053900000000000002"],
        )
        extra_bodies = [entry[2] for entry in fake.log if entry[1] == "/phone_numbers/3053900000000000001"]
        self.assertIn({"connection_id": CREATED_CONNECTION_ID}, extra_bodies)

    def test_record_without_the_lock_field_counts_as_unlocked(self):
        # A response that omits the key is no proof of a lock.
        fake = self.lock_host(None)
        steps = self.run_plan(fake)
        self.assertEqual(self.lock_details(steps), ["+15550100000: deletion_lock_enabled None -> True"])
        self.assertEqual(fake.log, [("PATCH", f"/phone_numbers/{NUMBER_ID}", self.LOCK_BODY)])



class ReconcilerPortoutPinTests(unittest.TestCase):
    """Family 16, the port-out PIN: every OWNED number whose live
    external_pin is empty is named in ONE report-only VERIFY step — the
    deletion lock stops a delete, never a port-out. Same ownership rule
    as the lock lane (named by the desired state, or attached to the
    desired connection or messaging profile). A record WITHOUT the field
    plans nothing: the engine does not know that shape, so it stays
    silent. Field provenance (no wire capture, no spec transcription):
    external_pin read null on every number of the account this engine
    runs against, 2026-11-06 — hence the fail-safe on the key."""

    run_plan = ReconcilerTests.run_plan
    converged_host = ReconcilerTests.converged_host
    other_record = ReconcilerDeletionLockTests.other_record
    main_against = ReconcilerDeletionLockTests.main_against
    FOREIGN_CONNECTION_ID = ReconcilerDeletionLockTests.FOREIGN_CONNECTION_ID
    PIN_VERB = "NOTICE portout pin"

    def pin_host(self, primary_pin, *others):
        """A converged, locked account whose primary number carries
        external_pin = `primary_pin` (None reads as null), followed by
        `others` (full number records). The default fixture carries NO
        external_pin key: that is the fail-safe shape of its own test."""
        fake = self.converged_host()
        primary = number_record(connection_id=CREATED_CONNECTION_ID)
        primary["external_pin"] = primary_pin
        fake.store["GET /phone_numbers?page[size]=100"] = {"data": [primary, *others]}
        return fake

    @staticmethod
    def pin_detail(number, pin):
        return (
            f"{number}: port-out PIN is empty (external_pin {pin!r}) — a port-out request "
            "not answered within one to two days is authorized automatically; the owner "
            "sets a PIN in the portal or records the accepted-risk verdict on the todo row"
        )

    def test_null_pin_plans_one_report_only_step_and_the_drift_gate_stays_green(self):
        # The 2026-11-06 live shape: the key is there, the value is null.
        # Report-only: it prints in every plan and never counts as drift.
        fake = self.pin_host(None)
        client = reconcile.TelnyxClient("test-key", sender=fake)
        steps = reconcile.build_plan(reconcile.discover(client))
        self.assertEqual([step.verb for step in steps], [self.PIN_VERB])
        self.assertTrue(steps[0].report_only)
        self.assertEqual(steps[0].detail, self.pin_detail(reconcile.DESIRED["phone_number"], None))
        self.assertEqual(self.main_against(fake, "--drift-exit-code"), 0)
        self.assertEqual(fake.log, [])  # a dry run mutates nothing

    def test_empty_string_pin_plans_the_same_step(self):
        fake = self.pin_host("")
        steps = self.run_plan(fake)
        self.assertEqual(
            [step.detail for step in steps],
            [self.pin_detail(reconcile.DESIRED["phone_number"], "")],
        )
        self.assertTrue(steps[0].report_only)
        self.assertEqual(fake.log, [])

    def test_set_pin_plans_nothing(self):
        fake = self.pin_host("4271")
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(fake.log, [])

    def test_record_without_the_pin_field_plans_nothing(self):
        # A response that omits the key is no proof of an empty PIN: the
        # lane does not know that shape, so it says nothing (the default
        # fixture carries no external_pin key — exactly that shape).
        fake = self.converged_host()
        self.assertNotIn("external_pin", fake.number)
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(self.main_against(fake, "--drift-exit-code"), 0)

    def test_unowned_number_with_a_null_pin_is_left_alone(self):
        foreign = dict(
            self.other_record("+15550100001", "3053900000000000001", connection_id=self.FOREIGN_CONNECTION_ID),
            external_pin=None,
        )
        fake = self.pin_host("4271", foreign)
        self.assertEqual(self.run_plan(fake), [])
        self.assertEqual(fake.log, [])

    def test_apply_makes_no_request_for_the_step(self):
        # FakeTelnyx raises on any unscripted request and logs every
        # mutation: the passing --apply run with an empty log IS the
        # never-writes proof (the step prints as a NOTE and is skipped).
        fake = self.pin_host(None)
        self.assertEqual(self.main_against(fake, "--apply"), 0)
        self.assertEqual(fake.log, [])


if __name__ == "__main__":
    unittest.main()
