"""The inbound JSONL log the text agent tails."""

import json

from telnyx_bridge_config import LOG_FILE


def append_entry(entry):
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    with LOG_FILE.open("a") as handle:
        handle.write(json.dumps(entry) + "\n")


def last_entries(limit):
    if not LOG_FILE.exists():
        return []
    entries = []
    for line in LOG_FILE.read_text().splitlines()[-limit:]:
        try:
            entries.append(json.loads(line))
        except ValueError:
            continue
    return entries
