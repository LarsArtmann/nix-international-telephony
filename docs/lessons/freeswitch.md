# FreeSWITCH lessons (long-form)

Moved verbatim from AGENTS.md 2026-09-16 to keep that file under its
line cap. AGENTS.md carries one-line pointers; the full stories live
here. Annotate, never rewrite — append new lessons at the bottom.

## Nix string escaping for FreeSWITCH XML

In indented strings write `''$''${var}` for a literal `$${var}` (FS
pre-processor variable) and `''${var}` for a literal `${var}` (channel
variable). `nix eval` prints dollars escaped as `\$` — do not "fix"
working code because output looks doubled. Same trap in Python
`testScript` blocks: any shell-level `''` (e.g. `ssh-keygen -N ''`)
TERMINATES the indented Nix string — use `""` or `'''` there, or you
get a baffling "syntax error, unexpected '>'" pointing at unrelated
later lines.

## Sounds URLs need the rate component

`freeswitch-sounds-en-us-callie-8000-1.0.52.tar.gz` (the name without
`-8000-` 404s). Music pack: `freeswitch-sounds-music-8000-1.0.52.tar.gz`.

## Upstream re-packs and drops old sound tarballs (2027-01-01)

`files.freeswitch.org` is not an archive: it re-packed the music 1.0.52
tarball (hash mismatch, fixed 2027-01-01) and removed callie 1.0.52 (HTTP
404 from 2027-01-01 00:33 CET), so every clean build failed. The pin moved
to callie 1.0.53 (a superset: the same 1,224 prompt files plus seven IVR
prompts). The durable fix is a tarball mirror under owner control; until
it exists, a 404 on a pinned tarball is this lesson again.

## Upstream module shape

The upstream `services.freeswitch` module copies `${package}/share/
freeswitch/conf/vanilla` and overlays `configDir`; our overrides must not
rely on `X-PRE-PROCESS` includes of template subdirectories we replaced.
`freeswitch` builds/substitutes from cache.nixos.org; VM tests are cheap.

Module list loaded by our config is deliberately minimal and must match
the modules compiled into nixpkgs' freeswitch (no mod_av, no
mod_signalwire, no mod_verto in ours). The nixpkgs build ships
`mod_spandsp` (the `rxfax`/`txfax`/`t38gateway` fax apps) but NOT the
legacy `mod_fax` — any fax work starts from mod_spandsp (fax posture:
docs/providers/).

`event_socket.conf.xml` is overridden to 127.0.0.1 with a configured
password; `fs_cli -p <password> -x "<cmd>"` in tests/ops. Sofia profiles
up ≠ event socket ready: mod_event_socket binds 8021 late in startup;
`fs_cli` right after the 5060 listener check raced it (`Error
Connecting`). The shared `wait_for_freeswitch` helper waits for a 8021
listener too.

Vanilla `acl.conf.xml` `domains` list (default deny) is unused by us:
our internal profile has no `apply-inbound-acl`, auth is digest
(`auth-calls`). When `gateway.allowedCidrs` is set we emit our own
`acl.conf.xml` (list `trusted-itsp`) and point the external profile's
`apply-inbound-acl` at it.

## Dialplan anti-action fires on CONDITION failure, never bridge failure

Shipping anti-action voicemail fallbacks inside extension/ring-group
entries made FreeSWITCH answer (200 OK + voicemail) every call whose
number did not match that entry — E.164 denial paths and unknown numbers
never reached their reject extensions. Found via VM-test siptrace +
`console loglevel debug` EXECUTE lines. Correct pattern for
bridge-failure fallback: plain `<action>`s listed after `bridge` with
`continue_on_fail=true` and `hangup_after_bridge=true` (they only run
when the bridge fails). Denial extensions use `hangup` with a mapped
cause; observed SIP mappings: `call_rejected`→603,
`normal_temporary_failure`→503, `unallocated_number`→404.

## SIP auth challenge specifics for scripted clients (tests/sip.py)

REGISTER is challenged with 401 + `WWW-Authenticate`, INVITE with 407 +
`Proxy-Authenticate`; answer with `Authorization` vs
`Proxy-Authorization` accordingly. In the test VM sofia binds
5060/5061/5080 on 127.0.0.1.

## The sofia nonce store: mechanics and the build-load race (2026-10-26)

mod_sofia persists every digest nonce it issues in the
`sip_authentication` table of its sqlite store
(`/var/lib/freeswitch/db/core` on this stack; per-profile DSNs would
move it). Each row carries the nonce, the GAP count and `last_nc` for
anti-replay. On a digest verify, sofia SELECTs the nonce row: hit →
the `last_nc` check enforces increasing nc values; MISS → the answer
is `407` with `stale=true` (a FRESH nonce in the challenge), and the
re-challenge's own nonce row does exist, so a well-behaved UA
converges on the next round.

Under build-load vCPU stalls (CI runners compile the closure while
the VM runs; loaded desktop hosts too) the fresh nonce row can LOSE
the race between challenge and verify — the SELECT misses, sofia
answers `407 stale=true`, and a ONE-ROUND client dies with the
CI signature (`INVITE 407`, test rc=2). Idle hosts never show it;
that asymmetry is the attribution tell. Deterministic reproduction:
`scripts/nonce-deleter.py` inside the VM deletes one fresh nonce row
at the challenge boundary (A/B: one-round client `rc=2 INVITE 407`,
re-challenging client `rc=0` via the stale round). Mitigations:
`tests/sip.py call()` answers up to 3 re-challenges like a real UA
(the fix), and the profile-level `nonce-ttl` knob exists as a
non-stacking pressure valve.

## DTMF from scripted clients must be RFC 4733 telephone-event RTP

(`RtpStream.send_digit` in tests/vmclient.py). sofia's ONLY dtmf-relay
INFO parser looks for `Signal=` (equals) behind the off-by-default
`extended-info-parsing` profile flag — "Signal: <d>" (colon) INFOs are
200-OK'd and silently dropped, so every Signal-colon digit in this
repo's history was theater (the voicemail PIN legs passed vacuously on
re-prompt phrase audio; the IVR suite never actually passed). Digits
sent WHILE a phrase macro or prompt plays are eaten as its cancel
input — send them after the collector starts (voicemail *98 asks for
the MAILBOX ID first, then the PIN).

## mod_dialplan_xml parses a whole extension BEFORE executing it

Nested conditions and action-data `${vars}` are evaluated at PARSE
time, so routing on a variable set by play_and_get_digits in the same
extension can never work. Runtime menus use mod_dptools' `ivr` app
(registered name "ivr", NOT "menu") with menu definitions generated
into ivr.conf.xml — digits there are config data, immune to the trap.

## mod_voicemail emails

Go through the core `mailer-app` param in switch.conf.xml (verified in
switch_core.c), invoked as `/bin/cat <msg> | <app> -f <from> <args>
<to>` with the full RFC 5322 message on stdin — and `/bin/cat` DOES NOT
EXIST on stock NixOS, so the module symlinks it via tmpfiles when
`voicemail.mailerCommand` is set (without it the mailer silently
receives an empty message). vm-mailto alone sends NOTHING —
`vm-email-all-messages` is required (the generator emits both plus
`vm-attach-file`; insert_db defaults to 1 so the local copy for *98
stays). A VM catch-all writes under /var/lib/freeswitch
(StateDirectory, host-readable via /var/lib/private); NOT /tmp
(PrivateTmp).

## Gateway didDestination may target extensions OR ring groups

(The public-context transfer lands in the default dialplan where the
group answers). The reference assertion used to accept extensions only,
failing the natural trunk-DID-to-desk-phones shape; tests/eval.nix
`ringGroupDidEval` pins the behavior.

## sofia binds $${local_ip_v4} and silently falls back to 127.0.0.1

…when no default route exists yet (`switch_find_local_ip` UDP-connects
toward `82.45.148.209` and keeps its loopback pre-fill on failure). A
slow-network boot therefore yields a PBX bound to loopback only
(unreachable-until-restart in production); our unit orders after
`network-online.target`, and VM tests derive listener addresses from
`ss -ltn 'sport = :<port>'` instead of assuming `localhost` (this race
masqueraded as a "sofia profile-start wedge" for two sessions — the
DIAG `ss` dump eventually showed 5060/5061/5080 bound on eth0). When a
test dials the external profile while an ACL lists `127.0.0.1`, the
scripted client must `--bind 127.0.0.1` explicitly (the source address
follows the destination address otherwise).

## VM-test journal gotcha (sofia channels)

Sofia-channel dialplan `EXECUTE` lines for `sofia/internal/...`
channels do NOT reach the VM journal (loopback channels' do). Grep
`Processing <cid>-><dest>` INFO lines instead, or use `sofia global
siptrace on` + `console loglevel debug` for evidence. Post-startup
evidence in general (voicemail app lines, DTMF) is only in
`/var/lib/freeswitch/log/freeswitch.log` — green suites grep the FILE.

## mod_conference pin prompts need a sound_prefix, or the join dies

With a PIN'd room, the first caller's join hangs up with
"Cannot ask the user for a pin, ending call" unless the conference
object carries a sound_prefix: mod_conference resolves its relative
prompt paths (conf-pin.wav, conf-bad-pin.wav, ...) as a bare
`<sound_prefix>/<relative>` concatenation against the profile param
`sound-prefix` or the CHANNEL VARIABLE `sound_prefix` of the caller
that CREATES the room (source-verified: conference_file.c:459,
mod_conference.c:3455). The vanilla conference.conf.xml profiles set no
sound-prefix, so the bare "conference/conf-pin.wav" opens nothing.

## ...and the prefix value is a trap: the relative paths carry their own subtree

The defaults already include the "conference/" app subtree
("conference/conf-pin.wav"), but the sounds package ships files
rate-shipped at "conference/8000/conf-*.wav". NO plain prefix value can
bridge that (a prefix cannot insert the rate between the relative
path's own subtree and the file): pointing sound_prefix at the rate dir
(complete with a "conference/" subtree) yields
".../8000/conference/conf-pin.wav", which does not exist — same
"Cannot ask the user for a pin" failure, one directory deeper. The
generator therefore materializes a flattened view
(`freeswitch-conference-sounds-8000-flattened`: "<compat>/conference/"
-> the 8000 files) and points the conference entry's sound_prefix at
it. Burned twice on 2026-09-17 before the dump-and-read made the
composed path visible in the mod_sndfile error line.

## Vanilla default caller-controls hang up on "#", which drops 4-digit-PIN users

The default caller-controls group binds action="hangup" to "#"
(vanilla conference.conf.xml line ~24). mod_conference's pin collector
calls switch_ivr_collect_digits_count ONLY while the buffer is shorter
than the pin (maxpin = len(pin)): a caller who enters exactly 4 digits

- # fills the buffer at the 4th digit, validate/admit runs immediately,

and the trailing # is never consumed as a terminator — it arrives after
admission and lands in the IN-CONFERENCE DTMF handler, where the
vanilla binding hangs the member up (~120 ms after joining, "Channel
leaving conference, cause: NONE"). The module therefore ships a patched
conference.conf.xml without that binding (freeswitch.nix
conferenceTemplate param). Evidence pattern that cracked it: the FS log
shows RECV DTMF lines with timestamps — read them against the admit
markers (digit-parser realm log) instead of assuming the digits all
went to the pin collector.

## Loopback channels never reach mod_cdr_csv (2026-10-03)

`originate ...loopback/2000` is a seductive CDR-test harness: cheap,
pure fs_cli, no scripted SIP clients. It is also CDR-BLIND — loopback
channels never hit mod_cdr_csv's reporting path at all. Probe evidence
(one VM, back to back): the loopback originate wrote ZERO Master.csv
rows; the same call driven through a real sofia self-INVITE
(`originate ... sofia/internal/2000@<listener-ip>:5060 &park()`, IP
derived from `ss -ltn`, never assumed) wrote rows immediately. This
retro-explains the 2026-09-30 VM-side confusion around the cancelled-leg
reproduction: the harness could not have produced rows for ANY call
shape. `tests/cdr-visibility.nix` is the green shape; the mid-ring
ORIGINATOR_CANCEL question stays on the live-host TODO track.

Related semantic that killed the original suite's premise: unregistered
ring-group members make `bridge(user/…)` fail INSTANTLY
(`Cannot create outgoing channel of type [error] cause:
[USER_NOT_REGISTERED]`), and the dialplan's `continue_on_fail=true`
then runs the plain `<action>`s after the bridge — `answer` +
`voicemail` — so the originate returns `+OK <uuid>` in ~0.2s. The
caller-gives-up-mid-ring shape (−ERR after `originate_timeout`) is not
constructible with unregistered endpoints; product-wise the missed-call
shape IS voicemail failover now.

## Gateway proxy strings must be BARE host[:port] — a ";transport=" suffix silently kills 407 digest (2026-10-08)

Proven by nine telephony-noreg-gateway driver runs plus a read of the
FS 1.11.1 source. When a gateway INVITE is 407-challenged, sofia only
answers the challenge if `is_legitimate_gateway()` passes: it compares
the 407's SOURCE IP against `gateway->proxy_host_cfg`, which
`sofia_glue_get_host_from_cfg()` (sofia_glue.c) builds by stripping a
leading "sip:"/"sips:" and truncating at the LAST ":" — URI params are
NOT stripped. A proxy value like `192.168.1.1;transport=udp` therefore
leaks the suffix into the "host" (the result is neither an IP nor a
domain), the challenge is judged illegitimate, the 407 is ACK'd and
abandoned, and the caller dies 480 Q.850 cause=96
MANDATORY_IE_MISSING — with ZERO journal lines explaining why (the
rejection path only fires a MY_EVENT_GATEWAY_INVALID_DIGEST_REQ event,
not a log). A bare IP (or host:port, which the truncation handles)
matches cleanly. The 2026-09-21 lab that "proved" gateway digest
retries used a bare host — the suffix shape was never lab-tested, and
production's `sip.telnyx.com;transport=tcp` (pbx-artmann hosts/pbx
gateway stanza) carries the same latent breakage against any future
Telnyx 407 on outbound INVITEs.

## Two-node VM tests: sofia binds the DEFAULT-ROUTE egress — pin it to the VLAN (2026-10-08)

In a multi-node VM test the QEMU user-net eth0 (10.0.2.15) is per-VM
isolated, yet it wins `$${local_ip_v4}`'s UDP-connect route lookup,
because its DHCP lease owns the default route. Every inter-node
gateway packet then carries source 10.0.2.15, which the peer's OWN
identical user-net address black-holes: the stub's 407 reply to
10.0.2.15 is delivered locally on the STUB. Symptom ladder: the INVITE
is sent (siptrace `send N bytes to udp/[peer]:5060`), the stub even
challenges it, but the reply never returns — while a raw-UDP probe
from an UNBOUND python socket (kernel picks the VLAN source) succeeds
and looks like "network is fine". Fix in the pbx node config:
`networking.useDHCP = false;` plus `networking.defaultGateway` = the
peer's VLAN address (route-lookup only — the gateway host is never
contacted), so sofia binds and sources from eth1.

## mod_xml_curl has NO bearer scheme — unknown auth-scheme values are SILENTLY IGNORED (2026-10-12)

FreeSWITCH 1.11.1's mod_xml_curl (`src/mod/xml_int/mod_xml_curl.c`) parses
`auth-scheme` from xml_curl.conf.xml through a chain that knows
`basic`, `digest`, `NTLM`, `GSS-NEGOTIATE`, and `any` — and ANY OTHER
VALUE FALLS THROUGH WITHOUT A LOG LINE, leaving CURLAUTH_BASIC as the
effective scheme. A binding configured with `auth-scheme="bearer"`
therefore degrades to HTTP Basic silently: FreeSWITCH sends
`Authorization: Basic base64(gateway-credentials)`, the bridge that
expects `Bearer <secret>` answers 401, and every dynamic REGISTER dies
with 403 while the config LOOKS right. Verified in the v1.11.1 source
(2026-10-12, the SUPERB train's T08 run 4). The wire the bridge actually
speaks: `gateway-credentials = "webphone:<secret>"` rendered as Basic
(`modules/freeswitch.nix`), accepted in `fs-directory.py` alongside
Bearer for curl probes. Defense: assert the rendered binding carries
`auth-scheme="basic"` and grep the secret is spliced (the
telephony-webphone-dynamic-directory suite does both). Related trap:
`auth-scheme` typos fail the same silent way — a wrong scheme is
indistinguishable from no scheme.

See also: nixpkgs' freeswitch default module set ships `xml_int.{cdr,
rpc,scgi}` but NOT `xml_int.curl` — the module CRIT-fails to load
SILENTLY (one journal line, easy to miss) and every dynamic REGISTER
403s; the stack mirrors the default list + `xml_int.curl` in
`modules/telephony/freeswitch-modules.nix` (ONE home, resolved against
nixpkgs' module universe by the telephony-eval check).
