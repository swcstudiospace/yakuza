#!/usr/bin/env bash
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it.
#   toolchain/fetch-rattle.sh               clone the pinned commit
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh   link a checkout that is already at that commit
set -euo pipefail
# Resolve RATTLE_SRC against the caller's directory, before the cd below moves it.
if [ -n "${RATTLE_SRC:-}" ]; then
	case "$RATTLE_SRC" in
	/*) ;;
	*) RATTLE_SRC="$PWD/$RATTLE_SRC" ;;
	esac
fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
commit="$(cat toolchain/RATTLE_COMMIT)"
# A pre-existing .rattle may not be ours (it is gitignored, so it can be planted or extracted
# from an archive). Never let its config run commands while inspecting it: status would invoke
# a core.fsmonitor from .rattle/.git/config, so override it (and hooks) on the command line,
# which outranks local config, and keep system/global config out of it entirely. Pin the git
# dir and worktree to .rattle itself on the command line too: a planted core.worktree in
# .rattle/.git/config would otherwise point status at a different, clean checkout while the
# files under .rattle that Bazel reads stay malicious.
git_rattle() {
	GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git --git-dir="$PWD/.rattle/.git" --work-tree="$PWD/.rattle" -c core.bare=false -c core.worktree="$PWD/.rattle" -c core.fsmonitor=false -c core.hooksPath=/dev/null -C .rattle "$@"
}
verify() {
	local head status
	head="$(git_rattle rev-parse HEAD)" || { echo ".rattle cannot be resolved to a commit" >&2; return 1; }
	[ "$head" = "$commit" ] || { echo ".rattle is at $head, not the pinned $commit" >&2; return 1; }
	# Default untracked reporting, expanded to files inside untracked directories: a planted
	# extra file here is one Bazel might load, so it counts as a local change. Ignored files
	# count too, so --ignored compares the whole worktree against the pinned tree. A failed
	# status (e.g. a corrupt index or object store) is a verification failure, not clean:
	# capture it separately instead of discarding the exit status in a test.
	status="$(git_rattle status --porcelain --untracked-files=all --ignored)" || { echo ".rattle status failed; refusing to trust it" >&2; return 1; }
	[ -z "$status" ] || { echo ".rattle has local changes" >&2; return 1; }
}
remove_rattle() {
	if [ -L .rattle ]; then
		rm -f -- .rattle
	else
		rm -rf -- .rattle
	fi
}
fetch() {
	git init -q .rattle || return 1
	git -C .rattle fetch -q --depth 1 https://github.com/anthropics/rattle "$commit" || return 1
	git -C .rattle checkout -q FETCH_HEAD || return 1
}
if [ -e .rattle ] || [ -L .rattle ]; then
	if git_rattle rev-parse HEAD >/dev/null 2>&1; then
		if ! verify; then
			echo ".rattle is not the pinned, clean Rattle; remove it (rm -rf .rattle) and re-run this script to fetch it again" >&2
			exit 1
		fi
	else
		echo ".rattle cannot be resolved to a commit; fetching it again" >&2
		remove_rattle
	fi
fi
if [ ! -e .rattle ] && [ ! -L .rattle ]; then
	if [ -n "${RATTLE_SRC:-}" ]; then
		ln -s "$RATTLE_SRC" .rattle
		if ! verify; then
			remove_rattle
			exit 1
		fi
	elif ! fetch || ! verify; then
		remove_rattle
		exit 1
	fi
fi
echo "Rattle $commit is at src/yakuza/.rattle"
