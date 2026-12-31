#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# The Phase 17 structural end-to-end registration check (phase-17-plan
# §5 unit 17-05, §6 "Structural registration check"): the built shim is
# registered, in a throwaway tree, in the two shapes the D-C switch
# registers on a real host — a containerd handler (runtime_type
# io.containerd.kata.v2, runtime_path at the shim) and a Docker runtime
# (runtimes.<name>.runtimeType at the shim) — both daemons are
# throwaway instances rooted in the same temporary tree, and the
# baseline suite's --dry-run is then run against the throwaway Docker
# daemon with BASELINE_RUNTIME naming the throwaway runtime.
#
# The registration assertion is the point of the leg. In the suite's
# dry-run the registration line is a SKIP when the runtime is not
# registered ("not registered yet (D-C switch not run)") — a green
# line that proves nothing. This script requires the line to be a real
# ok with no SKIP marker, against a daemon this script registered the
# runtime with itself; a SKIP there is a failure, named as the SKIP
# trap. The parity harness's structural run then produces its
# structural record from the recorded fixture, completing the §6 leg.
#
# Structural evidence, never parity (phase-16-plan §3.4): no guest is
# started, no sandbox is created, and nothing here is the FND-05
# record or a parity run.
#
# Usage:
#   test-structural-e2e.sh /path/to/shimd [out-dir]
#
#   The first argument is the shim binary as built (bazel-bin/shimd/
#   shimd); it is installed into the throwaway tree under the name the
#   registration points at, containerd-shim-kata-v2. The optional
#   out-dir receives dry-run.tap and structural-record.md; it defaults
#   to a temporary directory that is kept and named on stdout.
#
# The throwaway daemons need root (dockerd) or the containerd plugin
# set's privileges; when the caller is not root the script uses
# passwordless sudo, and refuses — as a failure, not a skip — when
# neither is available.
set -uo pipefail

SHIM_SRC="${1:?usage: toolchain/test-structural-e2e.sh /path/to/shimd [out-dir]}"
[[ -x "${SHIM_SRC}" ]] || {
	echo "${SHIM_SRC} is not an executable" >&2
	exit 1
}
SHIM_SRC="$(realpath -- "${SHIM_SRC}")"

TOOLCHAIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TOOLCHAIN_DIR}/../../.." && pwd)"
SUITE="${REPO_ROOT}/tests/baseline/baseline_suite.sh"
HARNESS="${REPO_ROOT}/tests/parity/parity_harness.sh"
FIXTURE="${REPO_ROOT}/tests/parity/fixtures/fixture-pass.tap"

RUNTIME_NAME="kata-rattle"
DAEMON_WAIT_S=60

OUT_DIR="${2:-}"
if [[ -z "${OUT_DIR}" ]]; then
	OUT_DIR="$(mktemp -d /tmp/yakuza-structural-e2e-out.XXXXXXXX)"
else
	mkdir -p "${OUT_DIR}"
	OUT_DIR="$(realpath -- "${OUT_DIR}")"
fi

WORK="$(mktemp -d /tmp/yakuza-structural-e2e.XXXXXXXX)"
BIN_DIR="${WORK}/bin"
SHIM="${BIN_DIR}/containerd-shim-kata-v2"
CTRD_DIR="${WORK}/containerd"
CTRD_CFG="${CTRD_DIR}/config.toml"
CTRD_SOCK="${CTRD_DIR}/containerd.sock"
DOCKER_DIR="${WORK}/docker"
DOCKER_CFG="${DOCKER_DIR}/daemon.json"
DOCKER_SOCK="${DOCKER_DIR}/docker.sock"

PRIV=()
if [[ "${EUID}" -ne 0 ]]; then
	if sudo -n true 2>/dev/null; then
		PRIV=(sudo -n)
	fi
fi

failures=0
step_no=0
ok()   { step_no=$((step_no+1)); echo "ok ${step_no} - $1"; }
bad()  { step_no=$((step_no+1)); echo "not ok ${step_no} - $1"; failures=$((failures+1)); }
note() { echo "# $1"; }

cleanup() {
	# The throwaway daemons carry this run's unique tree path in their
	# command lines; nothing else on the host matches it. They run
	# privileged (PRIV), so the kills run privileged too — an
	# unprivileged pkill cannot signal a root-owned daemon.
	"${PRIV[@]}" pkill -f "dockerd --config-file ${DOCKER_CFG}" 2>/dev/null || true
	"${PRIV[@]}" pkill -f "containerd --config ${CTRD_CFG}" 2>/dev/null || true
	local waited=0
	while pgrep -f "${WORK}" >/dev/null 2>&1 && [[ "${waited}" -lt 10 ]]; do
		sleep 1
		waited=$((waited+1))
	done
	# A daemon that ignored SIGTERM does not get to outlive the run on
	# a reused runner: escalate, then remove the tree.
	if pgrep -f "${WORK}" >/dev/null 2>&1; then
		"${PRIV[@]}" pkill -9 -f "dockerd --config-file ${DOCKER_CFG}" 2>/dev/null || true
		"${PRIV[@]}" pkill -9 -f "containerd --config ${CTRD_CFG}" 2>/dev/null || true
		sleep 1
	fi
	# The daemons ran privileged, so parts of the tree are root-owned.
	"${PRIV[@]}" rm -rf "${WORK}"
}
trap cleanup EXIT

# wait_for <description> <cmd...> : 0 iff the command succeeds within
# DAEMON_WAIT_S seconds, polling once a second.
wait_for() {
	local desc="$1"; shift
	local waited=0
	until "$@" >/dev/null 2>&1; do
		if [[ "${waited}" -ge "${DAEMON_WAIT_S}" ]]; then
			note "timed out after ${DAEMON_WAIT_S}s waiting for: ${desc}"
			return 1
		fi
		sleep 1
		waited=$((waited+1))
	done
}

note "structural end-to-end registration check (unit 17-05) — structural, never parity"
note "throwaway tree: ${WORK}"
note "records: ${OUT_DIR}"

# 1. The shim, installed under the name the registration points at.
install -D -m0755 "${SHIM_SRC}" "${SHIM}"
if [[ -x "${SHIM}" ]]; then
	ok "shim installed under the registration name containerd-shim-kata-v2"
else
	bad "shim installed under the registration name containerd-shim-kata-v2"
fi

# 2. The containerd handler registration, in the D-C drop-in's shape,
#    in a throwaway config: containerd's own merged dump must carry it.
mkdir -p "${CTRD_DIR}"
cat >"${CTRD_CFG}" <<EOF
version = 3
root = "${CTRD_DIR}/root"
state = "${CTRD_DIR}/state"
[grpc]
  address = "${CTRD_SOCK}"
[plugins."io.containerd.cri.v1.runtime".containerd.runtimes.${RUNTIME_NAME}]
  runtime_type = "io.containerd.kata.v2"
  runtime_path = "${SHIM}"
EOF
if command -v containerd >/dev/null 2>&1; then
	dump="$("${PRIV[@]}" containerd --config "${CTRD_CFG}" config dump 2>/dev/null || true)"
	if grep -q "runtimes.${RUNTIME_NAME}" <<<"${dump}" \
		&& grep -q "io.containerd.kata.v2" <<<"${dump}" \
		&& grep -qF "${SHIM}" <<<"${dump}"; then
		ok "containerd merged config carries the ${RUNTIME_NAME} handler (io.containerd.kata.v2 at the throwaway shim)"
	else
		bad "containerd merged config carries the ${RUNTIME_NAME} handler (io.containerd.kata.v2 at the throwaway shim)"
	fi
else
	bad "containerd binary is present (required for the handler registration check)"
fi

# 3. A throwaway containerd serving that config answers on its socket.
if command -v containerd >/dev/null 2>&1 && command -v ctr >/dev/null 2>&1; then
	"${PRIV[@]}" containerd --config "${CTRD_CFG}" >"${CTRD_DIR}/containerd.log" 2>&1 &
	if wait_for "throwaway containerd" "${PRIV[@]}" ctr --address "${CTRD_SOCK}" version; then
		ok "throwaway containerd answers with the Rattle handler registered"
	else
		bad "throwaway containerd answers with the Rattle handler registered"
		sed 's/^/# containerd: /' "${CTRD_DIR}/containerd.log" | tail -20 || true
	fi
else
	bad "throwaway containerd answers with the Rattle handler registered (containerd/ctr missing)"
fi

# 4. The Docker runtime registration, in the D-C daemon.json shape, in
#    a throwaway daemon: its config validates and the daemon answers
#    listing the runtime.
mkdir -p "${DOCKER_DIR}"
cat >"${DOCKER_CFG}" <<EOF
{
  "data-root": "${DOCKER_DIR}/data",
  "exec-root": "${DOCKER_DIR}/exec",
  "pidfile": "${DOCKER_DIR}/docker.pid",
  "hosts": ["unix://${DOCKER_SOCK}"],
  "storage-driver": "vfs",
  "iptables": false,
  "bridge": "none",
  "runtimes": {
    "${RUNTIME_NAME}": { "runtimeType": "${SHIM}" }
  }
}
EOF
docker_ok=0
if command -v dockerd >/dev/null 2>&1 && command -v docker >/dev/null 2>&1; then
	if "${PRIV[@]}" dockerd --validate --config-file "${DOCKER_CFG}" >/dev/null 2>&1; then
		ok "throwaway Docker daemon config validates with the ${RUNTIME_NAME} runtime registered"
	else
		bad "throwaway Docker daemon config validates with the ${RUNTIME_NAME} runtime registered"
	fi
	"${PRIV[@]}" dockerd --config-file "${DOCKER_CFG}" >"${DOCKER_DIR}/dockerd.log" 2>&1 &
	# The daemon creates its socket root-owned (0660, docker group),
	# so the client checks and the suite below run through PRIV, the
	# same privilege the daemon itself was started with. The socket
	# is never widened: a Docker socket is root-equivalent and stays
	# 0660 for the daemon's whole life.
	if wait_for "throwaway dockerd" "${PRIV[@]}" docker -H "unix://${DOCKER_SOCK}" info; then
		runtimes="$("${PRIV[@]}" docker -H "unix://${DOCKER_SOCK}" info --format '{{json .Runtimes}}' 2>/dev/null || true)"
		if grep -q "\"${RUNTIME_NAME}\":{" <<<"${runtimes}"; then
			ok "throwaway Docker daemon lists the ${RUNTIME_NAME} runtime"
			docker_ok=1
		else
			bad "throwaway Docker daemon lists the ${RUNTIME_NAME} runtime"
		fi
	else
		bad "throwaway Docker daemon answers on its throwaway socket"
		sed 's/^/# dockerd: /' "${DOCKER_DIR}/dockerd.log" | tail -20 || true
	fi
else
	bad "throwaway Docker daemon lists the ${RUNTIME_NAME} runtime (dockerd/docker missing)"
fi

# 5. The assertion the leg exists for: the suite's own dry-run,
#    against the throwaway daemon, reports the Rattle runtime
#    registered as a real ok — not the SKIP the suite prints when the
#    runtime is absent.
if [[ "${docker_ok}" -eq 1 ]]; then
	dry_tap="${OUT_DIR}/dry-run.tap"
	if "${PRIV[@]}" env DOCKER_HOST="unix://${DOCKER_SOCK}" BASELINE_RUNTIME="${RUNTIME_NAME}" \
		bash "${SUITE}" --dry-run >"${dry_tap}" 2>&1; then
		ok "baseline suite dry-run passes against the throwaway daemon"
	else
		bad "baseline suite dry-run passes against the throwaway daemon"
		sed 's/^/# suite: /' "${dry_tap}" || true
	fi
	if grep -qE "^ok [0-9]+ - runtime '${RUNTIME_NAME}' is registered with the daemon # SKIP" "${dry_tap}"; then
		bad "suite dry-run reports the ${RUNTIME_NAME} registration as a real ok (found the SKIP trap instead)"
	elif grep -qE "^ok [0-9]+ - runtime '${RUNTIME_NAME}' is registered with the daemon$" "${dry_tap}"; then
		ok "suite dry-run reports the ${RUNTIME_NAME} registration as a real ok (not a SKIP)"
	else
		bad "suite dry-run reports the ${RUNTIME_NAME} registration as a real ok (registration line absent)"
		sed 's/^/# suite: /' "${dry_tap}" || true
	fi
else
	bad "suite dry-run reports the ${RUNTIME_NAME} registration as a real ok (no throwaway daemon to run it against)"
fi

# 6. The harness's structural run produces its structural record.
record="${OUT_DIR}/structural-record.md"
if bash "${HARNESS}" --structural --fixture "${FIXTURE}" --out "${record}" \
	&& grep -q "STRUCTURAL RUN" "${record}"; then
	ok "parity harness structural run produced its structural record"
else
	bad "parity harness structural run produced its structural record"
fi

note "structural end-to-end registration check complete: ${failures} failure(s)"
[[ "${failures}" -eq 0 ]]
