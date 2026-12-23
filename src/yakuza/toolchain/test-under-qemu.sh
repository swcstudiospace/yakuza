#!/usr/bin/env bash
# Runs a crate's tests on a host without AVX2. `bazel test --run_under` cannot help there, because
# Rattle's test script starts the harness executables itself.
#   toolchain/test-under-qemu.sh verdict verdict_test
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
package="${1:?package}" name="${2:?rattle_test name}"
bazel build "//$package:$name"
runfiles="$(realpath "bazel-bin/$package/$name.sh.runfiles")"
out="$(realpath "bazel-bin/$package")"
wrappers="$(mktemp -d)"
trap 'rm -rf -- "$wrappers"' EXIT
for harness in "${name}_harness" "${name}_io_harness"; do
	# %q shell-escapes the path, so a checkout path containing $, " or ` cannot break out of
	# the quoting or be expanded by the wrapper shell.
	printf '#!/bin/sh\nexec qemu-x86_64 -cpu max %s "$@"\n' "$(printf '%q' "$out/$harness")" >"$wrappers/$harness"
	chmod +x "$wrappers/$harness"
done
mapfile -t lists < <(find "$out" -maxdepth 1 -name '*.test-list' -print)
if [ "${#lists[@]}" -ne 1 ]; then
	echo "expected exactly one *.test-list in $out, found ${#lists[@]}: ${lists[*]:-none}" >&2
	exit 1
fi
list="${lists[0]}"
bash "$runfiles/rattle+/bazel/run_tests.sh" "$wrappers/${name}_harness" "$wrappers/${name}_io_harness" "$list"
