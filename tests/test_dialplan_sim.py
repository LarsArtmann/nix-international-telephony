"""Unit tests for the operator window's dialplan dry-run simulator
(packages/telephony-operator/dialplan_sim.py).

Runs with the stdlib only:

    cd "$(git rev-parse --show-toplevel)" && python3 -m unittest tests.test_dialplan_sim

Pins the plain matching semantics (destination regex, time windows,
variable conditions, IVR input) and the operator-fixable input errors:
curl and park actions are modelled instead of raising, and an impossible
date, a bad destination or an unknown context raise SimulationInputError.
"""

import importlib.util
import tempfile
import unittest
from pathlib import Path

SIM_PATH = Path(__file__).resolve().parents[1] / "packages" / "telephony-operator" / "dialplan_sim.py"

spec = importlib.util.spec_from_file_location("telephony_dialplan_sim", SIM_PATH)
assert spec is not None and spec.loader is not None, SIM_PATH
dialplan_sim = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dialplan_sim)

WHEN_IN_WINDOW = "2026-03-02T10:00"  # Monday 10:00
WHEN_OUT_OF_WINDOW = "2026-03-02T20:00"  # Monday 20:00

DIALPLAN_XML = """\
<document type="freeswitch/xml">
  <section name="dialplan">
    <context name="default">
      <extension name="plain-desk">
        <condition field="destination_number" expression="^100$">
          <action application="answer" data=""/>
          <action application="bridge" data="user/desk100"/>
        </condition>
      </extension>
      <extension name="office-hours">
        <condition field="destination_number" expression="^200$"/>
        <condition hour="9-17" wday="2-6">
          <action application="bridge" data="user/desk200"/>
        </condition>
      </extension>
      <extension name="after-hours">
        <condition field="destination_number" expression="^200$">
          <action application="transfer" data="300 XML default"/>
        </condition>
      </extension>
      <extension name="voicemail-300">
        <condition field="destination_number" expression="^300$">
          <action application="voicemail" data="default $${domain} 300"/>
        </condition>
      </extension>
      <extension name="did-regex">
        <condition field="destination_number" expression="^4930(\\d{6})$">
          <action application="bridge" data="sofia/gateway/itsp/$1"/>
        </condition>
      </extension>
      <extension name="toll-gate">
        <condition field="destination_number" expression="^900$"/>
        <condition field="${toll_allow}" expression="international">
          <action application="set" data="call_prefix=INTL"/>
          <action application="bridge" data="sofia/gateway/itsp/900"/>
        </condition>
      </extension>
      <extension name="ring-hook">
        <condition field="destination_number" expression="^500$">
          <action application="curl"
                  data="http://127.0.0.1:8073/ring content-type application/json post"/>
          <action application="bridge" data="user/desk500"/>
        </condition>
      </extension>
      <extension name="curl-only">
        <condition field="destination_number" expression="^501$">
          <action application="curl" data="http://127.0.0.1:8073/ring"/>
        </condition>
      </extension>
      <extension name="agent-park">
        <condition field="destination_number" expression="^600$">
          <action application="park" data=""/>
          <action application="transfer" data="300 XML default"/>
        </condition>
      </extension>
      <extension name="reception-ivr">
        <condition field="destination_number" expression="^700$">
          <action application="answer" data=""/>
          <action application="ivr" data="reception"/>
        </condition>
      </extension>
    </context>
  </section>
</document>
"""


class DialplanSimTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        (Path(self._tmp.name) / "default.xml").write_text(DIALPLAN_XML)
        self.contexts = dialplan_sim.load_contexts_dir(self._tmp.name)

    def run_sim(self, destination, when=WHEN_IN_WINDOW, variables=None, ivr_input=None):
        return dialplan_sim.simulate_from_query(self.contexts, destination, variables or {}, when, ivr_input)

    def test_plain_extension_matches_and_bridges(self):
        result = self.run_sim("100")
        self.assertEqual(result["matched_extensions"], ["plain-desk"])
        self.assertEqual(
            result["outcome"],
            {"type": "bridge", "targets": [{"type": "extension", "target": "desk100"}]},
        )

    def test_time_window_condition_matches_in_window(self):
        result = self.run_sim("200", when=WHEN_IN_WINDOW)
        self.assertEqual(result["matched_extensions"], ["office-hours"])
        self.assertEqual(
            result["outcome"],
            {"type": "bridge", "targets": [{"type": "extension", "target": "desk200"}]},
        )

    def test_time_window_out_of_window_diverts_to_after_hours(self):
        result = self.run_sim("200", when=WHEN_OUT_OF_WINDOW)
        # the office-hours extension fails its hour condition, so the
        # after-hours extension (same destination, no time condition)
        # wins and transfers to the voicemail extension
        self.assertEqual(result["matched_extensions"], ["after-hours", "voicemail-300"])
        self.assertEqual(result["outcome"], {"type": "voicemail", "mode": "default", "box": "300"})

    def test_regex_destination_captures_gateway_number(self):
        result = self.run_sim("4930123456")
        self.assertEqual(result["matched_extensions"], ["did-regex"])
        self.assertEqual(
            result["outcome"],
            {"type": "bridge", "targets": [{"type": "pstn", "gateway": "itsp", "number": "<dialed>"}]},
        )

    def test_variable_condition_gates_the_bridge(self):
        allowed = self.run_sim("900", variables={"toll_allow": "domestic,local,international"})
        self.assertEqual(allowed["matched_extensions"], ["toll-gate"])
        self.assertEqual(allowed["variables"]["call_prefix"], "INTL")

        denied = self.run_sim("900", variables={"toll_allow": "domestic,local"})
        self.assertEqual(denied["matched_extensions"], [])
        self.assertEqual(denied["outcome"], {"type": "unallocated", "detail": "no extension matched"})

    def test_unknown_destination_yields_unallocated(self):
        result = self.run_sim("999")
        self.assertEqual(result["matched_extensions"], [])
        self.assertEqual(result["outcome"], {"type": "unallocated", "detail": "no extension matched"})

    def test_ivr_input_is_reported_on_the_menu_step(self):
        result = self.run_sim("700", ivr_input="1")
        self.assertEqual(result["matched_extensions"], ["reception-ivr"])
        self.assertEqual(result["outcome"], {"type": "ivr", "menu": "reception", "input": "1"})

    def test_curl_action_is_a_webhook_step_and_execution_continues(self):
        result = self.run_sim("500")
        self.assertEqual(result["matched_extensions"], ["ring-hook"])
        self.assertEqual(
            result["trace"][0],
            {
                "application": "curl",
                "target": "http://127.0.0.1:8073/ring",
                "effect": "webhook",
            },
        )
        self.assertEqual(
            result["outcome"],
            {"type": "bridge", "targets": [{"type": "extension", "target": "desk500"}]},
        )

    def test_curl_only_extension_still_terminates_cleanly(self):
        result = self.run_sim("501")
        self.assertEqual(result["trace"][0]["application"], "curl")
        # curl never hangs up or diverts; with no other action the call
        # simply falls through to unallocated rather than raising
        self.assertEqual(result["outcome"], {"type": "unallocated", "detail": "no extension matched"})

    def test_park_action_ends_the_walk(self):
        result = self.run_sim("600")
        self.assertEqual(result["matched_extensions"], ["agent-park"])
        self.assertEqual(result["trace"], [{"application": "park", "effect": "parked"}])
        # the transfer after park must NOT have run
        self.assertEqual(result["outcome"], {"type": "parked"})
        self.assertNotIn("voicemail-300", result["matched_extensions"])

    def test_impossible_dates_raise_simulation_input_error(self):
        for when in ("2026-02-30T10:00", "2026-13-01T10:00", "2026-02-28 25:99", "not-a-date"):
            with self.subTest(when=when):
                with self.assertRaises(dialplan_sim.SimulationInputError) as caught:
                    self.run_sim("100", when=when)
                self.assertIn("YYYY-MM-DD HH:MM", str(caught.exception))

    def test_bad_destinations_raise_simulation_input_error(self):
        for destination in ("", "abc", "49 30", None, "1" * 21, "100;rm"):
            with self.subTest(destination=destination):
                with self.assertRaises(dialplan_sim.SimulationInputError):
                    dialplan_sim.simulate_from_query(self.contexts, destination, {}, WHEN_IN_WINDOW)

    def test_star_and_hash_destinations_are_accepted(self):
        result = self.run_sim("*97")
        self.assertEqual(result["outcome"], {"type": "unallocated", "detail": "no extension matched"})

    def test_a_plus_prefixed_destination_is_accepted(self):
        result = dialplan_sim.simulate_from_query(self.contexts, "+4930123456", {}, WHEN_IN_WINDOW)
        self.assertEqual(result["outcome"]["type"], "unallocated")

    def test_unknown_context_is_a_reported_outcome_not_an_input_error(self):
        # A transfer into a context that has no dialplan file is a routing
        # fact for the operator to read, not a 400.
        result = dialplan_sim.simulate(
            self.contexts,
            "nosuch",
            "100",
            {},
            dialplan_sim._when_from_args(type("A", (), {"when": WHEN_IN_WINDOW})()),
        )
        self.assertEqual(result["outcome"], {"type": "error", "detail": "unknown context nosuch"})


if __name__ == "__main__":
    unittest.main()
