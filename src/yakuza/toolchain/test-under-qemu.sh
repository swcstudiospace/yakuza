#!/usr/bin/env bash
# Runs a crate's tests on a host without AVX2. `bazel test --run_under` cannot help there, because
# Rattle's test script starts the harness executables itself.
#   toolchain/test-under-qemu.sh verdict verdict_test
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ "$#" -ne 2 ]]; then
	echo "usage: toolchain/test-under-qemu.sh <package> <rattle_test name>" >&2
	exit 2
fi
package="$1" name="$2"
# .bazelrc deliberately does not auto-import user.bazelrc (see there); this script is the
# documented AVX2 workaround, so pass it explicitly, and only when the user put one here.
bazelrc_args=()
if [[ -f user.bazelrc ]]; then
	bazelrc_args+=(--bazelrc="${PWD}/user.bazelrc")
fi
# The `[@]+` form expands to nothing when there are no args, even under `set -u` on bash
# versions that reject an empty array expansion.
bazel "${bazelrc_args[@]+"${bazelrc_args[@]}"}" build "//${package}:${name}"
runfiles="$(realpath "bazel-bin/${package}/${name}.sh.runfiles")"
out="$(realpath "bazel-bin/${package}")"
wrappers="$(mktemp -d)"
trap 'rm -rf -- "$wrappers"' EXIT
# POSIX single-quote escaping for the /bin/sh wrapper: wrap in '...', turning each embedded '
# into '\''. Bash's %q is not usable here: for newlines and other control characters it emits
# $'...' ANSI-C quoting, which dash does not interpret, so the wrapper would exec a wrong path.
sh_single_quoted() {
	local path=$1 quoted
	quoted=${path//\'/\'\\\'\'}
	printf "'%s'" "${quoted}"
}
for harness in "${name}_harness" "${name}_io_harness"; do
	# Single-quoted, so a checkout path containing $, " or ` cannot break out of the quoting
	# or be expanded by the wrapper shell.
	printf '#!/bin/sh\nexec qemu-x86_64 -cpu max %s "$@"\n' "$(sh_single_quoted "${out}/${harness}")" >"${wrappers}/${harness}"
	chmod +x "${wrappers}/${harness}"
done
mapfile -t lists < <(find "${out}" -maxdepth 1 -name '*.test-list' -print)
if [[ "${#lists[@]}" -ne 1 ]]; then
	echo "expected exactly one *.test-list in ${out}, found ${#lists[@]}: ${lists[*]:-none}" >&2
	exit 1
fi
list="${lists[0]}"
bash "${runfiles}/rattle+/bazel/run_tests.sh" "${wrappers}/${name}_harness" "${wrappers}/${name}_io_harness" "${list}"
