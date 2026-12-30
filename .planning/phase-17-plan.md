# Phase 17 plan: Shim and runtime

Status: plan only (W5 plan-first, 2026-12-30). No shim code and no runtime
code are written by this plan; it is the phase's first unit. It is written
against the tree as it stands on main at `e81864ea`, the pinned Rattle
release (`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), the Phase 16 plan
(`.planning/phase-16-plan.md`) with units 16-02 and 16-04 landed and
16-01, 16-03, 16-05 and 16-06 still open, and the frozen baseline manifest
(`tests/parity/baseline-manifest.txt`, `baseline-manifest-v1`). Where this
plan names a fact about the tree, the artefact it came from is named with
it.

Phase 17 in ROADMAP.md: **Goal** — the containerd shim and runtime are
Rattle. **Requirements** — RW-01, RW-02. **Success criterion** — the
baseline suite passes with the Rust runtime removed. **Depends on** —
Phase 16. Phase 16's plan (§6) leaves this phase one explicit debt: the
shim shape constraint from gap G2, which §2 of this plan answers. §5 draws
the phase's two gates inside the phase, as Phase 16's plan drew its one:
the build units (17-01 to 17-05) need neither gate; parity and removal
(17-06) need both.

## 1. What is being replaced: the inventory

The replacement target is `src/runtime-rs` as the baseline drives it. The
D-C registration (the programme's DC-SWITCH.md) points both the containerd
handler (`io.containerd.kata.v2`) and the Docker runtime named `kata` at
one binary — `/opt/kata-4.5.0/runtime-rs/bin/containerd-shim-kata-v2` —
with the runtime-rs configuration
(`configuration-qemu-runtime-rs.toml`). The Go tree at `src/runtime` is
not on that path; 17-01 verifies that from the tree and the registration
rather than assuming it, and names any baseline path it finds routed
elsewhere as an inventory finding.

### 1.1 The shim binary and its process shapes

Crate `shim` (`src/runtime-rs/crates/shim`), binary
`containerd-shim-kata-v2`. Its `main.rs` parses go-flag-compatible flags
(`-address`, `-bundle`, `-debug`, `-id`, `-namespace`, `-publish-binary`)
— the invocation contract with containerd and Docker — into five actions:

- **Start** (`shim_start.rs`): validates the args, starts the daemon for
  one sandbox (`start_new_shim`), and writes the daemon's socket address
  to stdout. containerd reads that address and nothing else from the
  process. The socket can arrive pre-bound (`ENV_KATA_RUNTIME_BIND_FD`).
- **Run** (`shim_run.rs`): the daemon itself — serves §1.2's surfaces
  until Shutdown or death.
- **Delete** (`shim_delete.rs`): runs after a daemon has died; removes
  the sandbox's remains using only the persisted state (§3.4). It must
  work with no daemon alive, so no replacement behaviour may live only
  in daemon memory.
- **Version / Info**: prints the runtime info (`RuntimeInfo` /
  `RuntimeVersion` from `containerd_shim_protos`); trivial, and part of
  the surface because callers parse it.

Also in the crate, small and named so they are not silently dropped:
`config.rs` (the TOML configuration, §3.6), `core_sched.rs` (the
core-scheduling helper used at daemon start), `logger.rs` and
`panic_hook.rs` (the daemon's logging and panic behaviour — a Rattle
process has no panic in the Rust sense, §8, so 17-01 states what
replaces the hook's contract rather than copying it).

### 1.2 The served protocol surface

The daemon (`crates/service`) serves two ttrpc services and one outbound
channel. The method sets below are the tree's own macro tables
(`task_service.rs`, `sandbox_service.rs`); they are the protocol surface
17-01 enumerates against the `containerd-shim-protos` version the tree's
`Cargo.lock` pins, and no method may be added or dropped silently.

- **Task service** (16 methods): `state`, `create`, `start`, `delete`,
  `pids`, `pause`, `resume`, `kill`, `exec`, `resize_pty`, `update`,
  `wait`, `stats`, `connect`, `shutdown`, `close_io`.
- **Sandbox service** (8 methods): `create_sandbox`, `start_sandbox`,
  `platform`, `stop_sandbox`, `wait_sandbox`, `sandbox_status`,
  `ping_sandbox`, `shutdown_sandbox`.
- **Events** (outbound only): the daemon is a *client* of the upper
  runtime's event exchange (`service/src/event.rs`, `RemotePublisher`,
  address from the `TTRPC_ADDRESS` environment): task and sandbox event
  envelopes (`TaskCreate`, `TaskStart`, `TaskDelete`, …) flow out;
  nothing flows in on this channel.
- **Management server** (`runtimes/src/shim_mgmt`): a third, local
  surface (handlers + server) that `shim-ctl` and direct management
  calls use. It is easy to miss because it is not part of the shim
  protocol proper; 17-01 inventories its operations and this plan treats
  it as in-scope surface, not as an internal detail.

### 1.3 The runtime

Crate `runtimes` plus `crates/runtimes/common`:

- `RuntimeHandlerManager` (`runtimes/src/manager.rs`, 2,153 lines)
  receives the services' requests as `Action`/`Message` values
  (`common/src/message.rs`) and dispatches them to per-sandbox instances.
- The `RuntimeHandler` trait (`common/src/runtime_handler.rs`: `init`,
  `name`, `new_handler`, `new_instance`, `cleanup`) is implemented by
  three handlers: `virt_container` (the baseline's handler),
  `linux_container` and `wasm_container`. Only `virt_container` is
  exercised by the baseline: the FND-05 scope
  (`configuration-qemu-runtime-rs.toml`, handler
  `io.containerd.kata.v2`) never reaches the other two, so the Phase 17
  criterion cannot evidence them. A handler 17-03 defers is therefore
  not left silently in the tree: 17-06 removes it from the build by
  name (§5, 17-06), or the criterion would be ticked while its Rust
  code is still built.
- `common` also carries the `Sandbox` and `ContainerManager` types and
  the shared types both services translate through.
- `persist` (`crates/persist`): the on-disk sandbox state Delete and a
  restarted daemon rely on (§3.4).
- **The admission rider**: `runtimes/src/admission.rs` is Phase 10's
  host-side admission check (plan 10-03) living inside the component
  being replaced. It is part of this phase's inventory, not an
  externality: §3.5.
- `shim_metrics.rs` and `tracer.rs`: the metrics and tracing the daemon
  emits; inventoried in 17-01, carried or explicitly retired there.

### 1.4 The seams this phase does not replace

- **Hypervisor control (Phase 19).** `virt_container` drives the VMM as
  a child process (`vmm_process.rs`) through the `hypervisor` crate.
  §4 states this phase's seam decision.
- **The guest agent (Phase 18).** The runtime speaks to the in-guest
  agent through the runtime-side client crate (`crates/agent`: the kata
  client, `sock`, `log_forwarder`) over vsock, using the agent protocol
  (`src/libs/protocols/protos/agent.proto`). The guest side is Phase
  18's; the client behaviour — which methods the runtime calls, the fd
  passing, the log forwarding — is this phase's surface and is frozen
  for Phase 18 in 17-07.
- **The Phase 16 layer (beneath).** Every outward call the shim and
  runtime make — process spawn and confinement, memory mapping, KVM
  operations, fd passing — crosses only through the Phase 16 FFI layer
  (phase-16-plan §1.2, §2). A call the layer does not list enters
  through a Phase 16 unit, never directly in this phase (§4).
- **The measured guest image, the verdict gate and the ledger** are
  inputs the runtime consumes (Phases 5–8), not components it replaces;
  their call sites are inventoried in 17-01 so the replacement keeps
  them wired.

### 1.5 The established Rattle pattern this phase follows

The same shape as the security core and the FFI layer (phase-16-plan
§1.3), applied to a process rather than a library:

1. **SHIM-PROVED** (Rattle, `#![total]`): the protocol and lifecycle
   core — ttrpc framing and protobuf decoding, the sandbox/container
   state machine, request dispatch decisions, the admission check,
   error mapping. This is where correctness lives and it is proved like
   the verdict core.
2. **SHIM-SHELL** (Rattle, Rust dialect): the thinnest process around
   the core — argv and flags, the Start/Run/Delete actions, socket
   listen/accept (ttrpc and management servers, §1.2) including the
   inherited pre-bound descriptor (`ENV_KATA_RUNTIME_BIND_FD`, §1.1),
   the events client, and the outward calls of §4 through the Phase 16
   layer. No decisions, no policy: like `verdictd`'s shell, only its
   tests say what it does. Management messages are decoded and decided
   in the proved core (§2), not parsed for policy in the shell.
3. One Bazel target set per crate under `src/yakuza/`, built and proved
   by the CI `rattle` job. Working names (17-02 settles them): core
   crate `shim`, process crate `shimd`, on the `verdict`/`verdictd`
   pattern; the installed binary keeps the name
   `containerd-shim-kata-v2`, because that name is the registration's
   contract, not an implementation detail.

## 2. The shim shape: answering gap G2

Phase 16's plan (§1.2(f), §6) records the constraint: a program foreign
code calls into needs `proved = False`; a verdict with axioms refuses an
`extern "C" fn` and pointers to one; the boundary is one-way for proved
code. The shim is called by containerd, so Phase 17 must answer the
constraint explicitly. The answer:

**The shim is a process, never a library, and containerd's calls arrive
as data, never as code pointers.** Concretely, foreign callers reach
the shim in the ways §1.1–§1.2 inventory, and none of them is a
callback:

- **argv at exec** — the Start/Delete/Version/Info invocations of §1.1.
  Flags are bytes the shell parses; the Start process's whole contract
  with its caller is a socket address written to stdout.
- **descriptor passing at exec** — the daemon's socket may arrive
  pre-bound, inherited by the Run daemon across exec via
  `ENV_KATA_RUNTIME_BIND_FD` (§1.1). The shell receives that already-open
  descriptor as a handle, never a code pointer: acquiring it is
  unproved shell mechanics (§1.5 part 2), and every byte read from it is
  then parsed by the proved core like any other socket input.
- **bytes on the daemon's ttrpc socket** — the Task and Sandbox
  services (§1.2). A request is a byte stream the proved core parses
  totally (§3.1), exactly as the verdict service's frame parser
  (Phase 5) treats its socket input: being *spoken to* over a socket is
  I/O, not an FFI callback, and `verdictd` is the standing precedent
  for a proved Rattle process answering requests this way.
- **bytes on the management server's socket** — the third inbound
  surface of §1.2 (`runtimes/src/shim_mgmt`, used by `shim-ctl` and
  direct management calls). It is foreign-controlled input like the
  ttrpc services, not an internal detail: its messages get the same
  proved-core treatment — total framing/decoding in SHIM-PROVED
  (§3.1) — and 17-01 enumerates every operation and message type.
  Only if 17-01 finds an operation that cannot meet that treatment is
  it recorded explicitly as unproved shell, with this plan amended
  before any build unit starts (below).
- **nothing else inbound.** No foreign code ever receives a pointer
  into Rattle code: no `extern "C" fn`, no callback registration, no
  `rattle_join`. The events channel is outbound (§1.2). The one-way
  rule of the Phase 16 boundary (§2 of that plan) is preserved intact.

Daemonization follows from G6 (phase-16-plan §7): a forked child may not
return into Rattle code, so the daemon is never forked from Rattle. The
Start action uses the Phase 16 layer's spawn operation — the foreign
side performs the clone/exec of the Run daemon — and the Start process
then prints the address and exits. Process start is spawn-from-the-shim,
the same shape the layer already prescribes for container starts.

What is unproved, stated honestly: the shell (§1.5 part 2) — the accept
loop, the spawn, the descriptor juggling (including acquiring the
inherited `ENV_KATA_RUNTIME_BIND_FD` descriptor above) — is Rust-dialect
code whose behaviour rests on its tests, exactly like `verdictd`'s
shell. Every decision is delegated to the proved core, so the unproved
surface is mechanics, not judgement; the management server's messages
are decided in the core like the ttrpc requests. If 17-01 finds any
protocol element that genuinely requires a callback — none is known in
the tree today; every surface in §1.2 is request/response over sockets
(ttrpc and management), argv, or the inherited bind descriptor — that
element is recorded as unproved in the inventory and this plan is
amended before any build unit starts, per phase-16-plan §6. The fallback, named here so
it can only ever be a decision and never a drift: if the shape fails in
build, the shim is recorded as unproved as a whole, with the proved core
reduced to libraries the shell calls, and the phase's criterion is
re-examined against RW-02 before proceeding.

## 3. Protocol and lifecycle design

### 3.1 Framing and decoding are total byte work

Framing and decoding of the §1.2 message set are proved byte work in
SHIM-PROVED, held to the Phase 5 standard: the decoder returns a value
or a named refusal for every input, malformed frames never trap, and CI
fuzzes the decoder over its input space. No protobuf library is assumed
on the Rattle side; 17-01 inventories the full message set and states
whether the decoders are hand-written per message or generated from the
`.proto` files at build time. That set is not sized by the 24 ttrpc
methods (16 Task + 8 Sandbox, §1.2) alone: it also includes every
management-server operation and its request/response message types
(`runtimes/src/shim_mgmt`, §1.2 bullet 4 — 17-01 enumerates them by
name, since it is not part of the shim protocol proper), every outbound
event envelope type (§1.2 events, encoded totally rather than decoded),
and the shared types all of these carry. The decoder work is sized by
that enumerated total, not by 24. Generated code, if any,
is build-time output checked like any other source; it is not a runtime
dependency and it does not widen the axiom set.

### 3.2 The lifecycle state machine

Sandbox, container and process states, and the transitions each §1.2
method may take, form one proved state machine in the core — the
replacement for the state the manager and handlers currently keep in
Rust types. The baseline suite's refusal points are this machine's
named negative transitions, and they must refuse in the replacement
exactly as they do today: exec into a created (not started) container,
duplicate create, delete of a running container, exec into a stopped
container (manifest steps 3, 4, 8, 12), and the unregistered-runtime
refusal (step 9) at the registration layer above it. A transition the
machine does not list does not happen; an illegal one is a named error
(§3.3), never a trap and never a silent no-op.

### 3.3 Error mapping is lossless

The Phase 16 error rules (phase-16-plan §2.2) apply at this boundary
too, with the protocol's own codes as the encoding: a runtime error
crosses to the caller as the ttrpc status the current code produces —
the existing behaviour is the contract, down to its tests
(`missing_tasks_keep_not_found_status`,
`other_task_errors_keep_generic_status` in `task_service.rs`: a missing
container or process is `NOT_FOUND`, never a generic failure). Any error
with no mapped status crosses as a named generic carrying its chain in
the message. No error is collapsed silently, and a response that carries
a value also accounts for its error slot, per §2.2 of the Phase 16 plan.

### 3.4 Persistence

Delete-after-death (§1.1) and daemon restart both read the persisted
sandbox state, so the state format is part of this phase's contract.
17-01 inventories the `persist` crate's on-disk shape and decides: keep
the format (a daemon and a Delete from different builds can then share
a host during transition) or change it, in which case the change is
recorded as a parity-relevant fact in the 17-06 record — a parity run
compares behaviours, and a state format only the new build can read is
a behaviour. Either way, the format and its version are frozen in
17-07 with the other downstream contracts (§7).

### 3.5 The admission rider survives replacement

`runtimes/src/admission.rs` (plan 10-03: the runtime starts a sandbox
only with a fresh admission, and stops one that is revoked or stale
within a stated bound) is re-implemented inside the proved core's
create/start path in 17-03 — not beside it, not as a shell check. The
replacement may not weaken it: the same freshness and revocation inputs,
the same stated bound, and its evidence is the Phase 10 tests plus the
parity record's policy area (§5, 17-06). A Phase 17 build that starts a
sandbox the current runtime would refuse has failed this section even
if the suite passes.

### 3.6 Configuration

The daemon reads the runtime-rs TOML configuration (the file the
registration's `ConfigPath` names). The shell parses it and hands it to
the core as data; the core never reads files for policy. 17-01
inventories the fields the baseline path actually depends on
(hypervisor selection and its paths, sandbox cgroup and network,
shared-filesystem choice, agent channel) and the current defaults for
missing or unknown fields, because a replacement that defaults
differently has changed behaviour the suite may not name.

### 3.7 Parity consumption

This phase consumes the Phase 16 harness as designed (phase-16-plan
§3) and landed (16-04); it does not redesign it. The substitution a
17-06 parity run records is exactly one thing: the registration —
containerd handler and Docker runtime alike — points at the Rattle
`containerd-shim-kata-v2` built from this tree, with the same
`ConfigPath` and the same guest image. Results are recorded per the
manifest's own areas (lifecycle, guest-proof, exec, refusals, policy)
against the FND-05 baseline record. The policy area is where §3.5's
rider and the agent's SetPolicy refusal (manifest step 10) are read
together: the suite's step 10 exercises the guest side, and the
admission behaviour is evidenced by the Phase 10 tests cited in the
record, so the record says which evidence covers which claim rather
than letting one stand for both.

## 4. Outward calls and the two seams

Everything the shim and runtime do to the world crosses the Phase 16
layer's listed operations (phase-16-plan §1.2): spawn and
confine-and-exec for the VMM and any helper processes, the memory
operations, the named KVM operations, send-fds/receive-fds for console
and stdio plumbing, and native socket work (netlink message build/parse
is proved byte work; the socket itself is native). 17-01 produces this
phase's call inventory against the FFI-LIST; any call the list lacks is
filed as a Phase 16 unit and this phase waits for it — it is never
built here (phase-16-plan §6).

**The hypervisor seam (decision, defaulting in 17-01).** The runtime
cannot link the Rust `hypervisor` crate in-process once the runtime is
a Rattle process. The default this plan sets: for Phase 17 the
hypervisor crate stays Rust, hosted in a thin helper process the Rattle
runtime spawns through the layer and drives over a stated socket
protocol — the seam protocol is inventoried from what `virt_container`
actually asks the crate to do, and frozen in 17-07 as Phase 19's
substitution point. The alternatives, named so 17-01's choice is a
recorded decision: absorbing the hypervisor's control surface into the
runtime through the layer's KVM operations (rejected as the default —
it dissolves Phase 19's scope into this phase), and hosting the
hypervisor crate inside the shim's own shell process (rejected — it
leaves the runtime's centre of gravity in Rust and thickens the
unproved shell §2 keeps thin). 17-01 may move individual calls to the
layer where a call is already a listed Phase 16 operation; the VMM
process spawn itself is one such call (§1.2(a) of the Phase 16 plan).

**The agent seam (no helper).** The agent channel is a socket protocol
(vsock, §1.4): `sockaddr_vm` marshalling is proved byte work and the
socket is native (phase-16-plan G5), so the Rattle runtime speaks the
agent protocol directly, through the layer's fd-passing operations
where stdio and console descriptors cross. 17-01 inventories the subset
of the agent's 42 methods (plus `Health`) the runtime actually calls;
that subset is this phase's frozen contract to Phase 18 (§7).

## 5. Build sequence, with the gates inside the phase

- **17-01 Inventory and seam design.** §1 made exhaustive from the
  tree: every §1.2 method's path through the manager and handlers to
  the hypervisor, agent and resource surfaces; the §4 seam decisions
  taken on that evidence; the message set and decoder strategy (§3.1);
  the persist format decision (§3.4); the config defaults (§3.6); the
  mgmt surface (§1.2) enumerated exhaustively — every management
  operation and request/response message type by name, joining the
  §3.1 message set (not counted in the 24 ttrpc methods), plus every
  outbound event envelope type; the metrics/tracing disposition (§1.3); the
  FFI delta filed as Phase 16 units. Docs and data only.
- **17-02 The shim.** The `containerd-shim-kata-v2` binary in the §2
  shape: proved protocol core (framing, total decode, the §3.2 state
  machine's shim-facing half, §3.3 error mapping) behind the thin shell
  (argv, spawn-daemon Start, Delete from persisted state, Version/Info,
  socket serve, events client). Structural proof: a recorded
  containerd-side conversation (fixture requests, expected responses
  and event envelopes) replayed against the Rattle shim in CI, plus the
  decoder fuzz and the refusal tests of §6.
- **17-03 The runtime core.** The manager's and handlers' decision
  logic in the proved core: sandbox and container lifecycle (§3.2),
  the admission rider (§3.5), persistence (§3.4); the shell's outward
  calls only through the Phase 16 layer. The baseline's `virt_container`
  handler first (§1.3: the only handler FND-05 exercises);
  `linux_container` and `wasm_container` are ported, or their deferral
  is recorded in the wave record with the reason **and** they are
  removed from the build by name in 17-06 — a handler silently dropped
  is a defect, and a deferred handler left built is not "removed" for
  the criterion either.
- **17-04 The hypervisor seam.** The §4 helper process and its socket
  protocol (or the absorbed-calls record, if 17-01 moved the seam),
  structurally tested: the runtime drives a VMM lifecycle against a
  recorded hypervisor-side fixture, and the seam's failure modes (helper
  absent, helper dies mid-lifecycle) are named errors that fail closed,
  per phase-16-plan §2.1's supervision rule.
- **17-05 Structural end-to-end.** The Rattle shim and runtime built
  from this tree and registered in a throwaway containerd and Docker
  configuration (the D-C registration shape, on a test host or runner
  where that is possible without root on the build host); the suite's
  `--dry-run` and the harness's structural runs against them. Recorded
  as structural, never as parity (phase-16-plan §3.4 applies
  unchanged).
- **[GATE A: a real baseline exists]** — FND-04 evidenced and the
  baseline suite frozen with three consecutive passes recorded
  (FND-05, W3-exec, owner-gated on D-C). The same gate as 16-05,
  checked the same way: the harness refuses a parity run without the
  record.
- **[GATE B: boundary v1 frozen]** — 16-06 has frozen the Phase 16
  boundary as v1 with its FFI-LIST hash. A parity run made before this
  gate opens is recorded against the then-current list hash and
  **re-opens** if the freeze differs (phase-16-plan §6 versioning
  rule; §6 there requires re-running parity if the freeze differs).
  Such a pre-freeze run is provisional/diagnostic only: it is never
  the criterion evidence and must not be presented as satisfying the
  criterion. The criterion is claimed only against v1, on a run made
  after this gate has opened (or re-run after the freeze against the
  v1 hash, if an earlier run exists).
- **17-06 Parity execution and Rust removal.** The criterion run: the
  baseline suite run by the harness in the §3.7 substitution, recorded
  per area against the FND-05 record. Then the removal the criterion
  names, enumerated crate by crate and handler by handler in the
  record: the runtime-rs `shim` (incl. `containerd-shim-kata-v2` and
  `shim-ctl`), `service`, `runtimes` (incl. `runtimes/common`), and —
  per §1.3/17-03 — each handler crate (`virt_container`,
  `linux_container`, `wasm_container`) that was not ported in 17-03
  leaves the build by name (a deferral removed-from-build, never
  silently retained); any crate retained by a recorded decision (the
  `hypervisor` crate behind the §4 seam until Phase 19) is named as a
  retained exception, not left unexamined. The suite's pass is then
  re-verified against the tree without them — "with the Rust runtime
  removed" is a tree state, not a figure of speech. The ROADMAP
  Phase 17 criterion is ticked only on this unit's record, and only
  on a record made with Gate B open (boundary v1, 16-06) or re-run
  after the freeze against that v1 hash — never on a pre-freeze
  provisional record (Gate B above).
- **17-07 Evidence write-back and downstream freeze.** STATE.md and
  this plan updated with what the evidence shows; the agent-protocol
  subset (§4), the hypervisor seam protocol (§4) and the persisted
  state format (§3.4) frozen with their versions, under the §7
  re-open rule.

No unit after a gate starts before it, and no earlier unit's output is
described as parity evidence while either gate is shut. Units 17-01 to
17-05 proceed without D-C; nothing in this plan touches W3-exec or the
D-C switch.

## 6. CI legs: what "all-green" means for this phase

Phase 16's plan §5.1 defines all-green for v5.0 and this phase inherits
it whole: the `CI` workflow's `gate` job ("Yakuza CI") and every leg it
needs, plus the pull-request workflows branch protection requires, with
the programme's variation (pull requests skip Muse Code
Actions; the review leg runs as the repo provides it, its score is
recorded as achieved, and merge is on all-green CI). Legs this phase
adds, each wired into the same gate's `needs`:

- **Shim protocol fixtures** — the recorded containerd-side conversation
  of 17-02 replayed against the built shim: every §1.2 method's fixture
  request answered with its recorded response and event envelopes.
- **Protocol decoder fuzz** — the §3.1 decoder fuzzed over its input
  space (the Phase 5 standard), in the `rattle` job's family.
- **Lifecycle refusal tests** — the §3.2 machine's named refusals as
  unit tests against the core, runnable without a guest: the manifest's
  refusals area in miniature.
- **Structural registration check** — 17-05's throwaway registration:
  the suite's dry-run reports the Rattle runtime registered, and the
  harness's structural run produces its structural record.
- **Parity leg (post-gate only)** — the harness's parity mode with the
  §3.7 substitution, on the KVM-capable host the baseline runs on;
  absent — not skipped-green — until both gates of §5 open. This is
  the same leg 16-05 adds, with this phase's substitution recorded.

## 7. Downstream contract (Phases 18–20)

What later phases may assume, and what they may not:

- **Assume**: the shim and runtime are Rattle behind the versions
  frozen in 17-07 — the agent-protocol subset, the hypervisor seam
  protocol, the persisted state format — and the Phase 16 boundary v1
  beneath them; the harness runs the frozen suite against the §3.7
  substitution and records per area.
- **Phase 18 (guest agent)** replaces the guest side of the agent
  protocol. The runtime's client behaviour frozen in 17-07 — methods
  called, fd passing, log forwarding, error expectations — is the
  surface the Rattle agent must keep answering. A change to it re-opens
  this phase's parity.
- **Phase 19 (hypervisor control)** replaces the helper behind the §4
  seam. It may keep the seam protocol (and this phase's parity stands)
  or change it (and this phase's parity re-opens for the affected
  areas). It may not reach around the seam into the runtime.
- **Phase 20 (Dragonball)** consumes the layer's KVM operations and
  this phase's lifecycle machine; a Dragonball need the §4 inventory
  did not list enters through Phase 16 or Phase 17 units, never
  directly.
- **What re-opens Phase 17**: a boundary-version change (phase-16-plan
  §6); a baseline-suite manifest change (§3.1 of that plan); an
  agent-subset or seam-protocol change (above); a persisted-state
  format change (§3.4); or a containerd shim-protocol change — the
  §1.2 surface is pinned to the tree's `containerd-shim-protos` as
  inventoried in 17-01, and a baseline that moves containerd versions
  re-derives it.

## 8. Capability and research notes

Derived from the Phase 16 plan's research note (pinned release) and the
tree artefacts named in §1; each Phase 16 gap is re-read here only
where Phase 17 changes its weight.

- **G2 is this phase's gap**, answered in §2: the shim's inbound
  surfaces are argv, the inherited pre-bound descriptor
  (`ENV_KATA_RUNTIME_BIND_FD`), and socket bytes on both the ttrpc and
  the management servers, the verdictd shape is the precedent, and the
  one-way rule survives. The plan's honesty
  obligation is the fallback named in §2 — recorded here again so it
  cannot be lost: an unproved shim is a decision, never a drift.
- **G6 shapes Start**: spawn-from-the-shim via the layer, never
  fork-from-Rattle (§2). It also shapes the daemon's own process work:
  every child the runtime starts (the VMM, the §4 helper) is a listed
  spawn, with the exit status read losslessly (phase-16-plan §1.2(a)).
- **G4 (no ancillary data)** is load-bearing here: console and stdio
  descriptors cross between the shim, the runtime and the agent's
  plumbing constantly in the current code (`passfd_io` on the agent
  side; the shim's own stdio handling on this side). All of it goes
  through the layer's send-fds/receive-fds operations; 17-01 counts
  the sites so the layer's list is complete before build.
- **Concurrency**: the current daemon is a tokio process (two worker
  threads by default, `TOKIO_RUNTIME_WORKER_THREADS`). The Rattle side
  has threads and `epoll` natively (phase-16-plan §1.1); the shell's
  concurrency model is therefore threads plus epoll, with the proved
  core kept single-threaded per sandbox instance and the manager's
  dispatch serialised the way `manager.rs` serialises it today. 17-02
  verifies this against the actual call pattern rather than assuming
  it; a surface that genuinely needs shared mutable concurrency is
  recorded in the inventory, not discovered in build.
- **Panics**: the Rust daemon's `panic_hook.rs` has no counterpart —
  the proved core does not panic and the shell's failures are returned
  errors (phase-16-plan §2.1). What replaces the hook's *contract*
  (log the failure, leave the persisted state consistent, die in a way
  Delete can clean up) is stated in 17-01 and tested in 17-02's
  fixtures, including a killed-daemon Delete run.

No gap found makes the phase impossible as ROADMAP states it. G2 fixes
its shape — a Rattle process spoken to in bytes, deciding in a proved
core, acting only through the listed layer — and §4's seam keeps
Phase 19's scope intact for Phase 19.
