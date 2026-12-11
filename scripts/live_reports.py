#!/usr/bin/env python3
"""Cadence tripwire for the live status-report corpus.

The docs-health battery's `cadence` gate counts the unarchived snapshots
under ``docs/status/`` and fails above a threshold. None of this repo's
native checks covered that rule, so on 2026-12-11 the corpus reached 16
live reports against a threshold of 15 and only a full host run of
``docs-gates`` saw it; every wired flake check stayed green.

This script is the repo-side tripwire for that ONE rule. It is not a
re-implementation of the docs-gates battery: freshness, annotations,
routing, citations and the rest stay with docs-gates and with the
native marker/rendering/drift checks.

Two arms:

* count -- the number of ``*.md`` files directly under the status dir
  (subdirectories such as ``archived/`` are ignored). Deterministic,
  so it is safe inside a flake check.
* age -- the oldest report's age in days, parsed from the
  ``YYYY-MM-DD_HH-MM_`` filename prefix. DISABLED by default
  (``--max-age-days 0``) because a build result that moves with the
  wall clock is not reproducible; pass a threshold (and ``--today``)
  for a deliberate manual run.

Exit status: 0 = green, 1 = findings, 2 = usage/self-test failure.
"""

from __future__ import annotations

import argparse
import datetime as dt
import re
import sys
import tempfile
from pathlib import Path

DEFAULT_MAX_LIVE = 15
STAMP_RE = re.compile(r"^(\d{4})-(\d{2})-(\d{2})_(\d{2})-(\d{2})")


def report_dates(status_dir: Path) -> tuple[list[Path], list[tuple[Path, dt.date]]]:
    """(all live reports, those whose filename carries a parseable date)."""
    reports = sorted(p for p in status_dir.glob("*.md") if p.is_file())
    dated: list[tuple[Path, dt.date]] = []
    for path in reports:
        match = STAMP_RE.match(path.name)
        if not match:
            continue
        try:
            dated.append((path, dt.date(*map(int, match.groups()[:3]))))
        except ValueError:
            continue
    return reports, dated


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description="Fail when too many status reports stay unarchived.",
    )
    parser.add_argument("status_dir", help="the live corpus, e.g. docs/status")
    parser.add_argument(
        "--max-live",
        type=int,
        default=DEFAULT_MAX_LIVE,
        help=f"maximum unarchived reports (default {DEFAULT_MAX_LIVE})",
    )
    parser.add_argument(
        "--max-age-days",
        type=int,
        default=0,
        help="oldest allowed report age in days; 0 disables the age arm",
    )
    parser.add_argument(
        "--today",
        help="YYYY-MM-DD override for the age arm (reproducible manual runs)",
    )
    args = parser.parse_args(argv)

    status_dir = Path(args.status_dir)
    if not status_dir.is_dir():
        print(f"live-reports: not a directory: {status_dir}", file=sys.stderr)
        return 2

    reports, dated = report_dates(status_dir)
    findings = 0

    print(f"live-reports: {len(reports)} unarchived report(s) in {status_dir} (threshold {args.max_live})")
    if len(reports) > args.max_live:
        findings += 1
        print(
            f"live-reports: OVERDUE — {len(reports)} live reports against a threshold of "
            f"{args.max_live}; archive at least {len(reports) - args.max_live} "
            "(annotate, gate, git mv: scripts/archive_snapshot.py)"
        )

    if dated:
        oldest_path, oldest = min(dated, key=lambda item: item[1])
        today = dt.date.fromisoformat(args.today) if args.today else dt.date.today()
        age = (today - oldest).days
        print(f"live-reports: oldest {oldest_path.name} is {age} day(s) old")
        if args.max_age_days and age > args.max_age_days:
            findings += 1
            print(f"live-reports: STALE — oldest report is {age} day(s) old against a threshold of {args.max_age_days}")
        undated = [p.name for p in reports if p not in {d[0] for d in dated}]
    else:
        undated = [p.name for p in reports]
    if undated:
        print(f"live-reports: {len(undated)} report(s) without a date prefix (counted, not aged): {', '.join(undated)}")

    if findings:
        print("live-reports: FAIL")
        return 1
    print("live-reports: PASS")
    return 0


def self_test() -> int:
    """Both arms, both polarities, on synthetic corpora."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        corpus = root / "status"
        corpus.mkdir()
        (corpus / "archived").mkdir()

        def stamp(tag: str, count: int) -> None:
            for i in range(count):
                (corpus / f"2026-12-{10 + i:02d}_{i:02d}-00_{tag}.md").touch()

        # green: exactly at the threshold
        stamp("at", 3)
        assert main([str(corpus), "--max-live", "3"]) == 0, "threshold equal must pass"
        # red: one over
        stamp("over", 1)
        assert main([str(corpus), "--max-live", "3"]) == 1, "threshold+1 must fail"
        # archived/ is ignored (it holds no .md here, but the glob must not recurse)
        (corpus / "archived" / "2026-01-01_00-00_old.md").touch()
        assert main([str(corpus), "--max-live", "4"]) == 0, "archived/ must not count"

        # age arm: disabled by default, enforced when asked
        assert main([str(corpus), "--max-live", "9", "--today", "2026-12-19"]) == 0, "age arm off by default"
        assert main([str(corpus), "--max-live", "9", "--max-age-days", "3", "--today", "2026-12-19"]) == 1, (
            "age arm must fail"
        )
        assert main([str(corpus), "--max-live", "9", "--max-age-days", "30", "--today", "2026-12-19"]) == 0, (
            "age arm must pass"
        )

        # undated reports are counted, never crash the age arm
        (corpus / "notes.md").touch()
        assert main([str(corpus), "--max-live", "5", "--max-age-days", "30", "--today", "2026-12-19"]) == 0, (
            "undated counted"
        )

        # a missing directory is a usage error, not a silent pass
        assert main([str(root / "nope")]) == 2, "missing dir must be usage error"
    print("live-reports self-test: PASS")
    return 0


if __name__ == "__main__":
    if "--self-test" in sys.argv[1:]:
        sys.exit(self_test())
    sys.exit(main(sys.argv[1:]))
