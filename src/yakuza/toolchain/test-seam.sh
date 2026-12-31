#!/usr/bin/env bash
# The Phase 17 hypervisor seam's structural proof (phase-17-plan §5
# unit 17-04, §6): the seam's client driver (//seamcheck, deciding
# through the proved //seam core) runs the VM lifecycle against the
# built helper (//seamd) over its socket, and the seam's two failure
# modes are exercised as named errors — no helper there
# (HelperAbsent) and a helper killed mid-lifecycle (HelperDied, the
# lifecycle failed closed). Structural evidence, never parity.
set -euo pipefail
seamd="$(realpath -- "${1:?usage: toolchain/test-seam.sh /path/to/seamd /path/to/seamcheck}")"
seamcheck="$(realpath -- "${2:?usage: toolchain/test-seam.sh /path/to/seamd /path/to/seamcheck}")"
[[ -x "${seamd}" ]] || { echo "${seamd} is not an executable" >&2; exit 1; }
[[ -x "${seamcheck}" ]] || { echo "${seamcheck} is not an executable" >&2; exit 1; }
work="$(mktemp -d)"
helper_pid=""
trap 'kill "${helper_pid}" 2>/dev/null || true; rm -rf "${work}"' EXIT
sock="${work}/seam.sock"

echo "== absent helper: HelperAbsent"
out="$("${seamcheck}" absent "${sock}")"
echo "${out}"
[[ "${out}" == *"HelperAbsent"* ]] || { echo "absent: expected HelperAbsent" >&2; exit 1; }

echo "== lifecycle against the built helper"
"${seamd}" --socket "${sock}" &
helper_pid=$!
for _ in $(seq 1 50); do [[ -S "${sock}" ]] && break; sleep 0.1; done
[[ -S "${sock}" ]] || { echo "helper did not bind its socket" >&2; exit 1; }
"${seamcheck}" lifecycle "${sock}"

echo "== helper dies mid-lifecycle: HelperDied, failed closed"
"${seamcheck}" midlife "${sock}" &
check_pid=$!
for _ in $(seq 1 300); do [[ -e "${sock}.ready" ]] && break; sleep 0.1; done
[[ -e "${sock}.ready" ]] || { echo "midlife client never stood the lifecycle up" >&2; exit 1; }
kill "${helper_pid}"
touch "${sock}.kill"
wait "${check_pid}"
# The dead helper's socket path is stale now; a fresh connect is
# refused and the core's answer is again HelperAbsent.
out="$("${seamcheck}" absent "${sock}")"
echo "${out}"
[[ "${out}" == *"HelperAbsent"* ]] || { echo "post-death: expected HelperAbsent" >&2; exit 1; }

echo "== a respawned helper serves a fresh lifecycle"
rm -f "${sock}"
"${seamd}" --socket "${sock}" &
helper_pid=$!
for _ in $(seq 1 50); do [[ -S "${sock}" ]] && break; sleep 0.1; done
"${seamcheck}" lifecycle "${sock}"
kill "${helper_pid}" || true
echo "seam structural: PASS"
