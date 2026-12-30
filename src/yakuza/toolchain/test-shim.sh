#!/usr/bin/env bash
# The Phase 17 shim's structural proof (phase-17-plan §5 unit 17-02,
# §6): the recorded containerd-side conversation, replayed against
# the built shim by toolchain/shim_fixture.py — every method's
# fixture request answered with its recorded response, the event
# envelopes published as recorded, the named refusals refused, and
# Delete run against a live daemon's remains and a killed daemon's.
# Structural evidence, never parity (plan §3.4 of the Phase 16 plan).
set -euo pipefail
binary="$(realpath -- "${1:?usage: toolchain/test-shim.sh /path/to/containerd-shim-kata-v2}")"
[[ -x "${binary}" ]] || {
	echo "${binary} is not an executable" >&2
	exit 1
}
cd "$(dirname "${BASH_SOURCE[0]}")/.."
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
python3 toolchain/shim_fixture.py "${binary}" "${work}/run"
