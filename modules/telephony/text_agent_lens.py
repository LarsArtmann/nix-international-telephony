"""Call-history context from pbx-lens."""

import http.client
import json
import threading
import time
import urllib.error
import urllib.request

from text_agent_config import log, normalize_contact

# ---------------------------------------------------------------- lens


class LensContext:
    """Call-history context from the loopback lens (idea 37): one
    export.jsonl sweep, client-side filtered to the contact. A down
    lens degrades to no context — never a failed draft."""

    def __init__(self, config):
        self.config = config
        self.cached_at = 0
        self.cache = []
        self.lock = threading.Lock()

    def _refresh(self):
        after = time.strftime(
            "%Y-%m-%d",
            time.gmtime(time.time() - self.config.lens_context_days * 86400),
        )
        url = f"{self.config.lens_url}/api/export.jsonl?after={after}"
        request = urllib.request.Request(url)
        rows = None
        try:
            fetched = []
            with urllib.request.urlopen(request, timeout=20) as response:
                for line in response.read().decode("utf-8", "replace").splitlines():
                    if not line.strip():
                        continue
                    try:
                        fetched.append(json.loads(line))
                    except ValueError:
                        continue
            rows = fetched
        except (http.client.HTTPException, urllib.error.URLError, TimeoutError, OSError) as error:
            # A failed fetch keeps the LAST GOOD cache: a down lens must
            # degrade to slightly stale context, never wipe what the
            # drafts already have.
            log(f"lens context unavailable (keeping previous cache): {error}")
        if rows is None:
            return
        with self.lock:
            self.cache = rows
            self.cached_at = time.time()

    def timeline(self, contact, limit=6):
        if not self.config.lens_url:
            return []
        with self.lock:
            fresh = time.time() - self.cached_at < 900
            rows = list(self.cache)
        if not fresh:
            self._refresh()
            with self.lock:
                rows = list(self.cache)
        matched = []
        for row in rows:
            if row.get("export_incomplete"):
                continue
            if (
                normalize_contact(str(row.get("from_number", ""))) == contact
                or normalize_contact(str(row.get("to_number", ""))) == contact
            ):
                matched.append(row)
        matched.sort(key=lambda row: str(row.get("started_at", "")), reverse=True)
        return matched[:limit]
