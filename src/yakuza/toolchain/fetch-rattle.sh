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
verify() {
	local head
	head="$(git -C .rattle rev-parse HEAD)"
	[ "$head" = "$commit" ] || { echo ".rattle is at $head, not the pinned $commit" >&2; return 1; }
	[ -z "$(git -C .rattle status --porcelain --untracked-files=no)" ] || { echo ".rattle has local changes" >&2; return 1; }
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
	if git -C .rattle rev-parse HEAD >/dev/null 2>&1; then
		verify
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
