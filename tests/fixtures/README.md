# Event-socket capture fixtures

`esl-*.json` hold real FreeSWITCH event-socket wire exchanges, captured
2026-12-03 from FreeSWITCH 1.11.1 (the stack's own nixpkgs store build) on a
dev-box loopback with a raw TCP client. `tests/esl_capture.py` replays them
for the stub peers; a stub never invents a frame.

## What a capture must contain

- `capture`: the FreeSWITCH version, the store path and the bind address.
- `date`: the day it was taken.
- `method`: how it was taken (launch flags, loaded modules, what was
  removed, what was replaced by a placeholder).
- `greeting`: the first frame the socket sends (`auth/request`).
- `exchanges`: command/reply and api/response frames verbatim, header
  order preserved, LF line endings, `Content-Length` counting the
  trailing LF; `text/event-plain` frames removed.
- Placeholders, never live values: `<UUID>`, `<REC-PATH>`, `<HOST>`. The
  helper derives the placeholder set from the wire material itself.

## Rules

- A capture never holds a real DID, a real password or a real hostname
  (see `secrets/scrub-patterns.example`).
- The capture script is not in the tree yet (status report 2026-12-03
  19:04, item 26); the recipe is docs/ops-runbook.md, "Event-socket
  captures".
- Captured wire facts the old stubs got wrong are written up in
  docs/lessons/vm-testing.md.
