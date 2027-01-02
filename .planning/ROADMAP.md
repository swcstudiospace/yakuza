# Roadmap: Yakuza

## Overview

Yakuza starts from a Kata 4.5.0 baseline that provably runs, adds a security core in
Rattle and a Web3 control plane, then replaces Kata's components one at a time.
The order follows decision D1 in PROJECT.md: the security core comes before the rewrite.

## Milestones

- 📋 **v1.0 Foundation** - Phases 1-4
- 📋 **v2.0 Security core in Rattle** - Phases 5-8
- 📋 **v3.0 Web3 control plane** - Phases 9-12
- 📋 **v4.0 Trusted execution** - Phases 13-15 (deferred until a TDX or SEV-SNP host exists)
- 📋 **v5.0 Kata in Rattle** - Phases 16-21
- 📋 **v6.0 Nomad and Realm** - Phases 22-23

## Phases

- [ ] **Phase 1: Repository and merge gates**
- [ ] **Phase 2: Kata baseline on KVM**
- [ ] **Phase 3: Rattle toolchain and proof CI**
- [ ] **Phase 4: Threat model**
- [ ] **Phase 5: Verdict service**
- [ ] **Phase 6: Deny-by-default agent policy**
- [x] **Phase 7: Tamper-evident ledger**
- [ ] **Phase 8: Signed, measured guest images**
- [ ] **Phase 9: Two-chain anchoring**
- [ ] **Phase 10: Deploy admission and revocation**
- [x] **Phase 11: Threshold secret release**
- [x] **Phase 12: Snapshot and rollback**
- [ ] **Phase 13: Attestation verification**
- [ ] **Phase 14: Confidential guest**
- [ ] **Phase 15: Verifier quorum**
- [ ] **Phase 16: Foreign-function layer and parity harness**
- [ ] **Phase 17: Shim and runtime**
- [ ] **Phase 18: Guest agent**
- [ ] **Phase 19: Hypervisor control**
- [ ] **Phase 20: Dragonball VMM**
- [ ] **Phase 21: Cutover**
- [ ] **Phase 22: Nomad scheduling**
- [ ] **Phase 23: Realm on Yakuza**

## Phase Details

### 📋 v1.0 Foundation

#### Phase 1: Repository and merge gates
**Goal**: A Yakuza repository where nothing merges unchecked
**Depends on**: Nothing (first phase)
**Requirements**: [FND-01, FND-02, FND-03]
**Success Criteria** (what must be TRUE):
  1. CI builds and tests the Rust components from a clean checkout
  2. A pull request with a failing check or a score under 5/5 cannot merge
**Plans**: TBD

#### Phase 2: Kata baseline on KVM
**Goal**: Unmodified Kata runs on the build host and its behaviour is recorded
**Depends on**: Phase 1; root setup on the host by the owner
**Requirements**: [FND-04, FND-05]
**Success Criteria** (what must be TRUE):
  1. A container starts, runs a command and stops inside a KVM guest
  2. The baseline suite passes three times in a row
**Plans**: TBD

#### Phase 3: Rattle toolchain and proof CI
**Goal**: Yakuza Rattle crates build and prove in CI
**Depends on**: Phase 1; an AVX2 build host
**Requirements**: [RTL-01, RTL-02, RTL-03]
**Success Criteria** (what must be TRUE):
  1. A proven sample binary builds natively from a pinned toolchain
  2. A deliberately false contract fails CI
**Plans**: TBD

#### Phase 4: Threat model
**Goal**: Written adversaries, boundaries and claims, each tied to a test
**Depends on**: Phase 1
**Requirements**: [SEC-01]
**Success Criteria** (what must be TRUE):
  1. Every claim in PROJECT.md names its test or its missing hardware
**Plans**: TBD

### 📋 v2.0 Security core in Rattle

#### Phase 5: Verdict service
**Goal**: A standalone proven Rattle process answers verdict requests over a local socket
**Depends on**: Phase 3
**Requirements**: [SEC-03]
**Success Criteria** (what must be TRUE):
  1. The frame parser is total: fuzzing finds no abort
  2. A lost or malformed verdict is treated as deny
**Plans**: TBD

#### Phase 6: Deny-by-default agent policy
**Goal**: The guest agent performs only requests the policy allows
**Depends on**: Phases 2, 5
**Requirements**: [SEC-02, SEC-03]
**Success Criteria** (what must be TRUE):
  1. Every ttrpc request type is denied without a matching rule
  2. The baseline suite passes under the shipped policy
**Plans**: TBD

#### Phase 7: Tamper-evident ledger
**Goal**: Every sandbox action is chained and verifiable offline
**Depends on**: Phase 5
**Requirements**: [SEC-04, W3-06, W3-07]
**Success Criteria** (what must be TRUE):
  1. Editing, dropping or reordering any record fails verification
  2. An Expander proof of a ledger segment verifies, and fails for a changed segment
**Plans**: 3
- [x] 07-01: Chain core in Rattle and an offline verifier
- [x] 07-02: `verdictd` records each decision and gives out the checkpoint
- [x] 07-03: An Expander proof of a segment, with Expander as a separate program

#### Phase 8: Signed, measured guest images
**Goal**: Only the expected guest boots
**Depends on**: Phase 2
**Requirements**: [SEC-05]
**Success Criteria** (what must be TRUE):
  1. Two builds of the same commit give identical images
  2. A one-byte change to the image is refused at start
**Plans**: TBD

### 📋 v3.0 Web3 control plane

#### Phase 9: Two-chain anchoring
**Goal**: Ledger checkpoints are anchored on Solana devnet and ICP, with EXPchain as an extra witness
**Depends on**: Phase 7
**Requirements**: [W3-01, W3-08, W3-11]
**Success Criteria** (what must be TRUE):
  1. Verification fails when either chain disagrees or is missing the checkpoint
  2. A checkpoint sent to EXPchain testnet arrives unchanged on a second testnet through zkBridge
  3. With EXPchain, zkBridge or Proof Cloud switched off, the first criterion still holds
**Plans**: 4
- [x] 09-01: The anchor line, and a proved rule that both chains match, checked offline
- [ ] 09-02: Solana devnet: write anchors and read them back by the anchoring key, which stays on
  the host (W3-06). Sending needs the owner's yes. Written and tested on a local chain; nothing
  has been sent to devnet
- [ ] 09-03: ICP: an anchor canister, tested on a local replica. Deploying it publicly spends
  cycles and is the owner's decision. Written and tested on a local network; nothing has been
  deployed publicly
- [ ] 09-04: EXPchain testnet and a zkBridge copy as witnesses. Testnet gas is the owner's to
  claim. Written and tested on local chains with a stand-in for zkBridge; nothing has been sent to
  a testnet

#### Phase 10: Deploy admission and revocation
**Goal**: The owner controls what runs, and can stop it
**Depends on**: Phase 9
**Requirements**: [W3-02, W3-03]
**Success Criteria** (what must be TRUE):
  1. A sandbox without authorisation does not start
  2. Revocation stops a running sandbox within a stated bound
**Plans**: 4
- [x] 10-01: The grant and revocation lines, and a proved rule that both chains grant and none
  revokes, checked offline
- [ ] 10-02: Write and read the statements on the chains, with the owner's key kept off the hosts
  (W3-06). Sending on a public network needs the owner's yes. Written and tested on local chains;
  nothing has been sent to a public network
- [ ] 10-03: Host: the runtime starts a sandbox only with a fresh admission, and stops one that is
  revoked, or whose admission has gone stale, within a stated bound. A statements file that a failed
  read left in place has to age out within that bound. Written (`YAKUZA_ADMISSION=yes`) and tested
  without a virtual machine; not yet tried on a real host
- [ ] 10-04: Guest: the agent refuses containers without an admission, so a changed runtime cannot
  skip the check. Written (`YAKUZA_ADMISSION=yes` with `YAKUZA_VERDICT=yes`) as the owner's
  signature of the deploy, and tested without a virtual machine; not yet tried in a real guest. The
  guest does not learn of a revocation, and cannot see what an image holds

#### Phase 11: Threshold secret release
**Goal**: No single verifier can release a workload's secrets
**Depends on**: Phase 10
**Requirements**: [W3-04]
**Success Criteria** (what must be TRUE):
  1. t minus 1 verifiers cannot release or reconstruct a secret
**Plans**: 5 (`.planning/phase-11-plan.md`)
- [x] 11-01: This plan: the scheme (Shamir over GF(256), one polynomial per secret byte), the
  custody rule (verifiers hold shares off the hosts, W3-06), and the revocation rule (Phase 10's
  finality applied twice: a deploy Phase 10 does not admit, and any enrolled verifier's
  revocation of the release, both refuse it)
- [x] 11-02: The release rule as a proved Rattle crate (`//threshold`): distinct enrolled
  approvers counted, t of them required, either revocation refusing, composed with
  `admission::admitted` inside the proved crate
- [x] 11-03: The sharing arithmetic in the same crate (split and combine over GF(256));
  implemented and tested in the ledger SHA-256 precedent, not proved
- [x] 11-04: The offline release tool (`//threshold_verify`) and the criterion tests: release
  at t, refusal at t-1, t-1 shares constructively shown to determine nothing, a forged share
  refused past the threshold, both revocations refusing at t
- [x] 11-05: Evidence write-back: this phase's criterion ticked only on 11-04's CI record, and
  the threat model's A5 claim named as evidenced

#### Phase 12: Snapshot and rollback
**Goal**: A sandbox returns to a recorded state
**Depends on**: Phase 7
**Requirements**: [W3-05]
**Success Criteria** (what must be TRUE):
  1. Rollback restores files to the checkpoint and the ledger records the rollback
**Plans**: 12-01 (phase plan, .planning/phase-12-plan.md), 12-02 (proved snapshot core), 12-03 (snapshot tool), 12-04 (CI evidence leg + write-back)

### 📋 v4.0 Trusted execution (deferred, decision D2)

#### Phase 13: Attestation verification
**Goal**: Proven Rattle code verifies SEV-SNP and TDX evidence
**Depends on**: Phase 5
**Requirements**: [TEE-01]
**Success Criteria** (what must be TRUE):
  1. Vendor test vectors pass and every mutated vector is refused
**Plans**: TBD

#### Phase 14: Confidential guest
**Goal**: Workload memory is closed to the host
**Depends on**: Phases 8, 13; TEE host
**Requirements**: [TEE-02]
**Success Criteria** (what must be TRUE):
  1. A host-side memory read of the guest returns no plaintext
**Plans**: TBD

#### Phase 15: Verifier quorum
**Goal**: Attestation is decided by independent verifiers and recorded on chain
**Depends on**: Phases 11, 14
**Requirements**: [TEE-03]
**Success Criteria** (what must be TRUE):
  1. A single dishonest verifier cannot admit a sandbox
**Plans**: TBD

### 📋 v5.0 Kata in Rattle

#### Phase 16: Foreign-function layer and parity harness
**Goal**: The system calls Rattle lacks are available behind one audited layer
**Depends on**: Phases 2, 3
**Requirements**: [RTL-03, RW-01]
**Success Criteria** (what must be TRUE):
  1. Process start, mmap and KVM ioctls work from Rattle and are tested
**Plans**: 14 (`.planning/phase-16-plan.md`)
- [x] 16-01: The FFI inventory made exhaustive from the tree — every foreign call the shim, runtime,
  agent and Dragonball call sites need, classified native or FFI with its contract sketched — as the
  FFI-LIST data file the CI list check reads. Docs and list only
- [x] 16-02: FFI scaffolding: the `ffi` crates in the security-core shape (proved marshalling core,
  the listed foreign calls in a thin shim, Bazel targets), with the proofs, the false-contract leg
  and the axioms-diff leg green in CI
- [x] 16-03: Boundary tests: totality and lossless-error tests over every boundary function, and
  ownership tests (double-close, use-after-close), against the real foreign side in CI
- [x] 16-04: Parity harness mechanics: the harness runs the frozen baseline suite as an artefact
  and records per-area results; fixture runs only, recorded as structural, never as parity
- [ ] 16-05: Parity execution, behind the in-phase gate (a real baseline exists: FND-04 evidenced,
  FND-05 three consecutive passes recorded): process start, mmap and KVM ioctls from Rattle through
  the layer, and the baseline suite run against the FFI-layer environment, recorded per area
- [x] 16-07: Mount and namespace operations for resource management (filed by 17-01,
  inventory §14 D1): mount/umount and the netns create/persist/enter pair as named
  layer operations under the §2 rules
- [x] 16-08: Signal a process by pidfd (filed by 17-01, inventory §14 D2):
  `pidfd_send_signal` as one named operation — signal number in, lossless error out
- [x] 16-09: Core-scheduling prctl (filed by 17-01, inventory §14 D3): PR_SCHED_CORE
  create / share-from / get as named operations, the pinned native prctl subset
  covering name/dumpable/no-new-privs only
- [x] 16-06: Evidence write-back and the downstream freeze: boundary version v1 frozen with its
  FFI-LIST hash; a boundary change re-opens parity for every consumer (Phases 17-20)
- [x] 16-10: Start and reap (filed by 18-02, inventory F1, F2, F4 and the C5 delta): start with
  descriptors, exact env, cwd, session and PID namespace; non-blocking reap any; subreaper;
  block SIGCHLD for signalfd
- [ ] 16-11: Confinement (filed by 18-02): unshare, identity and capability sets, seccomp
  filter load, exec, resource limits
- [ ] 16-12: Mounts and root (filed by 18-02): pivot_root/chroot, hostname, long overlay mount,
  copy a mount tree
- [ ] 16-13: Terminal and machine (filed by 18-02): terminal open/size/controlling, entropy
  reseed, swapon, power-off
- [ ] 16-14: Boundary v2 frozen (filed by 18-02; after wave 4): FFI-LIST v2 hash, the 46 calls,
  and the parity re-open record

#### Phase 17: Shim and runtime
**Goal**: The containerd shim and runtime are Rattle
**Depends on**: Phase 16
**Requirements**: [RW-01, RW-02]
**Success Criteria** (what must be TRUE):
  1. The baseline suite passes with the Rust runtime removed
**Plans**: 7 (`.planning/phase-17-plan.md`)
- [x] 17-01: The replacement inventory made exhaustive from the tree — every Task and Sandbox
  method's path through the manager and handlers to the hypervisor, agent and resource surfaces,
  every management-server operation/message type and outbound event envelope (beyond the 24
  ttrpc methods), the hypervisor-seam decision, the agent-method subset, the persist format and
  the config defaults — plus the FFI delta filed as Phase 16 units. Docs and data only
- [x] 17-02: The shim: `containerd-shim-kata-v2` as a Rattle process in the plan's §2 shape —
  proved protocol core (ttrpc framing, total protobuf decode, the lifecycle state machine,
  lossless error mapping) behind a thin shell (argv, spawn-daemon start, socket serve, events
  client) — with the protocol fixture leg and the refusal leg green in CI
- [x] 17-03: The runtime core: the manager and handlers' decision logic in Rattle (sandbox and
  container lifecycle, the Phase 10 admission rider, persistence), outward calls only through
  the Phase 16 layer; the baseline's virt handler first (the only handler FND-05 exercises),
  the linux and wasm handlers ported or their deferral recorded and removed from the build
  by name in 17-06
- [x] 17-04: The hypervisor seam: the Rust hypervisor crate behind the plan's §4 socket protocol
  as a helper process (or the absorbed-calls record if 17-01 moves the seam), structurally
  tested; Phase 19's substitution point
- [x] 17-05: Structural end-to-end: the Rattle shim and runtime registered in a throwaway
  containerd and Docker config, the suite's dry-run and the harness's structural runs against
  them; recorded as structural, never as parity
- [ ] 17-06: Parity execution, behind both gates (a real baseline exists; boundary v1 frozen):
  the baseline suite run by the harness with the registration pointing at the Rattle shim,
  recorded per area; then the Rust runtime removed from the build and the suite's pass
  re-verified against the tree without it
- [x] 17-07: Evidence write-back and the downstream freeze: the agent-protocol subset and the
  hypervisor-seam protocol frozen with their versions; a change to either re-opens this phase's
  parity (Phases 18-20)

#### Phase 18: Guest agent
**Goal**: The guest agent is Rattle
**Depends on**: Phases 6, 16
**Requirements**: [RW-01, RW-02]
**Success Criteria** (what must be TRUE):
  1. The baseline suite passes with the Rust agent removed
**Plans**: 19 (`.planning/phase-18-plan.md`)
- [x] 18-01: Guest-agent inventory and the phase plan (`.planning/phase-18-inventory.md`)
- [x] 18-02: Capability check (C1–C4 and C6–C10 native, C5 partial) and boundary v2 filing (Phase 16 units 16-10 to 16-14)
- [ ] 18-03: Wire core (`agentwire`)
- [ ] 18-04: Sandbox core (`agentcore`)
- [ ] 18-05: OCI and settings core (`oci`)
- [ ] 18-06: Container start plan core (`jail`)
- [ ] 18-07: Network and event core (`guestnet`)
- [ ] 18-08: Storage and path core (`gueststore`)
- [ ] 18-09: Cgroup and metrics core (`guestcg`)
- [ ] 18-10: Policy helper (`policyd`)
- [ ] 18-11: Daemon shell (`agentd`)
- [ ] 18-12: Containers and processes
- [ ] 18-13: Storages and devices
- [ ] 18-14: Network
- [ ] 18-15: Guest machine
- [ ] 18-16: PID 1 mode
- [ ] 18-17: Guest image and structural end-to-end
- [ ] 18-18: Parity execution and Rust agent removal, behind the plan's three gates
- [ ] 18-19: Evidence write-back and freeze

#### Phase 19: Hypervisor control
**Goal**: VM lifecycle and devices are driven from Rattle
**Depends on**: Phase 17
**Requirements**: [RW-01, RW-02]
**Success Criteria** (what must be TRUE):
  1. The baseline suite passes on each supported hypervisor
**Plans**: TBD

#### Phase 20: Dragonball VMM
**Goal**: The built-in VMM is Rattle
**Depends on**: Phase 19
**Requirements**: [RW-01, RW-02]
**Success Criteria** (what must be TRUE):
  1. The baseline suite passes and device fuzzing finds no abort or escape
**Plans**: TBD

#### Phase 21: Cutover
**Goal**: The shipped runtime is Rattle
**Depends on**: Phases 17-20
**Requirements**: [RW-01]
**Success Criteria** (what must be TRUE):
  1. A release built without the replaced Rust crates passes the full suite
**Plans**: TBD

### 📋 v6.0 Nomad and Realm

#### Phase 22: Nomad scheduling
**Goal**: Nomad places Yakuza sandboxes
**Depends on**: Phase 10
**Requirements**: [DEP-01]
**Success Criteria** (what must be TRUE):
  1. A Nomad job starts, stops and is revoked on a Yakuza sandbox
**Plans**: TBD

#### Phase 23: Realm on Yakuza
**Goal**: Realm deploys into Yakuza under admission control
**Depends on**: Phase 22
**Requirements**: [DEP-02, W3-09, W3-10]
**Success Criteria** (what must be TRUE):
  1. A Realm cannot run outside an authorised Yakuza sandbox when the policy requires one
  2. A model inference has a zkPyTorch proof that fails for a different output
  3. A testnet settlement through Ocash happens only after the owner authorises it
**Plans**: TBD