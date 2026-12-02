"""Reading of Telnyx and gateway payloads: addresses, threads, parts and attachment types."""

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

from telnyx_bridge_config import MAX_GATEWAY_BODY, MMS_MEDIA_EXTENSIONS, WHATSAPP_ADDRESS_RE, WHATSAPP_CHANNEL, WHATSAPP_FROM, WHATSAPP_FROMS, WHATSAPP_FROM_BY_COUNTRY, WHATSAPP_TAG, WHATSAPP_THREAD_FROMS, WHATSAPP_THREAD_FROMS_MAX




def sniff_mime(data):
    """Detect an MMS-supported media type from magic bytes. None = unknown."""
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if data.startswith(b"BM") and len(data) > 14:
        return "image/bmp"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    if data[:4] == b"RIFF" and data[8:12] == b"WAVE":
        return "audio/wav"
    if data.startswith((b"II*\x00", b"MM\x00*")):
        return "image/tiff"
    if data.startswith(b"%PDF"):
        return "application/pdf"
    if data.startswith(b"OggS"):
        return "audio/ogg"
    if data.startswith(b"#!AMR"):
        return "audio/amr"
    if data.startswith(b"ID3") or (len(data) > 2 and data[0] == 0xFF and (data[1] & 0xE0) == 0xE0):
        return "audio/mpeg"
    if data[4:8] == b"ftyp":
        brand = data[8:12]
        if brand.startswith((b"heic", b"heix", b"hevc", b"heim", b"heis", b"hevx", b"mif1", b"msf1")):
            # iPhone High Efficiency photos: honest type, deliberately NOT
            # in MMS_MEDIA_EXTENSIONS — stage_mms_media answers with the
            # fix-the-phone copy instead of the generic unsupported wall.
            return "image/heic"
        if brand.startswith((b"3gp", b"3g2")):
            return "video/3gpp"
        return "video/mp4"
    head = data[:64].lstrip(b"\xef\xbb\xbf \t\r\n").upper()
    if head.startswith(b"BEGIN:VCARD"):
        return "text/vcard"
    return None


def phone_number(value):
    if isinstance(value, str):
        return value
    if isinstance(value, dict):
        number = value.get("phone_number")
        if isinstance(number, str):
            return number
    return ""


def dict_list(value):
    """The list-of-objects shape Telnyx uses for media, to, statuses and errors.

    Anything else (a string, a number, an object, a list of scalars) is
    an empty list: a malformed field must never crash the handler.
    """
    if not isinstance(value, list):
        return []
    return [entry for entry in value if isinstance(entry, dict)]


def text_of(value):
    """The value when it is a string, else the empty string."""
    return value if isinstance(value, str) else ""


def is_whatsapp_payload(payload):
    return str(payload.get("type") or "").upper() == "WHATSAPP"


def whatsapp_thread_address(number):
    """The Remote key webphone stores for WhatsApp threads.

    Outbound, the owner types 'whatsapp:+49…' and webphone's dialable
    sanitizer stores 'whatsapp+49…' (letters kept, colon dropped); the
    inbound sender must tag to the SAME key or one conversation splits
    into two threads.
    """
    return WHATSAPP_TAG + number.lstrip("+")


def whatsapp_inbound_content(payload):
    """(text, media_entries) from an inbound WhatsApp payload.

    Telnyx documents two shapes (both pinned by tests): the messaging
    envelope — payload.text plus payload.media — and the Meta-style
    payload.body object whose 'type' names the content: text
    (body.text.body), image/video/audio/document/sticker (url +
    mime_type + caption), location, contacts, interactive, reaction.
    Anything else still forwards as an honest bracketed placeholder —
    the thread must see that SOMETHING arrived.
    """
    parts = []
    media_entries = []
    envelope_text = payload.get("text")
    if isinstance(envelope_text, str) and envelope_text:
        parts.append(envelope_text)
    for entry in dict_list(payload.get("media")):
        media_entries.append(entry)
    body = payload.get("body")
    if isinstance(body, dict):
        kind = body.get("type")
        content = body.get(kind) if isinstance(kind, str) else None
        content = content if isinstance(content, dict) else {}
        if kind == "text":
            inner = content.get("body")
            if isinstance(inner, str) and inner:
                parts.append(inner)
        elif kind in ("image", "video", "audio", "document", "sticker"):
            url = content.get("url") or content.get("link")
            if isinstance(url, str) and url:
                media_entries.append({"url": url})
            caption = content.get("caption")
            if isinstance(caption, str) and caption:
                parts.append(caption)
        elif kind == "location":
            label = " ".join(str(value) for value in (content.get("name"), content.get("address")) if value)
            where = f"({content.get('latitude')}, {content.get('longitude')})"
            parts.append("[location] " + " ".join(piece for piece in (label, where) if piece))
        elif kind == "contacts":
            parts.append("[contact card]")
        elif kind == "reaction":
            parts.append(f"[reaction] {content.get('emoji', '')}".rstrip())
        elif kind:
            parts.append(f"[WhatsApp {kind} message]")
    return "\n".join(parts), media_entries


def redact_url(url):
    """scheme://host:port/path, the part of a media URL that is safe to log.

    Telnyx signs media URLs in their query string, and a query may carry
    a user:password@ in the authority: both are dropped.
    """
    try:
        parts = urllib.parse.urlsplit(url) if isinstance(url, str) else None
        if parts is None or not parts.hostname:
            return ""
        authority = parts.netloc.rsplit("@", 1)[-1]
        return f"{parts.scheme}://{authority}{parts.path}"
    except ValueError:
        return ""


def message_status_entries(payload):
    """Final-verdict candidate entries from a status-event payload.

    Telnyx documents two envelopes: the SMS shape (payload.to as a LIST
    of {phone_number, status, errors}) and the WhatsApp/Meta shape
    (payload.to as a STRING address echo — pinned by message.echo in the
    webhook catalog — with verdicts in payload.statuses or a flat
    payload.status). A string `to` must not silently drop delivery
    verdicts: the forwarder reads every shape.
    """
    entries = []
    to = payload.get("to")
    if isinstance(to, str):
        entries.extend(dict_list(payload.get("statuses")))
        status = payload.get("status")
        if isinstance(status, str):
            entries.append({"status": status, "errors": payload.get("errors") or []})
        return entries
    return dict_list(to)


def parse_destination(to_field):
    """(channel, address) from a gateway 'to' field; channel None = invalid.

    The channel selector is a literal 'whatsapp' prefix ahead of the
    +E164 address ('whatsapp:+49…' typed, 'whatsapp+49…' after
    webphone's sanitizer — both parse). Everything else is SMS, exactly
    as before the WhatsApp lane existed.
    """
    raw = (to_field or "").strip()
    if raw.lower().startswith("whatsapp"):
        address = raw[len("whatsapp") :].lstrip(":").strip()
        if not WHATSAPP_ADDRESS_RE.fullmatch(address):
            return None, raw
        return WHATSAPP_CHANNEL, address
    return "sms", raw


def whatsapp_rejection_guidance(rejection):
    """Append the 24-hour-window explanation to a WhatsApp rejection.

    WhatsApp refuses free-form sends outside the customer-service
    window with the 40008 catch-all; the fix (approved template) is
    portal-side, so the user-facing error must say so instead of
    looking like a transient failure worth retrying.
    """
    lowered = rejection.lower()
    if "template" in lowered or "window" in lowered or "24-hour" in lowered or "24 hour" in lowered:
        return (
            rejection + " — WhatsApp only accepts free-form replies within 24 hours of "
            "the contact's last message; outside that window only a "
            "pre-approved template (managed in the Telnyx portal, "
            "Messaging -> WhatsApp) can start the conversation"
        )
    return rejection


def attachment_type_error(filename, mime, lane):
    """The (status, payload) for an attachment mime ``lane`` ("MMS" or "WhatsApp") cannot carry, else None."""
    label = filename or "<unnamed>"
    if mime == "image/heic":
        # iPhone High Efficiency photos: honest type, deliberately NOT in
        # MMS_MEDIA_EXTENSIONS; answer with the fix-the-phone copy, not
        # the generic unsupported wall.
        return (
            422,
            {
                "error": f"attachment {label} is an iPhone High Efficiency photo (HEIC), "
                f"which {lane} cannot carry: on the iPhone set Settings → Camera → Formats "
                "→ Most Compatible and send the photo again (it becomes a JPG), or convert "
                "it to JPG before attaching"
            },
        )
    if mime not in MMS_MEDIA_EXTENSIONS:
        return (
            422,
            {
                "error": f"attachment {label} has an unsupported type for {lane}; allowed: "
                "jpeg, png, gif, bmp, webp, tiff, mp4, 3gp, mov, mp3, wav, amr, ogg, vcard, pdf"
            },
        )
    return None


def resolved_attachment_types(files):
    """[(filename, mime, content)] with every mime resolved (declared, else sniffed), or the (status, payload) refusal."""
    resolved = []
    for filename, declared, content in files:
        # Honest declared type (webphone >= 2.8) wins; sniffing remains
        # the fallback for producers that stamp octet-stream.
        mime = declared or sniff_mime(content)
        error_response = attachment_type_error(filename, mime, "MMS")
        if error_response is not None:
            return None, error_response
        resolved.append((filename, mime, content))
    return resolved, None


def whatsapp_from_set():
    """The configured WhatsApp From numbers, first = default."""
    return WHATSAPP_FROMS or ((WHATSAPP_FROM,) if WHATSAPP_FROM else ())


def remember_whatsapp_thread(sender, received_on):
    """Bind a customer's thread to the WhatsApp number they wrote to."""
    if received_on in whatsapp_from_set():
        if len(WHATSAPP_THREAD_FROMS) >= WHATSAPP_THREAD_FROMS_MAX:
            WHATSAPP_THREAD_FROMS.clear()
        WHATSAPP_THREAD_FROMS[sender] = received_on


def whatsapp_from_for(to):
    """The WhatsApp From for a destination, or None when none is configured.

    Order: the number this customer last wrote to (the 24-hour window
    is per From), then the longest matching calling-code rule, then the
    first configured From.
    """
    froms = whatsapp_from_set()
    if not froms:
        return None
    thread_from = WHATSAPP_THREAD_FROMS.get(whatsapp_thread_address(to))
    if thread_from:
        return thread_from
    digits = to.lstrip("+")
    best = None
    for code, from_number in WHATSAPP_FROM_BY_COUNTRY.items():
        if from_number not in froms:
            continue
        if digits.startswith(code.lstrip("+")) and (best is None or len(code) > len(best[0])):
            best = (code, from_number)
    if best:
        return best[1]
    return froms[0]


def parse_multipart(content_type, raw):
    """Parse multipart/form-data into (fields: dict, files).

    files is a list of (filename, declared_type_or_None, bytes). The
    part Content-Type is the declared type when the producer sent an
    honest one; None means absent or application/octet-stream (what
    Go's CreateFormFile used to stamp on every part), which the caller
    resolves by sniffing. The email parser handles what Go's
    mime/multipart writes; malformed input raises ValueError.
    """
    header = b"Content-Type: " + content_type.encode("latin-1") + b"\r\n\r\n"
    message = BytesParser(policy=email_policy).parsebytes(header + raw)
    if not message.is_multipart():
        raise ValueError("request is not multipart/form-data")
    fields = {}
    files = []
    for part in message.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if not isinstance(name, str):
            continue
        filename = part.get_filename()
        content = part.get_payload(decode=True) or b""
        if filename:
            files.append((filename, honest_part_type(part), content))
        else:
            fields[name] = content.decode("utf-8", "replace")
    return fields, files


def honest_part_type(part):
    """The part's declared Content-Type, or None when absent/generic.

    get_content_type() would lie "text/plain" for parts without the
    header, so presence is checked on the raw header first.
    application/octet-stream is the multipart default Go's CreateFormFile
    stamped on every file part, so it counts as undeclared.
    """
    if not part.get("Content-Type"):
        return None
    declared = part.get_content_type()
    return None if declared == "application/octet-stream" else declared


def gateway_oversize_message(lane, declared_length):
    """The 422 text for a gateway body over MAX_GATEWAY_BODY, in the lane's own terms."""
    size = (
        f"request body is {declared_length / (1 << 20):.1f} MiB, but the gateway reads at most "
        f"{MAX_GATEWAY_BODY >> 20} MiB per request"
    )
    if lane == "fax":
        return f"{size} (Telnyx accepts fax documents up to 20 MB / 350 pages — split or downscale the scan)"
    return (
        f"{size}, and Telnyx MMS carries at most 1 MB of attachments per message (600 KB "
        "is the carrier-safe size): send fewer or smaller attachments"
    )
