#!/usr/bin/env bash
# Builds Expander's expander-exec at the commit in EXPANDER_COMMIT, into a new directory.
#
# Usage: build-expander.sh <new-directory>
# The binary is <new-directory>/target/release/expander-exec.
#
# Expander is Polyhedra Network's prover, under AGPL-3.0. Yakuza runs it as a separate program and
# contains none of its code, so it is fetched and built here rather than kept in the tree. It needs
# git, rustup (Expander's rust-toolchain file names the nightly it builds with) and an MPI library
# (libopenmpi-dev on Debian and Ubuntu). It is built for the processor it is built on, which needs
# AVX2. Commits after the pinned one do not link without a GPU.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <new-directory>" >&2
  exit 2
fi
commit="$(cat "$(dirname "$0")/EXPANDER_COMMIT")"
if [[ ! "${commit}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "EXPANDER_COMMIT is not a commit hash" >&2
  exit 1
fi
if ! command -v mpicc >/dev/null; then
  echo "no mpicc: install an MPI library (libopenmpi-dev)" >&2
  exit 1
fi

# A directory that is already there could hold anything, so it is not built.
mkdir -- "$1"
directory="$(cd -- "$1" && pwd)"

git init -q "${directory}/source"
git -C "${directory}/source" fetch -q --depth=1 https://github.com/PolyhedraZK/Expander.git "${commit}"
git -C "${directory}/source" checkout -q --detach FETCH_HEAD
[[ "$(git -C "${directory}/source" rev-parse HEAD)" == "${commit}" ]]

# From inside the source, so that its toolchain and cargo settings apply.
cd "${directory}/source"
cargo build --release --locked --package bin --bin expander-exec --target-dir "${directory}/target"
