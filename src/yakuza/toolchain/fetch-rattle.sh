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
# Never lazily fetch missing objects: a planted promisor remote in a pre-existing
# .rattle must not get to run its transport (e.g. core.sshCommand) during inspection.
export GIT_NO_LAZY_FETCH=1
unset GIT_TEMPLATE_DIR
# Belt and braces against configuration that survives the above (template hooks copied by
# init, or config in a pre-existing .rattle): never run hooks or an fsmonitor, never use a
# credential helper, and never allow the ext:: transport. Caller-supplied git environment
# that could redirect the repository is dropped for the same reason.
git_safe() {
	env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY \
		-u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR \
		git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
		-c credential.helper= -c protocol.ext.allow=never \
		-c core.bare=false "$@"
}
# Reuse only a real directory (never a link) that byte-for-byte holds the pinned commit.
# Verification fails closed on any error. It trusts nothing planted in .rattle: it pins
# --git-dir/--work-tree to .rattle/.git and .rattle themselves (each a real directory),
# reads the pinned commit's own tree with plumbing, and byte-compares every tracked file
# against its blob. It never runs status or touches the planted index, so planted
# skip-worktree/assume-unchanged bits, sparse checkout, filter drivers, eol conversion,
# or core.worktree/gitdir redirection cannot make altered content look clean; plumbing
# applies no filters, so no planted driver runs either. The file set on disk must also
# match the tree exactly, so ignored or untracked extras Bazel would load are rejected.
rattle_is_pinned() {
	local gitdir="${PWD}/.rattle/.git" worktree="${PWD}/.rattle"
	local head entry meta rest mode type oid path f blob
	local -a expected=() actual=()
	local tmp_list tmp_exp tmp_act ok=1

	[[ -d .rattle && ! -L .rattle ]] || return 1
	[[ -d "${gitdir}" && ! -L "${gitdir}" ]] || return 1
	head="$(git_safe --git-dir="${gitdir}" --work-tree="${worktree}" rev-parse HEAD 2>/dev/null)" || return 1
	[[ "${head}" == "${commit}" ]] || return 1

	tmp_list="$(mktemp)" || return 1
	git_safe --git-dir="${gitdir}" --work-tree="${worktree}" ls-tree -r -z HEAD >"${tmp_list}" 2>/dev/null || ok=0
	while [[ "${ok}" -eq 1 ]] && IFS= read -r -d '' entry; do
		meta="${entry%%$'\t'*}"
		path="${entry#*$'\t'}"
		mode="${meta%% *}"
		rest="${meta#* }"
		type="${rest%% *}"
		oid="${rest##* }"
		f="${worktree}/${path}"
		expected+=("${path}")
		if [[ "${type}" != blob ]]; then
			ok=0
			break
		fi
		if [[ "${mode}" == 120000 ]]; then
			blob="$(git_safe --git-dir="${gitdir}" cat-file blob "${oid}" 2>/dev/null)" || { ok=0; break; }
			[[ -L "${f}" && "$(readlink "${f}" 2>/dev/null)" == "${blob}" ]] || { ok=0; break; }
		else
			[[ -f "${f}" && ! -L "${f}" ]] || { ok=0; break; }
			if [[ "${mode}" == 100755 ]]; then
				[[ -x "${f}" ]] || { ok=0; break; }
			else
				[[ ! -x "${f}" ]] || { ok=0; break; }
			fi
			git_safe --git-dir="${gitdir}" cat-file blob "${oid}" 2>/dev/null | cmp -s - "${f}" || { ok=0; break; }
		fi
	done <"${tmp_list}"
	rm -f -- "${tmp_list}"
	[[ "${ok}" -eq 1 && ${#expected[@]} -gt 0 ]] || return 1

	while IFS= read -r -d '' f; do
		actual+=("${f#"${worktree}/"}")
	done < <(find "${worktree}" -path "${gitdir}" -prune -o \( -type f -o -type l \) -print0 2>/dev/null)
	tmp_exp="$(mktemp)" || return 1
	tmp_act="$(mktemp)" || { rm -f -- "${tmp_exp}"; return 1; }
	printf '%s\0' "${expected[@]}" | sort -z >"${tmp_exp}" || ok=0
	if [[ ${#actual[@]} -gt 0 ]]; then
		printf '%s\0' "${actual[@]}" | sort -z >"${tmp_act}" || ok=0
	fi
	cmp -s "${tmp_exp}" "${tmp_act}" || ok=0
	rm -f -- "${tmp_exp}" "${tmp_act}"
	[[ "${ok}" -eq 1 ]]
}
if rattle_is_pinned; then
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
