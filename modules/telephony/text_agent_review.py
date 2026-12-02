"""The review API and its HTTP handler."""

import hmac
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from text_agent_config import LOG_PREFIX, MAX_API_BODY, MODES, log, normalize_contact, now_iso
from text_agent_gemini import GeminiError
from text_agent_outbound import GatewayError

# ---------------------------------------------------------------- review api


class ReviewApi:
    def __init__(self, config, state, autopilot, presence, gemini):
        self.config = config
        self.state = state
        self.autopilot = autopilot
        self.presence = presence
        self.gemini = gemini
        self.started = time.time()

    def health(self):
        conversation_count = 0
        try:
            conversation_count = len(
                [name for name in os.listdir(self.state._path("conversations")) if name.endswith(".json")]
            )
        except OSError:
            pass
        return {
            "status": "ok",
            "uptime_seconds": int(time.time() - self.started),
            "api_key_configured": not self.config.api_key_placeholder,
            "gateway_secret_configured": bool(self.config.gateway_secret),
            "system_prompt_configured": bool(self.config.system_prompt),
            "mode": self.autopilot.mode,
            "mode_source": self.autopilot.mode_source(),
            "default_mode": self.autopilot.default_mode,
            "presence": self.presence.snapshot(),
            "conversations": conversation_count,
            "pending_drafts": len(self.state.list_drafts()),
            "suppressed": len(self.state.suppression()),
        }


class ApiHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    api: ReviewApi  # set by serve() before the socket opens

    def log_message(self, fmt, *args):
        print(f"[{LOG_PREFIX}] api {fmt % args}", flush=True)

    def send_json(self, code, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_json(self):
        try:
            declared = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            declared = 0
        if declared > MAX_API_BODY:
            raise ValueError("request body too large")
        raw = self.rfile.read(declared) if declared else b""
        if not raw:
            return {}
        payload = json.loads(raw.decode("utf-8", "replace"))
        if not isinstance(payload, dict):
            raise TypeError("request body must be a JSON object")
        return payload

    def authorized(self):
        secret = self.api.config.shared_secret
        if not secret:
            self.send_json(
                503,
                {
                    "error": "shared secret credential missing — the unit's "
                    "LoadCredential source does not exist; fix the "
                    "secret file and restart the unit",
                },
            )
            return False
        presented = None
        header = self.headers.get("Authorization", "")
        if header.startswith("Bearer "):
            presented = header[len("Bearer ") :].strip()
        if presented is None or not hmac.compare_digest(presented, secret):
            self.send_json(
                401,
                {"error": "missing or invalid Authorization: Bearer <textagent shared secret>"},
            )
            return False
        self.api.presence.touch_owner()
        return True

    def route(self, method):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        segments = [segment for segment in path.split("/") if segment]
        try:
            if method == "GET":
                if path == "/health":
                    return self.send_json(200, self.api.health())
                if not self.authorized():
                    return
                if path == "/reviews":
                    return self.handle_reviews()
                if path == "/briefing/latest":
                    digest = self.api.state._read(self.api.state._path("briefing", "latest.json"), None)
                    if digest is None:
                        return self.send_json(
                            404,
                            {"error": "no briefing assembled yet — it lands daily at the configured hour"},
                        )
                    return self.send_json(200, digest)
                if path == "/suppression":
                    return self.send_json(200, self.api.state.suppression())
                if len(segments) == 2 and segments[0] == "conversations":
                    return self.handle_conversation_get(segments[1])
                return self.send_json(404, {"error": "not found"})
            if method != "POST" or not self.authorized():
                if method != "POST":
                    return self.send_json(405, {"error": "method not allowed"})
                return
            if path == "/draft":
                return self.handle_draft()
            if path == "/translate":
                return self.handle_translate()
            if path == "/presence":
                return self.handle_presence()
            if path == "/mode":
                return self.handle_mode()
            if len(segments) == 3 and segments[0] == "reviews":
                return self.handle_review_action(segments[1], segments[2])
            if len(segments) == 3 and segments[0] == "suppression" and segments[2] == "reset":
                return self.handle_suppression_reset(segments[1])
            if (
                len(segments) == 3
                and segments[0] == "conversations"
                and segments[2] in ("memory", "resume", "preferences")
            ):
                return self.handle_conversation_post(segments[1], segments[2])
            return self.send_json(404, {"error": "not found"})
        except (TypeError, ValueError) as error:
            return self.send_json(400, {"error": str(error)})
        except GeminiError as error:
            return self.send_json(503, {"error": str(error)})
        except GatewayError as error:
            return self.send_json(error.status, {"error": str(error)})
        except Exception as error:  # noqa: BLE001 - deliberate route guard
            # One broken route never takes the API down.
            log(f"route error on {method} {path}: {error!r}")
            return self.send_json(500, {"error": f"internal error: {error}"})

    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def handle_reviews(self):
        drafts = self.api.state.list_drafts()
        suppression = self.api.state.suppression()
        frozen = []
        try:
            names = os.listdir(self.api.state._path("conversations"))
        except OSError:
            names = []
        for name in names:
            if not name.endswith(".json"):
                continue
            conversation = self.api.state._read(self.api.state._path("conversations", name), {})
            if conversation.get("frozen"):
                frozen.append(
                    {
                        "contact": conversation.get("contact"),
                        "reason": conversation["frozen"],
                    }
                )
        payload = {
            "drafts": drafts,
            "frozen": frozen,
            "suppressed": [{"contact": contact, **entry} for contact, entry in suppression.items()],
            "presence": self.api.presence.snapshot(),
            "mode": self.api.autopilot.mode,
            "mode_source": self.api.autopilot.mode_source(),
            "default_mode": self.api.autopilot.default_mode,
            "modes": list(MODES),
        }
        self.send_json(200, payload)

    def handle_review_action(self, draft_id, action):
        payload = self.read_json()
        wanted = self.api.state.draft(draft_id)
        if wanted is None:
            return self.send_json(404, {"error": f"no draft {draft_id}"})
        if wanted.get("status") != "pending":
            return self.send_json(
                409,
                {"error": f"draft {draft_id} is {wanted.get('status')}, not pending"},
            )
        if action == "discard":
            updated = self.api.state.update_draft(draft_id, status="discarded", discarded_at=now_iso())
            return self.send_json(200, updated)
        if action == "approve":
            # Claim under the lock BEFORE sending: a second concurrent
            # approval of the same draft must never fire a second SMS.
            claimed = self.api.state.claim_draft_for_send(draft_id)
            if claimed is None:
                current = self.api.state.draft(draft_id)
                return self.send_json(
                    409,
                    {"error": f"draft {draft_id} is {current.get('status')}, not pending"},
                )
            text = (payload.get("text") or claimed.get("text") or "").strip()
            if not text:
                self.api.state.update_draft(draft_id, status="pending")
                return self.send_json(400, {"error": "approve needs text"})
            if (payload.get("text") or "").strip() and payload["text"].strip() != (claimed.get("text") or "").strip():
                self.api.state.record_correction(claimed["contact"], claimed.get("text", ""), payload["text"])
            updated, error = self.api.autopilot._send_draft(claimed, text, by_ai=False)
            if error:
                return self.send_json(502, {"error": error, "draft": updated})
            return self.send_json(200, updated)
        if action == "edit":
            text = (payload.get("text") or "").strip()
            if not text:
                return self.send_json(400, {"error": "edit needs text"})
            self.api.state.record_correction(wanted["contact"], wanted.get("text", ""), text)
            updated = self.api.state.update_draft(draft_id, text=text, edited_at=now_iso())
            return self.send_json(200, updated)
        return self.send_json(404, {"error": f"unknown action {action}"})

    def handle_draft(self):
        payload = self.read_json()
        contact = normalize_contact(payload.get("to", ""))
        if not contact:
            return self.send_json(400, {"error": "to (contact number) is required"})
        draft = self.api.autopilot.generate_draft(contact, "ondemand", note=payload.get("hint"))
        return self.send_json(200, draft)

    def handle_translate(self):
        payload = self.read_json()
        text = (payload.get("text") or "").strip()
        if not text:
            return self.send_json(400, {"error": "text is required"})
        if self.api.config.api_key_placeholder:
            raise GeminiError(
                "the Gemini API key is a placeholder — translation needs the real key (push-secrets + restart)"
            )
        translated = self.api.gemini.translate(text, payload.get("to", ""), payload.get("tone", ""))
        return self.send_json(200, {"text": translated})

    def handle_presence(self):
        payload = self.read_json()
        flags = {}
        if "dnd" in payload:
            flags["dnd"] = bool(payload["dnd"])
        if "vacation" in payload:
            flags["vacation"] = bool(payload["vacation"])
        updated = self.api.state.set_presence_overrides(**flags)
        return self.send_json(
            200,
            {
                "overrides": updated,
                "presence": self.api.presence.snapshot(),
            },
        )

    def handle_mode(self):
        """Runtime autopilot switch: the webphone's drafts panel posts
        here. `{"mode": "off"|"drafts"|"after-hours"|"full"}` pins an
        override; `{"reset": true}` drops it and returns to the
        configured default. Safety gates (suppression, VIP, kill
        switch, confidence) are unchanged by a mode flip."""
        payload = self.read_json()
        if payload.get("reset"):
            mode = self.api.autopilot.reset_mode()
        else:
            mode = self.api.autopilot.set_mode(str(payload.get("mode", "")).strip())
        body = self.api.autopilot.mode_payload()
        body["mode"] = mode
        return self.send_json(200, body)

    def handle_suppression_reset(self, contact):
        contact = normalize_contact(contact)
        if self.api.state.unsuppress(contact):
            return self.send_json(200, {"contact": contact, "reset": True})
        return self.send_json(404, {"error": f"{contact} was not suppressed"})

    def handle_conversation_get(self, contact):
        contact = normalize_contact(contact)
        conversation = self.api.state.conversation(contact)
        self.send_json(
            200,
            {
                "contact": contact,
                "messages": conversation.get("messages", []),
                "frozen": conversation.get("frozen"),
                "consecutive_auto": conversation.get("consecutive_auto", 0),
                "memory": self.api.state.memory(contact),
                "preferences": self.api.state.preferences(contact).get("rules", []),
                "suppressed": contact in self.api.state.suppression(),
                "vip": self.api.autopilot.is_vip(contact),
            },
        )

    def handle_conversation_post(self, contact, action):
        contact = normalize_contact(contact)
        if action == "resume":
            self.api.state.resume(contact)
            return self.send_json(200, {"contact": contact, "resumed": True})
        payload = self.read_json()
        if action == "memory":
            if "notes" in payload:
                if not isinstance(payload["notes"], list):
                    return self.send_json(400, {"error": "notes must be a list"})
                self.api.state.set_memory(contact, payload["notes"])
            elif payload.get("append"):
                notes = self.api.state.memory(contact)
                notes.append(str(payload["append"])[:500])
                self.api.state.set_memory(contact, notes)
            elif payload.get("clear"):
                self.api.state.set_memory(contact, [])
            return self.send_json(200, {"memory": self.api.state.memory(contact)})
        if action == "preferences":
            if payload.get("reset"):
                self.api.state.reset_preferences(contact)
            return self.send_json(
                200,
                {"preferences": self.api.state.preferences(contact).get("rules", [])},
            )
        return self.send_json(404, {"error": "not found"})


def serve(api, port):
    ApiHandler.api = api
    server = ThreadingHTTPServer(("127.0.0.1", port), ApiHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True, name="review-api")
    thread.start()
    return server
