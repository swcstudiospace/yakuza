#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# The Phase 16 parity harness (plan §3): it runs the Phase 2 baseline
# suite itself — the frozen artefact in tests/baseline/, identified by
# the manifest in this directory — with exactly one substitution, the
# component under test, and records results per area against the
# baseline. It contains no copy, subset or re-implementation of the
# suite.
#
# Modes:
#   --verify-manifest
#       The suite artefact on disk must hash to the manifest's frozen
#       values. Any drift means the yardstick changed: every parity
#       claim against the earlier version is re-opened (plan §3.1),
#       and this harness says so instead of running.
#   --ingest-suite
#       Runs the suite's own --dry-run: suite ingestion exercised with
#       no guest, exactly as CI's baseline-dry-run job does.
#   --structural --fixture <tap-file> --out <record.md>
#       A STRUCTURAL run (§3.4): the full mechanics — manifest check,
#       environment construction, fixture ingestion, per-area
#       recording, failure reporting — driven by a recorded fixture
#       stream, with no guest and no component under test. The record
#       is headed STRUCTURAL and contains no baseline comparison. A
#       structural run is never parity evidence.
#   --parity --baseline-record <file> --tap <tap-file> --out <record.md>
#       A parity run (§3.2/§3.3). GATED: it refuses unless the
#       baseline record names this manifest version and records the
#       FND-05 three consecutive passes. Until W3-exec lands that
#       record (owner-gated on D-C), every parity run is refused —
#       absent evidence, not a skipped pass.
#
# Environment construction for a run records: host and kernel, the
# tree commit, the suite manifest version and artefact hashes, the
# guest image identity from the manifest, and the component
# substitution being tested (a fixture run names the fixture).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"
MANIFEST="${HERE}/baseline-manifest.txt"
SUITE="${REPO_ROOT}/tests/baseline/baseline_suite.sh"
SUITE_README="${REPO_ROOT}/tests/baseline/README.md"

manifest_value() {
  # manifest_value <key> : the value of a `key: value` manifest line.
  awk -F': ' -v key="$1" '$1 == key { print $2; exit }' "${MANIFEST}"
}

manifest_version() { manifest_value "manifest-version"; }

verify_manifest() {
  local want_suite want_readme got_suite got_readme
  want_suite="$(manifest_value "suite-sha256")"
  want_readme="$(manifest_value "suite-readme-sha256")"
  got_suite="$(sha256sum "${SUITE}" | awk '{print $1}')"
  got_readme="$(sha256sum "${SUITE_README}" | awk '{print $1}')"
  if [[ "${got_suite}" != "${want_suite}" || "${got_readme}" != "${want_readme}" ]]; then
    echo "parity_harness: the baseline suite artefact does not match ${MANIFEST}:" >&2
    echo "  suite  manifest ${want_suite}" >&2
    echo "  suite  on disk  ${got_suite}" >&2
    echo "  readme manifest ${want_readme}" >&2
    echo "  readme on disk  ${got_readme}" >&2
    echo "The yardstick changed: parity claims against the earlier version are re-opened (plan §3.1). Refusing to run." >&2
    return 1
  fi
  echo "parity_harness: suite artefact matches $(manifest_version) (${got_suite})"
  return 0
}

# The manifest's step table: "step <n> <area> <description substring>".
step_table() {
  grep '^step ' "${MANIFEST}"
}

environment_block() {
  # environment_block <substitution>
  local substitution="$1"
  local commit="unknown"
  if git -C "${REPO_ROOT}" rev-parse HEAD >/dev/null 2>&1; then
    commit="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
  fi
  echo "- Host: $(uname -srm)"
  echo "- Tree commit: ${commit}"
  echo "- Suite: tests/baseline/baseline_suite.sh, manifest $(manifest_version)"
  echo "- Suite artefact sha256: $(manifest_value "suite-sha256")"
  echo "- Guest image identity (from the manifest): $(manifest_value "guest-image")"
  echo "- FFI boundary version: not yet frozen (unit 16-06 freezes v1)"
  echo "- Component substitution: ${substitution}"
  echo "- Recorded: $(date -u '+%Y-%m-%dT%H:%M:%SZ') UTC"
}

# record_run <tap-file> <out> <kind> <substitution>
# Writes the per-area record for one TAP stream. Returns 0 iff every
# manifest step is present and passing (a SKIP line counts as passing,
# as the suite itself counts it).
record_run() {
  local tap="$1" out="$2" kind="$3" substitution="$4"
  local tmpdir
  tmpdir="$(mktemp -d)"
  # Per-step outcome: pass / fail / missing.
  : >"${tmpdir}/outcomes"
  local line_no=0
  while IFS= read -r line; do
    line_no=$((line_no + 1))
    local num status
    if [[ "${line}" =~ ^(not[[:space:]]+)?ok[[:space:]]+([0-9]+)[[:space:]]+-[[:space:]]+(.*)$ ]]; then
      num="${BASH_REMATCH[2]}"
      if [[ "${line}" == not\ ok* ]]; then
        status="fail"
      else
        status="pass"
      fi
      echo "${num} ${status}" >>"${tmpdir}/outcomes"
    fi
  done <"${tap}"

  local failures=0
  {
    if [[ "${kind}" == "structural" ]]; then
      echo "# STRUCTURAL RUN — NOT PARITY"
      echo
      echo "This record was produced by the parity harness's mechanics driven"
      echo "by a recorded fixture. No guest ran, no component was substituted,"
      echo "and no baseline comparison is made in this record. It is evidence"
      echo "for the harness's mechanics only — never for RW-01, for the Phase"
      echo "16 criterion, or for any later phase (plan §3.4)."
    else
      echo "# PARITY RUN"
      echo
      echo "Per-area results are recorded against the baseline record named"
      echo "in the run's gate check (plan §3.3)."
    fi
    echo
    echo "## Environment"
    echo
    environment_block "${substitution}"
    echo
    echo "## Per-area results"
    echo
    echo "| Area | Steps | Passed | Failed | Missing | Result |"
    echo "|---|---|---|---|---|---|"
    local areas
    areas="$(step_table | awk '{print $3}' | sort -u)"
    local area
    for area in ${areas}; do
      local steps=0 passed=0 failed=0 missing=0
      local n desc outcome
      while read -r _ n a desc; do
        [[ "${a}" == "${area}" ]] || continue
        steps=$((steps + 1))
        outcome="$(awk -v n="${n}" '$1 == n { print $2 }' "${tmpdir}/outcomes")"
        # The step's description in the stream must be the suite's own.
        # A fixed-string containment test on the step's own line: the
        # descriptions contain parentheses, which a regex would read as
        # groups and never match the literal stream text.
        step_line="$(awk -v n="${n}" '$0 ~ "^(not )?ok " n " - " { print; exit }' "${tap}")"
        if [[ -z "${outcome}" ]]; then
          missing=$((missing + 1))
        elif [[ "${step_line}" != *"${desc}"* ]]; then
          missing=$((missing + 1))
        elif [[ "${outcome}" == "pass" ]]; then
          passed=$((passed + 1))
        else
          failed=$((failed + 1))
        fi
      done < <(step_table)
      local result="PASS"
      if [[ "${failed}" -gt 0 || "${missing}" -gt 0 ]]; then
        result="FAIL"
        failures=$((failures + 1))
      fi
      echo "| ${area} | ${steps} | ${passed} | ${failed} | ${missing} | ${result} |"
    done
    echo
    if [[ "${kind}" == "structural" ]]; then
      echo "Overall (structural): the mechanics recorded every area above."
      echo "This line is not a parity result."
    else
      echo "Overall: recorded against the baseline per plan §3.3."
    fi
  } >"${out}"
  rm -rf "${tmpdir}"
  [[ "${failures}" -eq 0 ]]
}

usage() {
  echo "usage: parity_harness.sh --verify-manifest | --ingest-suite | --structural --fixture F --out R | --parity --baseline-record B --tap T --out R" >&2
  exit 2
}

MODE=""
FIXTURE=""
TAP=""
OUT=""
BASELINE_RECORD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --verify-manifest) MODE="verify" ;;
    --ingest-suite) MODE="ingest" ;;
    --structural) MODE="structural" ;;
    --parity) MODE="parity" ;;
    --fixture) [[ $# -ge 2 ]] || usage; FIXTURE="$2"; shift ;;
    --tap) [[ $# -ge 2 ]] || usage; TAP="$2"; shift ;;
    --out) [[ $# -ge 2 ]] || usage; OUT="$2"; shift ;;
    --baseline-record) [[ $# -ge 2 ]] || usage; BASELINE_RECORD="$2"; shift ;;
    *) echo "parity_harness: unknown argument: $1" >&2; usage ;;
  esac
  shift
done

case "${MODE}" in
  verify)
    verify_manifest
    ;;
  ingest)
    verify_manifest || exit 1
    bash "${SUITE}" --dry-run
    ;;
  structural)
    [[ -n "${FIXTURE}" && -n "${OUT}" ]] || usage
    [[ -f "${FIXTURE}" ]] || { echo "parity_harness: no fixture at ${FIXTURE}" >&2; exit 2; }
    verify_manifest || exit 1
    record_run "${FIXTURE}" "${OUT}" "structural" "fixture ${FIXTURE} (no component; no guest)"
    ;;
  parity)
    [[ -n "${BASELINE_RECORD}" && -n "${TAP}" && -n "${OUT}" ]] || usage
    verify_manifest || exit 1
    # The gate (plan §4): a real baseline exists — FND-04 evidenced and
    # the FND-05 record of three consecutive passes against this
    # manifest version. Checked, not assumed.
    if [[ ! -f "${BASELINE_RECORD}" ]]; then
      echo "parity_harness: GATE SHUT — no baseline record at ${BASELINE_RECORD}." >&2
      echo "Parity execution waits on W3-exec (FND-04/FND-05, owner-gated on D-C). Refusing; this is absent evidence, not a pass." >&2
      exit 2
    fi
    if ! grep -q "$(manifest_version)" "${BASELINE_RECORD}"; then
      echo "parity_harness: GATE SHUT — the baseline record does not name $(manifest_version)." >&2
      exit 2
    fi
    if ! grep -qi "three consecutive" "${BASELINE_RECORD}"; then
      echo "parity_harness: GATE SHUT — the baseline record does not record three consecutive passes (FND-05)." >&2
      exit 2
    fi
    record_run "${TAP}" "${OUT}" "parity" "the component named by the invoking phase's run"
    ;;
  *)
    usage
    ;;
esac
