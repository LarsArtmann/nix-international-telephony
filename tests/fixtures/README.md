# Event-socket capture fixtures

`esl-*.json` hold real FreeSWITCH event-socket wire exchanges, captured
2026-12-03 from FreeSWITCH 1.11.1 (the stack's own nixpkgs store build) on a
dev-box loopback with a raw TCP client; `esl-phone-api-exchange.json` was
captured 2026-12-19 from the same build inside a stack VM suite (the
operator suite of that day, since retired). `tests/esl_capture.py` replays them for the stub
peers; a stub never invents a frame.

Captured fact worth knowing before touching voicemail writes: a missing
uuid is no refusal on the wire. `vm_read` and `vm_delete` both answer
`+OK` to a uuid that does not exist, and without a uuid at all each
command acts on a whole domain or mailbox (mod_voicemail.c, 1.11.1). The
caller's mailbox membership check plus a non-empty uuid are the only
guards.

## What a capture must contain

- `capture`: the FreeSWITCH version, the store path and the bind address.
- `date`: the day it was taken.
- `method`: how it was taken (launch flags, loaded modules, what was
  removed, what was replaced by a placeholder).
- `greeting`: the first frame the socket sends (`auth/request`).
- `exchanges`: command/reply and api/response frames verbatim, header
  order preserved, LF line endings, `Content-Length` counting the
  trailing LF; `text/event-plain` frames removed.
- Placeholders, never live values: `<UUID>`, `<NIL-UUID>`, `<REC-PATH>`,
  `<HOST>`, `<PASSWORD>`. The helper derives the placeholder set from the
  wire material itself.

## Rules

- A capture never holds a real DID, a real password or a real hostname
  (see `secrets/scrub-patterns.example`).
- `tests/esl_capture_make.py` is the capture maker (since 2026-12-19): one
  raw TCP connection per run, every reply stored as sent, live values
  replaced through `--replace <live value>=<PLACEHOLDER>`; `--out` appends
  a second run's exchanges to the same document. The phone-API capture
  (auth, `user_data`, `vm_read`, `vm_delete`) was taken that way against
  a booted stack VM's loopback socket. A dev-box capture still follows
  docs/ops-runbook.md, "Event-socket captures".
- Captured wire facts the old stubs got wrong are written up in
  docs/lessons/vm-testing.md.
