# Upstream contributions

Tracked work to give back to the ecosystem, with the evidence we already
hold. Everything here follows the verify-before-filing rule: each item
names the source-level verification behind it.

## nix-ssh-config: keys-only leaves kbd-interactive on

**Filed:** [LarsArtmann/nix-ssh-config#1](https://github.com/LarsArtmann/nix-ssh-config/issues/1)
**RESOLVED upstream in [v0.1.2](https://github.com/LarsArtmann/nix-ssh-config/releases/tag/v0.1.2) (2026-08-29).** The module now defaults
`KbdInteractiveAuthentication` to follow `passwordAuthentication`, so
keys-only means keys-only; our flake input tracks upstream main
(v0.1.3 added VM runtime proofs, a golden `sshd -T` snapshot and new
server options such as `listenAddresses`, `usePam` and
`authenticationMethods`; main additionally emits
`PermitRootLogin "prohibit-password"` for keys-only root) and the
downstream workaround is retired. `tests/ssh.nix` keeps its
`kbdinteractiveauthentication no` assertion — it now guards the upstream
default instead of our workaround. (Historical detail: the workaround was
`extraSettings.KbdInteractiveAuthentication = false` + a VM-test
assertion in `tests/ssh.nix`.)

## nixpkgs: freeswitch unit should order after network-online.target

**Status:** PR prep (not yet filed)

Symptom we hit twice: sofia resolves `$${local_ip_v4}` by
UDP-connecting outward; when no default route exists yet at unit start
it silently binds `127.0.0.1` and the PBX stays unreachable until a
manual restart. On slow-network boots this masquerades as a "profile
start wedge" (full story: our AGENTS.md, "sofia binds" note).

Prep checklist for the nixpkgs PR:

- [ ] Reproduce on stock `services.freeswitch` (no our-module config):
      delay the default route, observe `ss -ltn` binding 127.0.0.1.
- [ ] Change: `after = [ "network-online.target" ]` +
      `wants = [ "network-online.target" ]` in the nixpkgs module's
      unit (nixos/modules/services/misc/freeswitch.nix).
- [ ] Test: a nixosTests variant with a scripted late route.
- [ ] Filing target: NixOS/nixpkgs, `nixos/modules/services/misc`.

## services.telephony upstreamability checklist

What a nixpkgs/FAQ review would ask before this module could move
upstream, in rough order:

1. **Module review shape**: options all typed + described (done),
   `mkIf cfg.enable` wrappers (done), assertions (done — and their
   rejection paths now tested).
2. **nixpkgs module conventions**: no `warnings`, no `mdDoc`, examples
   `literalExpression` where store-pathed (mostly done), option docs
   rendered via `man services.telephony` — needs an options doc pass.
3. **Test suite in nixosTests shape**: our suites are standard
   `testers.nixosTest` modules; the browser suite stays out (chromium
   closure) — upstream would take the SIP-level ones.
4. **The generated-config design**: nixpkgs reviewers historically
   prefer upstreamable generators over XML templating in Nix; the
   strongest pitch is exactly our regression-tested eval checks.
5. **Inputs to drop first**: the flake's only runtime module input is
   nix-ssh-config (host-level, not part of `services.telephony`) —
   the telephony module itself is dependency-free.

Not planned until a real deployment proves the module shape in
production (ROADMAP Q4).

## services.telephony: voicemail-to-email has no mail-identity seam

**Status:** idea, source-verified 2026-10-12 (implement in-repo when the
voicemail email leg is proven live; no external filing needed)

mod_voicemail renders its own From header on the PBX subdomain, which
strict smarthosts reject as an unverified sender. The pbx-artmann
deployment therefore wraps the whole mail path
(pbx-artmann `hosts/pbx/default.nix`, the "telephony-voicemail-mailer"
script): its pbx-tools `voicemail-mail` stage normalizes the From header
to the verified sending domain (pbx-artmann
`internal/voicemailmail/voicemailmail.go:4`), and msmtp gets an explicit
`-f <envelope-from>` from hand-set let-bindings
(`voicemailFromHeader` / `voicemailEnvelopeFrom`). Nothing in this
module surfaces any of that: `services.telephony.voicemail` exposes only
`mailerCommand` (modules/telephony/options/voicemail.nix), so every consumer
re-implements the wrapper dance.

Proposed seam (small, typed, no new secrets):

- `voicemail.mailFromHeader` (nullOr str, default null): the RFC 5322
  From rewritten into the message before the mailer sees it.
- `voicemail.mailEnvelopeFrom` (nullOr str, default null): the RFC 5321
  envelope sender passed to the mailer as sendmail-style `-f`.

When either is set (and mailerCommand is set), the module wraps the
invocation itself: rewrite the header, then pass `-f <envelope>` to the
mailer. The argv contract to preserve is already documented at
modules/freeswitch.nix:63 (`mailerCommand -f <from> <args> <to>`, full
RFC 5322 message on stdin) and pinned end-to-end by pbx-artmann's
`voicemail-mailer-args` flake check. Assertion to carry: setting
`mailFromHeader` requires `mailEnvelopeFrom` — a rewritten header on the
stock envelope re-rejects on strict smarthosts, the exact failure the
rewrite exists to prevent.
