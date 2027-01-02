# Project State: Yakuza

- Milestone: v1.0 Foundation. Its code is landed; the phases that follow it in
  ROADMAP.md have landed as code too, and a phase is marked complete there only
  when its own success criteria are evidenced.
- Current position (2026-12-30): main carries PRs #1 to #42 (PR #35,
  the Phase 16 phase plan; PR #36, the W3-prep write-back; PR #37, unit
  16-02; PR #38, unit 16-04; PR #39, the Phase 17 phase plan). Unit
  17-01 (the Phase 17 replacement inventory) is in flight as this
  write-back's own pull request. In place: the repository and merge gates (#1, #6, #14), the
  threat model (#2), the verdict core and service (#3), the Rattle proof CI
  on GitHub-hosted runners (#5, #22), the guest agent's verdict gate and
  deny-by-default policy (#7, #9), the gated guest image (#8), the
  tamper-evident ledger (Phase 7: plans 07-01 to 07-03, PRs #11, #12, #13,
  and the wave-2 ledger commits in #27), the two-chain anchoring (#16 to
  #19) and deploy admission and revocation (#23 to #25). Since the
  2026-12-26 position: the post-finish write-back (#28), guest admission
  (#29), the zbus 6.9 move (#30), the osv-scanner 2.8.1 fix (#31), the
  Phase 5 frame-parser fuzz evidence (#32), the W2 write-back (#33) and
  the RTL-01 amendment under the owner's D-B ruling (#34).
- Phase 2 (Kata baseline on KVM) is still blocked on root setup on the build
  host by the owner (decision D-C). Its preparation is complete (W3-prep,
  below): the baseline suite is authored and frozen in `tests/baseline/`,
  the Kata 4.5.0 release artefacts are staged on the host, and the D-C
  switch enumerates every remaining privileged step, so the owner's root
  setup is the only step between the current state and the FND-04/FND-05
  runs. Several later phases' success criteria call for runtime
  evidence (a baseline suite run, a KVM guest run) that has not been recorded,
  so their ROADMAP checkboxes stay open until it is. Phase 1's second
  criterion is also not met as written while the owner's merge-on-green-CI
  ruling (2026-12-25, review leg skipped) stands.
- Finish-list (Realm Fix + Yakuza Finish programme, Wave 3, 2026-12-25/26):
  PR #14 (CI gate hardening) and PR #27 (ledger wave 2) merged on green CI
  under that ruling; no 5/5 claimed. feat/agent-verdict-gate wave 2 was
  verified fully superseded by main and retired (archive tag
  archive/feat-agent-verdict-gate-wave2). The fix/agent-confine residuals were
  verified landed or net-zero and retired (archive tag
  archive/fix-agent-confine-residual). PR #6 was merged by the owner-side
  flow (536944411).
- Decisions D1 to D3 are settled (PROJECT.md).
- Tracking: this .planning record is the record for Yakuza. (The earlier
  "Linear and Notion: not synced" line is dropped; write-backs go against the
  repo record only.)

## W2 housekeeping and small evidence (2026-12-29, Kata-in-Rattle continuation)

Executed by the W2 seat under a fresh Realm binding PASS for this
workspace (receipt: sota-realm-bound evidence,
yakuza-binding-receipt-2026-12-29-provision.json; the sandbox was
brought up by the provisioning run and the probe that followed it
passed).

- PR #31 (osv-scanner 2.8.1): a review score DOES exist, correcting
  the W1 review's note — driver 3/5 on head f3e43f641, three findings,
  all dispositioned by the author as evidenced stale at head. W2
  recorded the score as achieved, dispositioned the findings, and
  marked the PR ready (comment 8169982531). Its merge holds on the
  owner's D-A decision (this repo's FND-03 driver-score gate versus
  the standing merge-on-green-CI rule — the same tension STATE.md
  already records for Phase 1 criterion 2).
- OSV-Scanner (Scheduled) failing on main: root cause found, not a
  rerun. With scanner 2.3.8 and --call-analysis=none, the scanner
  still attempts Go call analysis on src/runtime/go.mod; the image's
  Go 1.26.2 (GOTOOLCHAIN=local) cannot load a module requiring Go
  1.26.12, the scan records an error and exits 127 despite zero
  findings. The fix is PR #31 (2.8.1 plus --no-call-analysis=all);
  ablation in the dispatch history isolates the flag change as the
  fix. Proof: run 52422480583, scheduled workflow dispatched on the
  fix branch, success. Main goes green when #31 merges.
- Phase 5 criterion 1 evidence (PR #32): the frame parser is fuzzed
  over its whole input space — all 16,777,216 three-byte frames
  against two policies, every shorter frame, and 50,000 deterministic
  random frames and policy texts — in CI, where the theorem step also
  proves the tests as written: Rattle build and proofs job, run
  52428380359, success; verdict_test PASSED in 0.2s. Review history
  on the PR: reviewer 5/5, driver 3.5/5 from four findings that are
  fixed or evidenced stale at head and are carried verbatim by the
  review ledger without re-verification (the defect also seen on
  Ultrathink #625/#629). The PR's merge holds on D-A with #31.
- Phase 8 evidence (scratch, /data/administrator/scratch/yakuza-w2):
  verdictd refuses to start on a one-byte change to a method line of
  the shipped policy (nothing served, no ledger created; comment
  bytes are not read by the format; a digit-to-digit change parses
  and would silently alter the policy — the file's protection is the
  measured image). Twin gated rootfs builds of this commit: file
  manifests identical (7,004 entries) and 5,735 of 5,737 files
  byte-identical, the kata-agent binary included; the two differing
  files are /etc/hostname (the builder container's ID) and
  osbuilder.yaml's rootfs-creation-time, both by construction.
- D-B evidence: the published Rattle compiler for the pinned release
  dies with SIGILL on the Texas host (no AVX2) in the bodies step for
  @rattle//library/core; the rattle README puts a from-source
  bootstrap at 4-6 hours and it also needs AVX2. Local Rattle builds
  and tests are not possible on Texas; GitHub-hosted CI is the only
  execution surface, which is where the Phase 5 evidence above ran.
- W3 (Phase 2 baseline) not started: it is owner-gated on D-C (root
  setup on the Texas build host).
- D-B settled (owner ruling, 2026-12-29): RTL-01 is amended in
  REQUIREMENTS.md — Rattle builds and proofs run on GitHub-hosted
  AVX2 runners and local execution on the Texas build host is not
  required. ROADMAP Phase 3's "an AVX2 build host" dependency is read
  as those runners. D-A was settled the same day (the standing merge
  rule governs over FND-03): PRs #31, #32 and this write-back's
  predecessor #33 merged on green CI with their scores recorded as
  achieved.

## W3-prep — Phase 2 preparation (2026-12-30, Kata-in-Rattle continuation)

Executed by the W3-prep seat under a fresh Realm binding PASS for this
workspace (receipt: sota-realm-bound evidence,
yakuza-binding-receipt-2026-12-30-w3prep.json, verdict pass, checked
2026-12-29T21:42:17Z; the sandbox was already active and the probe that
followed provisioning passed). Texas build governor: advisory PASS
(lane yakuza-w3prep).

- Main health: CI on main is green at `2d1c36ca` — the `CI` workflow's
  latest main-push run (52439475771, PR #34) succeeded, and the
  OSV-Scanner (Scheduled) run on the same push (52439475671) succeeded.
  One earlier main-push CI run failed (52434748857, the PR #32 merge);
  the two main-push CI runs after it (#33, #34) are green, so main's
  current state is green and no other lane's work was touched.
- Baseline suite (FND-05's record, authored before its first run and
  frozen under the rule in its README): `tests/baseline/` —
  `baseline_suite.sh` plus `README.md`. It runs unmodified Kata 4.5.0
  (the version in this repo's `VERSION` file) through create, start,
  the FND-04 guest proof (guest kernel != host kernel), exec, the
  named refusal points (exec before start / after stop, duplicate
  create, delete of a running container, unregistered runtime) and
  the recorded guest-agent policy points, then stop and delete. The
  workload image is pinned by digest; every step has a fixed timeout;
  the only network step is the pinned pull. `--passes 3` is the
  FND-05 record run. A `--dry-run` mode exercises the suite's
  structure with no guest and runs in CI as the `baseline-dry-run`
  job, wired into the `Yakuza CI` gate; it passed on the build host
  during this prep (runtime registration correctly reported as not
  yet done).
- Host inventory (read-only, unprivileged; nothing on the host was
  changed): Ubuntu 26.04.1 LTS, kernel 7.0.0-48-generic, 48 cores
  (Xeon E5-2697 v2, vmx present, no AVX2 as recorded). `/dev/kvm`
  exists; `administrator` is in the `kvm` group. containerd 2.2.2 is
  running as a standalone service (no `/etc/containerd/config.toml`
  exists yet; the default config imports `/etc/containerd/conf.d/*.toml`,
  so a handler can be added as a drop-in). Its socket is root-only, so
  `ctr` inventory is not readable unprivileged. Docker serves ~29
  running containers (all runc) with runtimes runc, kata-linux and
  kata-asterinas registered in `/etc/docker/daemon.json`. An existing
  Kata 3.28.0 install lives at `/opt/kata` (a custom Wanda/Asterinas
  build: its default config is the Asterinas one, `/etc/kata-containers/`
  holds only `wanda-*.toml`, and `kata-runtime kata-env` finds no
  usable default config) — it is NOT the stock 4.5.0 baseline and the
  D-C switch leaves it untouched. QEMU is present (system
  qemu-system-x86_64 10.2.1 and the /opt/kata build). `kata-check`
  against the existing install's QEMU config fails on exactly one
  item: the `vhost_net` kernel module is not loaded (a root step,
  in the switch). /data has 634G free.
- Staged artefacts (download only, no installation):
  /data/administrator/scratch/yakuza-w3prep/kata-static-4.5.0-amd64.tar.zst
  (upstream Kata Containers 4.5.0 release, the repo's pinned version),
  with its sha256 recorded in the programme's W3-PREP-RECORD.md.
- D-C switch: the programme folder's DC-SWITCH.md enumerates every
  privileged step (kernel modules, extraction to a new
  /opt/kata-4.5.0 tree that does not overwrite the existing install,
  one ADDITIVE containerd drop-in handler plus one ADDITIVE Docker
  runtime entry, daemon restarts), each with its expected state, a
  paste-back post-check, a rollback, and a diagnostic ladder.
  Phase 2's gate is now D-C only.
- W3-exec (gated on D-C) runs the suite: FND-04 guest proof, then
  three consecutive passes for FND-05, with the Phase 6 criterion 2
  and Phase 10-03/10-04 real-host/guest riders.
## W4 plan-first: Phase 16 phase plan (2026-12-30, Kata-in-Rattle continuation)

Executed by the W4 seat under a fresh Realm binding PASS for this
workspace (receipt: sota-realm-bound evidence,
yakuza-binding-receipt-2026-12-30-w4plan.json, verdict pass; the
provisioning run reported the workspace PROVEN and the probe that
followed it passed). Texas governor: advisory PASS for lane
yakuza-kata-rattle-2026-12-29-w4plan (window closed, mode advisory).

- Phase 16's phase plan is authored at `.planning/phase-16-plan.md`
  and the ROADMAP Phase 16 Plans line now names its six units
  (16-01 to 16-06). This unit is plan authoring only: no FFI code and
  no harness code were written.
- The plan grounds its FFI inventory in the tree as it stands
  (src/runtime-rs incl. the shim crates, src/agent incl. rustjail,
  src/dragonball incl. its crates) and its capability claims in the
  pinned Rattle release (RATTLE_COMMIT 3237c149). Two findings shape
  the design and are recorded in the plan (section 7): the pinned
  library cannot start a process and has no mmap or generic ioctl —
  the phase criterion calls are exactly the foreign ones — and a
  program foreign code calls into cannot be proved, which makes the
  boundary one-way for proved code and constrains Phase 17's shim
  shape.
- The parity gate is drawn inside the phase (unit 16-05): parity
  execution waits on W3-exec (FND-04/FND-05, owner-gated on D-C);
  units 16-01 to 16-04 proceed without it and their fixture runs are
  recorded as structural, never as parity evidence.
- W4 continues from this plan: FFI scaffolding (16-02) and harness
  mechanics (16-04) are the next units; parity execution (16-05)
  remains gated on D-C.

## W4 build: units 16-02 and 16-04 landed (2026-12-30, resumed seat)

The W4 build seat was stopped by an execution-risk flag on a CI log
retrieval and resumed under the owner's stamp (Decision card
widget-207b69a3c1df, tapped 2026-12-30 09:54 AEDT): "I approve
continuing the Yakuza W4 build in the swcstudiospace/yakuza
repository — fixing PR #37's CI failures, merging it on all-green
CI, and landing unit 16-04 — following the execution-risk flag on
the CI log retrieval." Fresh Realm binding PASS for this resumption
(receipt: sota-realm-bound evidence,
yakuza-binding-receipt-2026-12-30-w4build-resumption.json; the prior
lane's PASS did not carry forward). Texas governor: advisory PASS for
lane yakuza-kata-rattle-2026-12-29-w4build-resumption.

- Unit 16-02 (PR #37, squash-merged e0e3c10e): the two flagged CI
  failures were fixed (rules_cc bazel_dep visibility; SC2250 braces),
  and the CI loop then surfaced and fixed, in order: rattle_test on
  three testless FFI crates (removed; they are exercised as programs
  by toolchain/test-ffi.sh, plan §5.2), the spawn_path_valid proof
  chain in ffi/proofs/Lib.antt (import placement, grind form, the
  List lemma import), the check-ffi-list invariant (the FFI-LIST
  axiom column is a listed subset, not an equality — the probe
  rests on 8 of the 20 declared calls), and three defects the
  ffi_selftest's own diagnostics exposed: the shim's uid_map/gid_map
  writes now report the kernel's real errno instead of a synthesized
  EIO (lossless, §2.2), the munmap case now matches Linux semantics
  (an aligned unmapped range succeeds; the unaligned length is the
  EINVAL case), and the mmap_file case opens its temp file read+write
  (a write-only fd is EACCES under MAP_SHARED PROT_READ). Final CI:
  Yakuza CI gate green. The Ultrathink review leg recorded reviewer
  1/5, driver 0/5 (round 13), recorded as achieved and never claimed
  otherwise; the merge proceeded under the owner's 2026-12-29
  standing ruling (the score is a signal, not a gate) and this
  commission's skip-review variation, with the basis recorded on the
  PR.
- Unit 16-04 (this PR): the parity harness under tests/parity/ —
  the frozen baseline manifest (baseline-manifest-v1, hashes verified
  against tests/baseline/), the harness itself, and the pass/fail
  fixture streams — plus the CI harness-structural job wired into
  the Yakuza CI gate. One defect was found and fixed while landing:
  the harness's per-step description check used the description as a
  regex, so steps whose suite descriptions contain parentheses never
  matched the literal stream text; the check is now a fixed-string
  containment test on the step's own line. All four behaviours were
  exercised on the canonical tree before pushing: manifest
  verification, suite ingestion, the pass fixture recorded with every
  area PASS, the fail fixture failing the harness, and --parity
  refusing with exit 2 and no record while no baseline record exists.
- The Phase 16 criterion stays open: units 16-01, 16-03 and 16-06
  remain, and parity execution (16-05) remains gated on W3-exec /
  D-C, which is the owner's separate decision and untouched here.

## W5 plan-first: Phase 17 phase plan (2026-12-30, Kata-in-Rattle continuation)

Executed by the W5 seat under a fresh Realm binding PASS for this
workspace (receipt: sota-realm-bound evidence,
yakuza-binding-receipt-2026-12-30-w5plan.json, verdict pass, checked
2026-12-30T02:25:23Z; the sandbox was already active and the probe that
followed provisioning passed — the earlier lanes' PASSes did not carry
forward). Texas governor: advisory PASS for lane
yakuza-kata-rattle-2026-12-29-w5plan (window closed, mode advisory).

- Phase 17's phase plan is authored at `.planning/phase-17-plan.md`
  and the ROADMAP Phase 17 Plans line now names its seven units
  (17-01 to 17-07). This unit is plan authoring only: no shim code and
  no runtime code were written.
- The plan grounds its inventory in the tree as it stands: the
  `containerd-shim-kata-v2` binary and its Start/Run/Delete shapes, the
  Task service's 16 methods and the Sandbox service's 8 (the `service`
  crate's own macro tables), the outbound events channel, the
  management server, the `runtimes` manager and the three
  `RuntimeHandler` implementations, the `persist` state, and the
  Phase 10 admission rider (`runtimes/src/admission.rs`) carried as
  part of the replacement, not an externality. The D-C registration
  points the baseline at the runtime-rs shim in both its containerd
  and Docker forms; the Go `src/runtime` tree is not on that path
  (17-01 verifies, not assumes).
- The plan answers the Phase 16 plan's shim shape constraint (gap
  G2) explicitly: the shim is a Rattle process spoken to in bytes —
  argv at exec, the inherited pre-bound descriptor
  (`ENV_KATA_RUNTIME_BIND_FD`), and requests on its ttrpc and
  management sockets are data the proved core parses totally, on the
  `verdictd` precedent — never a library foreign code calls into; the
  daemon is spawned through the Phase 16 layer, never forked from
  Rattle. The fallback (the whole shim
  recorded unproved) is named in the plan as a decision, not a drift.
- The plan's central scoping decision is the hypervisor seam: the
  Rust `hypervisor` crate stays hosted in a helper process behind a
  stated socket protocol for this phase (Phase 19's substitution
  point), rather than absorbing hypervisor control into the runtime
  or hosting the crate inside the shim's shell. 17-01 takes the
  decision on the inventoried evidence.
- Two gates are drawn inside the phase: parity and Rust removal
  (17-06) wait on both a real baseline (FND-04/FND-05, W3-exec,
  owner-gated on D-C) and the Phase 16 boundary freeze (16-06).
  Units 17-01 to 17-05 proceed without either; nothing here touches
  W3-exec, the D-C switch, or unit 16-05 parity.

## W5 build: unit 17-01 landed — Phase 17 replacement inventory (2026-12-30, Kata-in-Rattle continuation)

- Unit 17-01 (`.planning/phase-17-inventory.md`, this pull request) makes
  the Phase 17 plan's §1 exhaustive from the tree at `3b5db68d`: the
  registration verified against DC-SWITCH (both consumers at the
  runtime-rs binary; the Go tree is not on the baseline path); every
  Task (16) and Sandbox (8) method's path through the translation
  layer, the runtimes manager and the handler traits to the agent,
  hypervisor-seam and resource surfaces; the management server's full
  operation set (7 routes, 9 operations, HTTP over a unix socket);
  the five outbound event envelopes; the message set counted at 57
  protocol types with the decoder strategy decided (hand-written
  total decoders in the proved core); the persist format inventoried
  with the decision to keep it; the config fields and defaults the
  baseline depends on; the admission rider's full semantics and its
  three call sites.
- Decisions taken in the unit: the hypervisor seam default is
  confirmed (the Rust `hypervisor` crate in a helper process behind a
  stated socket protocol; the trait's operation set is inventoried as
  the protocol's input); the agent-protocol subset the runtime can
  call is fixed at 37 Agent + 2 Health methods (5 protocol methods
  the client never implements are named); the persist format is kept.
- Findings recorded against the plan's sketch: the `resource` crate
  and the `shim-ctl` binary were unnamed in §1 (shim-ctl is a stub,
  not a management client); the linux/wasm handlers are outside the
  baseline build's default features, not merely unexercised; the
  admission rider is feature-gated off in the upstream default set.
- FFI delta filed as Phase 16 units (inventory §14): 16-07 mount
  operations for resource management (blocks 17-03), 16-08
  pidfd_send_signal (blocks 17-03), 16-09 core-scheduling prctl
  (blocks 17-02's daemon-start fidelity only). No callback-requiring
  protocol element exists; the Phase 17 plan needs no amendment.
- Gates: Realm PASS (receipt
  `yakuza-binding-receipt-2026-12-30-w5build.json`, probe-attributed
  tool calls 315 → 317); governor advisory PASS, lane
  `yakuza-kata-rattle-2026-12-29-w5build`. D-C untouched: W3-exec,
  16-05 and 17-06 remain gated; 17-06 also waits on the 16-06
  boundary freeze.

## W5 build: unit 17-02 landed under the owner's CI waiver (2026-12-31)

- Unit 17-02 (PR #41, recorded head `a2b9eccb1`) merged into main on the
  owner's direct directive (2026-12-31 04:17 AEDT, verbatim: "for the PRs
  we can just merge into main without all Green CI's"). The waiver removes
  CI as a merge precondition; the check state is recorded, not green:
  run 52678923466 attempt 8 (the first attempt to receive runners after
  the org-wide provisioning outage; six sibling workflows green) closed
  at 42 pass, 4 fail, 7 skipping. "Rattle build and proofs" FAILED at
  theorem checking of `//shim:shim.tests` with 28 unproved-goal errors
  (first: `varint_step`, goal `overflow_add-result`,
  shim/src/lib.rt:182/190); "Shim protocol fixtures" was SKIPPED behind
  it and has never run; the "Yakuza CI" gate failed consequently.
  Review recorded as achieved: reviewer 2/5, driver 0/5; no 5/5 claimed.
  Merge basis comment on PR #41: issuecomment-8228790971.
- DEBT carried past this merge: the 28 `//shim:shim.tests` theorem
  obligations remain owed by the originating W5 build lane as fix-up
  work — discharge or correct them, then re-run CI until the Rattle leg
  and the Shim protocol fixtures leg actually run green. The full list
  of 28 is recorded on PR #41 and in the programme's W5-BUILD-RECORD.md.
  This unit's ROADMAP tick records the landing under the waiver, not a
  green proof leg.
- Next: unit 17-03 lands via PR #42 (retargeted to main after this
  merge); unit 17-04 is the next build unit after that. D-C untouched:
  W3-exec, 16-05 and 17-06 remain gated.
## W5 build: unit 17-03 landed under the owner's CI waiver (2026-12-31)

- Unit 17-03 (PR #42, head `9ea3617d8`) was built stacked on 17-02 and,
  after PR #41 landed (merge commit `fd33fc9b`), was retargeted to main
  — clean, no conflicts; the diff against main is exactly the 17-03
  files (the `//runtime` crate, 4 files, 2,505 insertions). It merged
  under the same owner directive as 17-02 (2026-12-31 04:17 AEDT: "for
  the PRs we can just merge into main without all Green CI's"). Check
  state recorded on the PR (basis comment issuecomment-8228900135):
  its last completed runs are outage-era no-runner failures (run
  52710896757 et al., every job failed in 2–7 s with no runner assigned
  during the org-wide provisioning outage); no product check has passed
  or failed on the merits for this head and no review score exists —
  none is claimed. Local evidence from the build lane stands as
  recorded in the programme's W5-BUILD-RECORD.md (codec fuzz proof and
  structural verification, both exit 0); the `//runtime` Rattle
  build+proofs leg remains owed to CI, alongside the 28
  `//shim:shim.tests` obligations carried as 17-02's debt.
- Next unit: 17-04 (the hypervisor seam) — the next build unit in the
  Phase 17 sequence; 17-05 and 17-07 ungated; 17-06 still gated on D-C
  plus the 16-06 boundary freeze.

## Wave 0: main green again (2026-12-31, Plane YAKUZA-17)

- PR #43 merged (merge commit 2f4569a3b) on all-green CI; Muse Review skipped
  at the owner's request and no score is claimed. It discharges the debt
  carried by #41 and #42: the `//shim` and `//runtime` theorems prove, the
  shim protocol fixtures run and pass, the runtime test list builds, and zbus
  is at 6.10 (RUSTSEC-2026-0740).
- Two defects the fixtures exposed are fixed there: Start passed the daemon its
  own path as the action, and a spawned process held its parent's pipes. The
  layer's spawn now gives the child null standard streams (boundary change,
  ahead of the v1 freeze in 16-06).
- Shim shell hardening (YAKUZA-22): sandbox ids are checked in the proved core
  before any path is built, and the socket, inherited descriptor, state file
  and Kill synthesis are tightened (its own pull request).
- Open follow-up: the daemon logs to a null stderr; route it to the bundle's
  log (with the concurrent daemon work, YAKUZA-30).
- Next units: 16-01, 16-08, 16-07, 16-03, then 17-04 and 17-05. 16-05 and 17-06
  stay gated on D-C.



## W10 Phase 11 plan (2026-12-31, Kata-in-Rattle continuation)

- Phase 11 (threshold secret release) was the census's untouched-but-buildable
  remainder: no threshold code existed and Plans were TBD, with Phase 10's code
  landed. Unit 11-01 (the phase plan, `.planning/phase-11-plan.md`) is in
  flight as this write-back's own pull request. The plan takes the scheme the
  record implies: Shamir over GF(256), one polynomial per secret byte;
  verifiers hold shares off the hosts (W3-06); the release rule is a proved
  Rattle crate in the `//admission` shape, composing `admission::admitted`
  inside the proved rule, with Phase 10's revocation finality applied twice
  (a deploy Phase 10 does not admit, and any enrolled verifier's revocation
  of the release, both refuse it). Units 11-02 to 11-05 follow in order.
## Phase 11 build: units 11-02 to 11-05 landed (2027-01-03)

- `//threshold` holds the proved release rule (`released`, equal to
  `specs/Lib.antt`) and the GF(256) sharing arithmetic (`shares`, total,
  tested, not proved). `//threshold_verify` is the offline tool: `line`,
  `split`, `combine` and `release`. `//admission_files` now holds the
  statement-file reading that `admission_verify` and `threshold_verify`
  share.
- Criterion evidence: CI run 53304859399, job "Rattle build and proofs"
  (`bazel build //...` checked every proof and `bazel test //...` passed 14
  of 14 test targets, `//threshold_verify:threshold_verify_test` among
  them). t-1 approvals or t-1 shares release nothing, and t-1 shares are
  completed by one further share to any other secret of the same length.
- Choices made against the plan: a release is named by the deploy's own
  digest, so an approval cannot be carried over to another deploy's
  admission; the GF(256) tests live in `threshold_verify`, as the repo
  tests a proved crate from its `_verify` program.
- Limits, not claimed: statements carry no signature (whoever writes the
  files decides the answer, as in Phase 10); the rule does not bind a
  holder of t shares, who can combine them without it; a forged share among
  exactly t is not detected; the arithmetic is not constant time.

## W11 plan-first: Phase 12 phase plan (2026-12-31, Kata-in-Rattle continuation)

- Phase 12's phase plan is authored at `.planning/phase-12-plan.md` and
  the ROADMAP Phase 12 Plans line now names its four units (12-01 to
  12-04). This unit is plan authoring only: no snapshot or rollback code
  was written.
- The plan builds the phase on the landed Phase 7 ledger exactly as
  W3-05 states it: a snapshot is a chained manifest of file entries
  (path digest, content digest, length) bound in its header to a ledger
  checkpoint supplied from outside the snapshot store, verified the way
  `ledger_verify` verifies a segment; rollback is decided by the proved
  core, applied by the Rust-dialect tool only after the whole snapshot
  verifies, and recorded in the ledger segment itself as a record with
  method 0x1201. Design choices the record left open are taken and
  recorded in the plan's section 6 (files not guest memory; path
  digests in the core; rollback removes post-snapshot files; the
  ledger's SHA-256 copied into the core and pinned by test vectors).
- Next unit: 12-04 (CI evidence leg + ROADMAP tick on evidenced criteria).
## W5 build: unit 17-04 landed - the hypervisor seam (2026-12-31)

- PR #52: the proved //seam core (the full Hypervisor trait method
  set numbered, a total frame codec, the one lifecycle table both
  sides decide by, the named errors with their status table,
  fail-closed failure modes), the //seamd stand-in helper shell and
  the //seamcheck structural client, plus the CI "Hypervisor seam
  fixtures" leg (toolchain/test-seam.sh) wired into the gate.
- CI on the landing head: all green - "Rattle build and proofs",
  "Shim protocol fixtures", "Hypervisor seam fixtures" and the
  "Yakuza CI" gate job all pass (CI run 52899207526). Review
  recorded as achieved: reviewer 3/5, driver 0/5 (rounds 1-2;
  findings dispositioned on the PR - the majors fixed in
  2865e73eb, F-1 stale at head, the stand-in limitations and the
  fork-shape note recorded). Merge by the recorded-basis admin
  path, as branch protection hard-requires the review check.
- The seam's failure modes are named errors that fail closed:
  HelperAbsent (nothing sent), HelperDied (lifecycle Failed),
  Malformed (likewise Failed); Cleanup/Disconnect are idempotent
  in every state so a respawned helper converges with the client.
- Next unit: 17-05 (structural end-to-end), then 17-07 (evidence
  write-back and the downstream freeze). 17-06 stays gated on
  Gate A (FND-05's baseline record) and Gate B (16-06's boundary
  freeze).

## W5 build: unit 17-05 landed - structural end-to-end (2026-12-31)

- PR #55: toolchain/test-e2e-structural.sh registers the built
  //shimd and //seamd in a throwaway containerd and Docker
  configuration in the exact D-C shapes (DC-SWITCH.md steps 5-6,
  paths inside the throwaway tree), validates both files parse and
  name the built binary, runs the binary -version action, the
  baseline suite --dry-run, the seam lifecycle against the
  registered helper, and the harness structural run; a new CI leg
  "Structural end-to-end" is wired into the gate.
- Recorded as structural, never as parity (phase-16-plan 3.4): no
  guest started, no daemon restarted, nothing outside the
  throwaway tree written. The runtime core is a proved library
  exercised by the Rattle leg; the registration surface of this
  phase is the shim, as the baseline registration names it.
- Next unit: 17-07 (evidence write-back and the downstream
  freeze). 17-06 stays gated on Gate A (FND-05) and Gate B
  (16-06).

## W5 remainder: the 17-02/17-03 debt discharged (verified 2026-12-31)

The 28 //shim:shim.tests theorem obligations carried as debt past
PR #41's waiver merge, and the //runtime proof leg owed past
PR #42's, were discharged by PR #43 (merged 2f4569a3b) and verified
again by this seat on current main: CI runs 52833033217 (post-#45)
and 52837571675 (post-#44) both completed success with "Rattle
build and proofs", "Shim protocol fixtures" and the "Yakuza CI"
gate green. Per-obligation dispositions (PR #43 commits d4e363e24,
fa513b5af, 2afdbdc3b; no proof was weakened to pass):

- varint_step - CORRECTED IN CODE: accumulation by + and * could
  overflow (the counterexample stood: value=2^63, byte=1, count=9);
  it now accumulates with | and <<, which cannot overflow. The goal
  was genuinely false as stated; the contract is unchanged.
- parser_feed - CORRECTED IN CODE: the tag-to-field-number cast is
  guarded (numbers above 2^29-1 stand for 0 and refuse) and the
  byte count saturates.
- put_varint, bytes_eq - DISCHARGED by restructure: put_varint now
  mirrors the counted recursion of its spec, and bytes_eq walks
  both strings in the shape of its specification, with the loop
  invariant recorded in shim/proofs/Invariants.antt.
- task_start, task_delete, task_state, task_pids, task_pause_resume,
  task_kill, task_exec, task_exists, task_wait, task_connect,
  report_exit - DISCHARGED by contract: the three finders now
  promise an index inside the list they searched (ensures), which
  is what every caller's indexing already assumed.
- parse_http_head, json_hex4, json_string, json_u64 - DISCHARGED:
  the readers state the bounds their scans guarantee.
- headers_round_trip_and_refuse, wire_round_trip,
  request_envelope_round_trip, lifecycle_and_the_named_refusals,
  unserved_methods_and_services_refuse_unimplemented,
  management_routes_are_the_inventory_table,
  delete_plans_from_the_kept_format,
  create_decodes_flat_request_and_exec_refuses_empty_id,
  round_two_findings - DISCHARGED: the test theorems are marked
  panics_only_if, the honest statement for test code (an assert may
  fail); the tests still run and fail the test leg when one does.
- //runtime - DISCHARGED by PR #43 commit f4d603448 (bounded
  readers, fuel-carrying recursion, finder contracts); its Rattle
  build+proofs leg runs inside the same green job on main.

## W5 build: unit 17-07 landed - evidence write-back and the downstream freeze (2026-12-31)

- This PR: .planning/phase-17-freeze.md freezes, each at v1, the
  agent-protocol subset (inventory section 12: 37 Agent + 2 Health
  methods, the 5 unimplemented named), the hypervisor seam
  protocol (unit 17-04: method table, frame format, lifecycle,
  status table, fail-closed failure modes) and the persisted state
  format (kept format, no version field), under the plan section 7
  re-open rule.
- Unit 17-06 starting state, exact: NOT STARTED, gated twice.
  Gate A (a real baseline exists): D-C was executed 2026-12-31
  (W3-EXEC-RECORD in the programme folder); FND-05 - the baseline
  suite's three consecutive passes - is still outstanding, blocked
  on Texas host load (the guest's boot-to-agent time races the
  suite's frozen 120s step timeout under load; the suite is not to
  be modified). Gate B (boundary v1 frozen): unit 16-06, owned by
  the Phase 16 lane, still open (16-07 landed as PR #49 during
  this wave; 16-06 has not). 17-06 starts when both gates open,
  and its criterion is claimed only against the v1 boundary and
  the FND-05 record.
- With 17-07, every ungated Phase 17 unit is landed: 17-01 to
  17-05 and 17-07. Phase 17's criterion itself waits on 17-06.

## W11 build: unit 12-03 landed - the snapshot tool (2026-12-31)

- PR #54: the //snapshot_tool Rust-dialect shell (plan section 3)
  over the proved //snapshot core - capture, verify and rollback
  against the ledger segment, with the pinned-fd discipline the
  plan requires (resolved parents, O_NOFOLLOW component opens,
  preflight before any mutation, the segment lock held across a
  rollback apply). Merged as ac6792683 on 2026-12-31.
- The review leg ran 17+ rounds. The final rounds introduced two
  compile breaks (a RefOsStr/OsString mismatch on the reserved
  segment name, and an Iterator::partition_point call outside the
  dialect's std surface); post-merge verification caught them on
  main and PR #59 repaired both (merged; main at 112c467cd).
- Evidence: PR #59's CI all green (54 pass); locally on merged
  main, toolchain/test-under-qemu.sh snapshot_tool
  snapshot_tool_test - 82 passed, 0 failed.
- Review record, as achieved: reviewer 3/5 in the settled cycle,
  driver 0/5 on the raw ledger. All 56 findings open at close-out
  are dispositioned on PR #54 (originating-session disposition,
  comment 8250439897): the F-20 blocker does not reproduce (fsync
  on an O_RDONLY directory fd is the standard idiom and the
  capture suite exercises the path end to end), F-112 was stale,
  the majors are fixed at head or addressed with residuals
  recorded, and F-107 (the lock-path stat/open window) is accepted
  with its reasoning on the record.
- 12-02's proved //snapshot core is on main. Remaining in
  Phase 12: 12-04 (CI evidence leg + ROADMAP tick).

## W4 build: unit 16-09 landed - core-scheduling prctl (2026-12-31)

- The sched_core FFI surface: yakuza_ffi_sched_core_create,
  yakuza_ffi_sched_core_get and yakuza_ffi_sched_core_share_from
  (plus yakuza_ffi_setsid), their lib.rt declarations and
  FFI-LIST entries, and the ffi_selftest sched_core section
  (fresh-process scope probes, the corroborated EINVAL
  classification, Cases::check_unless_skip).
- Reviewed on PR #50 (reviewer 5/5, round 11; all 45 findings
  dispositioned there, comment 8250878908 - the F-19 blocker
  does not hold: the shim's prctl layout is the kernel layout,
  pid in arg2 and pid_type in arg3). PR #50 itself could not be
  merged: GitHub's mergeability state for it wedged at
  CONFLICTING although the branch was strictly ahead of main
  (compare API ahead 35 / behind 0; git merge-tree clean; REST
  and GraphQL merges refused on the stale state). The content
  landed byte-identically via PR #62 (merged c7153b184,
  2026-12-31); PR #50 is closed as superseded.
- PR #62's own review: reviewer 5/5, driver 2/5 as achieved;
  its 5 findings dispositioned at comment 8252660137 (F-8 and
  F-10 fixed at head). One CI runner failed all seven sched_core
  cases with no skip; the not-applied classification gained the
  runner-refused GET shape, since evidence-gated (F-8) so a
  transposed GET cannot be masked by an LSM refusal.
- Evidence on merged main: bazel build
  //ffi_selftest:ffi_selftest.crate and //ffi:ffi_test green;
  toolchain/test-under-qemu.sh ffi ffi_test - 6 passed,
  0 failed.
- Remaining in Phase 16: 16-03 (boundary tests, PR #51 in
  continuation) and 16-06 (open; it is also Gate B for 17-06).

## W4 build: unit 16-03 landed - FFI boundary tests (2026-12-31)

- The ffi crate's proved boundary tests
  (errno_table_is_complete_and_lossless,
  exit_and_kvm_structures_refuse_every_malformed_shape) and
  ffi_selftest's ownership/errno boundary cases: a handle
  closed twice and used after the close (fresh pidfd per case,
  the second close's errno captured before any intervening
  call), the ENOTTY named-error case, the mprotect probe
  cases and the recv_fds EINVAL case.
- Reviewed on PR #51 (reviewer 5/5 over 20 rounds; all 25
  findings dispositioned there, comment 8253084338 - the two
  blockers and F-28 attached to that branch's own superseded
  sched_core shim draft, whose CREATE genuinely was
  transposed; F-9 addressed in the kept content).
- The content landed via PR #64 (merged bc4168ba5,
  2026-12-31), a three-way rebuild of PR #51 onto post-16-09
  main: the shim files are main's unchanged (16-09's landed
  implementation), and PR #51's sched_core selftest iteration
  was dropped with its shim. PR #51 itself shows MERGED on
  GitHub - its commits entered main through PR #64's merge.
- Evidence on merged main: bazel build
  //ffi_selftest:ffi_selftest.crate and //ffi:ffi_test green;
  toolchain/test-under-qemu.sh ffi ffi_test - 8 passed,
  0 failed (up from 6: the two new proved tests).
- Phase 16 remaining: 16-06 only (evidence write-back and
  the downstream freeze; it is also Gate B for 17-06).


### W11 — Phase 12 landed (2026-12-31)

- Phase 12 (Snapshot and rollback) is complete: 12-01 the plan
  (PR #46), 12-02 the proved snapshot core (PR #53), 12-03 the
  snapshot tool (PR #54, merged at `ac6792683`; the landing basis,
  the findings dispositions and the scores as achieved — reviewer
  3/5 in the settled cycle, driver 0/5 on the raw ledger — are
  recorded on the PR), and 12-04 the CI leg and this write-back.
- The phase criterion is evidenced by the `snapshot-structural`
  leg of the Yakuza CI gate (`toolchain/test-snapshot.sh` against
  the built `snapshot_tool` and `ledger_verify`): capture, mutation
  (modified / deleted / added), rollback to a byte-identical tree
  by digest list, the segment replaying through `ledger_verify` to
  a checkpoint one record longer whose last record carries method
  `0x1201` and verdict 1 (twice — a second rollback records again),
  and the plan section 4 script-level refusals: stale and wrong
  checkpoints, an honestly extended ledger, a segment that does
  not reach the checkpoint (tree and segment both untouched), a
  flipped mirror byte, flipped / truncated / trailing-garbage
  manifest bytes, a symlink in the tree, a symlinked mirror entry,
  and the empty tree (capture itself refuses — a zero-entry
  manifest never holds — and a rollback aimed at the never-created
  store removes nothing). The core-level
  refusal (duplicate or unsorted `decide` entries) is unit-tested
  in 12-02/12-03.
- Known residue, recorded not hidden: review rounds pushed after
  the green head of PR #54 were left as outstanding-findings
  fix-ups for the originating lane (named in the PR's recorded
  basis), and the `Shellcheck required` failure on main's
  `toolchain/test-e2e-structural.sh` (SC2034, from PR #55) is a
  main-side fix owed by its owning lane, not Phase 12.

## W4 build: unit 16-06 landed - evidence write-back and boundary v1 freeze (2027-01-01)

- The 16-09 sched_core defect found after landing: the
  selftests were red on main itself (CI run 52959898637 on
  PR #62's merge; create succeeded while GET answered EINVAL,
  and the landed record's not-applied classification misread
  the shape). Root cause, proven against the kernel ABI
  (sched/core_sched.c), C probes on a live sched_core kernel,
  and a harness linked against the baseline and fixed shim
  objects: the shim forwarded the caller's scope as the prctl
  type word for GET and SHARE_FROM, which the kernel defines
  only at PIDTYPE_PID; there is no session scope (any type
  word above PIDTYPE_PGID is EINVAL) and no EBUSY in the
  interface; cookies are inherited across fork and exec, so
  the probes' zero-cookie assumptions were wrong too. Fixed
  in PR #66 (merged 1e21e3415, 2026-12-31): PIDTYPE_PID
  passed for GET/SHARE_FROM, admitted scopes 0..2 with
  scope 3 EINVAL pinned by new cases, the selftest probes
  rebuilt on the true model, and the plan §4 / inventory §7
  records corrected in the same PR. Review 5/5 in one round;
  the rattle leg is green on main again. The same PR clears
  the shellcheck-required red in toolchain/test-snapshot.sh
  (landed with 12-04) that was failing the Muse Review gate
  check despite its 5/5 verdicts.
- Boundary v1 frozen (plan §6 freeze record): FFI-LIST.txt
  SHA-256 9f7736e2d724a277573ff250a69c379f92873c7f35f3804ca86e87b122a9007a
  at main 1e21e3415.
- Phase 16 position: 16-01, 16-02, 16-03, 16-04, 16-06,
  16-07, 16-08 and 16-09 are landed. 16-05 (parity
  execution) remains, gated on the in-phase gate (a real
  baseline: FND-04 evidenced and FND-05's three consecutive
  passes recorded, through W3 execution on the build host);
  the Phase 16 ROADMAP criterion stays unticked until
  16-05's record exists, per the plan. The ROADMAP ticks
  for 16-08 and 16-09, which lagged their landings
  (PRs #45 and #62), are applied in this write-back.
- 16-06 is Gate B for 17-06: Gate B is satisfied by this
  landing. 17-06 remains gated on Gate A (the FND-05
  host-load proof) - this landing does not open it.

## W6 plan-first: Phase 18 unit 18-01 (2027-01-01, Kata-in-Rattle continuation)

- Unit 18-01 (Plane YAKUZA-47 and YAKUZA-49, this pull request):
  `.planning/phase-18-inventory.md` and `.planning/phase-18-plan.md`
  (19 units in waves; the first wave needs no gate). Documents only: no
  agent code was written, built or run, and the plan's defaults are
  unconfirmed.
- The plan's 18-18 waits on three gates: a recorded baseline (D-C was
  carried out on 2026-12-31; FND-05 is still missing), boundary v2, and
  a parity host the Rattle agent can run on.
- The daemon follow-up of Phase 17 (YAKUZA-30) is split: concurrent
  connections and journal logging are pull request #69; the process
  reaper waits for the runtime core to be wired into the daemon.

## W12 Phase 18 unit 18-02: capability check and boundary v2 filed (2027-01-02)

- PR #72 (this unit's own pull request): `src/yakuza/agent_caps` is a
  Rattle program (`#![dialect(Rust)]`, unproved shell) that exercises
  each of the guest agent's C1–C10 needs against the running kernel and
  prints one TAP line per capability. `toolchain/test-agent-caps.sh`
  runs it in the `rattle` job of the Yakuza CI gate; it is structural
  evidence, never parity.
- The check's output (10/10 cases; local run under qemu-x86_64 because
  the build host has no AVX2, where the emulator adds its own host
  thread and the C10 baseline reads 2 — on the native CI runner it
  records 1):
  - **C1 native**: `mknod` (FIFO and regular file) and `mknodat` (the
    `mkfifo` path); the mode word is read back through `stat`.
  - **C2 native**: `chown`, `lchown`, `fchown`, `fchownat`;
    `setxattr`, `lsetxattr`, `fsetxattr` (xattrs skip only on a
    filesystem's EOPNOTSUPP).
  - **C3 native**: `statfs`, `fstatfs`.
  - **C4 native**: `chdir`, `fchdir`, `getcwd`, `umask`.
  - **C5 partial**: `signalfd4` is public and handled; blocking SIGCHLD
    is not public (`std::signal::Signal` has no SIGCHLD;
    `rt_sigprocmask_block` is `pub(crate)`) → delta
    `yakuza_ffi_block_sigchld` filed in 16-10.
  - **C6 native**: `fcntl_setpipe_sz` and `fcntl_getpipe_sz` exist; the
    inventory's "ignore the option by name" fallback is not needed.
  - **C7 native**: `clock_settime`, `settimeofday`, `clock_adjtime`
    (checked with refusable arguments so no clock is changed).
  - **C8 native**: `socket` and `bind` with raw `sockaddr` bytes.
  - **C9 native**: `openat` (including `O_PATH`), `openat2`, `linkat`,
    `renameat`, `renameat2`, `fchmodat`, `symlinkat`, `unlinkat`.
  - **C10 native**: the `/proc/self/status` thread count holds its
    baseline before spawn, reads exactly one more while a spawned
    thread is held at a barrier, and returns to the baseline after
    join.
- Filing: `.planning/phase-16-plan.md` §4 now carries units 16-10 to
  16-14 with contract sketches for F1–F16 and the C5 delta (boundary v2:
  the 29 v1 calls plus 17 new ones = 46 calls). §1.2(a) is amended to
  the named-operation start shape: F1 starts the program, the proved
  `jail` core orders the confinement steps and proves the order, and
  `confine_and_exec` stays v1 for its existing consumer only. Inventory
  §14.3 has the result table; phase-18 plan §5 marks 18-02 landed.
  `src/yakuza/.gitignore` now ignores the generated `user.bazelrc`.
- Decisions (2027-01-02): under the owner's instruction to answer
  blocking questions with default answers and HITL cards, Phase 18's
  Q1–Q13 are taken as the working answers of this run at their
  defaults in `.planning/phase-18-plan.md` §10; this is not owner
  confirmation of the design. Q11 (the AVX2 parity host) and Q12
  (removing the Rust agent while Rattle is unaudited) still need the
  owner before 18-18's gate and are not claimed as approval. The
  Substrate HTIL queue for project yakuza has 0 open items
  (`mcp-substrate htil queue --project yakuza`).
- Merge (2027-01-02): PR #72 merged as 67d18ef5e (merge commit) with
  Yakuza CI and every workflow green on head 1ccf8cca6; the required
  Muse Review check could not score on that head. Five review rounds
  ran: round 1 scored 2/5 with four findings (F-1 xattr skip excused
  a mixed answer; F-2 predictable world-writable temp path; F-3 raw
  x86_64 stat offset; F-4 contradictory defaults wording), all fixed
  in 1ccf8cca6; the next four runs (one automatic, three
  workflow_dispatch) failed to produce a score because Muse's
  subscription quota is exhausted until 2027-01-04 and the Claude and
  DeepSeek fallbacks returned no valid JSON (the workflow log records
  the rate-limit error). The admin merge path was used with that basis
  recorded here; no 5/5 is claimed. The wave-1 escalation was cancelled
  since F-1 to F-4 were addressed. The owner's 2027-01-02 instruction
  restores Muse Code Actions (up to five rounds) with all-green CI as
  the merge rule for this programme's PRs; phase-16 plan §5.1 records
  the restoration.
- Next: 18-03 (wire core), 18-04 (sandbox core), 18-05 (oci), 18-07
  (guestnet), 18-10 (policyd); then 16-10 (start and reap), first in
  wave 2.

## W13 Phase 16 unit 16-10: start and reap (2027-01-02)

- Unit 16-10 (this unit's own pull request, filed by 18-02): the four
  calls that start and reap programs for the Rattle guest agent.
  - `yakuza_ffi_start` (F1) starts one program through the shim's
    clone (never Rattle code after the fork): exact environment
    (empty buffer = empty env), argv wire form with argv[0] = path,
    NUL-terminated cwd or empty for the caller's, descriptor table of
    little-endian (source fd, target fd) pairs (at most 1024, no
    duplicate target, values <= INT_MAX), flags bit 1 new session,
    bit 2 new PID namespace, bit 4 new mount namespace, bit 8 restore
    default signal handling, and `pidns_fd >= 0` to join a given PID
    namespace via a short-lived intermediate (`setns(CLONE_NEWPID)` +
    `CLONE_PARENT`, pidfd passed over SCM_RIGHTS). Sources are
    duplicated to high temporaries then to targets; every unlisted
    descriptor is closed with `close_range(2)`; exec failures cross a
    CLOEXEC error pipe; outputs are written only on success.
  - `yakuza_ffi_reap_any` (F2): non-blocking `waitpid(-1, WNOHANG |
    __WALL)`; result 0 writes `out_reaped` (0/1), and on a reaped
    child `out_pid` and the 8-byte exit structure `ffi::parse_exit`
    decodes; ECHILD folds to `out_reaped = 0`; `out_status` must be 8
    bytes.
  - `yakuza_ffi_set_subreaper` (F4): `prctl(PR_SET_CHILD_SUBREAPER,
    1)`.
  - `yakuza_ffi_block_sigchld` (C5 delta): blocks SIGCHLD in the
    calling thread with raw `rt_sigprocmask`; threads started later
    inherit it; pairs with the public `signalfd4`.
- FFI-LIST.txt, the `lib.rt` contracts and `ffi_selftest` are updated;
  the list now names 33 calls (29 v1 + 4). v2 stays open until 16-11
  to 16-13 add F3, F5-F16 and 16-14 freezes it.
- Evidence: `bazel build //ffi_selftest:ffi_selftest` green; under
  qemu-x86_64 (this host has no AVX2) every new real-call case passes
  — invalid forms leave outputs untouched, full start with
  descriptors/env/cwd/new session, given PID namespace attempted
  (unprivileged refuses, decoded), new PID namespace attempted
  (qemu refuses EINVAL; native unprivileged refuses EPERM, recorded
  as SKIP), reap_any, subreaper reparenting, blocked SIGCHLD arriving
  on the public signalfd4, and waiting through the pidfd while blocked.
  The native CI runner is the execution surface for the full
  test-ffi leg; local qemu has known failures in pre-existing cases
  (missing-program errno, user ns, KVM, sched_core) unrelated to this
  unit. Structural evidence, never parity.
- Next: 16-11 (confinement), then 16-12 and 16-13; 18-03 and the other
  wave-1 Phase 18 cores remain.
