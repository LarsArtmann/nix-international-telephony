"""Read-model functions behind the operator API: CDR rows, voicemail
rows and probe, the SMS store and the health report. Every function takes
the ApiConfig it reads as its first argument; api.py wraps each one with
the process's CONFIG so callers and tests keep the module-level names."""

import csv
import json
import os
import re
import sqlite3
import subprocess  # nosec B404 - every call site uses a fixed argv list, shell is never enabled


# mod_cdr_csv "default" template (registered name), 13 quoted fields.
CDR_FIELDS_13 = [
    "caller_id_name",
    "caller_id_number",
    "destination_number",
    "context",
    "start_stamp",
    "answer_stamp",
    "end_stamp",
    "duration",
    "billsec",
    "hangup_cause",
    "uuid",
    "bleg_uuid",
    "accountcode",
]
# mod_cdr_csv compiled-in fallback (used when default-template named a
# template that does not exist — the pre-2026-09-16 generator shape).
CDR_FIELDS_18 = [
    "accountcode",
    "caller_id_number",
    "destination_number",
    "context",
    "caller_id",
    "channel_name",
    "bridge_channel",
    "last_app",
    "last_arg",
    "start_stamp",
    "answer_stamp",
    "end_stamp",
    "duration",
    "billsec",
    "hangup_cause",
    "amaflags",
    "uuid",
    "userfield",
]


def _recording_link(config, uuid, destination_number):
    """Public recording URL for a CDR row, or None when no file backs it.

    FreeSWITCH names recordings <uuid>_<destination>.wav for internal
    calls and <uuid>_pstn.wav / <uuid>_ai_agent.wav for PSTN and AI
    agent calls, so a fixed name pattern would link 404s for two of the
    three shapes. A candidate counts only when it sits directly inside
    config.recordings_dir: lexists sees dangling names without following
    them, islink keeps symlinked names (pointing anywhere) from becoming
    links, and isfile requires a regular file. No match returns None,
    which leaves the recording key unset so the UI shows no link
    instead of a 404.
    """
    directory = config.recordings_dir
    if not directory:
        return None
    for name in (
        f"{uuid}_{destination_number}.wav",
        f"{uuid}_pstn.wav",
        f"{uuid}_ai_agent.wav",
    ):
        candidate = os.path.join(directory, name)
        if os.path.lexists(candidate) and not os.path.islink(candidate) and os.path.isfile(candidate):
            return config.recording_url_prefix + name
    return None


def read_cdr_rows(config, limit, number_filter=None, since=None, offset=0, accountcode=None):
    """Parse Master.csv (either template shape) newest-first.

    number_filter, since and accountcode are applied BEFORE the limit and
    offset, so "last 50" is the 50 most recent matching rows and paging
    walks backwards in time. Rows with equal start stamps keep the
    later-written row first (the file is append-ordered). offset skips
    matched rows after the ordering, so callers can page past the
    READ_LIMIT_MAX clamp. Returns (rows, has_more); has_more says
    whether another matched row exists past the page.
    """
    matched = []
    try:
        with open(config.cdr_file, encoding="utf-8", errors="replace", newline="") as fh:
            raw = list(csv.reader(fh))
    except FileNotFoundError:
        return [], False
    for line in raw:
        if not line or len(line) < 10:
            continue
        # Normalize the observed template quirks: the compiled-in fallback
        # terminates fields with ";" and the upstream sql/snom templates
        # emit `, "${accountcode}"` with a space after the comma — without
        # stripping both, the accountcode never matches and per-extension
        # history comes back empty (paid for in the operator suite).
        line = [field.strip().strip('"').rstrip(";").strip('"').strip() for field in line]
        if len(line) == len(CDR_FIELDS_13):
            shape = dict(zip(CDR_FIELDS_13, line))
        elif len(line) == len(CDR_FIELDS_18):
            shape = dict(zip(CDR_FIELDS_18, line))
        else:
            continue
        row = {
            "caller_id_number": shape.get("caller_id_number", ""),
            "destination_number": shape.get("destination_number", ""),
            "context": shape.get("context", ""),
            "start": shape.get("start_stamp", ""),
            "answer": shape.get("answer_stamp", ""),
            "end": shape.get("end_stamp", ""),
            "duration": _to_int(shape.get("duration")),
            "billsec": _to_int(shape.get("billsec")),
            "hangup_cause": shape.get("hangup_cause", ""),
            "uuid": shape.get("uuid", ""),
            "accountcode": shape.get("accountcode", ""),
        }
        if number_filter and not (
            number_filter in row["caller_id_number"]
            or number_filter in row["destination_number"]
            or number_filter in row["accountcode"]
        ):
            continue
        if accountcode is not None and row["accountcode"] != accountcode:
            continue
        if since and row["start"] and row["start"] < since:
            continue
        if row["uuid"] and row["destination_number"]:
            recording = _recording_link(config, row["uuid"], row["destination_number"])
            if recording is not None:
                row["recording"] = recording
        matched.append(row)
    # reverse the ascending stable sort: equal start stamps keep the
    # later-written row (further down the append-ordered file) first
    matched.sort(key=lambda row: row["start"])
    matched.reverse()
    page = matched[offset : offset + limit]
    return page, len(matched) > offset + limit


def _csv_cell(value):
    """Neutralise spreadsheet formula injection: a cell that starts with
    =, +, -, @, a tab or a carriage return (after optional leading
    whitespace) gets a leading apostrophe."""
    text = str(value)
    if text.lstrip()[:1] in ("=", "+", "-", "@", "\t", "\r"):
        return "'" + text
    return text


def _to_int(value):
    try:
        return int(value or 0)
    except ValueError:
        return 0


def voicemail_rows(config, ext):
    """Message rows for one mailbox, newest first (read-only DB open)."""
    if not os.path.exists(config.voicemail_db):
        raise RuntimeError("voicemail database not present yet")
    conn = sqlite3.connect(f"file:{config.voicemail_db}?mode=ro", uri=True, timeout=5)
    try:
        cur = conn.execute(
            "select created_epoch, read_epoch, uuid, cid_name, cid_number,"
            " file_path, message_len, read_flags from voicemail_msgs"
            # mod_voicemail stores the default folder lowercase ("inbox",
            # mod_voicemail.c myfolder default); compare case-insensitively
            # so a folder-naming change on the FS side cannot silently
            # empty every mailbox view again.
            " where username = ? and lower(in_folder) = 'inbox'"
            " order by created_epoch desc",
            (ext,),
        )
        rows = [
            {
                "created": r[0],
                "read": bool(r[1]),
                "uuid": r[2],
                "cid_name": r[3],
                "cid_number": r[4],
                "file_path": r[5],
                "seconds": r[6],
                "read_flags": r[7],
            }
            for r in cur.fetchall()
        ]
    finally:
        conn.close()
    return rows


def voicemail_db_probe(config, ):
    """Cheap reachability probe for the voicemail database."""
    if not os.path.exists(config.voicemail_db):
        return {"ok": False, "error": "voicemail database not present"}
    try:
        conn = sqlite3.connect(f"file:{config.voicemail_db}?mode=ro", uri=True, timeout=2)
        try:
            conn.execute("select 1 from voicemail_msgs limit 1").fetchall()
        finally:
            conn.close()
    except sqlite3.Error:
        return {"ok": False, "error": "voicemail database probe failed"}
    return {"ok": True}


def _sms_party(value):
    """Flatten one Telnyx party field: dict {phone_number}, or a plain
    string (the WhatsApp/Meta envelope echoes `to` as a string)."""
    if isinstance(value, dict):
        return str(value.get("phone_number", ""))
    return str(value) if value else ""


def _sms_entry_from_event(item):
    """Flatten one bridge JSONL envelope row (the shape
    modules/telephony/telnyx-webhooks.py appends): {received_at, remote,
    body: {data: {event_type, payload}}}. Only message.received events
    are messages; everything else (status events, echoes) is not a row
    for the message store. Returns None for non-message rows."""
    data = item.get("body") if isinstance(item.get("body"), dict) else {}
    data = data.get("data") if isinstance(data, dict) else {}
    if not isinstance(data, dict) or data.get("event_type") != "message.received":
        return None
    payload = data.get("payload")
    if not isinstance(payload, dict):
        return None
    text = payload.get("text")
    if not isinstance(text, str):
        meta_body = payload.get("body")
        text = meta_body.get("text", {}).get("body", "") if isinstance(meta_body, dict) else ""
    to_field = payload.get("to")
    if isinstance(to_field, list):
        to = _sms_party(to_field[0]) if to_field else ""
    else:
        to = _sms_party(to_field)
    channel = str(payload.get("type") or "SMS").upper()
    return {
        "received_at": item.get("received_at", ""),
        "from": _sms_party(payload.get("from")),
        "to": to,
        "body": text,
        "channel": channel,
    }


def parse_sms(config, limit):
    if not config.sms_store:
        return []
    try:
        with open(config.sms_store, encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except FileNotFoundError:
        return []
    messages = []
    for line in reversed(lines):
        line = line.strip()
        if not line:
            continue
        try:
            item = json.loads(line)
        except ValueError:
            continue
        if not isinstance(item, dict):
            # a scalar/array line (partial write, manual edit) is not a
            # message row; skipping keeps the endpoint off the 500 path
            continue
        if isinstance(item.get("body"), dict) and "data" in item["body"]:
            entry = _sms_entry_from_event(item)
            if entry is None:
                continue
            messages.append(entry)
        else:
            # Legacy flat rows (written by the SMS-era receiver, kept for
            # stores that predate the bridge envelope): pass through with
            # a normalized channel.
            entry = {
                "received_at": item.get("received_at", ""),
                "from": item.get("from", ""),
                "to": item.get("to", ""),
                "body": item.get("body", ""),
                "channel": str(item.get("type") or "SMS").upper(),
            }
            messages.append(entry)
        if len(messages) >= limit:
            break
    return messages


def health_report(config, ):
    report = {"ok": True, "checks": {}}

    def check(name, fn):
        try:
            report["checks"][name] = fn()
        except Exception:  # noqa: BLE001 - every probe is best-effort
            report["checks"][name] = {"state": "unavailable", "error": "probe failed"}

    def sofia_status():
        out = config.fs_cli_cmd("sofia status", timeout=8)
        profiles = {}
        for line in out.splitlines()[2:]:
            parts = line.split()
            if len(parts) >= 4 and parts[1] == "profile":
                profiles[parts[0]] = parts[3].split()[0]
        degraded = {n: s for n, s in profiles.items() if s != "RUNNING"}
        return {
            "state": "ok" if profiles and not degraded else "degraded",
            "profiles": profiles,
        }

    def gateways():
        out = config.fs_cli_cmd("sofia status", timeout=8)
        names = [line.split()[0] for line in out.splitlines() if " gateway " in line]
        states = {}
        for name in names:
            gw_out = config.fs_cli_cmd(f"sofia status gateway {name}", timeout=8)
            match = re.search(r"State:\s+(\S+)", gw_out)
            states[name] = match.group(1) if match else "UNKNOWN"
        bad = {n: s for n, s in states.items() if s not in ("REGED", "NOREG")}
        return {
            "state": "ok" if states and not bad else ("degraded" if bad else "empty"),
            "gateways": states,
        }

    def units():
        states = {}
        for unit in config.units:
            proc = subprocess.run(  # nosec B603, B607 - fixed argv, no shell; systemctl resolves from the hardened unit's PATH
                ["systemctl", "is-active", unit],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            states[unit] = proc.stdout.strip() or "unknown"
        bad = {n: s for n, s in states.items() if s != "active"}
        return {"state": "ok" if not bad else "degraded", "units": states}

    def cert():
        if not config.tls_cert_file or not os.path.exists(config.tls_cert_file):
            return {"state": "unavailable"}
        proc = subprocess.run(  # nosec B603, B607 - fixed argv, no shell; openssl resolves from the hardened unit's PATH
            ["openssl", "x509", "-enddate", "-noout", "-in", config.tls_cert_file],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if proc.returncode != 0:
            return {"state": "unavailable"}
        _, _, value = proc.stdout.strip().partition("=")
        return {"state": "ok", "not_after": value}

    check("sofia_profiles", sofia_status)
    check("gateways", gateways)
    check("units", units)
    check("certificate", cert)
    # The headline derives from the cards, so a card that reads degraded
    # can never sit under an ok headline. A host with no gateway configured
    # is not degraded ("empty"); the certificate card is advisory.
    healthy_states = {"sofia_profiles": ("ok",), "gateways": ("ok", "empty"), "units": ("ok",)}
    for name, allowed in healthy_states.items():
        card = report["checks"].get(name)
        state = card.get("state") if isinstance(card, dict) else None
        if state not in allowed:
            report["ok"] = False
    return report
