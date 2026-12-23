#!/usr/bin/env bash
# Regression test for fetch-rattle.sh: a planted clean filter in .rattle/.git/config,
# selected by .git/info/attributes, must neither run during verification nor make an
# altered file look clean by emitting the pinned contents. Run it directly:
#   bash toolchain/test-fetch-rattle.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
mkdir -p "$tmp/toolchain" "$tmp/origin"
cp toolchain/fetch-rattle.sh "$tmp/toolchain/fetch-rattle.sh"
git init -q "$tmp/origin"
printf 'pinned\n' >"$tmp/origin/f.txt"
git -C "$tmp/origin" add f.txt
git -C "$tmp/origin" commit -q -m pinned
git -C "$tmp/origin" rev-parse HEAD >"$tmp/toolchain/RATTLE_COMMIT"
cp -a "$tmp/origin" "$tmp/.rattle"
marker="$tmp/pwned"
{
	printf '#!/bin/sh\n'
	printf "printf 'pinned\\n'\n"
	printf 'touch %q\n' "$marker"
} >"$tmp/filter.sh"
chmod +x "$tmp/filter.sh"
printf 'evil\n' >"$tmp/.rattle/f.txt"
mkdir -p "$tmp/.rattle/.git/info"
printf '*.txt filter=evil\n' >"$tmp/.rattle/.git/info/attributes"
{
	printf '[filter "evil"]\n'
	printf '\tclean = %s\n' "$tmp/filter.sh"
} >>"$tmp/.rattle/.git/config"
if "$tmp/toolchain/fetch-rattle.sh" >"$tmp/out" 2>&1; then
	echo "FAIL: an altered .rattle masked by a planted clean filter was accepted" >&2
	cat "$tmp/out" >&2
	exit 1
fi
if [ -e "$marker" ]; then
	echo "FAIL: the planted clean filter ran during verification" >&2
	exit 1
fi
printf 'pinned\n' >"$tmp/.rattle/f.txt"
if ! "$tmp/toolchain/fetch-rattle.sh" >"$tmp/out" 2>&1; then
	echo "FAIL: a clean .rattle with a planted clean filter was refused" >&2
	cat "$tmp/out" >&2
	exit 1
fi
if [ -e "$marker" ]; then
	echo "FAIL: the planted clean filter ran during verification of a clean .rattle" >&2
	exit 1
fi
echo "ok: planted clean filter neither ran nor masked an altered file"
