#!/usr/bin/env bash
# drvPath/outPath baseline capture + diff for source-only flake edits
# (the issue-#8 flake/ split proof, reusable for later splits).
#
#   scripts/drvpath-baseline.sh capture <out.json>
#   scripts/drvpath-baseline.sh diff <before.json> <after.json>
#
# capture evaluates (never builds) every per-system output family
# (packages, checks, legacyPackages, devShells, formatter) for
# x86_64-linux and aarch64-linux plus the nixosConfigurations toplevels,
# recording {drvPath, outPath} per attribute. --no-eval-cache so a stale
# flake eval cache cannot serve a false SAME (the AGENTS.md eval-cache
# class). diff prints SAME/MOVED/ADDED/REMOVED per attribute and exits 1
# unless every attribute is SAME; only derivations embedding ${self} are
# expected to move across a source-only edit.
set -euo pipefail

usage() {
  echo "usage: $0 capture <out.json> | $0 diff <before.json> <after.json>" >&2
  exit 2
}

[ $# -ge 2 ] || usage
cmd=$1
file=$2

SYSTEMS=(x86_64-linux aarch64-linux)

capture() {
  local out=$1
  local scratch="${out}.parts.d"
  mkdir -p "$scratch"

  python3 - "$out" "$scratch" "${SYSTEMS[@]}" <<'PYEOF'
import json
import pathlib
import subprocess
import sys

out = pathlib.Path(sys.argv[1])
scratch = pathlib.Path(sys.argv[2])
systems = sys.argv[3:]

FAMILIES = ["packages", "checks", "legacyPackages", "devShells"]


def nix_eval(attr, apply_fn, part_file):
    cmd = [
        "nix", "eval", "--no-eval-cache", "--json",
        attr, "--apply", apply_fn,
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        raise SystemExit(f"FAILED: {' '.join(cmd)}")
    data = json.loads(proc.stdout)
    (scratch / part_file).write_text(json.dumps(data, indent=1, sort_keys=True))
    return data


result = {}

# flake-level attrset, not per-system: the toplevels are the strongest
# value-level fingerprints we capture.
configs = nix_eval(
    ".#nixosConfigurations",
    "cs: builtins.mapAttrs (_: c: "
    "let t = c.config.system.build.toplevel; "
    "in { drv = t.drvPath; out = t.outPath; }) cs",
    "nixosConfigurations.json",
)
for name, v in configs.items():
    result[f"nixosConfigurations.{name}"] = v

DRV_MAP = (
    # NB: nix eval --json coerces any attrset with an `outPath` attribute to
    # that string, so the keys must not be named drvPath/outPath.
    "ps: builtins.mapAttrs (_: d: "
    "{ drv = d.drvPath; out = d.outPath; }) ps"
)
for system in systems:
    for family in FAMILIES:
        vals = nix_eval(f".#{family}.{system}", DRV_MAP, f"{family}.{system}.json")
        for name, v in vals.items():
            result[f"{family}.{system}.{name}"] = v
    formatter = nix_eval(
        f".#formatter.{system}",
        "d: { drv = d.drvPath; out = d.outPath; }",
        f"formatter.{system}.json",
    )
    result[f"formatter.{system}"] = formatter

missing = [k for k, v in result.items() if v.get("drv") is None]
if missing:
    raise SystemExit("FAILED: no drvPath for: " + ", ".join(sorted(missing)))

out.write_text(json.dumps(result, indent=1, sort_keys=True) + "\n")
print(f"captured {len(result)} attributes -> {out}")
PYEOF
}

compare() {
  local before=$1
  local after=$2
  python3 - "$before" "$after" <<'PYEOF'
import json
import sys

with open(sys.argv[1]) as f:
    before = json.load(f)
with open(sys.argv[2]) as f:
    after = json.load(f)

counts = {"SAME": 0, "MOVED": 0, "ADDED": 0, "REMOVED": 0}
for key in sorted(set(before) | set(after)):
    b = before.get(key)
    a = after.get(key)
    if b is None:
        verdict = "ADDED"
        print(f"ADDED   {key}")
    elif a is None:
        verdict = "REMOVED"
        print(f"REMOVED {key}")
    elif b == a:
        verdict = "SAME"
        print(f"SAME    {key}")
    else:
        verdict = "MOVED"
        print(f"MOVED   {key}")
        print(f"          before: {b['drv']}")
        print(f"          after:  {a['drv']}")
    counts[verdict] += 1

print()
print(
    f"{counts['SAME']} SAME, {counts['MOVED']} MOVED, "
    f"{counts['ADDED']} ADDED, {counts['REMOVED']} REMOVED"
)
sys.exit(0 if counts["MOVED"] == counts["ADDED"] == counts["REMOVED"] == 0 else 1)
PYEOF
}

case "$cmd" in
  capture)
    [ $# -eq 2 ] || usage
    capture "$file"
    ;;
  diff)
    [ $# -eq 3 ] || usage
    compare "$file" "$3"
    ;;
  *) usage ;;
esac
