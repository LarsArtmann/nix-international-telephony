#!/usr/bin/env python3
"""Prove that a split of a stdlib service file moved its code verbatim.

Compares the pre-split file with the split entry and its siblings on three
arms: every top-level statement of the old file is AST-identical to a
statement of some new file (formatting and line numbers do not count);
every public name the old module defined is still reachable through the
entry; and, with ``--uses MODULE FILE...``, every ``MODULE.X`` the named
suite files reach still resolves on the entry. Exit 0 only when all three
hold. Formatting changes pass; a dropped branch, a changed constant or a
renamed helper fails.

usage: split_equality.py OLD.py NEW_ENTRY.py SIBLING.py... \
    [--uses MODULE TEST_FILE.py...]
"""

import ast
import importlib.util
import sys


def load(path):
    name = "eq_" + path.replace("/", "_").replace("-", "_").replace(".", "_")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def stmts(path):
    return [
        ast.dump(node)
        for node in ast.parse(open(path).read()).body
        if not (isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant))
        and not (isinstance(node, (ast.Import, ast.ImportFrom)))
        and not (
            isinstance(node, ast.Assign) and all(isinstance(t, ast.Name) and t.id == "__doc__" for t in node.targets)
        )
    ]


args = sys.argv[1:]
if "--uses" in args:
    i = args.index("--uses")
    uses_mod, uses_files, args = args[i + 1], args[i + 2 :], args[:i]
else:
    uses_mod, uses_files = None, []
old, entry, *siblings = args
new_pool = {}
for path in [entry, *siblings]:
    for dump in stmts(path):
        new_pool.setdefault(dump, path)
missing = [(d[:80], path) for d, path in ((d, None) for d in stmts(old)) if d not in new_pool]
old_mod, new_mod = load(old), load(entry)
old_defined = {n.name for n in ast.parse(open(old).read()).body if isinstance(n, (ast.FunctionDef, ast.ClassDef))} | {
    t.id
    for n in ast.parse(open(old).read()).body
    if isinstance(n, ast.Assign)
    for t in n.targets
    if isinstance(t, ast.Name)
}
lost = sorted(n for n in old_defined if not n.startswith("_") and not hasattr(new_mod, n))
moved = len([d for d in stmts(old) if d in new_pool and new_pool[d] != entry])
print(
    f"old top-level statements: {len(stmts(old))}; AST-identical somewhere in the split: {len(stmts(old)) - len(missing)}; of which moved to a sibling: {moved}"
)
print(f"old defined public names: {len(old_defined)}; missing from the entry surface: {lost or 'none'}")
if uses_mod:
    import re

    reached = set()
    for path in uses_files:
        reached |= set(re.findall(rf"\b{uses_mod}\.([A-Za-z_]\w*)", open(path).read()))
    unreachable = sorted(n for n in reached if not hasattr(new_mod, n))
    print(
        f"names the suite reaches through `{uses_mod}`: {len(reached)}; missing from the entry surface: {unreachable or 'none'}"
    )
    lost += unreachable
for d, _ in missing:
    print("MISSING", d)
sys.exit(1 if missing or lost else 0)
