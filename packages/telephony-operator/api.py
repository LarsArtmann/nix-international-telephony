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

# Siblings ship next to this file (see default.nix): the ESL client and
# the read-model bodies.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import operator_readmodel as _readmodel  # noqa: E402
from operator_esl import EslClient, EslError  # noqa: E402
from operator_readmodel import (  # noqa: E402
    CDR_FIELDS_13,
    CDR_FIELDS_18,
    _csv_cell,
)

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


# Read-model seam: the bodies live in operator_readmodel.py and take the
# config explicitly; these wrappers hand them the process's CONFIG at call
# time, so the Handler and the tests keep the module-level names.


def _recording_link(uuid, destination_number):
    return _readmodel._recording_link(CONFIG, uuid, destination_number)


def read_cdr_rows(limit, number_filter=None, since=None, offset=0, accountcode=None):
    """Parse Master.csv (either template shape) newest-first; see
    operator_readmodel.read_cdr_rows for the contract."""
    return _readmodel.read_cdr_rows(CONFIG, limit, number_filter, since, offset, accountcode)


def voicemail_rows(ext):
    """Message rows for one mailbox, newest first (read-only DB open)."""
    return _readmodel.voicemail_rows(CONFIG, ext)


def voicemail_db_probe():
    """Cheap reachability probe for the voicemail database."""
    return _readmodel.voicemail_db_probe(CONFIG)


def parse_sms(limit):
    return _readmodel.parse_sms(CONFIG, limit)


def health_report():
    return _readmodel.health_report(CONFIG)


def parse_basic_auth(header):
    if not header or not header.startswith("Basic "):
        return None
    try:
        decoded = base64.b64decode(header[6:].strip()).decode("utf-8")
        user, _, password = decoded.partition(":")
    except (ValueError, UnicodeDecodeError):
        return None
    return user, password

def _to_int(value):
    try:
        return int(value or 0)
    except ValueError:
        return 0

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
