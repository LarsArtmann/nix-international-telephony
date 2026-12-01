"""Stdlib tests pinning scripts/doc_counts.py behaviour against temporary
files (never the real FEATURES.md, never nix): claim regexes, the
per-module test-count derivation, exit codes, and the top-level tempfile
import (the module previously imported it only under __main__).
"""

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from typing import cast

REPO_ROOT = Path(__file__).resolve().parents[1]


def _load_doc_counts():
    spec = importlib.util.spec_from_file_location("t18_doc_counts", REPO_ROOT / "scripts" / "doc_counts.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["t18_doc_counts"] = module
    spec.loader.exec_module(module)
    return module


doc_counts = _load_doc_counts()


def _make_pin_package(root: Path, method_count: int) -> None:
    tests_dir = root / "tests"
    tests_dir.mkdir(parents=True, exist_ok=True)
    (tests_dir / "__init__.py").write_text("", encoding="utf-8")
    methods = "\n".join(f"    def test_case_{index}(self):\n        pass\n" for index in range(method_count))
    (tests_dir / "t18_pinmod.py").write_text(
        "import unittest\n\n\nclass Pin(unittest.TestCase):\n" + methods,
        encoding="utf-8",
    )


class ClaimRegexTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)

    def test_finds_seeded_claims(self) -> None:
        (self.root / "FEATURES.md").write_text("- 43 flake `checks` re-derived\n", encoding="utf-8")
        (self.root / "AGENTS.md").write_text("# 169 stdlib tests total\n", encoding="utf-8")
        claims = doc_counts.count_claims(self.root)
        self.assertIn(("FEATURES.md", "43 flake `checks`", 43), claims)
        self.assertIn(("AGENTS.md", "169 stdlib tests", 169), claims)

    def test_ignores_unrelated_numbers(self) -> None:
        (self.root / "FEATURES.md").write_text("- 42 VM suites mentioned in prose\n", encoding="utf-8")
        (self.root / "AGENTS.md").write_text("the number 7 and the word stdlib apart\n", encoding="utf-8")
        self.assertEqual(doc_counts.count_claims(self.root), [])

    def test_flake_check_claim_only_scanned_in_features(self) -> None:
        (self.root / "AGENTS.md").write_text("99 flake `checks` here must be ignored\n", encoding="utf-8")
        (self.root / "FEATURES.md").write_text("", encoding="utf-8")
        self.assertEqual(doc_counts.count_claims(self.root), [])


class ModuleClaimTests(unittest.TestCase):
    """Per-module derivation: `tests/<name>.py` N claims in FEATURES.md."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        _make_pin_package(self.root, method_count=2)
        self._saved_path = list(sys.path)
        self._saved_modules = {
            name: sys.modules.pop(name) for name in ("tests", "tests.t18_pinmod") if name in sys.modules
        }
        sys.path.insert(0, str(self.root))
        self.addCleanup(self._restore)

    def _restore(self) -> None:
        sys.path.remove(str(self.root))
        sys.modules.pop("tests.t18_pinmod", None)
        sys.modules.pop("tests", None)
        sys.path[:] = self._saved_path
        sys.modules.update(cast(dict, self._saved_modules))

    def _features(self, body: str) -> None:
        (self.root / "FEATURES.md").write_text(body, encoding="utf-8")

    def test_matching_claim_yields_no_finding(self) -> None:
        self._features("pinned by `tests/t18_pinmod.py` 2 methods\n")
        self.assertEqual(doc_counts.module_claim_findings(self.root), [])

    def test_mismatched_claim_yields_one_mismatch(self) -> None:
        self._features("overstated `tests/t18_pinmod.py` 5 methods\n")
        findings = doc_counts.module_claim_findings(self.root)
        self.assertEqual(len(findings), 1, findings)
        self.assertIn("MISMATCH", findings[0])
        self.assertIn("derived 2", findings[0])

    def test_unloadable_module_yields_finding(self) -> None:
        self._features("`tests/t18_missing.py` 3 methods\n")
        findings = doc_counts.module_claim_findings(self.root)
        self.assertEqual(len(findings), 1, findings)
        self.assertIn("unloadable", findings[0])

    def test_derived_module_test_count(self) -> None:
        self.assertEqual(doc_counts.derived_module_test_count("tests.t18_pinmod"), 2)


class ExitCodeAndImportTests(unittest.TestCase):
    def test_tempfile_imported_at_module_top(self) -> None:
        # the import-order trap: self_test() needs tempfile at call time,
        # not only when the file is executed as __main__
        self.assertIsNotNone(getattr(doc_counts, "tempfile", None))

    def test_self_test_passes(self) -> None:
        self.assertEqual(doc_counts.self_test(), 0)

    def test_exit_zero_when_every_claim_matches(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "FEATURES.md").write_text("- 43 flake `checks`\n", encoding="utf-8")
            (root / "AGENTS.md").write_text("0 stdlib tests\n", encoding="utf-8")
            _make_pin_package(root, 2)
            self.assertEqual(doc_counts.main(["--repo-root", str(root), "--check-count", "43"]), 0)

    def test_exit_one_on_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "FEATURES.md").write_text("- 7 flake `checks`\n", encoding="utf-8")
            (root / "AGENTS.md").write_text("", encoding="utf-8")
            _make_pin_package(root, 2)
            self.assertEqual(doc_counts.main(["--repo-root", str(root), "--check-count", "43"]), 1)


if __name__ == "__main__":
    unittest.main()
