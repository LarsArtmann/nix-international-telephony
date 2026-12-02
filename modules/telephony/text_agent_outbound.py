"""Outbound text through the messaging bridge."""

import hashlib
import http.client
import json
import urllib.error
import urllib.request

from text_agent_config import whatsapp_destination

# ---------------------------------------------------------------- outbound


class GatewayError(RuntimeError):
    def __init__(self, message, status=502):
        super().__init__(message)
        self.status = status


def encode_multipart(fields):
    digest = hashlib.sha1(json.dumps(fields).encode(), usedforsecurity=False).hexdigest()
    boundary = f"textagent-{digest[:24]}"
    lines = []
    for name, value in fields.items():
        lines.append(f"--{boundary}")
        lines.append(f'Content-Disposition: form-data; name="{name}"')
        lines.append("")
        lines.append(value)
    lines.append(f"--{boundary}--")
    body = ("\r\n".join(lines)).encode("utf-8")
    return body, f"multipart/form-data; boundary={boundary}"


class BridgeSender:
    """Outbound path: the SAME loopback gateway the webphone uses
    (POST /gateway/message, bearer gateway secret) — MMS staging,
    Telnyx rejections and honest limits all come along for free."""

    def __init__(self, config):
        self.config = config

    def send(self, contact, text):
        if not self.config.gateway_secret:
            raise GatewayError(
                "gateway secret credential missing — the unit's LoadCredential "
                "source does not exist or is unreadable; autonomous sends and "
                "approvals stay pending until it is fixed",
                status=503,
            )
        body, content_type = encode_multipart({"to": whatsapp_destination(contact), "body": text})
        request = urllib.request.Request(
            f"{self.config.bridge_url}/gateway/message",
            data=body,
            headers={
                "Content-Type": content_type,
                "Authorization": f"Bearer {self.config.gateway_secret}",
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                payload = json.loads(response.read().decode("utf-8", "replace"))
        except urllib.error.HTTPError as error:
            detail = error.read().decode("utf-8", "replace")[:500]
            raise GatewayError(f"bridge refused: HTTP {error.code}: {detail}", status=502) from error
        except (http.client.HTTPException, urllib.error.URLError, TimeoutError, OSError, ValueError) as error:
            raise GatewayError(f"bridge unreachable: {error}", status=502) from error
        return payload.get("provider_ref")
