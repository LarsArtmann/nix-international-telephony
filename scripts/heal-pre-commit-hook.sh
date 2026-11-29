#!/usr/bin/env bash
# Heal the repo's pre-commit hook installation.
#
# Why this exists (2026-09-29): git-hooks.nix installs the hook only on
# `nix develop` entry and REFUSES to reinstall while .pre-commit-config.yaml
# exists, and `pre-commit install` refuses whenever core.hooksPath is set
# (the global ~/.gitconfig sets core.hookspath=.githooks). Once the hook
# file vanishes (fresh clone metadata, .git/hooks cleanup, git upgrade),
# every daemon commit runs ungated — the auto-commit daemon itself cannot
# bypass an INSTALLED hook (it shells out to `git commit` without
# --no-verify; verified against go-commit v0.9.0 source), so restoring the
# file closes the gap completely.
#
# Safety contract: new hook files are built in a temporary directory next
# to the target and moved into place only once complete, so a reader never
# sees a half-written hook. Any failure before the swap leaves the
# previous hooks untouched and exits non-zero saying what failed.
# core.hooksPath is anchored ABSOLUTE (a relative anchor silently disarms
# linked git worktrees, whose .git file resolves against a different cwd).
#
# Usage: scripts/heal-pre-commit-hook.sh [--hooks-dir DIR]
#   --hooks-dir DIR  install pre-commit and commit-msg from DIR instead of
#                    the devshell/pre-commit path (hermetic, offline)
set -euo pipefail

hooks_dir=""
while [ $# -gt 0 ]; do
	case "$1" in
	--hooks-dir)
		[ $# -ge 2 ] || {
			echo "heal-pre-commit-hook: --hooks-dir needs a directory" >&2
			exit 2
		}
		hooks_dir="$2"
		shift
		;;
	-h | --help)
		sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
		exit 0
		;;
	*)
		echo "heal-pre-commit-hook: unknown arg: $1" >&2
		exit 2
		;;
	esac
	shift
done

root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
	echo "heal-pre-commit-hook: not inside a git repository" >&2
	exit 2
}
cd "$root"

hook=".git/hooks/pre-commit"
commit_msg_hook=".git/hooks/commit-msg"

both_hooks_present() {
	[ -x "$hook" ] && [ -x "$commit_msg_hook" ]
}

# Build BOTH hook files completely inside a staging directory first; only
# after both exist and are executable are they renamed into place.
build_staged_hook() {
	local name="$1"
	if [ -n "$hooks_dir" ]; then
		if [ ! -f "$hooks_dir/$name" ]; then
			echo "heal-pre-commit-hook: hook source '$hooks_dir/$name' missing — previous hooks left untouched" >&2
			return 1
		fi
		cp "$hooks_dir/$name" "$stage/$name"
	else
		cat >"$stage/$name" <<STUB
#!/usr/bin/env bash
# installed by scripts/heal-pre-commit-hook.sh (offline fallback): fail
# closed rather than let a commit run ungated
root="\$(git rev-parse --show-toplevel)" || exit 1
STUB
		if [ "$name" = "pre-commit" ]; then
			cat >>"$stage/$name" <<'STUB'
if [ -f "$root/.pre-commit-config.yaml" ] && command -v pre-commit >/dev/null 2>&1; then
	exec pre-commit run
fi
echo "pre-commit hook missing its real backend — commit blocked (rerun scripts/heal-pre-commit-hook.sh)" >&2
exit 1
STUB
		else
			cat >>"$stage/$name" <<'STUB'
# commit-msg gate: attribute lock moves via the repo's lock_move_hook
exec python3 "$root/scripts/lock_move_hook.py" "$1"
STUB
		fi
	fi
	chmod +x "$stage/$name"
}

swap_staged_hooks_in() {
	mkdir -p "$root/.git/hooks"
	# Same filesystem: each rename is atomic, so a reader never sees a
	# half-written hook.
	mv -f "$stage/pre-commit" "$hook"
	mv -f "$stage/commit-msg" "$commit_msg_hook"
}

if both_hooks_present; then
	echo "heal-pre-commit-hook: $hook and $commit_msg_hook already present — nothing to do."
else
	stage="$(mktemp -d "$root/.git/heal-hooks.XXXXXXXX")"
	cleanup_stage() { rm -rf "$stage"; }
	trap cleanup_stage EXIT

	if [ -n "$hooks_dir" ]; then
		# Hermetic path: install the given files, no devshell involved.
		build_staged_hook pre-commit && build_staged_hook commit-msg || exit 1
		swap_staged_hooks_in
	else
		# Preferred path 1: the devshell installer regenerates the hooks.
		nix develop -c true 2>&1 | grep -v '^$' || true
		if both_hooks_present; then
			echo "heal-pre-commit-hook: devshell entry restored the hooks."
		else
			# Preferred path 2 (the updater may refuse on the visible global
			# core.hooksPath): install inside the devshell with HOME masked
			# (the global gitconfig's core.hooksPath is invisible), the
			# local override unset and re-anchored afterwards.
			nix develop -c bash -c '
				set -e
				git config --local --unset-all core.hooksPath || true
				tmp_home="$(mktemp -d)"
				trap "rm -rf $tmp_home" EXIT
				HOME="$tmp_home" pre-commit install -c "$PWD/.pre-commit-config.yaml" -t pre-commit -t commit-msg
			' || echo "heal-pre-commit-hook: devshell install unavailable — installing the fail-closed fallback" >&2
			if both_hooks_present; then
				echo "heal-pre-commit-hook: manual devshell install restored the hooks."
			else
				# Last resort: fail-closed stand-ins, never an ungated repo.
				build_staged_hook pre-commit && build_staged_hook commit-msg || exit 1
				swap_staged_hooks_in
				echo "heal-pre-commit-hook: fail-closed fallback hooks installed (pre-commit blocks until a devshell entry heals it)."
			fi
		fi
	fi
	cleanup_stage
	trap - EXIT
fi

resolved_hooks="$(cd "$root/.git/hooks" && pwd -P)"
git config --local core.hooksPath "$resolved_hooks"
[ -x "$hook" ] && echo "heal-pre-commit-hook: hook installed at $hook." || {
	echo "heal-pre-commit-hook: install reported success but $hook missing" >&2
	exit 1
}
[ -x "$commit_msg_hook" ] && echo "heal-pre-commit-hook: hook installed at $commit_msg_hook." || {
	echo "heal-pre-commit-hook: install reported success but $commit_msg_hook missing" >&2
	exit 1
}
echo "heal-pre-commit-hook: core.hooksPath anchored to $resolved_hooks (absolute)."
