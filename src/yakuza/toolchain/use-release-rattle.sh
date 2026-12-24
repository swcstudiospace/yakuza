#!/usr/bin/env bash
# Points the build at the compiler that swcstudiospace/forge-bot publishes for the commit in
# toolchain/RATTLE_COMMIT. Rattle publishes no binary of its own, so CI takes that one and checks
# its digest. Run it after toolchain/fetch-rattle.sh.
#   toolchain/use-release-rattle.sh      (refuses a commit with no published compiler)
set -euo pipefail
# The published compiler and the commit it was built from. After moving toolchain/RATTLE_COMMIT,
# publish that compiler and change both.
published=3237c1496bb7566637d2bacf51c67d8c984d4e56
sha256=f33002fbf311d44a0c1d4df229dbcbed5bdb06e401a992fb12f615fdc35747e0
cd "$(dirname "${BASH_SOURCE[0]}")/.."
commit="$(<toolchain/RATTLE_COMMIT)"
if [[ ${commit} != "${published}" ]]; then
	echo "no compiler is published for ${commit}; see ${0}" >&2
	exit 1
fi
# A new directory, so nothing an earlier step left is ever run. It stays for the build, which runs
# the compiler from there. Not under /tmp where CI offers another place: a Bazel sandbox may hide it.
compiler="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rattle.XXXXXX")/rattle"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 600 --max-filesize 200000000 --retry 3 \
	-o "${compiler}" "https://github.com/swcstudiospace/forge-bot/releases/download/rattle-${published}/rattle-x86_64-linux"
echo "${sha256}  ${compiler}" | sha256sum -c -
chmod +x "${compiler}"
toolchain/use-rattle.sh "${compiler}"
