#!/usr/bin/env bash
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it.
#   toolchain/fetch-rattle.sh                    fetch the pinned commit from GitHub
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh   fetch it from a local repository that has it
# .rattle is gitignored and may not be ours: an existing checkout is removed and re-fetched,
# unless it verifies as exactly the pinned commit with a clean worktree, in which case it is
# reused as-is, so a vendored checkout works offline and network is not needed again.
set -euo pipefail
source=https://github.com/anthropics/rattle
if [[ -n "${RATTLE_SRC:-}" ]]; then
	# Resolve RATTLE_SRC against the caller's directory, before the cd below moves it.
	case "${RATTLE_SRC}" in
	/*) source="${RATTLE_SRC}" ;;
	*) source="${PWD}/${RATTLE_SRC}" ;;
	esac
fi
cd "$(dirname "${BASH_SOURCE[0]}")/.."
commit="$(cat toolchain/RATTLE_COMMIT)"
# No system or user configuration: its hooks, filters and URL rewrites stay out of the
# checkout. GIT_CONFIG_SYSTEM is set explicitly, not only GIT_CONFIG_NOSYSTEM, so a caller
# environment pointing GIT_CONFIG_SYSTEM at a file cannot smuggle configuration in.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_NO_REPLACE_OBJECTS=1
unset GIT_TEMPLATE_DIR
# Belt and braces against configuration that survives the above (template hooks copied by
# init, or config in a pre-existing .rattle): never run hooks or an fsmonitor, never use a
# credential helper, and never allow the ext:: transport.
git_safe() {
	git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
		-c credential.helper= -c protocol.ext.allow=never "$@"
}
# Reuse only a real directory (never a link) whose HEAD is the pinned commit and whose
# worktree is clean against it. Anything else is replaced below.
if [[ -d .rattle && ! -L .rattle ]] &&
	[[ "$(git_safe -C .rattle rev-parse HEAD 2>/dev/null || true)" == "${commit}" ]] &&
	[[ -z "$(git_safe -C .rattle status --porcelain 2>/dev/null || true)" ]]; then
	echo "Rattle ${commit} is already at src/yakuza/.rattle"
	exit 0
fi
# A link is removed as a link, leaving what it points at.
rm -rf -- .rattle
trap 'rm -rf -- .rattle' EXIT
git_safe init -q .rattle
# Asking for the commit by its hash is what pins the content: git checks what it receives.
# GitHub allows fetching a reachable commit by hash. Some local sources do not
# (uploadpack.allowTipSHA1InWant / allowReachableSHA1InWant unset, or a shallow source),
# so on failure fall back to fetching every ref and checking out the pinned commit from
# what arrived; if it is not among them, the checkout fails and the trap cleans up.
if ! git_safe -C .rattle fetch -q --depth 1 "${source}" "${commit}"; then
	git_safe -C .rattle fetch -q "${source}" \
		"+refs/heads/*:refs/heads/local-fallback/*" \
		"+refs/tags/*:refs/tags/local-fallback/*"
fi
git_safe -C .rattle checkout -q --detach "${commit}"
trap - EXIT
echo "Rattle ${commit} is at src/yakuza/.rattle"
