# Nix flake-visibility and eval-cache lessons (long-form)

Moved verbatim from AGENTS.md 2026-12-11 to keep that file inside its size
budget (the same ritual that produced `vm-testing.md` in 2026-09). AGENTS.md
carries a distilled pointer; the evidence and probe recipes live here.
Annotate, never rewrite — append new lessons at the bottom.

## Git-tree flake visibility (proven 2026-10-08, experiment-driven)

- **Untracked files are INVISIBLE to flake evals** — an import of an
  untracked file fails, and nix itself prints the fix
  (`git add <file>`). `git add -N` (intent-to-add, nothing staged) is
  enough to make it visible.
- **Dirty TRACKED content IS visible immediately**: an uncommitted edit
  to a tracked file moves the evaluated drvPath on the next eval (no
  commit needed for CONTENT, only for NEW files). Proven by the
  telephony-eval drvPath A/B/A probe (czyz3r23 -> w0599i1 -> czyz3r23).
- **A clean-tree `nix flake check` failing `path 'X.drv' is not valid`
  is the EVAL CACHE serving a GC'd input derivation**, not a source
  problem: rerun with `--no-eval-cache` (it re-instantiates the missing
  .drvs) before suspecting the tree. Same class as pbx-artmann's
  `nix-fresh-cache*` incidents — the historical "dirty-tree behaves
  inconsistently" observations were almost certainly this cache, not
  the fetcher.
- **The eval cache can green-light a SUITE against the WRONG pin —
  proven both directions (2026-11-07).** Gate-4 anomaly RESOLVED: the
  2026-10-28 webphone suite green at `5f331e6` (while the binary
  demonstrably served the new `agent` key the suite's exact-key-set
  assert rejects) was the cached 814fdb5-era check derivation;
  rerunning the suite at the `be53c99` base with `--no-eval-cache` is
  RED at the `configjs_check.py` key-set assert, exactly as the pin
  honestly should be. No ordering bug exists. Corollary: any suite
  verdict that predates a lock move needs the `--no-eval-cache`
  rerun before it counts (the runbook's post-move note encodes this);
  and an intermittent "path ... is not valid" during CI's parallel
  check eval on a cold store is the same family — raw addToStore'd
  sources from a non-flake nixpkgs re-import losing the race (fixed
  in ci.yml 2026-11-07: serial pre-force + --no-eval-cache).
- **drvPath A/B across flake.nix edits: the plan-era "impossible" claim
  was WRONG, proven 2026-11-08.** vm-test-run derivations (and every
  value-level check) are STABLE under flake.nix edits — the derivation
  inputs are evaluated values (store paths, strings), not the flake
  source. Only derivations embedding `${self}` move on any tree edit
  (format/treefmt, doc-counts `src = self`, docs-drift, markers-test,
  rendering-audit, pre-commit). So the strongest possible refactor
  proof is per-check drvPath byte-equality (covers tester, args, nodes,
  testScript at once) — capture attrNames + drvPaths before, diff
  after, expect only the self-embedding set to move. (Gotchas learned
  the same day: `nix eval .#checks...<suite>.testScript` does NOT work
  — the testers passthru hides testScript behind a self-recursive
  `.test`; eval the suite module import directly instead. And forcing
  `config.assertions` messages can crash on lazily-null interpolations
  — some passing assertions' messages interpolate null values NixOS
  never forces; fingerprint assertion PREDICATE booleans instead.
  Working probe route (2026-11-08 mkForce audit):
  `import (nixpkgs.outPath + "/nixos/lib/testing-python.nix") { system;
  pkgs; }` → `evalTest { imports = [ suite ]; }` → `.config.nodes.machine`
  — machine IS the config, no trailing `.config`; `pkgs.path` is absent
  from this flake's legacyPackages, use `inputs.nixpkgs.outPath`;
  getFlake needs `--impure` and exposes no `self`. Precedence rule that
  audit settled: at each option node the lowest-priority group wins and
  higher defs are DISCARDED — `mkVMOverride` (10) beats `mkForce` (50)
  (the framework's fileSystems made prod-boot's root mkForces inert;
  deleted), attrsOf `mkForce {}` DOES erase sibling leaves (the NIC
  neutralization), list options CONCAT same-priority defs (grub's
  device→devices mirror makes prod-boot's grub.devices force REQUIRED;
  qemu.drives likewise), and a `mkForce` with no competing definition is
  decorative — write a plain assignment instead. Full inventory + probe
  recipe: docs/research/2026-11-08_mkforce-audit.md.)
