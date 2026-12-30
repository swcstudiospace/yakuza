# Phase 16 parity harness

The harness that makes RW-01 checkable (`.planning/phase-16-plan.md`
§3): each replaced component passes the Phase 2 baseline suite before
the Rust one is removed.

- It runs **the baseline suite itself** — the frozen artefact in
  `tests/baseline/`, identified by `baseline-manifest.txt` (version
  `baseline-manifest-v1`, with the suite files' SHA-256 hashes and the
  suite's own step table grouped into areas). It contains no copy,
  subset or re-implementation of the suite. If the artefact's hashes
  drift from the manifest, the harness refuses to run: the yardstick
  changed, and prior parity claims are re-opened.
- A run records its environment (host, kernel, tree commit, manifest
  version, guest image identity, the component substitution) and
  per-area results (lifecycle, guest-proof, exec, refusals, policy —
  the suite's own divisions as frozen in the manifest).

## Modes

```sh
tests/parity/parity_harness.sh --verify-manifest
tests/parity/parity_harness.sh --ingest-suite        # the suite's own --dry-run
tests/parity/parity_harness.sh --structural --fixture tests/parity/fixtures/fixture-pass.tap --out <record.md>
tests/parity/parity_harness.sh --parity --baseline-record <fnd05-record> --tap <run.tap> --out <record.md>
```

**Fixture runs are not parity** (§3.4). A `--structural` run drives
the full mechanics — manifest check, environment construction,
ingestion, per-area recording, failure reporting — from a recorded
fixture stream, with no guest. Its record is headed
`STRUCTURAL RUN — NOT PARITY` and contains no baseline comparison.
The fixtures in `fixtures/` are synthetic recorded streams in the
suite's TAP shape; `fixture-fail.tap` exists so failure recording is
exercised, not just success.

**Parity is gated** (§4). `--parity` refuses unless the baseline
record it is handed names this manifest version and records the
FND-05 three consecutive passes. That record lands with W3-exec
(owner-gated on D-C); until then every parity run is refused — absent
evidence, not a skipped pass. The first parity record of v5.0 will be
unit 16-05's.

CI runs the structural leg (`harness-structural` job, wired into the
`Yakuza CI` gate): manifest verification, suite ingestion, the pass
fixture's record, the fail fixture's failure, and the parity gate's
refusal.
