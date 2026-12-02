"""The sqlite-backed store of contacts, drafts and stops."""

import json
import os
import threading
import time

from text_agent_config import MODES, log, now_iso

# ---------------------------------------------------------------- state


class StateStore:
    """Per-contact derived state under the service state dir.

    Layout (all JSON, atomic tmp+rename writes, one lock):
      conversations/<contact>.json   rolling message tail + counters
      drafts/<id>.json               one file per draft lifecycle
      suppression.json               opted-out contacts
      memory/<contact>.json          shared contact memory notes
      preferences/<contact>.json     learned corrections
      presence.json                  DND/vacation toggles
      tailer.json                    JSONL read offsets + seen ids
      briefing/latest.json + <date>.md
      audit.jsonl                    one line per draft/send decision
    """

    def __init__(self, base):
        self.base = base
        self.lock = threading.RLock()
        for name in (
            "conversations",
            "drafts",
            "memory",
            "preferences",
            "briefing",
        ):
            os.makedirs(os.path.join(base, name), exist_ok=True)

    def _path(self, *parts):
        return os.path.join(self.base, *parts)

    def _write(self, path, payload):
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=1)
            handle.write("\n")
        os.replace(tmp, path)

    def _read(self, path, default):
        try:
            with open(path, encoding="utf-8") as handle:
                return json.load(handle)
        except (OSError, ValueError):
            return default

    def audit(self, kind, **fields):
        record = {"ts": now_iso(), "kind": kind}
        record.update(fields)
        with self.lock:
            try:
                with open(self._path("audit.jsonl"), "a", encoding="utf-8") as handle:
                    handle.write(json.dumps(record, ensure_ascii=False) + "\n")
            except OSError as error:
                log(f"audit write failed: {error}")

    # -- autopilot mode override

    def mode_override(self):
        payload = self._read(self._path("mode.json"), {})
        mode = payload.get("mode") if isinstance(payload, dict) else None
        return mode if mode in MODES else None

    def set_mode_override(self, mode):
        with self.lock:
            if mode is None:
                try:
                    os.unlink(self._path("mode.json"))
                except FileNotFoundError:
                    pass
                return None
            self._write(self._path("mode.json"), {"mode": mode, "set_at": now_iso()})
            return mode

    # -- conversations

    def conversation(self, contact):
        with self.lock:
            return self._read(
                self._path("conversations", f"{contact}.json"),
                {
                    "contact": contact,
                    "messages": [],
                    "consecutive_auto": 0,
                    "frozen": None,
                },
            )

    def _save_conversation(self, data):
        with self.lock:
            self._write(self._path("conversations", f"{data['contact']}.json"), data)

    def append_message(self, contact, message, tail=50):
        with self.lock:
            data = self.conversation(contact)
            data["contact"] = contact
            data["messages"].append(message)
            data["messages"] = data["messages"][-tail:]
            if message.get("direction") == "out" and not message.get("by_ai"):
                data["consecutive_auto"] = 0
                if data.get("frozen"):
                    data["frozen"] = None
            self._save_conversation(data)
            return data

    def mark_auto_sent(self, contact, max_auto):
        """Bump the kill-switch counter after an autonomous send;
        returns the frozen reason when the switch arms."""
        with self.lock:
            data = self.conversation(contact)
            data["consecutive_auto"] = int(data.get("consecutive_auto", 0)) + 1
            frozen = None
            if data["consecutive_auto"] >= max_auto:
                frozen = f"kill-switch: {data['consecutive_auto']} autonomous sends without a human outbound"
                data["frozen"] = frozen
            self._save_conversation(data)
            return frozen

    def freeze(self, contact, reason):
        with self.lock:
            data = self.conversation(contact)
            data["frozen"] = reason
            self._save_conversation(data)

    def resume(self, contact):
        with self.lock:
            data = self.conversation(contact)
            data["frozen"] = None
            data["consecutive_auto"] = 0
            self._save_conversation(data)

    # -- drafts

    def _draft_path(self, draft_id):
        return self._path("drafts", f"{draft_id}.json")

    def create_draft(self, draft):
        with self.lock:
            self._write(self._draft_path(draft["id"]), draft)
            self.audit(
                "draft",
                **{k: draft.get(k) for k in ("id", "contact", "trigger", "confidence")},
            )
            return draft

    def draft(self, draft_id):
        with self.lock:
            return self._read(self._draft_path(draft_id), None)

    def update_draft(self, draft_id, **fields):
        with self.lock:
            draft = self.draft(draft_id)
            if draft is None:
                return None
            draft.update(fields)
            self._write(self._draft_path(draft_id), draft)
            return draft

    def list_drafts(self, statuses=None):
        wanted = set(statuses or ("pending",))
        found = []
        with self.lock:
            try:
                names = os.listdir(self._path("drafts"))
            except OSError:
                names = []
            for name in names:
                if not name.endswith(".json"):
                    continue
                draft = self._read(self._path("drafts", name), None)
                if draft and draft.get("status") in wanted:
                    found.append(draft)
        found.sort(key=lambda item: item.get("created_at", ""))
        return found

    def claim_draft_for_send(self, draft_id):
        """Atomically flip a pending draft to 'sending' under the lock.

        The claim must happen BEFORE the gateway call: two concurrent
        approvals of the same draft otherwise both pass the pending
        check and both send. Exactly one caller gets the draft; the
        loser gets None and the API answers 409 without sending.
        """
        with self.lock:
            draft = self.draft(draft_id)
            if draft is None or draft.get("status") != "pending":
                return None
            draft["status"] = "sending"
            draft["claimed_at"] = now_iso()
            self._write(self._draft_path(draft_id), draft)
            return draft

    def sweep_expired_drafts(self, ttl):
        cutoff = time.time() - ttl
        flipped = 0
        with self.lock:
            for draft in self.list_drafts(statuses=("pending",)):
                try:
                    mtime = os.path.getmtime(self._draft_path(draft["id"]))
                except OSError:
                    continue
                if mtime < cutoff:
                    self.update_draft(draft["id"], status="expired", expired_at=now_iso())
                    flipped += 1
        return flipped

    # -- suppression

    def suppression(self):
        with self.lock:
            return self._read(self._path("suppression.json"), {})

    def suppress(self, contact, keyword, raw):
        with self.lock:
            data = self.suppression()
            data[contact] = {"since": now_iso(), "keyword": keyword, "raw": raw}
            self._write(self._path("suppression.json"), data)
            self.audit("suppressed", contact=contact, keyword=keyword)

    def unsuppress(self, contact):
        with self.lock:
            data = self.suppression()
            if contact in data:
                del data[contact]
                self._write(self._path("suppression.json"), data)
                self.audit("suppression_reset", contact=contact)
                return True
            return False

    # -- memory + preferences

    def memory(self, contact):
        with self.lock:
            return self._read(self._path("memory", f"{contact}.json"), [])

    def set_memory(self, contact, notes):
        with self.lock:
            self._write(self._path("memory", f"{contact}.json"), list(notes))

    def preferences(self, contact):
        with self.lock:
            return self._read(self._path("preferences", f"{contact}.json"), {"rules": []})

    def record_correction(self, contact, original, final):
        """Teachable corrections (idea 8): a human edit between the
        draft and the approved text becomes a preference rule. v1
        learns whole-message replacements as style hints (kept capped);
        the prompt renders them as 'the human changed X to Y'."""
        if not original or not final or original.strip() == final.strip():
            return None
        with self.lock:
            data = self.preferences(contact)
            rule = {
                "draft": original.strip()[:400],
                "approved": final.strip()[:400],
                "learned_at": now_iso(),
            }
            data["rules"] = (data.get("rules", []) + [rule])[-10:]
            self._write(self._path("preferences", f"{contact}.json"), data)
            self.audit("correction_learned", contact=contact)
            return rule

    def reset_preferences(self, contact):
        with self.lock:
            self._write(self._path("preferences", f"{contact}.json"), {"rules": []})

    # -- presence

    def presence_overrides(self):
        with self.lock:
            return self._read(self._path("presence.json"), {"dnd": False, "vacation": False})

    def set_presence_overrides(self, **flags):
        with self.lock:
            data = self.presence_overrides()
            data.update(flags)
            self._write(self._path("presence.json"), data)
            return data

    # -- tailer bookkeeping

    def tailer_state(self):
        with self.lock:
            return self._read(self._path("tailer.json"), {"offset": 0, "seen": [], "inode": None})

    def save_tailer_state(self, offset, seen, inode=None):
        with self.lock:
            self._write(
                self._path("tailer.json"),
                {"offset": offset, "seen": seen, "inode": inode},
            )

    # -- briefing

    def save_briefing(self, digest):
        with self.lock:
            self._write(self._path("briefing", "latest.json"), digest)
            date = time.strftime("%Y-%m-%d")
            try:
                with open(self._path("briefing", f"{date}.md"), "w", encoding="utf-8") as handle:
                    handle.write(digest.get("markdown", ""))
            except OSError as error:
                log(f"briefing markdown write failed: {error}")
