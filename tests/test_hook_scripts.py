"""Hermetic end-to-end tests for the five operator shell scripts
(lock-move canary, hook heal, selfheal drill, relock ladder, scrub
check). Each test builds a throw-away git repository under
/tmp/t18-scripts and runs the script with bash; every git call runs with
HOME, GIT_CONFIG_GLOBAL and GIT_CONFIG_NOSYSTEM pinned to the sandbox.
"""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = REPO_ROOT / "scripts"
SCRATCH_BASE = Path("/tmp/t18-scripts")

HERMETIC_ENV_KEYS = {
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "TERM": "dumb",
}


def git_env(home: Path) -> dict[str, str]:
    env = dict(os.environ)
    env.update(HERMETIC_ENV_KEYS)
    env["HOME"] = str(home)
    return env


class HookScriptSandbox(unittest.TestCase):
    """One throw-away git repo per test, plus a masked HOME for git."""

    def setUp(self) -> None:
        SCRATCH_BASE.mkdir(parents=True, exist_ok=True)
        self._base_tmp = tempfile.TemporaryDirectory(dir=SCRATCH_BASE)
        self.addCleanup(self._base_tmp.cleanup)
        self.base = Path(self._base_tmp.name)
        self.home = self.base / "home"
        self.home.mkdir()
        self.repo = self.base / "repo"
        self.repo.mkdir()
        self.env = git_env(self.home)
        self.git("init", "-b", "main", "-q")
        self.git("config", "user.email", "t18@example.invalid")
        self.git("config", "user.name", "t18-sandbox")

    def git(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["git", *args], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False)

    def commit_all(self, message: str) -> None:
        self.git("add", "-A")
        result = self.git("commit", "-m", message)
        self.assertEqual(result.returncode, 0, result.stderr)

    def run_script(self, script: str, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPTS / script), *args],
            cwd=self.repo,
            env=self.env,
            capture_output=True,
            text=True,
            check=False,
        )

    def write(self, rel: str, content: str, executable: bool = False) -> Path:
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        if executable:
            path.chmod(0o755)
        return path


class LockMoveCanaryTests(HookScriptSandbox):
    CANARY_HOOK = (
        "#!/usr/bin/env python3\nimport sys\nmsg = open(sys.argv[1]).read()\nsys.exit(0 if 'relock' in msg else 1)\n"
    )

    def _write_lock(self) -> None:
        self.write(
            "flake.lock",
            json.dumps(
                {
                    "nodes": {
                        "root": {"inputs": {"webphone": "webphone"}, "locked": {}},
                        "webphone": {"locked": {"rev": "a" * 40, "narHash": "sha256-AAAA="}},
                    },
                    "version": 7,
                }
            ),
        )

    def _seed(self, with_lock: bool) -> None:
        # the canary's installed hook execs the clone's own
        # scripts/lock_move_hook.py, so seed a minimal tripwire stand-in
        self.write(
            "scripts/lock_move_hook.py",
            "import sys\nmsg = open(sys.argv[1]).read()\nsys.exit(0 if 'relock' in msg else 1)\n",
        )
        if with_lock:
            self._write_lock()
        self.commit_all("seed repo")

    def _install_hook(self) -> None:
        # installed only after seeding so the seed commit itself is not gated
        hooks = self.repo / ".git" / "hooks"
        hooks.mkdir(parents=True, exist_ok=True)
        hook = hooks / "commit-msg"
        hook.write_text(self.CANARY_HOOK, encoding="utf-8")
        hook.chmod(0o755)

    def test_canary_fails_when_nothing_is_staged(self) -> None:
        # no flake.lock in the repo: the mutation edits nothing, git stages
        # nothing, and the old canary mistook the empty commit failure for a pass
        self._seed(with_lock=False)
        self._install_hook()
        result = self.run_script("lock-move-canary.sh")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("NOT staged", result.stdout + result.stderr)

    def test_canary_passes_on_a_healthy_tripwire(self) -> None:
        self._seed(with_lock=True)
        self._install_hook()
        result = self.run_script("lock-move-canary.sh")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("lock-move canary green", result.stdout)


class HealPreCommitHookTests(HookScriptSandbox):
    def _install_old_hook(self) -> Path:
        hooks = self.repo / ".git" / "hooks"
        hooks.mkdir(parents=True, exist_ok=True)
        hook = hooks / "pre-commit"
        hook.write_text("#!/bin/sh\necho previous-hook\n", encoding="utf-8")
        hook.chmod(0o755)
        return hook

    def test_missing_source_leaves_previous_hook_in_place(self) -> None:
        old_hook = self._install_old_hook()
        result = self.run_script("heal-pre-commit-hook.sh", "--hooks-dir", str(self.base / "no-such-dir"))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("missing", result.stderr)
        self.assertTrue(old_hook.exists(), "previous hook was removed by a failed heal")
        self.assertEqual(old_hook.read_text(encoding="utf-8"), "#!/bin/sh\necho previous-hook\n")

    def test_hooks_path_is_absolute_after_heal(self) -> None:
        source = self.base / "fixture-hooks"
        source.mkdir()
        for name in ("pre-commit", "commit-msg"):
            (source / name).write_text("#!/bin/sh\necho pre-commit commit-msg gate\n", encoding="utf-8")
            (source / name).chmod(0o755)
        result = self.run_script("heal-pre-commit-hook.sh", "--hooks-dir", str(source))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        hooks_path = self.git("config", "--local", "core.hooksPath").stdout.strip()
        self.assertNotEqual(hooks_path, "")
        self.assertTrue(os.path.isabs(hooks_path), f"core.hooksPath is relative: {hooks_path!r}")
        resolved = (self.repo / ".git" / "hooks").resolve()
        self.assertEqual(Path(hooks_path).resolve(), resolved)
        for name in ("pre-commit", "commit-msg"):
            hook = self.repo / ".git" / "hooks" / name
            self.assertTrue(hook.exists() and os.access(hook, os.X_OK), f"{name} not executable after heal")
        leftovers = [p.name for p in (self.repo / ".git").glob("heal-hooks.*")]
        self.assertEqual(leftovers, [], "heal left a staging directory behind")


class VerifyHookSelfhealTests(HookScriptSandbox):
    HOOK_BODY = "#!/bin/sh\n# pre-commit and commit-msg battery stages\nexit 0\n"

    def _install_both_hooks(self, body: str) -> None:
        hooks = self.repo / ".git" / "hooks"
        hooks.mkdir(parents=True, exist_ok=True)
        for name in ("pre-commit", "commit-msg"):
            hook = hooks / name
            hook.write_text(body, encoding="utf-8")
            hook.chmod(0o755)

    def test_no_lost_files_left_on_success(self) -> None:
        # the heal arm succeeds offline via the heal script's fallback hooks,
        # so every arm of the drill can run green
        self._install_both_hooks(self.HOOK_BODY)
        self.write("scripts/heal-pre-commit-hook.sh", (SCRIPTS / "heal-pre-commit-hook.sh").read_text(encoding="utf-8"))
        self.write("scripts/lock_move_hook.py", "import sys\nsys.exit(0)\n")
        result = self.run_script("verify-hook-selfheal.sh")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lost = list((self.repo / ".git" / "hooks").glob("*.lost"))
        self.assertEqual(lost, [], f".lost files left behind: {lost}")

    def test_no_lost_files_left_on_forced_failure(self) -> None:
        self._install_both_hooks(self.HOOK_BODY)
        # the drill invokes scripts/heal-pre-commit-hook.sh inside the repo
        # under test; leaving it absent forces arm 2 red
        result = self.run_script("verify-hook-selfheal.sh")
        self.assertNotEqual(result.returncode, 0, "expected a forced red drill")
        lost = list((self.repo / ".git" / "hooks").glob("*.lost"))
        self.assertEqual(lost, [], f".lost files left behind on failure: {lost}")
        for name in ("pre-commit", "commit-msg"):
            hook = self.repo / ".git" / "hooks" / name
            self.assertTrue(hook.exists(), f"{name} not restored after failed drill")


class RelockLadderTests(HookScriptSandbox):
    def test_dry_run_prints_no_green_banner(self) -> None:
        log_dir = self.base / "ladder-logs"
        result = self.run_script("relock-ladder.sh", "--dry-run", "--log-dir", str(log_dir))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("ladder green", result.stdout)
        self.assertIn("dry run complete", result.stdout)

    def test_help_prints_usage(self) -> None:
        result = self.run_script("relock-ladder.sh", "--help")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Usage:", result.stdout)


class ScrubCheckHistoryTests(HookScriptSandbox):
    PATTERN = "+4812345678"

    def test_history_labels_addition_and_removal(self) -> None:
        patterns = self.write("patterns.txt", f"{self.PATTERN}\n")
        self.write("note.txt", f"call from {self.PATTERN} recorded\n")
        self.commit_all("add the value")
        (self.repo / "note.txt").write_text("value scrubbed\n", encoding="utf-8")
        self.commit_all("scrub the value")
        result = self.run_script("scrub-check.sh", "--history", "--patterns", str(patterns))
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, output)
        self.assertIn(" addition ", output)
        self.assertIn(" removal ", output)
        self.assertNotIn("edits", output)
        self.assertNotIn("ADDED", output)
        self.assertNotIn("REMOVED", output)


if __name__ == "__main__":
    unittest.main()
