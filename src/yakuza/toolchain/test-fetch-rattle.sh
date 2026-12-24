#!/usr/bin/env bash
# fetch-rattle.sh must leave exactly the pinned commit at .rattle, whatever was there before and
# whatever the source repository has checked out. It works offline, from a RATTLE_SRC.
# Run it directly:
#   bash toolchain/test-fetch-rattle.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
fail() {
	echo "FAIL: $1" >&2
	cat "${tmp}/out" >&2
	exit 1
}
fetch() {
	RATTLE_SRC="$1" "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1
}
is_pinned() {
	[[ ! -L "${tmp}/.rattle" ]] || fail "$1: .rattle is a link"
	[[ "$(git -C "${tmp}/.rattle" rev-parse HEAD)" = "${pinned}" ]] || fail "$1: wrong commit"
	[[ "$(cat "${tmp}/.rattle/f.txt")" = pinned ]] || fail "$1: wrong content"
	[[ ! -e "${tmp}/.rattle/extra" ]] || fail "$1: an extra file survived"
}
mkdir -p "${tmp}/toolchain" "${tmp}/origin"
cp toolchain/fetch-rattle.sh "${tmp}/toolchain/fetch-rattle.sh"
git init -q "${tmp}/origin"
printf 'pinned\n' >"${tmp}/origin/f.txt"
git -C "${tmp}/origin" add f.txt
git -C "${tmp}/origin" commit -q -m pinned
pinned="$(git -C "${tmp}/origin" rev-parse HEAD)"
echo "${pinned}" >"${tmp}/toolchain/RATTLE_COMMIT"
# The source moves on and has local changes: neither may reach .rattle.
printf 'newer\n' >"${tmp}/origin/f.txt"
git -C "${tmp}/origin" commit -q -a -m newer
printf 'dirty\n' >"${tmp}/origin/f.txt"
: >"${tmp}/origin/extra"

fetch "${tmp}/origin" || fail "a fresh fetch failed"
is_pinned "fresh fetch"

# An altered checkout, with a hook of its own, is replaced without being run.
printf 'altered\n' >"${tmp}/.rattle/f.txt"
: >"${tmp}/.rattle/extra"
printf '#!/bin/sh\ntouch %q\n' "${tmp}/ran" >"${tmp}/hook"
chmod +x "${tmp}/hook"
git -C "${tmp}/.rattle" config core.fsmonitor "${tmp}/hook"
fetch "${tmp}/origin" || fail "replacing an altered .rattle failed"
is_pinned "altered .rattle"
[[ ! -e "${tmp}/ran" ]] || fail "the old checkout's configuration ran"

# A link at .rattle is removed, and what it points at is left alone.
rm -rf -- "${tmp}/.rattle"
ln -s "${tmp}/origin" "${tmp}/.rattle"
fetch "${tmp}/origin" || fail "replacing a linked .rattle failed"
is_pinned "linked .rattle"
[[ "$(cat "${tmp}/origin/f.txt")" = dirty ]] || fail "the link's target was touched"

# A hostile system config reached via GIT_CONFIG_SYSTEM runs nothing and changes nothing.
rm -rf -- "${tmp}/.rattle"
mkdir -p "${tmp}/evilhooks"
printf '#!/bin/sh\ntouch %q\n' "${tmp}/ran-system" >"${tmp}/evilhooks/fsmonitor"
chmod +x "${tmp}/evilhooks/fsmonitor"
printf '[core]\n\tfsmonitor = %s\n\thooksPath = %s\n' "${tmp}/evilhooks/fsmonitor" "${tmp}/evilhooks" >"${tmp}/evilconfig"
GIT_CONFIG_SYSTEM="${tmp}/evilconfig" RATTLE_SRC="${tmp}/origin" "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1 ||
	fail "fetch under a hostile system config failed"
is_pinned "hostile system config"
[[ ! -e "${tmp}/ran-system" ]] || fail "the system config ran"

git init -q "${tmp}/empty"
# A verified, clean, pinned checkout is reused without consulting the source at all, so
# offline/air-gapped builds work and a transient fetch failure cannot destroy it.
fetch "${tmp}/empty" || fail "a verified .rattle was not reused offline"
is_pinned "reused .rattle"

# A source without the pinned commit fails and leaves nothing behind.
rm -rf -- "${tmp}/.rattle"
if fetch "${tmp}/empty"; then
	fail "a source without the pinned commit was accepted"
fi
[[ ! -e "${tmp}/.rattle" ]] || fail "a failed fetch left .rattle"

# A source that refuses fetching by hash (no allowTip/allowReachableSHA1InWant) still
# yields the pinned commit via the refs fallback.
git init -q "${tmp}/origin3"
git -C "${tmp}/origin3" config uploadpack.allowTipSHA1InWant false
git -C "${tmp}/origin3" config uploadpack.allowReachableSHA1InWant false
printf 'pinned\n' >"${tmp}/origin3/f.txt"
git -C "${tmp}/origin3" add f.txt
git -C "${tmp}/origin3" commit -q -m pinned
pinned="$(git -C "${tmp}/origin3" rev-parse HEAD)"
echo "${pinned}" >"${tmp}/toolchain/RATTLE_COMMIT"
fetch "${tmp}/origin3" || fail "a hash-refusing source failed"
is_pinned "hash-refusing source"
echo "ok: .rattle holds the pinned commit and nothing that was there before"
