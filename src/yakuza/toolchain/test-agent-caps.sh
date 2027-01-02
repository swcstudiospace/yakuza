#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Phase 18 (unit 18-02): the guest agent's capability check. Runs the
# built //agent_caps program, whose TAP cases use C1-C10 natively
# through the pinned Rattle standard library against the running
# kernel, and requires the recorded result: ten passing cases and the
# one absent capability (C5's blocking of SIGCHLD, filed as a delta in
# Phase 16 unit 16-10) named in the output.
#
# Run from src/yakuza after `bazel build //...`.
set -euo pipefail

binary="${1:-bazel-bin/agent_caps/agent_caps}"
[[ -x "${binary}" ]] || {
  echo "test-agent-caps: ${binary} was not built" >&2
  exit 1
}

status=0
out="$("${binary}")" || status=$?
printf '%s\n' "${out}"
if [[ "${status}" -ne 0 ]]; then
  echo "test-agent-caps: ${binary} exited ${status}" >&2
  exit 1
fi

failures="$(grep -c '^not ok ' <<<"${out}" || true)"
if [[ "${failures}" -ne 0 ]]; then
  echo "test-agent-caps: ${failures} case(s) failed" >&2
  exit 1
fi
passed="$(grep -c '^ok ' <<<"${out}" || true)"
if [[ "${passed}" -ne 10 ]]; then
  echo "test-agent-caps: expected 10 passing cases, got ${passed}" >&2
  exit 1
fi
grep -q '^# C5 blocking SIGCHLD: ABSENT' <<<"${out}" || {
  echo "test-agent-caps: the C5 absence line is missing" >&2
  exit 1
}
echo "test-agent-caps: PASS (10 capabilities exercised; C5 blocking SIGCHLD absent, filed in 16-10)"
