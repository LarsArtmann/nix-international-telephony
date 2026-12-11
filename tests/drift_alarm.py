#!/usr/bin/env python3
"""Drift alarm: keep TODO_LIST.md rows honest against FEATURES.md and the tree.

Doc drift in this repo historically needed archaeology to notice (a feature
shipped, its TODO row survived, and sessions re-did or re-triaged finished
work, see the 2026-08-27 docs-health audit). This script makes the drift a
gate error instead. Five failure classes:

1. Duplication: a TODO task whose stable identifiers (backtick-quoted
   spans, e.g. option or file names) overlap a FULLY_FUNCTIONAL FEATURES
   row is presumed to describe already-shipped work. Two shared
   identifiers always flag; a single identifier that is an option-style
   path (dotted lowercase, like recording.retentionDays) flags on its
   own, while generic single tokens (a shared file path or port number)
   do not.
2. Archived-snapshot citation: a row citing a path under an archived/
   directory points at history no future session will be routed to.
3. Live-snapshot citation: a row citing docs/status/ or docs/planning/
   (not yet archived) will rot into class 2 the day the snapshot is
   filed away; evidence for open work belongs in living docs or code.
4. Ghost citation: a cited repo-relative path that does not exist in
   the source tree the gate runs against (the 2026-09-18 round-4
   rebuild repaired two of these by hand; the gate catches the class).
5. Table damage: a markdown table row must sit in one contiguous block
   with its header and carry the header's cell count. `dprint fmt`
   reflows a table to the HEADER's width and SILENTLY DROPS overflow
   cells, and a row appended without its leading newline lands inside
   the previous row or after a blank line that splits the table (the
   2026-12-11 docs pass lost three TODO rows this way, then left two
   orphaned rows behind when they were restored).

Usage: drift_alarm.py TODO_LIST.md FEATURES.md [repo-root]
       drift_alarm.py --self-test

repo-root defaults to the TODO file's parent directory (correct for
local runs); the flake check passes the flake source explicitly because
a per-file store path lands directly in /nix/store with no tree around
it.
"""

import re
import sys
import tempfile
from pathlib import Path

BACKTICK = re.compile(r"`([^`]+)`")
# Option-style identifier: lowercase first segment, dotted, e.g.
# recording.retentionDays or services.telephony. Dashes/slashes (file
# paths, package names) deliberately do not match: too easy to share
# incidentally across distinct work items.
OPTION_PATH = re.compile(r"^[a-z][a-zA-Z0-9]*(\.[a-zA-Z0-9]+)+$")
STATUS_FULLY = "FULLY_FUNCTIONAL"
SNAPSHOT_DIRS = ("docs/status/", "docs/planning/")
ARCHIVED = "archived/"
# Plain-text path candidates: must not start mid-path (so absolute
# paths like /var/tmp are never matched at their second segment).
PLAIN_PATH = re.compile(r"(?<![\w/])[A-Za-z][\w.-]*(?:/[\w.-]+)+")
GLOB_CHARS = set("*?[]")
# Gitignored operator-local files: they exist on the operator's machine
# but never in the flake source this gate sees (the committed *.example
# template is the in-repo contract).
LOCAL_ONLY_PATHS = {"secrets/scrub-patterns.txt"}
# A separator row is the `| --- | --- |` line under a table header; a
# data row sitting alone with no separator under it was split off by a
# blank line.
TABLE_SEPARATOR = re.compile(r"^\|[\s:*=|-]+$")


def table_rows(text: str):
    """Yield the cell list of every markdown table data row."""
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("|") or set(line) <= {"|", "-", " ", ":"}:
            continue
        cells = [c.strip() for c in line.strip("|").split("|")]
        if cells and cells[0]:
            yield cells


def is_relative_path(text: str) -> bool:
    """A candidate citation that can resolve inside the repo source."""
    return (
        "/" in text
        and not text.startswith("/")
        and not (set(text) & GLOB_CHARS)
        and not any(char.isspace() for char in text)
    )


def cited_paths(row_text: str) -> set[str]:
    """All repo-relative path candidates cited anywhere in a row.

    Two tiers: backticked spans containing a slash (the stable-name
    convention for citations) and plain-text candidates that carry a
    dot, so annotated mentions like "see docs/deploy.md (section 3)"
    still resolve. The dot filter keeps section refs like P31/P32 from
    being mistaken for paths. Absolute paths and globs are out of scope.
    """
    candidates = set()
    for span in BACKTICK.findall(row_text):
        if is_relative_path(span):
            candidates.add(span)
    for match in PLAIN_PATH.findall(row_text):
        if "." in match and is_relative_path(match):
            candidates.add(match)
    return candidates


def missing_paths(row_text: str, repo_root: Path) -> list[str]:
    """Cited candidates that resolve to nothing in the source tree."""
    return [
        path
        for path in sorted(cited_paths(row_text))
        if path not in LOCAL_ONLY_PATHS and not (repo_root / path).exists()
    ]


def normalize_status(cell: str) -> str:
    """Strip emoji / backticks / whitespace: '🟡 `PARTIALLY_FUNCTIONAL`' ->
    'PARTIALLY_FUNCTIONAL'."""
    return re.sub(r"[^A-Za-z0-9_]", "", cell)


def _table_line(line: str) -> bool:
    stripped = line.strip()
    return stripped.startswith("|") and not set(stripped) <= {"|", "-", " ", ":"}


def _table_pause(line: str) -> bool:
    """A line that belongs to a table but carries no cells: blank or a
    separator row. Crossing one keeps the current table's state (the
    separator sits BETWEEN the header and the data rows)."""
    stripped = line.strip()
    return not stripped or set(stripped) <= {"|", "-", " ", ":"}


def features_status_failures(features_text: str) -> list[str]:
    """Legend-vs-usage arm: every Status cell in FEATURES.md must use
    exactly a label the document's own legend defines (a `PARTIALLY_DONE`
    passed three review rounds before the 2026-09-30 lint). The legend
    table is the one headed `| Status | Meaning |` (first column carries
    the labels); feature tables are those whose second header cell is
    `Status`. No legend in the document -> the arm skips (imported
    fixtures in the self-test rely on that)."""
    lines = features_text.splitlines()
    legend_labels: set[str] = set()
    failures: list[str] = []

    in_legend = False
    for line in lines:
        if not _table_line(line):
            if not _table_pause(line):
                in_legend = False
            continue
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if cells[:2] == ["Status", "Meaning"]:
            in_legend = True
            continue
        if in_legend and cells:
            label = normalize_status(cells[0])
            if label:
                legend_labels.add(label)
    if not legend_labels:
        return []

    in_feature_table = False
    for line in lines:
        if not _table_line(line):
            if not _table_pause(line):
                in_feature_table = False
            continue
        cells = [cell.strip() for cell in line.strip("|").split("|")]
        if len(cells) < 2:
            continue
        if cells[:2] == ["Status", "Meaning"]:
            continue
        if cells[:2] == ["Feature", "Status"]:
            in_feature_table = True
            continue
        if not in_feature_table:
            continue
        status = normalize_status(cells[1])
        if status not in legend_labels:
            failures.append(
                "FAIL: FEATURES.md status cell is not a legend label\n"
                f"  feature row: {cells[0]}\n"
                f"  status cell: {cells[1] or '(empty)'}\n"
                f"  legend labels: {', '.join(sorted(legend_labels))}\n"
                "  (a status outside the vocabulary makes the inventory"
                " unauditable; use a legend label or extend the legend)"
            )
    return failures


def table_integrity_failures(text: str, label: str) -> list[str]:
    """Row-shape arm: every table row must sit in one contiguous block with
    its header and carry the header's cell count.

    This is the formatter-damage class. `dprint fmt` reflows a table to
    the HEADER's column count and silently drops overflow cells, and a
    row appended without its leading newline lands inside the previous
    row or after a blank line that splits the table.
    """
    failures: list[str] = []
    lines = text.splitlines()
    total = len(lines)
    index = 0
    while index < total:
        if not lines[index].startswith("|"):
            index += 1
            continue
        block: list[tuple[int, str]] = []
        while index < total and lines[index].startswith("|"):
            block.append((index + 1, lines[index]))
            index += 1
        if len(block) == 1 and not TABLE_SEPARATOR.match(block[0][1]):
            failures.append(
                f"FAIL: {label} table row is orphaned (line {block[0][0]})\n"
                f"  row: {block[0][1].strip()[:140]}\n"
                "  (a blank line split the table; append rows as whole"
                " lines with their leading newline)"
            )
            continue
        header_width = block[0][1].replace("\\|", "").count("|")
        for line_number, row in block[1:]:
            row_width = row.replace("\\|", "").count("|")
            if row_width != header_width:
                failures.append(
                    f"FAIL: {label} table row has {row_width} pipe(s), its"
                    f" header has {header_width} (line {line_number})\n"
                    f"  row: {row.strip()[:140]}\n"
                    "  (a formatter reflows to the header width and drops"
                    " overflow cells; a literal pipe in a cell needs `\\|`)"
                )
    return failures


def collect_failures(todo_text: str, features_text: str, repo_root: Path) -> list[str]:
    """Return one report block per gate violation (empty list = pass)."""
    failures: list[str] = []

    failures.extend(table_integrity_failures(todo_text, "TODO_LIST.md"))
    failures.extend(table_integrity_failures(features_text, "FEATURES.md"))

    shipped: list[tuple[str, set[str]]] = []
    for line in features_text.splitlines():
        if STATUS_FULLY not in line:
            continue
        rows = list(table_rows(line))
        if rows:
            feature = rows[0][0]
            shipped.append((feature, set(BACKTICK.findall(feature))))

    for cells in table_rows(todo_text):
        task = cells[0]
        row_text = " | ".join(cells)

        task_ids = set(BACKTICK.findall(task))
        for feature, feature_ids in shipped:
            shared = task_ids & feature_ids
            duplicates_work = len(shared) >= 2 or any(OPTION_PATH.match(s) for s in shared)
            if shared and duplicates_work:
                failures.append(
                    "FAIL: TODO_LIST row duplicates a FULLY_FUNCTIONAL feature\n"
                    f"  todo-list row: {task}\n"
                    f"  shipped feature: {feature}\n"
                    f"  shared identifiers: {', '.join(sorted(shared))}\n"
                    "  (delete the TODO row, or the feature status is lying)"
                )

        for path in sorted(cited_paths(row_text)):
            if not any(directory in path for directory in SNAPSHOT_DIRS):
                continue
            if ARCHIVED in path:
                failures.append(
                    "FAIL: TODO_LIST row cites an archived/ snapshot as evidence\n"
                    f"  todo-list row: {task}\n"
                    f"  cited path: {path}\n"
                    "  (archived reports are history; cite code or a live doc)"
                )
            else:
                failures.append(
                    "FAIL: TODO_LIST row cites a not-yet-archived snapshot\n"
                    f"  todo-list row: {task}\n"
                    f"  cited path: {path}\n"
                    "  (docs/status and docs/planning are point-in-time"
                    " snapshots; cite a living doc or code so the row"
                    " survives their archival)"
                )

        for path in missing_paths(row_text, repo_root):
            failures.append(
                "FAIL: TODO_LIST row cites a path missing from the tree\n"
                f"  todo-list row: {task}\n"
                f"  missing path: {path}\n"
                "  (a moved or deleted file; fix the citation or the path)"
            )

    failures.extend(features_status_failures(features_text))

    return failures


def self_test() -> int:
    """Negative tests: every arm must fire on crafted violations and stay
    silent on the control rows next to them."""
    features = "| Feature | Status |\n| --- | --- |\n| `recording.retentionDays` auto-delete | FULLY_FUNCTIONAL |\n"

    def todo(row: str) -> str:
        return f"| Task | Status |\n| --- | --- |\n{row}"

    cases = [
        (
            "control backticked live path",
            "| polish `docs/exists.md` wording | TODO |",
            None,
        ),
        (
            "control plain-text live path",
            "| discussed in docs/exists.md already | TODO |",
            None,
        ),
        ("control absolute path", "| kill `/var/tmp/fspbx-trial` | TODO |", None),
        ("control glob", "| batch `scripts/*.sh` checks | TODO |", None),
        ("control section ref", "| rerun the P31/P32 probes | TODO |", None),
        (
            "control gitignored local file",
            "| rotate keys per `secrets/scrub-patterns.txt` | TODO |",
            None,
        ),
        (
            "duplication",
            "| add `recording.retentionDays` again | TODO |",
            "duplicates a FULLY_FUNCTIONAL",
        ),
        (
            "ghost backticked",
            "| fix `docs/missing.md` drift | TODO |",
            "missing path: docs/missing.md",
        ),
        (
            "ghost plain-text",
            "| read docs/missing-too.md closely | TODO |",
            "missing path: docs/missing-too.md",
        ),
        (
            "archived snapshot",
            "| see `docs/status/archived/2026-01-01_a.md` | TODO |",
            "archived/ snapshot",
        ),
        (
            "live status snapshot",
            "| see `docs/status/2026-01-02_b.md` | TODO |",
            "docs/status/2026-01-02_b.md",
        ),
        (
            "live planning snapshot",
            "| see `docs/planning/2026-01-03_c.md` | TODO |",
            "docs/planning/2026-01-03_c.md",
        ),
    ]

    broken = 0
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "docs").mkdir()
        (root / "docs" / "exists.md").write_text("live doc\n")
        for label, row, expected in cases:
            got = collect_failures(todo(row), features, root)
            if expected is None:
                if got:
                    broken += 1
                    print(f"SELF-TEST FAIL ({label}): control row was flagged:")
                    for block in got:
                        print(block)
                else:
                    print(f"self-test ok (control clean): {label}")
            elif not any(expected in block for block in got):
                broken += 1
                print(f"SELF-TEST FAIL ({label}): expected a report containing {expected!r}")
            else:
                print(f"self-test ok (arm fires): {label}")

    # Table-integrity arm: a split table and an overflow cell must fire,
    # a well-formed table (and a cell holding an escaped pipe) stays clean.
    good_table = "| Task | Status |\n| --- | --- |\n| one | TODO |\n| two | TODO |\n"
    if table_integrity_failures(good_table, "fixture"):
        broken += 1
        print("SELF-TEST FAIL (table integrity): a well-formed table was flagged")
    else:
        print("self-test ok (control clean): table integrity")
    escaped_pipe = "| Task | Status |\n| --- | --- |\n| `a \\| b` | TODO |\n"
    if table_integrity_failures(escaped_pipe, "fixture"):
        broken += 1
        print("SELF-TEST FAIL (table integrity): an escaped pipe was counted as a cell")
    else:
        print("self-test ok (control clean): escaped pipe in a cell")
    split_table = "| Task | Status |\n| --- | --- |\n| one | TODO |\n\n| two | TODO |\n"
    if not any("orphaned" in block for block in table_integrity_failures(split_table, "fixture")):
        broken += 1
        print("SELF-TEST FAIL (table integrity): a blank-line split was not flagged")
    else:
        print("self-test ok (arm fires): blank-line split")
    overflow = "| Task | Status |\n| --- | --- |\n| one | TODO | extra |\n"
    if not any("pipe(s)" in block for block in table_integrity_failures(overflow, "fixture")):
        broken += 1
        print("SELF-TEST FAIL (table integrity): an overflow cell was not flagged")
    else:
        print("self-test ok (arm fires): overflow cell")

    # Legend-vs-usage arm: a status outside the document's own legend
    # must fire; a legend label next to it must stay clean. The fixture
    # builds a minimal FEATURES with both rows.
    legend_features = (
        "## Status legend\n\n"
        "| Status | Meaning |\n"
        "| --- | --- |\n"
        "| 🟢 `FULLY_FUNCTIONAL` | works |\n"
        "| ⚪ `PLANNED` | not yet |\n"
        "\n"
        "## Area\n\n"
        "| Feature | Status | Notes |\n"
        "| --- | --- | --- |\n"
        "| honest row | 🟢 `FULLY_FUNCTIONAL` | clean |\n"
        "| liar row | 🟡 `PARTIALLY_DONE` | outside the vocabulary |\n"
    )
    got = features_status_failures(legend_features)
    if len(got) == 1 and "PARTIALLY_DONE" in got[0]:
        print("self-test ok (arm fires): legend-vs-usage")
    else:
        broken += 1
        print("SELF-TEST FAIL (legend-vs-usage): expected exactly the PARTIALLY_DONE row to fire")
        for block in got:
            print(block)
    if features_status_failures("| Feature | Status |\n| --- | --- |\n| no legend | X |"):
        broken += 1
        print("SELF-TEST FAIL (legend-vs-usage): no-legend document must skip the arm")

    if broken:
        print(f"FAIL: {broken} drift_alarm self-test case(s) broken")
        return 1
    print("PASS: drift_alarm self-test (every arm fires, every control clean)")
    return 0


def main() -> int:
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        return self_test()
    if len(sys.argv) not in (3, 4):
        print(__doc__, file=sys.stderr)
        return 2
    todo_path = Path(sys.argv[1])
    todo_text = todo_path.read_text()
    features_text = Path(sys.argv[2]).read_text()
    repo_root = Path(sys.argv[3]) if len(sys.argv) == 4 else todo_path.resolve().parent

    failures = collect_failures(todo_text, features_text, repo_root)
    if failures:
        for block in failures:
            print(block)
        return 1
    print("PASS: TODO_LIST rows agree with FEATURES.md, cite live paths only")
    return 0


if __name__ == "__main__":
    sys.exit(main())
