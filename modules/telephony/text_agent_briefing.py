"""The periodic briefing mail."""

import calendar
import email.utils
import os
import subprocess
import threading
import time

from text_agent_config import log, now_iso, with_plus

# ---------------------------------------------------------------- briefing


class Briefing:
    """The daily digest: overnight traffic, AI answers, needs-you,
    missed calls, opt-outs, backup verdict — served on the review API
    and optionally mailed sendmail-style."""

    def __init__(self, config, state, autopilot):
        self.config = config
        self.state = state
        self.autopilot = autopilot
        self.stop = threading.Event()
        self._last_date = None

    def assemble(self):
        state = self.state
        suppression = state.suppression()
        drafts = state.list_drafts(statuses=("pending",))
        sent = state.list_drafts(statuses=("sent",))
        recent_sent = [d for d in sent if (time.time() - _parse_iso_age(d.get("sent_at"))) < 86400]
        auto_sent = [d for d in recent_sent if d.get("sent_by") == "ai"]
        try:
            names = os.listdir(state._path("conversations"))
        except OSError:
            names = []
        needs_human = []
        for name in names:
            if not name.endswith(".json"):
                continue
            conversation = state._read(state._path("conversations", name), {})
            if conversation.get("frozen"):
                needs_human.append(f"- {with_plus(conversation.get('contact', '?'))}: {conversation['frozen']}")
        owner = self.config.owner_name or "the owner"
        lines = [
            f"# Morning briefing for {owner} — {time.strftime('%Y-%m-%d')}",
            "",
            f"- Pending drafts waiting for review: **{len(drafts)}**",
            (
                f"- Sent in the last 24h: {len(recent_sent)} "
                f"({len(auto_sent)} autonomous, {len(recent_sent) - len(auto_sent)} approved)"
            ),
            f"- Conversations needing a human: {len(needs_human)}",
            f"- Opted-out contacts: {len(suppression)}",
        ]
        for draft in drafts[:10]:
            lines.append(
                f"- Draft for {with_plus(draft.get('contact', '?'))} "
                f"(confidence {draft.get('confidence', '?')}%): "
                f'"{(draft.get("text") or "")[:120]}"'
            )
        if needs_human:
            lines.append("")
            lines.append("## Needs you")
            lines.extend(needs_human[:10])
        if suppression:
            lines.append("")
            lines.append("## Opt-outs")
            for contact, entry in list(suppression.items())[:10]:
                lines.append(
                    f"- {with_plus(contact)} opted out {entry.get('since', '?')} (keyword: {entry.get('keyword', '?')})"
                )
        digest = {
            "generated_at": now_iso(),
            "pending_drafts": len(drafts),
            "sent_24h": len(recent_sent),
            "auto_sent_24h": len(auto_sent),
            "needs_human": len(needs_human),
            "suppressed": len(suppression),
            "markdown": "\n".join(lines) + "\n",
        }
        state.save_briefing(digest)
        return digest

    def mail(self, digest):
        config = self.config
        if not (config.mailer_command and config.briefing_to):
            return False
        message = (
            f"From: {config.briefing_from or config.briefing_to}\n"
            f"To: {config.briefing_to}\n"
            f"Subject: Morning briefing {time.strftime('%Y-%m-%d')}\n"
            f"Date: {email.utils.formatdate()}\n"
            f"Message-ID: <{int(time.time())}.textagent@localhost>\n"
            "Content-Type: text/plain; charset=utf-8\n"
            "\n"
            f"{digest['markdown']}\n"
        )
        try:
            result = subprocess.run(
                [
                    config.mailer_command,
                    "-f",
                    config.briefing_from or config.briefing_to,
                    "-t",
                    config.briefing_to,
                ],
                input=message.encode("utf-8"),
                capture_output=True,
                timeout=60,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            log(f"briefing mail failed: {error}")
            return False
        if result.returncode != 0:
            log(f"briefing mailer exited {result.returncode}: {result.stderr.decode('utf-8', 'replace')[:200]}")
            return False
        return True

    def run(self):
        while not self.stop.is_set():
            local = time.localtime()
            if local.tm_hour == self.config.briefing_hour:
                date = time.strftime("%Y-%m-%d")
                if date != self._last_date:
                    self._last_date = date
                    digest = self.assemble()
                    mailed = self.mail(digest)
                    log(f"briefing assembled (pending={digest['pending_drafts']}, mailed={mailed})")
            self.stop.wait(600)


def _parse_iso_age(stamp):
    """Seconds since an ISO-UTC stamp. An unparseable or future stamp
    reads as ANCIENT (minus infinity): the briefing's 24h filter must
    count it as not recently sent, never as fresh (a garbage or
    clock-skewed sent_at must not inflate the 'sent in the last 24h'
    number).
    """
    try:
        parsed = time.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ")
    except (TypeError, ValueError):
        return float("-inf")
    seconds = calendar.timegm(parsed)
    if seconds > time.time() + 60:  # small skew allowance for clocks
        return float("-inf")
    return seconds
