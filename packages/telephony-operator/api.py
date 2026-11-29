"""telephony-operator read-model API.

A stdlib-only HTTP service that renders PBX runtime state for two
consumers:

* the webphone's voicemail/history panels (/phone-api/... — authenticated
  per extension with the extension's own SIP credentials, verified
  through FreeSWITCH's directory), and
* the operator window (/api/... — basic-auth gated by nginx before the
  request ever reaches this service; loopback bind, proxied only).

It is a WINDOW, never an editor: the only state-changing operations
are deleting a voicemail message and flipping its read flag; both are
delegated to mod_voicemail's own vm_delete/vm_read APIs (DB row +
file removed by FreeSWITCH itself, MWI invalidated correctly).

Endpoints (all JSON unless noted):
  GET  /healthz                                   liveness + voicemail DB probe (no auth)
  GET  /api/health                                operator: profiles, gateways, units, cert
  GET  /api/cdr?limit&offset&number&since         operator: call detail records (paged)
  GET  /api/cdr.csv?number&since                  operator: CDR export (text/csv)
  GET  /api/sms?limit                             operator: SMS store (if configured)
  GET  /api/simulate?dest&when&var&ivr-input      operator: dialplan dry run
  GET  /phone-api/voicemail/<ext>/summary         extension: MWI badge counts
  GET  /phone-api/voicemail/<ext>/messages        extension: message list
  GET  /phone-api/voicemail/<ext>/messages/<uuid>/audio[?t=<tok>&e=<exp>]
                                                    extension: WAV stream (HTTP Range)
  POST /phone-api/voicemail/<ext>/messages/<uuid>/read    extension: mark read (vm_read)
  POST /phone-api/voicemail/<ext>/messages/<uuid>/unread  extension: mark unread (vm_read)
  DELETE /phone-api/voicemail/<ext>/messages/<uuid>  extension: delete via vm_delete
  GET  /phone-api/history?limit                   extension: own CDR history
"""

import argparse
import base64
import csv
import hashlib
import hmac
import io
import json
import os
import re
import socket
import sqlite3
import subprocess  # nosec B404 - every call site uses a fixed argv list, shell is never enabled
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

AUTH_CACHE_TTL = 300
# Brute-force damper for the phone API: per-extension failure counting.
# After AUTH_FAIL_LIMIT failures inside AUTH_FAIL_WINDOW the extension's
# auth is rejected (429) for AUTH_LOCK_SECONDS, even with correct
# credentials - a wrong-password storm must not become an offline
# guessing service. Operator endpoints are exempt (nginx basic auth
# fronts them before requests reach this process).
AUTH_FAIL_LIMIT = 5
AUTH_FAIL_WINDOW = 600
AUTH_LOCK_SECONDS = 900
READ_LIMIT_DEFAULT = 50
READ_LIMIT_MAX = 500
EXPORT_LIMIT_MAX = 5000
EXT_RE = re.compile(r"^[0-9]{2,7}$")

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


# Column order of the /api/cdr.csv export (same keys as the JSON rows).
CDR_EXPORT_FIELDS = [
    "start",
    "caller_id_number",
    "destination_number",
    "context",
    "duration",
    "billsec",
    "hangup_cause",
    "answer",
    "end",
    "uuid",
    "accountcode",
    "recording",
]


class EslError(RuntimeError):
    """Event socket failure: connection, authentication or protocol trouble,
    or the command's own refusal (FreeSWITCH's -ERR text is `reply` then)."""

    def __init__(self, message, reply=""):
        super().__init__(message)
        self.reply = reply


class EslClient:
    """Minimal FreeSWITCH event socket client, inbound mode.

    One short-lived TCP connection per api() call, mirroring the cost of
    the fs_cli process-per-call it replaces. The password travels inside
    the established session, never on a command line. Raised messages
    carry short fixed texts: no OS error detail and never the password.
    """

    def __init__(self, host, port, password, timeout):
        self.host = host
        self.port = port
        self.password = password
        self.timeout = timeout

    def _read_headers(self, sock):
        """Read one header block (terminated by a blank line). FreeSWITCH
        ends lines with \n; \r\n is tolerated. Byte-by-byte is fine: the
        block is tiny and bounded by the socket timeout."""
        data = bytearray()
        while not data.endswith(b"\n\n") and not data.endswith(b"\r\n\r\n"):
            chunk = sock.recv(1)
            if not chunk:
                raise EslError("event socket closed the connection early")
            data += chunk
            if len(data) > 65536:
                raise EslError("event socket header too large")
        headers = {}
        for raw_line in data.decode("utf-8", errors="replace").split("\n"):
            line = raw_line.strip("\r")
            if not line:
                continue
            name, _, value = line.partition(":")
            headers[name.strip()] = value.strip()
        return headers

    def api(self, command):
        try:
            with socket.create_connection((self.host, self.port), timeout=self.timeout) as sock:
                headers = self._read_headers(sock)
                if headers.get("Content-Type") != "auth/request":
                    raise EslError("event socket did not request authentication")
                sock.sendall(f"auth {self.password}\n\n".encode())
                headers = self._read_headers(sock)
                reply = headers.get("Reply-Text", "")
                if not reply.startswith("+OK"):
                    raise EslError(f"event socket refused authentication: {reply}")
                sock.sendall(f"api {command}\n\n".encode())
                headers = self._read_headers(sock)
                if headers.get("Content-Type") != "api/response":
                    raise EslError("event socket sent no api response")
                length_text = headers.get("Content-Length")
                if length_text is None or not length_text.isdigit():
                    raise EslError("event socket reply has no valid content length")
                length = int(length_text)
                body = bytearray()
                while len(body) < length:
                    chunk = sock.recv(min(65536, length - len(body)))
                    if not chunk:
                        raise EslError("event socket closed the connection early")
                    body += chunk
        except EslError:
            raise
        except TimeoutError as exc:
            # socket.timeout is an alias of TimeoutError on py3.10+
            raise EslError("event socket timed out") from exc
        except OSError as exc:
            raise EslError("event socket connection failed") from exc
        text = body.decode("utf-8", errors="replace")
        refusal = text.strip()[:200]
        if refusal.startswith(("-ERR", "-ERROR", "-USAGE")):
            raise EslError(f"event socket refused the command: {refusal}", reply=refusal)
        return text


def _normalise_url_prefix(value):
    """Force a single leading and trailing slash on a URL prefix.

    The prefix is glued to bare file names, so a missing trailing slash
    would fuse the two and a doubled one would emit "//" links.
    """
    stripped = value.strip().strip("/")
    return f"/{stripped}/" if stripped else "/"


class ApiConfig:
    def __init__(self, args):
        self.port = args.port
        self.domain = args.domain
        self.esl_password = None
        self.esl_password_file = args.esl_password_file
        self.esl_host = args.esl_host
        self.esl_port = args.esl_port
        self.stream_token_secret = None
        self.stream_token_secret_file = args.stream_token_secret_file
        self.cdr_file = args.cdr_file
        self.fs_root = args.fs_root
        self.recordings_dir = args.recordings_dir
        self.recording_url_prefix = _normalise_url_prefix(args.recording_url_prefix)
        self.voicemail_db = args.voicemail_db
        self.dialplan_dir = args.dialplan_dir
        self.sms_store = args.sms_store
        self.tls_cert_file = args.tls_cert_file
        self.units = [u for u in args.unit.split(",") if u]
        self._auth_cache = {}
        self._auth_lock = threading.Lock()
        # ext -> [failures, last_fail_monotonic, locked_until_monotonic]
        self._auth_fails: dict[str, list[float]] = {}

    def esl(self):
        if self.esl_password is None:
            with open(self.esl_password_file, encoding="utf-8") as fh:
                self.esl_password = fh.read().strip()
        return self.esl_password

    def stream_secret(self):
        """HMAC key for stream tokens.

        A dedicated secret file when given (the module always passes one);
        the ESL password only remains as the fallback for direct binary
        invocations without that wiring, so a leaked stream token never
        implies knowledge of the event-socket credential.
        """
        if self.stream_token_secret_file is None:
            return self.esl()
        if self.stream_token_secret is None:
            with open(self.stream_token_secret_file, encoding="utf-8") as fh:
                self.stream_token_secret = fh.read().strip()
        return self.stream_token_secret

    def fs_cli_cmd(self, command, timeout=10):
        """Run an event socket API command; return the reply or raise EslError."""
        client = EslClient(self.esl_host, self.esl_port, self.esl(), timeout=timeout)
        return client.api(command)

    def check_extension_auth(self, ext, password):
        """Verify an extension/password pair against the directory via ESL.

        The password compared is the SAME secret the webphone already
        holds (SIP registration credential); nothing new is minted.
        """
        key = hashlib.sha256(f"{ext}:{password}".encode()).hexdigest()
        now = time.monotonic()
        with self._auth_lock:
            cached = self._auth_cache.get(key)
            if cached and cached > now:
                return True
            self._auth_cache.pop(key, None)
        try:
            actual = self.fs_cli_cmd(f"user_data {ext}@{self.domain} param password").strip()
        except EslError:
            return False
        # compare_digest on str raises TypeError for non-ASCII input;
        # compare the UTF-8 bytes so such a password is just a mismatch
        # (a failed attempt in the damper) instead of a 500.
        if not actual or not hmac.compare_digest(actual.encode("utf-8"), password.encode("utf-8")):
            return False
        with self._auth_lock:
            self._auth_cache[key] = now + AUTH_CACHE_TTL
        return True

    def auth_gate(self, ext, password):
        """Password check behind the brute-force damper.

        Returns (ok, retry_after_seconds). A lockout wins over the
        success cache: even cached-correct credentials are rejected
        while the extension is locked.
        """
        now = time.monotonic()
        with self._auth_lock:
            fails = self._auth_fails.get(ext)
            if fails and fails[2] > now:
                return False, int(fails[2] - now) + 1
        if self.check_extension_auth(ext, password):
            with self._auth_lock:
                self._auth_fails.pop(ext, None)
            return True, 0
        with self._auth_lock:
            fails = self._auth_fails.get(ext)
            in_window = fails and now - fails[1] < AUTH_FAIL_WINDOW
            count = fails[0] + 1 if in_window else 1
            if count >= AUTH_FAIL_LIMIT:
                self._auth_fails[ext] = [0, now, now + AUTH_LOCK_SECONDS]
                return False, AUTH_LOCK_SECONDS
            self._auth_fails[ext] = [count, now, 0.0]
        return False, 0

    def stream_token(self, ext, uuid, expiry):
        msg = f"{ext}:{uuid}:{expiry}".encode()
        return hmac.new(self.stream_secret().encode(), msg, hashlib.sha256).hexdigest()[:32]


CONFIG = None  # set in main()
OIDC = None  # OidcSessionManager when OIDC_ISSUER is configured; set in main()
OPERATOR_WEBROOT = None  # webroot dir to serve directly when OIDC owns the surface
OPERATOR_URL_PREFIX = "/operator"  # public mount prefix; set in main()


def _load_oidc():
    """Build the OIDC session manager from the environment, or None when
    OIDC_ISSUER is unset (the surface stays edge-authed, exactly as
    before this layer existed). A PARTIAL config is a boot FATAL, never
    a silent half-protected surface."""
    issuer = os.environ.get("OIDC_ISSUER")
    if not issuer:
        return None
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from oidc_session import OidcSessionManager

    missing = [
        name
        for name in (
            "OIDC_CLIENT_ID",
            "OIDC_CLIENT_SECRET_FILE",
            "SESSION_SECRET_FILE",
            "OIDC_REDIRECT_URL",
        )
        if not os.environ.get(name)
    ]
    if missing:
        raise SystemExit(f"FATAL: operator OIDC configured but missing env: {', '.join(missing)}")
    return OidcSessionManager(
        issuer_url=issuer,
        client_id=os.environ["OIDC_CLIENT_ID"],
        client_secret_file=os.environ["OIDC_CLIENT_SECRET_FILE"],
        session_secret_file=os.environ["SESSION_SECRET_FILE"],
        redirect_url=os.environ["OIDC_REDIRECT_URL"],
        required_group=os.environ.get("OIDC_REQUIRED_GROUP") or None,
        cookie_name=os.environ.get("SESSION_COOKIE_NAME", "operator_session"),
    )


def _sso_error_page(code, login_path):
    return (
        '<!doctype html><meta charset="utf-8">'
        "<title>Sign-in failed</title><h1>Sign-in failed</h1>"
        f"<p>reason: <code>sso_error={code}</code></p>"
        f'<p><a href="{login_path}">Try again</a></p>'
    ).encode()


def parse_basic_auth(header):
    if not header or not header.startswith("Basic "):
        return None
    try:
        decoded = base64.b64decode(header[6:].strip()).decode("utf-8")
        user, _, password = decoded.partition(":")
    except (ValueError, UnicodeDecodeError):
        return None
    return user, password


def _recording_link(uuid, destination_number):
    """Public recording URL for a CDR row, or None when no file backs it.

    FreeSWITCH names recordings <uuid>_<destination>.wav for internal
    calls and <uuid>_pstn.wav / <uuid>_ai_agent.wav for PSTN and AI
    agent calls, so a fixed name pattern would link 404s for two of the
    three shapes. A candidate counts only when it sits directly inside
    CONFIG.recordings_dir: lexists sees dangling names without following
    them, islink keeps symlinked names (pointing anywhere) from becoming
    links, and isfile requires a regular file. No match returns None,
    which leaves the recording key unset so the UI shows no link
    instead of a 404.
    """
    directory = CONFIG.recordings_dir
    if not directory:
        return None
    for name in (
        f"{uuid}_{destination_number}.wav",
        f"{uuid}_pstn.wav",
        f"{uuid}_ai_agent.wav",
    ):
        candidate = os.path.join(directory, name)
        if os.path.lexists(candidate) and not os.path.islink(candidate) and os.path.isfile(candidate):
            return CONFIG.recording_url_prefix + name
    return None


def read_cdr_rows(limit, number_filter=None, since=None, offset=0, accountcode=None):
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
        with open(CONFIG.cdr_file, encoding="utf-8", errors="replace", newline="") as fh:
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
            recording = _recording_link(row["uuid"], row["destination_number"])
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


def voicemail_rows(ext):
    """Message rows for one mailbox, newest first (read-only DB open)."""
    if not os.path.exists(CONFIG.voicemail_db):
        raise RuntimeError("voicemail database not present yet")
    conn = sqlite3.connect(f"file:{CONFIG.voicemail_db}?mode=ro", uri=True, timeout=5)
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


def voicemail_db_probe():
    """Cheap reachability probe for the voicemail database."""
    if not os.path.exists(CONFIG.voicemail_db):
        return {"ok": False, "error": "voicemail database not present"}
    try:
        conn = sqlite3.connect(f"file:{CONFIG.voicemail_db}?mode=ro", uri=True, timeout=2)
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


def parse_sms(limit):
    if not CONFIG.sms_store:
        return []
    try:
        with open(CONFIG.sms_store, encoding="utf-8", errors="replace") as fh:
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


def health_report():
    report = {"ok": True, "checks": {}}

    def check(name, fn):
        try:
            report["checks"][name] = fn()
        except Exception:  # noqa: BLE001 - every probe is best-effort
            report["checks"][name] = {"state": "unavailable", "error": "probe failed"}

    def sofia_status():
        out = CONFIG.fs_cli_cmd("sofia status", timeout=8)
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
        out = CONFIG.fs_cli_cmd("sofia status", timeout=8)
        names = [line.split()[0] for line in out.splitlines() if " gateway " in line]
        states = {}
        for name in names:
            gw_out = CONFIG.fs_cli_cmd(f"sofia status gateway {name}", timeout=8)
            match = re.search(r"State:\s+(\S+)", gw_out)
            states[name] = match.group(1) if match else "UNKNOWN"
        bad = {n: s for n, s in states.items() if s not in ("REGED", "NOREG")}
        return {
            "state": "ok" if states and not bad else ("degraded" if bad else "empty"),
            "gateways": states,
        }

    def units():
        states = {}
        for unit in CONFIG.units:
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
        if not CONFIG.tls_cert_file or not os.path.exists(CONFIG.tls_cert_file):
            return {"state": "unavailable"}
        proc = subprocess.run(  # nosec B603, B607 - fixed argv, no shell; openssl resolves from the hardened unit's PATH
            ["openssl", "x509", "-enddate", "-noout", "-in", CONFIG.tls_cert_file],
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


class Handler(BaseHTTPRequestHandler):
    server_version = "telephony-operator/0.1"

    def log_message(self, fmt, *args):
        print(f"{self.client_address[0]} {fmt % args}", flush=True)

    def log_request(self, code="-", size="-"):
        # access log: path only; the query string can carry stream tokens,
        # OIDC authorization codes and session-adjacent secrets
        path = self.path
        if "?" in path:
            path = path.split("?", 1)[0] + "?<redacted>"
        self.log_message('"%s" %s %s', path, str(code), str(size))

    def send_response(self, code, message=None):
        super().send_response(code, message)
        # once here: every response of this handler (static, api, errors)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")

    def send_json(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def send_file(self, path, content_type):
        """Serve a file with single-range HTTP Range support (browser
        seek). Multi-range requests are answered in full (a valid RFC
        7233 choice)."""
        try:
            size = os.path.getsize(path)
        except OSError as exc:
            print(f"send_file stat failed: {path!r}: {exc!r}", flush=True)
            self.send_json(404, {"error": "audio not found"})
            return
        start, end = 0, size - 1
        partial = False
        range_header = (self.headers.get("Range") or "").strip()
        match = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header) if "," not in range_header else None
        if match and (match.group(1) or match.group(2)):
            first, last = match.group(1), match.group(2)
            if not first:  # suffix range: the final N bytes
                length = _to_int(last)
                if length <= 0 or size == 0:
                    self.range_unsatisfiable(size)
                    return
                start, end = max(0, size - length), size - 1
            else:
                start = _to_int(first)
                end = min(_to_int(last) if last else size - 1, size - 1)
                if start >= size or start > end:
                    self.range_unsatisfiable(size)
                    return
            partial = True
        try:
            with open(path, "rb") as fh:
                if partial:
                    fh.seek(start)
                    data = fh.read(end - start + 1)
                else:
                    data = fh.read()
        except (FileNotFoundError, PermissionError) as exc:
            print(f"send_file failed: {path!r}: {exc!r}", flush=True)
            self.send_json(404, {"error": "audio not found"})
            return
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Accept-Ranges", "bytes")
        if partial:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Cache-Control", "private, max-age=3600")
        self.end_headers()
        self.wfile.write(data)

    def range_unsatisfiable(self, size):
        self.send_response(416)
        self.send_header("Content-Range", f"bytes */{size}")
        self.send_header("Content-Type", "application/json")
        body = b'{"error": "range not satisfiable"}'
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_csv(self, filename, rows, fields):
        buf = io.StringIO()
        writer = csv.writer(buf)
        writer.writerow(fields)
        for row in rows:
            writer.writerow([_csv_cell(row.get(field, "")) for field in fields])
        body = buf.getvalue().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/csv; charset=utf-8")
        self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    # --- auth helpers -----------------------------------------------------

    def send_redirect(self, location, cookies=()):
        self.send_response(302)
        self.send_header("Location", location)
        for cookie in cookies:
            self.send_header("Set-Cookie", cookie)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def auth_result(self):
        """(ext, None) on success; (None, (kind, retry_after)) on failure."""
        auth = parse_basic_auth(self.headers.get("Authorization"))
        if not auth:
            return None, ("unauthorized", 0)
        ext, password = auth
        if not EXT_RE.match(ext):
            return None, ("unauthorized", 0)
        ok, retry_after = CONFIG.auth_gate(ext, password)
        if ok:
            return ext, None
        if retry_after:
            return None, ("locked", retry_after)
        return None, ("unauthorized", 0)

    def reject_auth(self, failure):
        kind, retry_after = failure
        if kind == "locked":
            self.locked(retry_after)
        else:
            self.unauthorized()

    def token_admitted(self, ext, uuid, query):
        token = (query.get("t") or [""])[0]
        expiry = _to_int((query.get("e") or ["0"])[0])
        if not token or expiry < time.time():
            return False
        expected = CONFIG.stream_token(ext, uuid, expiry)
        return hmac.compare_digest(expected, token)

    # --- routing ----------------------------------------------------------

    def do_GET(self):
        try:
            self.route_get()
        except Exception:  # noqa: BLE001 - one answer per request
            traceback.print_exc()
            self.send_json(500, {"error": "internal error"})

    def do_DELETE(self):
        try:
            self.route_delete()
        except Exception:  # noqa: BLE001
            traceback.print_exc()
            self.send_json(500, {"error": "internal error"})

    def do_POST(self):
        try:
            self.route_post()
        except Exception:  # noqa: BLE001
            traceback.print_exc()
            self.send_json(500, {"error": "internal error"})

    def route_get(self):
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)

        if path == "/healthz":
            if CONFIG is None:
                # the config loads a file at boot; until it lands the
                # service is starting, not broken
                self.send_json(503, {"status": "starting"})
                return
            db = voicemail_db_probe()
            self.send_json(
                200 if db["ok"] else 503,
                {"ok": db["ok"], "checks": {"voicemail_db": db}},
            )
            return

        # --- native-OAuth surface (authMode "oidc"): the app owns the
        # login; nginx is a dumb proxy. Every leg below except the oidc
        # routes themselves is session-gated; /api/* answers 401 JSON
        # (the UI's fetch()) while pages redirect into the dance.
        if OIDC is not None:
            login_path = f"{OPERATOR_URL_PREFIX}/oidc/login"
            if path == "/oidc/login":
                url, cookies = OIDC.login_redirect()
                self.send_redirect(url, cookies)
                return
            if path == "/oidc/callback":
                result = OIDC.handle_callback(parsed.query, self.headers.get("Cookie"))
                if result.error:
                    body = _sso_error_page(result.error, login_path)
                    self.send_response(403)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_redirect(f"{OPERATOR_URL_PREFIX}/", [result.session_cookie])
                return
            if path == "/oidc/logout":
                self.send_redirect(login_path, OIDC.logout_cookies())
                return
            if path.startswith("/api/"):
                if OIDC.identity(self.headers.get("Cookie")) is None:
                    self.send_json(
                        401,
                        {"error": "unauthenticated", "sso_error": "unauthenticated"},
                    )
                    return
            elif OPERATOR_WEBROOT is not None:
                static = {
                    "/operator.css": ("operator.css", "text/css"),
                    "/operator.js": ("operator.js", "application/javascript"),
                }
                if path == "/":
                    if OIDC.identity(self.headers.get("Cookie")) is None:
                        self.send_redirect(login_path)
                        return
                    try:
                        with open(os.path.join(OPERATOR_WEBROOT, "index.html"), "rb") as fh:
                            body = fh.read()
                    except OSError:
                        self.send_json(500, {"error": "webroot missing"})
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if path in static:
                    filename, ctype = static[path]
                    if OIDC.identity(self.headers.get("Cookie")) is None:
                        self.send_redirect(login_path)
                        return
                    try:
                        with open(os.path.join(OPERATOR_WEBROOT, filename), "rb") as fh:
                            body = fh.read()
                    except OSError:
                        self.send_json(404, {"error": "not found"})
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    self.wfile.write(body)
                    return

        if path == "/api/health":
            self.send_json(200, health_report())
            return

        if path == "/api/cdr":
            limit = min(
                _to_int((query.get("limit") or [READ_LIMIT_DEFAULT])[0]) or READ_LIMIT_DEFAULT,
                READ_LIMIT_MAX,
            )
            offset = max(0, _to_int((query.get("offset") or ["0"])[0]))
            rows, more = read_cdr_rows(
                limit,
                number_filter=(query.get("number") or [None])[0],
                since=(query.get("since") or [None])[0],
                offset=offset,
            )
            self.send_json(
                200,
                {"entries": rows, "offset": offset, "limit": limit, "more": more},
            )
            return

        if path == "/api/cdr.csv":
            rows, _more = read_cdr_rows(
                EXPORT_LIMIT_MAX,
                number_filter=(query.get("number") or [None])[0],
                since=(query.get("since") or [None])[0],
            )
            self.send_csv("cdr.csv", rows, CDR_EXPORT_FIELDS)
            return

        if path == "/api/sms":
            limit = min(
                _to_int((query.get("limit") or [READ_LIMIT_DEFAULT])[0]) or READ_LIMIT_DEFAULT,
                READ_LIMIT_MAX,
            )
            self.send_json(200, {"entries": parse_sms(limit)})
            return

        if path == "/api/simulate":
            self.api_simulate(query)
            return

        # Per-extension phone API.
        match = re.match(r"^/phone-api/voicemail/(\d+)(/.*)?$", path)
        if match:
            ext = match.group(1)
            rest = match.group(2) or ""
            authed, failure = self.auth_result()

            if rest in ("", "/") or rest == "/summary":
                if failure:
                    self.reject_auth(failure)
                    return
                if authed != ext:
                    self.unauthorized()
                    return
                rows = voicemail_rows(ext)
                self.send_json(
                    200,
                    {
                        "new": sum(1 for r in rows if not r["read"]),
                        "saved": sum(1 for r in rows if r["read"]),
                    },
                )
                return

            if rest == "/messages":
                if failure:
                    self.reject_auth(failure)
                    return
                if authed != ext:
                    self.unauthorized()
                    return
                rows = voicemail_rows(ext)
                expiry = int(time.time()) + 3600
                messages = []
                for row in rows:
                    messages.append(
                        {
                            "uuid": row["uuid"],
                            "created": row["created"],
                            "read": row["read"],
                            "cid_name": row["cid_name"],
                            "cid_number": row["cid_number"],
                            "seconds": row["seconds"],
                            "audio_url": f"/phone-api/voicemail/{ext}/messages/{row['uuid']}/audio"
                            f"?t={CONFIG.stream_token(ext, row['uuid'], expiry)}&e={expiry}",
                        }
                    )
                self.send_json(200, {"messages": messages})
                return

            audio = re.match(r"^/messages/([A-Za-z0-9_-]+)/audio$", rest)
            if audio:
                uuid = audio.group(1)
                basic_ok = failure is None and authed == ext
                if not basic_ok and not self.token_admitted(ext, uuid, query):
                    if failure:
                        self.reject_auth(failure)
                    else:
                        self.unauthorized()
                    return
                rows = voicemail_rows(ext)
                file_path = next((r["file_path"] for r in rows if r["uuid"] == uuid), None)
                if not file_path:
                    self.send_json(404, {"error": "no such message"})
                    return
                # The DB carries FreeSWITCH's view (/var/lib/freeswitch/...);
                # this service reads the same tree via its read-only bind.
                # Replace the DIRECTORY PREFIX only — consuming the trailing
                # slash glued fs_root to the remainder ("freeswitch-rostorage")
                # and 404'd every audio request (paid for in the operator suite).
                local = file_path.replace("/var/lib/freeswitch", CONFIG.fs_root, 1)
                if not os.path.abspath(local).startswith(CONFIG.fs_root):
                    self.send_json(404, {"error": "no such message"})
                    return
                self.send_file(local, "audio/wav")
                return

            self.send_json(404, {"error": "not found"})
            return

        if path == "/phone-api/history":
            authed, failure = self.auth_result()
            if failure:
                self.reject_auth(failure)
                return
            if not authed:
                self.unauthorized()
                return
            limit = min(
                _to_int((query.get("limit") or [READ_LIMIT_DEFAULT])[0]) or READ_LIMIT_DEFAULT,
                READ_LIMIT_MAX,
            )
            rows, _more = read_cdr_rows(limit, accountcode=authed)
            self.send_json(200, {"entries": rows})
            return

        self.send_json(404, {"error": "not found"})

    def api_simulate(self, query):
        dest = (query.get("dest") or [""])[0]
        if not dest or not re.match(r"^[0-9+*#]{1,20}$", dest):
            self.send_json(400, {"error": "dest must be a dialable number"})
            return
        when = (query.get("when") or [None])[0]
        variables = {
            "toll_allow": "domestic,local,international",
            **{k: v[0] for k, v in query.items() if k.startswith("var_")},
        }
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import dialplan_sim

        try:
            contexts = dialplan_sim.load_contexts_dir(CONFIG.dialplan_dir)
            result = dialplan_sim.simulate_from_query(
                contexts, dest, variables, when, (query.get("ivr-input") or [None])[0]
            )
        except dialplan_sim.SimulationInputError as exc:
            # Operator-fixable input (bad date, destination or context):
            # hand the simulator's message straight back as HTTP 400.
            self.send_json(400, {"error": str(exc)})
            return
        except Exception:  # noqa: BLE001 - surface the simulator failure as a fixed text
            traceback.print_exc()
            self.send_json(500, {"error": "simulation failed"})
            return
        self.send_json(200, result)

    def route_post(self):
        """Mark a voicemail message read/unread via mod_voicemail's vm_read
        (the API itself never writes FS state; the request body, if any,
        is ignored)."""
        parsed = urlparse(self.path)
        match = re.match(
            r"^/phone-api/voicemail/(\d+)/messages/([A-Za-z0-9_-]+)/(read|unread)$",
            parsed.path,
        )
        if not match:
            self.send_json(404, {"error": "not found"})
            return
        ext, uuid, state = match.groups()
        authed, failure = self.auth_result()
        if failure:
            self.reject_auth(failure)
            return
        if authed != ext:
            self.unauthorized()
            return
        # vm_read (like vm_delete) scopes its SQL by uuid only; make sure
        # the message really lives in THIS mailbox before delegating.
        if not any(r["uuid"] == uuid for r in voicemail_rows(ext)):
            self.send_json(404, {"error": "no such message"})
            return
        try:
            CONFIG.fs_cli_cmd(f"vm_read {ext}@{CONFIG.domain} {state} {uuid}", timeout=15)
        except EslError as error:
            if error.reply:
                # mod_voicemail refused this message: not found, not a fault
                self.send_json(404, {"error": error.reply})
                return
            traceback.print_exc()
            self.send_json(502, {"error": "voicemail update failed"})
            return
        rows = voicemail_rows(ext)
        self.send_json(
            200,
            {
                "uuid": uuid,
                "read": state == "read",
                "new": sum(1 for r in rows if not r["read"]),
                "saved": sum(1 for r in rows if r["read"]),
            },
        )

    def route_delete(self):
        parsed = urlparse(self.path)
        match = re.match(r"^/phone-api/voicemail/(\d+)/messages/([A-Za-z0-9_-]+)$", parsed.path)
        if not match:
            self.send_json(404, {"error": "not found"})
            return
        ext, uuid = match.groups()
        authed, failure = self.auth_result()
        if failure:
            self.reject_auth(failure)
            return
        if authed != ext:
            self.unauthorized()
            return
        # vm_delete deletes by uuid without scoping to the user (verified
        # in mod_voicemail.c: api_del_callback selects where uuid='…');
        # refuse to delegate anything that is not in this mailbox.
        if not any(r["uuid"] == uuid for r in voicemail_rows(ext)):
            self.send_json(404, {"error": "no such message"})
            return
        try:
            CONFIG.fs_cli_cmd(f"vm_delete {ext}@{CONFIG.domain} {uuid}", timeout=15)
        except EslError as error:
            if error.reply:
                self.send_json(404, {"error": error.reply})
                return
            traceback.print_exc()
            self.send_json(502, {"error": "voicemail delete failed"})
            return
        rows = voicemail_rows(ext)
        self.send_json(
            200,
            {
                "deleted": uuid,
                "new": sum(1 for r in rows if not r["read"]),
                "saved": sum(1 for r in rows if r["read"]),
            },
        )

    def unauthorized(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="pbx-phone-api"')
        self.send_header("Content-Type", "application/json")
        body = b'{"error": "unauthorized"}'
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def locked(self, retry_after):
        self.send_response(429)
        self.send_header("Retry-After", str(retry_after))
        self.send_header("Content-Type", "application/json")
        body = b'{"error": "too many failed logins; retry later"}'
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main(argv=None):
    parser = argparse.ArgumentParser(prog="telephony-operator-api")
    parser.add_argument("--port", type=int, default=8071)
    parser.add_argument("--domain", required=True)
    parser.add_argument("--esl-password-file", required=True)
    parser.add_argument(
        "--stream-token-secret-file",
        default=None,
        help="file with the dedicated HMAC secret for audio stream tokens (falls back to the ESL password when unset)",
    )
    parser.add_argument("--esl-host", default="127.0.0.1")
    parser.add_argument("--esl-port", type=int, default=8021)
    parser.add_argument("--cdr-file", required=True)
    parser.add_argument("--fs-root", default="/var/lib/freeswitch")
    parser.add_argument("--recordings-dir", default="/var/lib/telephony/recordings")
    parser.add_argument(
        "--recording-url-prefix",
        default="/recordings/",
        help="public URL prefix for recording links (normalised to one leading and trailing slash)",
    )
    parser.add_argument("--voicemail-db", required=True)
    parser.add_argument("--dialplan-dir", required=True)
    parser.add_argument("--sms-store", default=None)
    parser.add_argument("--tls-cert-file", default=None)
    parser.add_argument(
        "--unit",
        default="freeswitch.service,nginx.service",
        help="comma-separated units in the health view",
    )
    args = parser.parse_args(argv)

    global CONFIG
    CONFIG = ApiConfig(args)
    CONFIG.esl()

    global OIDC, OPERATOR_WEBROOT, OPERATOR_URL_PREFIX
    OIDC = _load_oidc()
    OPERATOR_WEBROOT = os.environ.get("OPERATOR_WEBROOT") or None
    OPERATOR_URL_PREFIX = os.environ.get("OPERATOR_URL_PREFIX", "/operator").rstrip("/")
    if OIDC is not None:
        print(
            f"telephony-operator-api: native OIDC login on (issuer {os.environ['OIDC_ISSUER']})",
            flush=True,
        )

    server = ThreadingHTTPServer(("127.0.0.1", CONFIG.port), Handler)
    print(f"telephony-operator-api listening on 127.0.0.1:{CONFIG.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
