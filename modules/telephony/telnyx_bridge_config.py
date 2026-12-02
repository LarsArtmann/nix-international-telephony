"""The bridge's settings: every environment-derived constant and table."""

import base64
import datetime
import errno
import hashlib
import hmac
import http.client
import ipaddress
import io
import json
import os
import re
import secrets
import select
import socket
import ssl
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
from email.parser import BytesParser
from email.policy import default as email_policy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path




LOG_FILE = Path("/var/lib/telnyx-webhooks/inbound.jsonl")
# systemd exposes LoadCredential files at /run/credentials/<unit>.service/
# and exports $CREDENTIALS_DIRECTORY pointing there — that is the variable
# systemd has always exported (since v244). $CREDENTIALS_DIR was never a
# systemd variable; it stays accepted only for explicit overrides. The
# unit-named directory includes the ".service" suffix, easy to miss.
CREDENTIALS_DIR = Path(
    os.environ.get("CREDENTIALS_DIRECTORY")
    or os.environ.get("CREDENTIALS_DIR")
    or "/run/credentials/telnyx-webhooks.service"
)

BIND = ("127.0.0.1", int(os.environ.get("PORT", "8069")))
WEBPHONE_URL = os.environ.get("WEBPHONE_URL", "http://127.0.0.1:8080").rstrip("/")
SMS_TO_EXTENSION = os.environ.get("SMS_TO_EXTENSION", "1000")
FROM_NUMBER = os.environ.get("FROM_NUMBER", "")
PUBLIC_BASE_URL = os.environ.get("PUBLIC_BASE_URL", "http://127.0.0.1").rstrip("/")
MEDIA_DIR = Path(os.environ.get("MEDIA_DIR", "/var/lib/telnyx-webhooks/media"))
# API base is env-overridable so an in-VM stub Telnyx (tests/messaging.nix)
# can exercise the REAL outbound wiring; production keeps the real host.
TELNYX_API_BASE = os.environ.get("TELNYX_API_BASE", "https://api.telnyx.com/v2")
TELNYX_MESSAGES_API = TELNYX_API_BASE + "/messages"
TELNYX_WHATSAPP_API = TELNYX_API_BASE + "/messages/whatsapp"
TELNYX_FAXES_API = TELNYX_API_BASE + "/faxes"
WHATSAPP_FROM = os.environ.get("WHATSAPP_FROM", "")
# Every WhatsApp-registered From (the module's whatsapp.dids); the
# legacy single WHATSAPP_FROM stays the one-element shape.
WHATSAPP_FROMS = tuple(
    dict.fromkeys(number for number in [WHATSAPP_FROM] + os.environ.get("WHATSAPP_FROMS", "").split(",") if number)
)
# Destination calling code -> From ("+49=+4969…", comma-joined env).
WHATSAPP_FROM_BY_COUNTRY = {}
for rule in os.environ.get("WHATSAPP_FROM_BY_COUNTRY", "").split(","):
    code, sep, from_number = rule.partition("=")
    if sep and code.startswith("+") and from_number in WHATSAPP_FROMS:
        WHATSAPP_FROM_BY_COUNTRY[code] = from_number
# Thread memory: a customer's 24-hour window is bound to the number
# they wrote TO, so their thread replies from exactly that number. The
# last inbound per sender wins; a restart falls back to the country
# rule (documented, honest — the carrier refuses a From outside a
# window rather than misdelivering).
WHATSAPP_THREAD_FROMS = {}
WHATSAPP_THREAD_FROMS_MAX = 5000
FAX_CONNECTION_ID = os.environ.get("FAX_CONNECTION_ID", "")
FAX_FROM_NUMBER = os.environ.get("FAX_FROM_NUMBER", "")
WHATSAPP_CHANNEL = "whatsapp"
# Thread-key tag both directions: webphone's dialable sanitizer keeps
# letters (mnemonics) and strips the colon, so 'whatsapp:+49…' and the
# tagged inbound sender both collapse to 'whatsapp+49…' — one thread.
WHATSAPP_TAG = "whatsapp+"
WHATSAPP_ADDRESS_RE = re.compile(r"\+[0-9]{6,15}")
WHATSAPP_MAX_TEXT_BYTES = 4096
WHATSAPP_MAX_CAPTION_BYTES = 1024
# Inbound WhatsApp media rides the Meta caps (video 16 MB) — Telnyx MMS
# stays at MAX_MEDIA_BYTES. The webphone hook accepts a 40 MiB body, so
# one 16 MiB medium survives the base64 inflation (~22 MiB) end to end.
WHATSAPP_MAX_INBOUND_MEDIA_BYTES = 16 << 20
# WhatsApp media kinds by (sniffed or declared) mime: (type, caption
# allowed). Mimes the MMS set carries but WhatsApp has no native kind
# for (gif, tiff, vcard, mov, …) ride as documents — WhatsApp documents
# accept arbitrary files and keep the filename.
WHATSAPP_MEDIA_KINDS = {
    "image/jpeg": ("image", True),
    "image/png": ("image", True),
    "video/mp4": ("video", True),
    "application/pdf": ("document", True),
    "audio/mpeg": ("audio", False),
    "audio/ogg": ("audio", False),
    "audio/amr": ("audio", False),
}

MAX_BODY = 1 << 20  # Telnyx webhook bodies
MAX_GATEWAY_BODY = 8 << 20  # webphone multipart (text + attachments)
MAX_MEDIA_BYTES = 5 << 20  # inbound MMS media fetch cap
MAX_OUTBOUND_MEDIA_BYTES = 1 << 20  # Telnyx MMS total-attachment cap (600 KB safest)
MEDIA_TTL_SECONDS = 7 * 24 * 3600  # outbound media only has to outlive the send
MEDIA_NAME_RE = re.compile(r"[A-Za-z0-9_-]{16,64}\.[a-z0-9]{2,5}")
# Retries exist for IDEMPOTENT calls only (the webphone hook forwards).
# An SMS, WhatsApp or fax send is never repeated on a 5xx or a timeout:
# the peer may have accepted the first attempt, and a second attempt
# would deliver the customer's message twice.
HTTP_RETRIES = 1
TRANSPORT_ERRORS = (
    urllib.error.URLError,
    http.client.HTTPException,
    TimeoutError,
    OSError,
)
# A refused connection, a failed name lookup or an unreachable network
# are the only transport errors that PROVE no request byte reached the
# peer. Resets and timeouts can strike after the peer acted on the request.
NOTHING_SENT_ERRNOS = frozenset({errno.ECONNREFUSED, errno.EHOSTUNREACH, errno.ENETUNREACH})

# Inbound media: Telnyx supplies the URL inside a webhook, so nothing
# about it is trusted. https only, public addresses only, the certificate
# verified, redirects only to the same, and connect, TLS handshake,
# headers and body all under ONE total deadline: a socket timeout alone
# is per read, and a peer that dribbles one byte per timeout window
# would otherwise hold a thread for hours.
MEDIA_FETCH_CHUNK = 64 << 10
MEDIA_MAX_REDIRECTS = 3
REDIRECT_STATUSES = frozenset({301, 302, 303, 307, 308})
MEDIA_REQUEST_HEADERS = {
    "User-Agent": "telephony-bridge/1.0",
    "Accept-Encoding": "identity",
    "Connection": "close",
}
# fec0::/10: site-local before link-local existed, never routed, still answered on LANs.
SITE_LOCAL_PREFIX = ipaddress.ip_network("fec0::/10")
# RFC 6052's well-known prefix: the IPv4 it carries is what a NAT64 gateway dials.
NAT64_WELL_KNOWN_PREFIX = ipaddress.ip_network("64:ff9b::/96")
# Characters kept as-is when a media URL's path and query are re-quoted.
URL_SAFE_CHARACTERS = "/:?#[]@!$&'()*+,;=%~"
# A message carries few media; one fetch each, never more than this many.
MAX_INBOUND_MEDIA_FILES = 10
# An over-cap request is answered and then closed; this bounds how much
# of its unread body is drained first so the answer survives the close.
DRAIN_MAX_BYTES = 32 << 20
DRAIN_TIMEOUT_SECONDS = 2
# A body that is not JSON is logged as text, cut to this many bytes: the
# log feeds the operator's SMS tab and the text-agent tailer, and anyone
# who can reach the receiver can send non-JSON.
MAX_RAW_LOG_BYTES = 64 << 10


# Telnyx webhook signatures (see the module docstring).
SIGNATURE_HEADER = "telnyx-signature-ed25519"
TIMESTAMP_HEADER = "telnyx-timestamp"
SIGNATURE_TOLERANCE_SECONDS = 300
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


# The MMS types Telnyx accepts, mapped to the storage extension. The
# type is the part's declared Content-Type when honest, else
# magic-byte sniffing (sniff_mime) for octet-stream producers.
MMS_MEDIA_EXTENSIONS = {
    "image/jpeg": "jpg",
    "image/png": "png",
    "image/gif": "gif",
    "image/bmp": "bmp",
    "image/webp": "webp",
    "image/tiff": "tif",
    "video/mp4": "mp4",
    "video/3gpp": "3gp",
    "video/quicktime": "mov",
    "audio/mpeg": "mp3",
    "audio/wav": "wav",
    "audio/amr": "amr",
    "audio/ogg": "ogg",
    "text/vcard": "vcf",
    "application/pdf": "pdf",
}

TELEPHONE_STATUS_DELIVERED = "delivered"
TELEPHONE_STATUS_FAILED = {"delivery_failed", "failed"}

ACTIONABLE_KEY_MISSING = (
    "telnyx_api_key is not configured: create a Telnyx V2 API key at "
    "https://portal.telnyx.com/#/app/api-keys, write it to "
    "/var/lib/telephony-secrets/telnyx_api_key (owner, root, 0600), then "
    "run: systemctl restart telnyx-webhooks"
)

ACTIONABLE_KEY_MALFORMED = (
    "the telnyx_key credential holds characters a Telnyx V2 API key never "
    "contains (whitespace or non-ASCII, a copy-paste artifact?): create a "
    "key at https://portal.telnyx.com/#/app/api-keys, write it as a single "
    "line to the file behind services.telephony.messaging.telnyxApiKeyFile "
    "(owner, root, 0600), then run: systemctl restart telnyx-webhooks"
)


ACTIONABLE_SECRET_MISSING = (
    "webphone_secret credential is missing: write the shared gateway "
    "secret to /var/lib/telephony-secrets/webphone_gateway_secret "
    "(must equal WEBPHONE_GATEWAY__WEBHOOK_SECRET in webphone_env), then "
    "run: systemctl restart telnyx-webhooks"
)
ACTIONABLE_WHATSAPP_DISABLED = (
    "WhatsApp is not configured on this deployment: set services.telephony"
    ".messaging.whatsapp.enable = true and messaging.whatsapp.dids to a "
    "number registered for WhatsApp (Telnyx portal: Messaging -> WhatsApp, "
    "embedded signup with a Meta Business Manager account; verify the "
    "number by VOICE call — SMS codes often never arrive on virtual "
    "numbers), then redeploy"
)
ACTIONABLE_FAX_DISABLED = (
    "the fax lane is not configured on this deployment: set services."
    "telephony.messaging.fax.enable = true with messaging.fax.connectionId "
    "(the Telnyx connection to send with) and messaging.fax.from (an "
    "E.164 number, ideally the same number as the gateway's faxDid), "
    "then redeploy"
)
ACTIONABLE_OUTCOME_UNKNOWN = (
    "Telnyx did not confirm the send, so the message MAY already be on its "
    "way: check the thread for it before sending again"
)
