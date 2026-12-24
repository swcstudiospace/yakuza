#!/usr/bin/env bash
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it.
#   toolchain/fetch-rattle.sh                    fetch the pinned commit from GitHub
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh   fetch it from a local repository that has it
# .rattle is gitignored, so whatever is already there may not be ours: it is removed, never read.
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
# A link is removed as a link, leaving what it points at.
rm -rf -- .rattle
# No system or user configuration: its hooks, filters and URL rewrites stay out of the checkout.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1
trap 'rm -rf -- .rattle' EXIT
git init -q .rattle
# Asking for the commit by its hash is what pins the content: git checks what it receives.
git -C .rattle fetch -q --depth 1 "${source}" "${commit}"
git -C .rattle checkout -q --detach "${commit}"
trap - EXIT
echo "Rattle ${commit} is at src/yakuza/.rattle"
