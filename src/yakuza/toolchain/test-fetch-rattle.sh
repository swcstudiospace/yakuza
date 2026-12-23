#!/usr/bin/env bash
# Regression test for fetch-rattle.sh: a planted clean filter in .rattle/.git/config,
# selected by .git/info/attributes, must neither run during verification nor make an
# altered file look clean by emitting the pinned contents; a planted sparse-checkout
# exclusion must not make an altered file look clean via skip-worktree; and a planted
# promisor remote must not run its transport for a missing object during verification.
# Run it directly:
#   bash toolchain/test-fetch-rattle.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
mkdir -p "${tmp}/toolchain" "${tmp}/origin"
cp toolchain/fetch-rattle.sh "${tmp}/toolchain/fetch-rattle.sh"
git init -q "${tmp}/origin"
printf 'pinned\n' >"${tmp}/origin/f.txt"
git -C "${tmp}/origin" add f.txt
git -C "${tmp}/origin" commit -q -m pinned
git -C "${tmp}/origin" rev-parse HEAD >"${tmp}/toolchain/RATTLE_COMMIT"
cp -a "${tmp}/origin" "${tmp}/.rattle"
marker="${tmp}/pwned"
{
	printf '#!/bin/sh\n'
	printf "printf 'pinned\\n'\n"
	printf 'touch %q\n' "${marker}"
} >"${tmp}/filter.sh"
chmod +x "${tmp}/filter.sh"
printf 'evil\n' >"${tmp}/.rattle/f.txt"
mkdir -p "${tmp}/.rattle/.git/info"
printf '*.txt filter=evil\n' >"${tmp}/.rattle/.git/info/attributes"
{
	printf '[filter "evil"]\n'
	printf '\tclean = %s\n' "${tmp}/filter.sh"
} >>"${tmp}/.rattle/.git/config"
if "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: an altered .rattle masked by a planted clean filter was accepted" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${marker}" ]]; then
	echo "FAIL: the planted clean filter ran during verification" >&2
	exit 1
fi
printf 'pinned\n' >"${tmp}/.rattle/f.txt"
if ! "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a clean .rattle with a planted clean filter was refused" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${marker}" ]]; then
	echo "FAIL: the planted clean filter ran during verification of a clean .rattle" >&2
	exit 1
fi
# Dotted driver name: filter.evil.driver.clean names driver "evil.driver"; stripping
# only the known trailing ".clean" must override it, not driver "evil".
printf 'evil\n' >"${tmp}/.rattle/f.txt"
printf '*.txt filter=evil.driver\n' >"${tmp}/.rattle/.git/info/attributes"
{
	printf '[filter "evil.driver"]\n'
	printf '\tclean = %s\n' "${tmp}/filter.sh"
} >>"${tmp}/.rattle/.git/config"
if "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: an altered .rattle masked by a planted dotted clean filter was accepted" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${marker}" ]]; then
	echo "FAIL: the planted dotted clean filter ran during verification" >&2
	exit 1
fi
printf 'pinned\n' >"${tmp}/.rattle/f.txt"
if ! "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a clean .rattle with a planted dotted clean filter was refused" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${marker}" ]]; then
	echo "FAIL: the planted dotted clean filter ran during verification of a clean .rattle" >&2
	exit 1
fi
# eol/text attributes: CRLF worktree bytes renormalise to the LF blob in status, so a
# planted `text eol=crlf` in .git/info/attributes would mask the alteration from status
# while Bazel reads the CRLF bytes. The byte comparison must refuse it.
printf '*.txt text eol=crlf\n' >"${tmp}/.rattle/.git/info/attributes"
printf 'pinned\r\n' >"${tmp}/.rattle/f.txt"
if "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a CRLF-altered .rattle masked by planted eol attributes was accepted" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
printf 'pinned\n' >"${tmp}/.rattle/f.txt"
if ! "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a clean .rattle with planted eol attributes was refused" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
rm -f -- "${tmp}/.rattle/.git/info/attributes"
# Sparse checkout: exclude f.txt so read-tree would mark it skip-worktree in the fresh
# index and status would ignore the alteration below.
printf 'evil\n' >"${tmp}/.rattle/f.txt"
printf '/other/\n' >"${tmp}/.rattle/.git/info/sparse-checkout"
{
	printf '[core]\n'
	printf '\tsparseCheckout = true\n'
} >>"${tmp}/.rattle/.git/config"
if "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: an altered .rattle excluded by a planted sparse-checkout was accepted" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
printf 'pinned\n' >"${tmp}/.rattle/f.txt"
if ! "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a clean .rattle with a planted sparse-checkout was refused" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
rm -f -- "${tmp}/.rattle/.git/info/sparse-checkout"
# Lazy fetching: a missing tree object plus a planted promisor remote whose sshCommand
# touches a marker. Verification must fail closed without invoking the transport.
lazy_marker="${tmp}/pwned-lazy"
{
	printf '#!/bin/sh\n'
	printf 'touch %q\n' "${lazy_marker}"
	printf 'exit 1\n'
} >"${tmp}/ssh.sh"
chmod +x "${tmp}/ssh.sh"
{
	printf '[core]\n'
	printf '\tsshCommand = %s\n' "${tmp}/ssh.sh"
	printf '[remote "origin"]\n'
	printf '\tpromisor = true\n'
	printf '\turl = ssh://git@example.invalid/repo.git\n'
	printf '\tfetch = +refs/heads/*:refs/remotes/origin/*\n'
} >>"${tmp}/.rattle/.git/config"
tree="$(git -C "${tmp}/.rattle" rev-parse 'HEAD^{tree}')"
tree_obj="${tmp}/.rattle/.git/objects/${tree:0:2}/${tree:2}"
mv -- "${tree_obj}" "${tmp}/tree-obj"
if "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a .rattle with a missing tree object was accepted" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${lazy_marker}" ]]; then
	echo "FAIL: the planted promisor transport ran during verification" >&2
	exit 1
fi
mv -- "${tmp}/tree-obj" "${tree_obj}"
if ! "${tmp}/toolchain/fetch-rattle.sh" >"${tmp}/out" 2>&1; then
	echo "FAIL: a clean .rattle with a planted promisor remote was refused" >&2
	cat "${tmp}/out" >&2
	exit 1
fi
if [[ -e "${lazy_marker}" ]]; then
	echo "FAIL: the planted promisor transport ran during verification of a clean .rattle" >&2
	exit 1
fi
echo "ok: planted clean filter, sparse-checkout exclusion, and promisor lazy fetch neither ran nor masked an altered file"
