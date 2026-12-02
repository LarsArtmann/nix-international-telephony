"""Credentials, bearer secrets and the Ed25519 webhook-signature check."""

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

from telnyx_bridge_config import ACTIONABLE_KEY_MALFORMED, ACTIONABLE_KEY_MISSING, CREDENTIALS_DIR, ED25519_SPKI_PREFIX, SIGNATURE_HEADER, SIGNATURE_TOLERANCE_SECONDS, TIMESTAMP_HEADER




def credential(name):
    """A LoadCredential file as one stripped line; None when absent or unreadable.

    A UTF-8 byte-order mark (what Windows editors prepend) is dropped and
    undecodable bytes become U+FFFD, so a damaged secret fails to match
    instead of crashing the request that needed it.
    """
    try:
        raw = (CREDENTIALS_DIR / name).read_bytes()
    except OSError:
        return None
    return raw.decode("utf-8", "replace").lstrip("\ufeff").strip()


def telnyx_api_key():
    """(key, error); exactly one of the two is None.

    Missing, empty, PLACEHOLDER* and malformed (whitespace or non-ASCII
    inside) all count as absent, each with the operator's fix as error.
    """
    key = credential("telnyx_key")
    if placeholder_or_absent(key):
        return None, ACTIONABLE_KEY_MISSING
    if not re.fullmatch(r"[!-~]+", key):  # printable ASCII, no space
        return None, ACTIONABLE_KEY_MALFORMED
    return key, None


def placeholder_or_absent(value):
    """The credential convention: missing, empty and PLACEHOLDER* all mean off."""
    return value is None or not value.strip() or value.strip().startswith("PLACEHOLDER")


class WebhookKeyError(Exception):
    """The telnyx_public_key credential exists but cannot be used as a key."""


# --- Ed25519 (RFC 8032, section 5.1) on stdlib integers ---
# Extended twisted-Edwards coordinates: a point is (X, Y, Z, T) with
# x = X/Z, y = Y/Z, T = XY/Z. The reference arithmetic, nothing cleverer.

_ED_P = 2**255 - 19
_ED_L = 2**252 + 27742317777372353535851937790883648493
_ED_D = -121665 * pow(121666, _ED_P - 2, _ED_P) % _ED_P
_ED_SQRT_MINUS_1 = pow(2, (_ED_P - 1) // 4, _ED_P)
_ED_IDENTITY = (0, 1, 1, 0)


def _ed_add(p, q):
    x1, y1, z1, t1 = p
    x2, y2, z2, t2 = q
    a = (y1 - x1) * (y2 - x2) % _ED_P
    b = (y1 + x1) * (y2 + x2) % _ED_P
    c = 2 * t1 * _ED_D * t2 % _ED_P
    d = 2 * z1 * z2 % _ED_P
    e, f, g, h = b - a, d - c, d + c, b + a
    return (e * f % _ED_P, g * h % _ED_P, f * g % _ED_P, e * h % _ED_P)


def _ed_mul(point, scalar):
    result = _ED_IDENTITY
    while scalar:
        if scalar & 1:
            result = _ed_add(result, point)
        point = _ed_add(point, point)
        scalar >>= 1
    return result


def _ed_equal(p, q):
    x1, y1, z1, _ = p
    x2, y2, z2, _ = q
    return (x1 * z2 - x2 * z1) % _ED_P == 0 and (y1 * z2 - y2 * z1) % _ED_P == 0


def _ed_decode(encoded):
    """The point of a 32-byte little-endian Edwards encoding.

    Raises ValueError for a wrong length, a non-canonical y (>= p), a y
    with no square root (not on the curve), or a set sign bit on x = 0.
    """
    if len(encoded) != 32:
        raise ValueError("a point encoding is 32 bytes")
    y = int.from_bytes(encoded, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    if y >= _ED_P:
        raise ValueError("y is not canonical")
    x2 = (y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P) % _ED_P
    x = pow(x2, (_ED_P + 3) // 8, _ED_P)
    if (x * x - x2) % _ED_P:
        x = x * _ED_SQRT_MINUS_1 % _ED_P
    if (x * x - x2) % _ED_P:
        raise ValueError("the point is not on the curve")
    if x == 0 and sign:
        raise ValueError("x = 0 carries no sign bit")
    if x & 1 != sign:
        x = _ED_P - x
    return (x, y, 1, x * y % _ED_P)


_ED_BASE_POINT = _ed_decode(bytes.fromhex("58" + "66" * 31))


def ed25519_verify(public_key, message, signature):
    """True when signature is a valid RFC 8032 Ed25519 signature of message."""
    if len(public_key) != 32 or len(signature) != 64:
        return False
    try:
        public_point = _ed_decode(public_key)
        r_point = _ed_decode(signature[:32])
    except ValueError:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= _ED_L:
        return False
    digest = hashlib.sha512(signature[:32] + public_key + message).digest()
    k = int.from_bytes(digest, "little") % _ED_L
    return _ed_equal(_ed_mul(_ED_BASE_POINT, s), _ed_add(r_point, _ed_mul(public_point, k)))


def parse_ed25519_public_key(text):
    """The 32 raw key bytes from a credential.

    Accepted spellings: base64 (standard or url-safe) of the raw key, of
    the DER SubjectPublicKeyInfo wrapper, or PEM; hex of the raw key.
    Raises WebhookKeyError for anything else, including the identity
    element and any key that is not a point of the prime-order subgroup
    (for such a key, signatures can be forged without the private key).
    """
    body = "".join(line.strip() for line in text.splitlines() if line.strip() and not line.startswith("-----"))
    if re.fullmatch(r"[0-9a-fA-F]{64}", body):
        # 64 hex digits are also legal base64 (of 48 bytes): read them as hex.
        raw = bytes.fromhex(body)
    else:
        # altchars accepts the standard and the url-safe alphabet in one go.
        padded = body + "=" * (-len(body) % 4)
        try:
            raw = base64.b64decode(padded, altchars=b"-_", validate=True)
        except ValueError:
            raise WebhookKeyError(
                "the telnyx_public_key credential is not base64 or hex; paste the "
                "Ed25519 public key from the Telnyx portal (Keys & Credentials -> Public Key)"
            ) from None
    if len(raw) == 44 and raw.startswith(ED25519_SPKI_PREFIX):
        raw = raw[12:]
    if len(raw) != 32:
        raise WebhookKeyError(
            f"the telnyx_public_key credential decodes to {len(raw)} bytes, expected 32 "
            "(the Ed25519 public key from the Telnyx portal, Keys & Credentials -> Public Key)"
        )
    try:
        point = _ed_decode(raw)
    except ValueError as error:
        raise WebhookKeyError(f"the telnyx_public_key credential is not a valid Ed25519 key ({error})") from None
    if _ed_equal(point, _ED_IDENTITY):
        raise WebhookKeyError(
            "the telnyx_public_key credential is the identity element, for which every signature verifies"
        )
    if not _ed_equal(_ed_mul(point, _ED_L), _ED_IDENTITY):
        raise WebhookKeyError("the telnyx_public_key credential is not a point of the Ed25519 subgroup")
    return raw


_PUBLIC_KEY_CACHE: dict[str, tuple[object, WebhookKeyError | None]] = {}


def webhook_signature_key():
    """(key, error): key None and error None means verification is off.

    error is a WebhookKeyError when the credential exists but is unusable:
    the receiver then refuses every event (fail closed) until the key is
    fixed. The credential cannot change while the unit runs, so the
    parse result is cached.
    """
    text = credential("telnyx_public_key")
    if text is None or placeholder_or_absent(text):
        return None, None
    cached = _PUBLIC_KEY_CACHE.get(text)
    if cached is None:
        try:
            cached = (parse_ed25519_public_key(text), None)
        except WebhookKeyError as error:
            cached = (None, error)
        _PUBLIC_KEY_CACHE[text] = cached
    return cached


def signature_state():
    """'required', 'misconfigured' or 'off' (the startup line and the gateway health card)."""
    key, error = webhook_signature_key()
    if error is not None:
        return "misconfigured"
    return "required" if key is not None else "off"


def verify_webhook_signature(raw_body, headers, public_key):
    """True, or a short string naming why the event is refused."""
    signature = headers.get(SIGNATURE_HEADER)
    timestamp = headers.get(TIMESTAMP_HEADER)
    if not isinstance(signature, str) or not isinstance(timestamp, str) or not signature or not timestamp:
        return f"missing {SIGNATURE_HEADER} or {TIMESTAMP_HEADER} header"
    timestamp = timestamp.strip()
    if not re.fullmatch(r"[0-9]{1,16}", timestamp):
        return f"{TIMESTAMP_HEADER} is not an integer"
    signed_at = int(timestamp)
    if signed_at > 10**11:  # a millisecond epoch, should Telnyx ever send one
        signed_at /= 1000
    if abs(time.time() - signed_at) > SIGNATURE_TOLERANCE_SECONDS:
        return f"{TIMESTAMP_HEADER} is outside the {SIGNATURE_TOLERANCE_SECONDS // 60} minute window"
    signed = timestamp.encode("ascii") + b"|" + raw_body
    try:
        decoded = base64.b64decode(signature.strip(), validate=True)
    except ValueError:
        return "the signature header is not base64"
    if not ed25519_verify(public_key, signed, decoded):
        return "the signature does not match this account's public key"
    return True


def token_valid(headers):
    """True only for a configured, non-placeholder token presented byte-exact.

    An empty or PLACEHOLDER* token file closes the reader (403): the
    placeholder text lives in the world-readable store, so honouring it
    would publish the log to anyone who reads the module.
    """
    expected = credential("webhook_token")
    if placeholder_or_absent(expected):
        return False
    presented = headers.get("Authorization", "").encode("utf-8")
    return hmac.compare_digest(presented, f"Bearer {expected}".encode())


def bearer_token(headers):
    auth = headers.get("Authorization", "")
    if not isinstance(auth, str) or not auth.startswith("Bearer "):
        return None
    return auth[len("Bearer ") :].strip()


def secret_matches(presented, expected):
    """Constant-time equality of two secrets, whatever bytes the peer sent.

    hmac.compare_digest refuses non-ASCII str arguments, and a header
    may carry any byte; the comparison therefore runs on UTF-8 bytes.
    """
    return hmac.compare_digest(presented.encode("utf-8"), expected.encode("utf-8"))
