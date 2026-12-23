#!/usr/bin/env bash
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it.
#   toolchain/fetch-rattle.sh               clone the pinned commit
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh   link a checkout that is already at that commit
set -euo pipefail
# Resolve RATTLE_SRC against the caller's directory, before the cd below moves it.
if [[ -n "${RATTLE_SRC:-}" ]]; then
	case "${RATTLE_SRC}" in
	/*) ;;
	*) RATTLE_SRC="${PWD}/${RATTLE_SRC}" ;;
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
# files under .rattle that Bazel reads stay malicious. Status also hashes worktree files
# through any clean filter its attributes select (e.g. from a planted .git/info/attributes):
# a planted filter.<driver>.clean in .rattle/.git/config would run here, and could emit the
# pinned contents for an altered file so status reports it clean. The driver name is chosen
# by the planted attributes, so enumerate every filter driver the effective config defines
# (config --list only reads config; it runs no filter) and override each one to cat, which
# passes the worktree bytes through unchanged. Disable sparse checkout too: a planted
# core.sparseCheckout with .git/info/sparse-checkout would make verify's read-tree mark
# excluded paths skip-worktree in the fresh index, so status would ignore altered files
# there while Bazel still reads them from the worktree. And disable lazy fetching
# (GIT_NO_LAZY_FETCH): a planted promisor remote would otherwise let a missing object
# needed by read-tree invoke that remote's transport (e.g. a planted core.sshCommand or
# credential helper in .rattle/.git/config) during inspection, running attacker code
# before verification could fail.
git_rattle_base() {
	GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 git --no-replace-objects --git-dir="${PWD}/.rattle/.git" --work-tree="${PWD}/.rattle" -c core.bare=false -c core.worktree="${PWD}/.rattle" -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.autocrlf=false -c core.sparseCheckout=false -c core.attributesFile=/dev/null -c diff.external= -C .rattle "$@"
}
git_rattle() {
	# Enumerating config alone cannot be the whole defence: an attributes file selected by a
	# planted core.attributesFile (killed above by overriding it to /dev/null, which also
	# kills the default XDG attributes file), or a driver defined only under a conditional
	# includeIf that config --list here evaluates differently from status, could select a
	# driver this scan missed. So enumerate filter, diff and merge drivers alike and override
	# every one of them; command-line -c outranks every config scope, conditional includes
	# included, and diff.external is emptied in git_rattle_base too.
	local -a filter_args=(-c filter.lfs.clean=cat -c filter.lfs.smudge=cat -c filter.lfs.process=cat)
	local key name
	while IFS= read -r key; do
		key=${key%%=*}
		# Strip only the known trailing component: a subsection name may itself
		# contain dots (filter.evil.driver.clean names driver "evil.driver").
		case "${key}" in
		filter.*.clean)
			name=${key#filter.}
			name=${name%.clean}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "filter.${name}.clean=cat" -c "filter.${name}.smudge=cat" -c "filter.${name}.process=cat")
			fi
			;;
		filter.*.smudge)
			name=${key#filter.}
			name=${name%.smudge}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "filter.${name}.clean=cat" -c "filter.${name}.smudge=cat" -c "filter.${name}.process=cat")
			fi
			;;
		filter.*.process)
			name=${key#filter.}
			name=${name%.process}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "filter.${name}.clean=cat" -c "filter.${name}.smudge=cat" -c "filter.${name}.process=cat")
			fi
			;;
		diff.*.textconv)
			name=${key#diff.}
			name=${name%.textconv}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "diff.${name}.textconv=cat" -c "diff.${name}.command=")
			fi
			;;
		diff.*.command)
			name=${key#diff.}
			name=${name%.command}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "diff.${name}.textconv=cat" -c "diff.${name}.command=")
			fi
			;;
		merge.*.driver)
			name=${key#merge.}
			name=${name%.driver}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "merge.${name}.driver=true" -c "merge.${name}.recursive=true")
			fi
			;;
		merge.*.recursive)
			name=${key#merge.}
			name=${name%.recursive}
			if [[ -n "${name}" ]]; then
				filter_args+=(-c "merge.${name}.driver=true" -c "merge.${name}.recursive=true")
			fi
			;;
		esac
	done < <(git_rattle_base config --list 2>/dev/null || true)
	if [[ "${#filter_args[@]}" -gt 0 ]]; then
		git_rattle_base "${filter_args[@]}" "$@"
	else
		git_rattle_base "$@"
	fi
}
verify() {
	local head status tmp_index status_rc
	head="$(git_rattle rev-parse HEAD)" || { echo ".rattle cannot be resolved to a commit" >&2; return 1; }
	[[ "${head}" = "${commit}" ]] || { echo ".rattle is at ${head}, not the pinned ${commit}" >&2; return 1; }
	# Compare against a fresh temporary index populated from HEAD (resolved with
	# --no-replace-objects, see git_rattle), not .rattle's own index: skip-worktree or
	# assume-unchanged bits in a planted index, or a planted replace ref for HEAD's tree,
	# would otherwise let altered tracked files report a clean status.
	# Default untracked reporting, expanded to files inside untracked directories: a planted
	# extra file here is one Bazel might load, so it counts as a local change. Ignored files
	# count too, so --ignored compares the whole worktree against the pinned tree. A failed
	# status (e.g. a corrupt object store) is a verification failure, not clean:
	# capture it separately instead of discarding the exit status in a test.
	status=""
	tmp_index="$(mktemp -d)" || { echo ".rattle verification index could not be created; refusing to trust it" >&2; return 1; }
	export GIT_INDEX_FILE="${tmp_index}/index"
	status_rc=0
	git_rattle read-tree "${head}" || status_rc=$?
	if [[ "${status_rc}" -eq 0 ]]; then
		status="$(git_rattle status --porcelain --untracked-files=all --ignored)" || status_rc=$?
	fi
	unset GIT_INDEX_FILE
	rm -rf -- "${tmp_index}"
	[[ "${status_rc}" -eq 0 ]] || { echo ".rattle status failed; refusing to trust it" >&2; return 1; }
	[[ -z "${status}" ]] || { echo ".rattle has local changes" >&2; return 1; }
	# Status alone can be masked by text/eol attributes: a planted `*.txt text eol=crlf`
	# in .git/info/attributes (which no config override can disable) renormalises CRLF
	# worktree bytes back to the LF blob, so status reports clean while Bazel reads the
	# CRLF bytes on disk. Byte-compare every tracked file against its HEAD blob with
	# --no-filters, which reads the worktree bytes exactly as they are. ls-tree and
	# hash-object run no filters, hooks or fsmonitor, so git_rattle_base suffices here.
	local tree_file="" entry meta mode rest type oid path got mismatch=0
	tree_file="$(mktemp)" || { echo ".rattle verification listing could not be created; refusing to trust it" >&2; return 1; }
	if ! git_rattle_base ls-tree -r -z "${head}" >"${tree_file}"; then
		rm -f -- "${tree_file}"
		echo ".rattle tree cannot be listed; refusing to trust it" >&2
		return 1
	fi
	while IFS= read -r -d '' entry; do
		meta=${entry%%$'\t'*}
		path=${entry#*$'\t'}
		mode=${meta%% *}
		rest=${meta#* }
		type=${rest%% *}
		oid=${rest#* }
		[[ "${type}" = blob ]] || continue
		if [[ "${mode}" = 120000 ]]; then
			got="$(printf '%s' "$(readlink -- ".rattle/${path}" 2>/dev/null)" | git_rattle_base hash-object --no-filters --stdin 2>/dev/null)" || got=""
		else
			got="$(git_rattle_base hash-object --no-filters --stdin <".rattle/${path}" 2>/dev/null)" || got=""
		fi
		if [[ "${got}" != "${oid}" ]]; then
			echo ".rattle/${path} differs byte for byte from the pinned blob; attributes cannot mask this" >&2
			mismatch=1
			break
		fi
	done <"${tree_file}"
	rm -f -- "${tree_file}"
	[[ "${mismatch}" -eq 0 ]] || return 1
}
remove_rattle() {
	if [[ -L .rattle ]]; then
		rm -f -- .rattle
	else
		rm -rf -- .rattle
	fi
}
fetch() {
	# Keep the ambient user/system git configuration (credential helpers, fsmonitor,
	# hooks, hooks templates) out of a fresh fetch too, as verification already does:
	# a planted global config must not run commands here. verify() afterwards pins
	# HEAD to $commit and compares the worktree byte for byte.
	local -a fetch_env=(GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1)
	env "${fetch_env[@]}" git init -q .rattle || return 1
	env "${fetch_env[@]}" git -C .rattle -c credential.helper= -c core.fsmonitor=false -c core.hooksPath=/dev/null fetch -q --depth 1 https://github.com/anthropics/rattle "${commit}" || return 1
	env "${fetch_env[@]}" git -C .rattle -c core.fsmonitor=false -c core.hooksPath=/dev/null checkout -q FETCH_HEAD || return 1
}
if [[ -e .rattle ]] || [[ -L .rattle ]]; then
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
if [[ ! -e .rattle ]] && [[ ! -L .rattle ]]; then
	if [[ -n "${RATTLE_SRC:-}" ]]; then
		ln -s "${RATTLE_SRC}" .rattle
		if ! verify; then
			remove_rattle
			exit 1
		fi
	elif ! fetch || ! verify; then
		remove_rattle
		exit 1
	fi
fi
echo "Rattle ${commit} is at src/yakuza/.rattle"
