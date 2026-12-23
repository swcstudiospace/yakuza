#!/usr/bin/env bash
# Points the build at a compiler already on this host, built from the commit in RATTLE_COMMIT.
#   toolchain/use-rattle.sh /path/to/rattle
# Writes local/ and user.bazelrc. Pass the latter to bazel with --bazelrc="$PWD/user.bazelrc".
set -euo pipefail
compiler="$(realpath -- "${1:?usage: toolchain/use-rattle.sh /path/to/rattle}")"
[[ -x "${compiler}" ]] || {
	echo "${compiler} is not an executable" >&2
	exit 1
}
cd "$(dirname "${BASH_SOURCE[0]}")/.."

mkdir -p local
cat >local/BUILD.bazel <<'BUILD'
load("@rules_shell//shell:sh_binary.bzl", "sh_binary")

sh_binary(
    name = "rattle",
    srcs = ["rattle.sh"],
    visibility = ["//visibility:public"],
)
BUILD
printf '#!/usr/bin/env bash\nexec %q "$@"\n' "${compiler}" >local/rattle.sh
chmod +x local/rattle.sh
printf 'build --@rattle//bazel:rattle=@@//local:rattle\n' >user.bazelrc
