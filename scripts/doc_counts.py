#!/usr/bin/env python3
"""Derive the living docs' count claims from the repo instead of trusting
hand-maintained literals (docs-health BUILD rule: "prefer a standing gate
that re-derives doc numbers").

Derives today:
* flake checks (per system) via `nix eval`;
* the stdlib test count via unittest discovery over tests/;
* the pytest-module method count (subset of the above, informative);
* per-module test counts: every "`tests/<name>.py` N" claim in FEATURES.md
  is re-derived by loading tests.<name> with unittest and counting its
  test methods.

Compares them against the count claims in FEATURES.md and AGENTS.md and
reports every mismatch. Exit status: 0 = every derived count matches a
claim, 1 = at least one mismatch (update the docs — the code wins),
2 = usage/self-test failure. (Wired as the doc-counts flake check since
2026-11-07; this docstring keeps the origin note.)
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]

# One regex per claim kind, shared by every reader below.
FLAKE_CHECKS_CLAIM_RE = re.compile(r"(\d+)\s+flake\s+`?checks`?", re.IGNORECASE)
STDLIB_TESTS_CLAIM_RE = re.compile(r"(\d+)\s+stdlib tests", re.IGNORECASE)
MODULE_TEST_COUNT_CLAIM_RE = re.compile(r"`(tests/[A-Za-z0-9_./-]+\.py)`\s+(\d+)")


def derived_check_names(system: str) -> list[str]:
    out = subprocess.run(
        [
            "nix",
            "eval",
            f".#checks.{system}",
            "--apply",
            "builtins.attrNames",
            "--json",
        ],
        capture_output=True,
        text=True,
        check=False,
        cwd=REPO_ROOT,
    )
    if out.returncode != 0:
        raise RuntimeError(f"nix eval checks.{system}: {out.stderr.strip()[:400]}")
    return sorted(json.loads(out.stdout))


def derived_test_count(repo_root: Path = REPO_ROOT) -> int:
    loader = unittest.TestLoader()
    suite = loader.discover(str(repo_root / "tests"), top_level_dir=str(repo_root))
    return suite.countTestCases()


def derived_module_test_count(dotted_module: str) -> int:
    """Method count of a tests.<module> import, via the unittest loader."""
    suite = unittest.defaultTestLoader.loadTestsFromName(dotted_module)
    tests = list(_flatten(suite))
    failed = [t for t in tests if type(t).__name__ in ("_FailedTest", "FailedTest")]
    if failed:
        raise ImportError(f"failed to import: {failed[0].id()}")
    return len(tests)


def _flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from _flatten(item)
        else:
            yield item


def count_claims(repo_root: Path = REPO_ROOT) -> list[tuple[str, str, int]]:
    """(file, claim text, number) for every checks/tests count literal."""
    claims: list[tuple[str, str, int]] = []
    patterns = {
        "FEATURES.md": FLAKE_CHECKS_CLAIM_RE,
        "AGENTS.md": STDLIB_TESTS_CLAIM_RE,
    }
    for name, pattern in patterns.items():
        text = (repo_root / name).read_text(encoding="utf-8", errors="replace")
        for match in pattern.finditer(text):
            claims.append((name, match.group(0).strip(), int(match.group(1))))
    return claims


def module_claim_findings(repo_root: Path = REPO_ROOT) -> list[str]:
    """Human-readable mismatch reports for per-module test-count claims.

    Every occurrence of a backticked `tests/<name>.py` followed by an
    integer in FEATURES.md is re-derived by importing tests.<name> and
    counting its test methods.
    """
    findings: list[str] = []
    text = (repo_root / "FEATURES.md").read_text(encoding="utf-8", errors="replace")
    for match in MODULE_TEST_COUNT_CLAIM_RE.finditer(text):
        rel_path, claimed_raw = match.group(1), match.group(2)
        claimed = int(claimed_raw)
        dotted = rel_path[: -len(".py")].replace("/", ".")
        try:
            actual = derived_module_test_count(dotted)
        except (ImportError, AttributeError, ValueError) as error:
            findings.append(f"FEATURES.md: '{rel_path} {claimed}' -> unloadable module ({error})")
            continue
        status = "ok" if claimed == actual else "MISMATCH"
        if claimed != actual:
            findings.append(f"FEATURES.md: '`{rel_path}` {claimed}' -> {claimed} ({status}; derived {actual})")
    return findings


def self_test() -> int:
    """The claim scanners must find the seeded literals and nothing else,
    and the per-module derivation must flag a wrong count but pass a true
    one."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "FEATURES.md").write_text(
            "- 43 flake `checks` re-derived 2026-10-12; no other checks\n",
            encoding="utf-8",
        )
        (root / "AGENTS.md").write_text(
            "# 169 stdlib tests across six modules; checks: 42 flake checks\n",
            encoding="utf-8",
        )
        found = count_claims(root)
        assert ("FEATURES.md", "43 flake `checks`", 43) in found, found
        assert ("AGENTS.md", "169 stdlib tests", 169) in found, found
        assert all("42 flake checks" not in c[1] for c in found), found

        # per-module claim arms: a throwaway tests package on sys.path
        tests_dir = root / "tests"
        tests_dir.mkdir()
        (tests_dir / "__init__.py").write_text("", encoding="utf-8")
        (tests_dir / "t18_pinmod.py").write_text(
            "import unittest\n\n\nclass Pin(unittest.TestCase):\n    def test_one(self):\n        pass\n\n    def test_two(self):\n        pass\n",
            encoding="utf-8",
        )
        (root / "FEATURES.md").write_text(
            "- 43 flake `checks`\n- pinned by `tests/t18_pinmod.py` 2 methods\n"
            "- overstated `tests/t18_pinmod.py` 5 methods\n",
            encoding="utf-8",
        )
        sys.path.insert(0, str(root))
        # a parent "tests" package may already be imported (unittest
        # discovery, gate runners); evict it so the throwaway package wins
        saved_tests = sys.modules.pop("tests", None)
        saved_pinmod = sys.modules.pop("tests.t18_pinmod", None)
        try:
            positive = module_claim_findings(root)
            # the correct claim (2 methods) must produce no finding
            assert all("t18_pinmod.py` 2" not in line for line in positive), positive
            # the overstated claim (5 methods) must produce exactly one mismatch
            mismatched = [line for line in positive if "`tests/t18_pinmod.py` 5" in line]
            assert len(mismatched) == 1, positive
            assert "MISMATCH" in mismatched[0] and "derived 2" in mismatched[0], mismatched
            assert derived_module_test_count("tests.t18_pinmod") == 2
        finally:
            sys.path.remove(str(root))
            sys.modules.pop("tests.t18_pinmod", None)
            sys.modules.pop("tests", None)
            if saved_tests is not None:
                sys.modules["tests"] = saved_tests
            if saved_pinmod is not None:
                sys.modules["tests.t18_pinmod"] = saved_pinmod
    print("self-test: ok")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__.splitlines()[0],
        epilog=(
            "Exit status: 0 = every derived count matches a doc claim; "
            "1 = at least one mismatch (update the docs); 2 = "
            "usage/self-test failure."
        ),
    )
    parser.add_argument("--system", default="x86_64-linux")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=REPO_ROOT,
        help="tree holding tests/ + FEATURES.md + AGENTS.md "
        "(the flake check passes a store copy; default: this checkout)",
    )
    parser.add_argument(
        "--check-count",
        type=int,
        default=None,
        help="flake checks count provided by the caller (the wired flake "
        "check passes its own attrNames count — a sandboxed check cannot "
        "run nix eval); default: derive via nix eval",
    )
    args = parser.parse_args(argv)

    if args.self_test:
        try:
            return self_test()
        except AssertionError as error:  # an arm regressed: the gate itself is broken
            print(f"{Path(__file__).name}: self-test FAILED: {error}", file=sys.stderr)
            return 2

    findings = 0
    if args.check_count is None:
        try:
            checks = derived_check_names(args.system)
        except RuntimeError as error:
            print(f"derive checks: {error}")
            return 1
        check_count = len(checks)
    else:
        check_count = args.check_count
    tests = derived_test_count(args.repo_root)
    print(f"derived: {check_count} checks on {args.system}; {tests} stdlib tests")

    claims = count_claims(args.repo_root)
    check_claims = [c for c in claims if re.search(r"flake\s+`?checks`?", c[1], re.IGNORECASE)]
    test_claims = [c for c in claims if "stdlib tests" in c[1]]
    for label, actual, group in (
        ("flake checks", check_count, check_claims),
        ("stdlib tests", tests, test_claims),
    ):
        for file, text, number in group:
            status = "ok" if number == actual else "MISMATCH"
            print(f"{file}: '{text}' -> {number} ({status}; derived {actual})")
            if number != actual:
                findings += 1
        if not group:
            print(f"no '{label}' claim found in FEATURES.md/AGENTS.md (add one or drop the claim class)")

    for line in module_claim_findings(args.repo_root):
        print(line)
        findings += 1

    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
