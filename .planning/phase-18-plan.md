# Phase 18 plan: Guest agent

Status: plan only (unit 18-01, plan-first). No agent code is written by
this plan; it is the phase's first unit, together with
`.planning/phase-18-inventory.md` ("the inventory" below). It is written
against the tree at `dda82d362`, the pinned Rattle release
(`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), boundary v1
(phase-16-plan §6) and the downstream freeze
(`.planning/phase-17-freeze.md`).

Phase 18 in ROADMAP.md: **Goal** — the guest agent is Rattle.
**Requirements** — RW-01, RW-02. **Success criterion** — the baseline
suite passes with the Rust agent removed. **Depends on** — Phases 6 and
16. It does not depend on Phase 17: the agent is tried under the stock
Rust runtime, so that one thing changes at a time (§3.7).

Every design choice marked **default** was made by this plan and
confirmed by nobody. §10 lists them in one place.

## 1. What is being replaced

The inventory has the detail. In short:

- Four crates under `src/agent` (81 files, 44,499 lines, 27,602 of them
  outside test code), and the memory agent, which only they use.
- 39 frozen methods (37 Agent, 2 Health) over 108 message types.
- One binary in three roles: the daemon, the container-setup child
  (`init`), and the PID-namespace keeper (`pause`).
- The guest half of Yakuza's own controls: the verdict gate, the Rego
  policy, deploy admission and the no-links rule.

The installed name stays `/usr/bin/kata-agent`, because the guest
image, the systemd unit and the osbuilder scripts use it.

**Stays as it is:** the agent protocol, `verdictd` and its channel, the
shipped policy files, the guest kernel and image recipe, and the
runtime. Changing any of them is not this phase's work.

## 2. The shape

### 2.1 Proved core and unproved shell

The same split as `verdict`/`verdictd` and `shim`/`shimd`. Crate names
are working names.

| Part | Crates | What it holds | What can be said of it |
|---|---|---|---|
| **Proved core** (`#![total]`) | `agentwire`, `agentcore`, `oci`, `jail`, `guestnet`, `gueststore`, `guestcg` | Decoding and encoding, state machines, spec checks, the ordered plan of a container start, path rules, message building, statistics parsing | Never panics, always ends, and where a rule is stated, computes that rule |
| **Unproved shell** (Rust dialect) | `agentd` | Sockets, epoll, threads, files, and the calls into the Phase 16 layer. It carries out what the core returns | Only what its tests say |
| **Foreign calls** | `ffi_shim`, through Phase 16 units | §4 | An assumed contract and a test against the real call |
| **Rust helper** (default, Q3) | `policyd` | The Rego engine and the ed25519 check | Only what its tests say |

The core takes facts in and gives decisions out. It opens nothing. A
decision is data: "answer stream 7 with this", "run these steps in this
order", "park this request until pid 41 exits".

**What a proof will not say.** The core can be proved to order the
steps of a container start correctly. Nothing proves that the shell ran
them, or that the kernel did what the step asks. Claims in the
write-back keep to that line.

### 2.2 The container child without a fork

Today the child unshares the PID namespace, forks, and the grandchild
carries on in Rust. Rattle code may not run after a fork
(phase-16-plan §7, G6). Default (Q1):

1. The daemon asks the layer for one new call, F1: start a program with
   these descriptors, in this PID namespace. The foreign side does the
   namespace entry, the fork and the exec.
2. The program is `agentd init`. It starts already inside its PID
   namespace, as a fresh Rattle process with one thread.
3. It reads the spec and carries out the core's step list: namespaces,
   mounts, root switch, identity, seccomp.
4. Its last step is F7, which replaces it with the container's program.

`agentd pause` and the thread that copies mounts between containers
become started programs the same way.

phase-16-plan §1.2(a) wanted confinement as one foreign call, so that
no caller could get the order wrong. That does not fit an OCI
container: hooks, a wait for StartContainer and a choice of seccomp
point sit in the middle (inventory §4.2). Here the order is fixed by a
proof over the step list instead. That is a change to Phase 16's
approach, and 18-02 records it there.

### 2.3 Concurrency

Several requests wait a long time while others must go on (inventory
§2.4). Default (Q9): one thread owns all state and runs an epoll loop.
A waiting request is an entry in the state, not a blocked thread. File
reads that can hang (cgroup statistics, `statfs`, `mkfs`) go to worker
threads, which hand back bytes. This keeps the core single-threaded,
and keeps two properties the Rust agent had to be fixed to get: a stuck
statistics read does not hold up a kill, and slow metrics do not hold
up the health check.

`shimd` serves one connection at a time and is not a model for this.

### 2.4 Nothing calls in

Requests, kernel events, signals (through `signalfd`) and verdicts all
arrive as bytes on a descriptor. No foreign code gets a pointer to
Rattle code, so gap G2 does not arise. If a unit finds a callback it
cannot avoid, the plan is amended before it builds.

## 3. Design rules

### 3.1 Decoding is total

Every byte from the host, the kernel, a helper or a container gets a
value or a named refusal. The fuzz standard is Phase 5's. Decoders are
written by hand, as in `shim`. The shared framing and wire code moves
out of `shim` into `agentwire` with no change in behaviour, and the
shim's fixtures must still pass.

### 3.2 The gate cannot be left out

Default (Q4): there is one build, and it is gated. Order is fixed in
the core: verdict, then policy, then admission (CreateContainer only),
then the work, then the policy's state change. The core returns no work
for a request until the answers it needs are in, and that is proved.
Each fault stays a denial: no server, no answer in 5 seconds, a wrong
sequence byte, extra bytes, a dead helper. Health stays outside.

The gate reads which method to allow from the image's policy files, as
now. An image with wide policy files is still gated; it allows more.

One oddity is kept on purpose: ReadStdout and ReadStderr read first and
ask second, and a refusal empties the answer.

### 3.3 The order of a container start

The step list is checked against a stated rule: the bounding set comes
down before any filter; the filter goes on before capabilities are
dropped when no-new-privileges is off, and straight before the exec when
it is on; nothing but those steps and the exec follow the identity
change, apart from the ready signal, the FIFO wait and the StartContainer
hooks. This is the piece most worth proving.

### 3.4 The no-links rule

Walking a path under `/run/kata-containers` one name at a time is a
state machine over what each open returns. The core decides; the shell
opens. The rule is always on, since there is no ungated build.

### 3.5 Errors

`NOT_FOUND`, `INVALID_ARGUMENT`, `PERMISSION_DENIED`, `UNAVAILABLE`,
`UNIMPLEMENTED` and `INTERNAL` come back where they do today (inventory
§2.7), because the runtime acts on them. The text of a message may
differ; the code may not.

### 3.6 What is left out is refused, not ignored

Default (Q7), not ported in this phase: tracing, the memory agent, the
debug console, CDI and VFIO devices, dm-verity layers, init data, the
confidential guest components with their data hub (so also guest image
pull and sealed secrets), and the five methods outside the freeze.

A request or setting that needs one of these is refused with an error
that names it. Init data found on a disk stops the agent, since going on
without it could mean looser rules than the pod asked for. `agent.trace`
is the one exception: it is logged and ignored. 18-18 removes each from
the build by name, as Phase 17 does with its handlers.

### 3.7 What a parity run changes

One thing: `/usr/bin/kata-agent` in the guest image, and with it
`verdictd`, `policyd` and their policy files, which are part of how this
agent works. The kernel, the rest of the image, the runtime and its
configuration stay the baseline's. The record lists the extra files, so
that "one substitution" is not read as "one file".

## 4. The boundary grows

Inventory §14: nine of v1's calls are used, sixteen new ones are
needed, and ten more have to be looked up. By phase-16-plan §6 a new
call enters through a Phase 16 unit, never in the consumer. 18-02 files
these, and they are listed here because this phase waits on them:

| Unit | Calls | Blocks |
|---|---|---|
| **16-10** Start and reap | F1 start with descriptors, F2 reap any, F4 subreaper, the C5 delta `yakuza_ffi_block_sigchld` (found by 18-02) | 18-11 and all after it |
| **16-11** Confinement | F3 unshare, F5 identity, F6 seccomp, F7 exec, F16 limits | 18-12 |
| **16-12** Mounts and root | F8 root switch, F9 hostname, F10 long overlay, F11 copy a mount tree | 18-12, 18-13 |
| **16-13** Terminal and machine | F12 terminal, F13 entropy, F14 swap, F15 power-off | 18-12, 18-15, 18-16 |
| **16-14** Boundary v2 frozen | the new list hash; anything 18-02 adds | 18-18 |

Each lands the four things phase-16-plan §2.4 asks for. They all edit
`ffi_shim.c`, `lib.rt` and `FFI-LIST.txt`, so they land one after
another even though their content is independent.

**The cost.** v2 re-opens parity for every consumer. Neither 16-05 nor
17-06 has run, so nothing is lost yet. Default (Q10): they are not held
back for v2. If a baseline exists first, they run against v1 and run
again against v2.

## 5. Units

Each is one pull request, with evidence of its own from CI. None of the
evidence before 18-18 is parity, and no record may call it that.

- **18-01 Inventory and plan.** This document and the inventory. Docs
  only.
- **18-02 Capability check and filing.** A small Rattle program that
  uses each of C1 to C10, run in CI, so that "native" is a green check
  rather than a reading. Files units 16-10 to 16-14 in
  `phase-16-plan.md` with a contract sketch for each call, and amends
  its §1.2(a) as in §2.2 above. *Evidence:* the check's output.
  **Landed 2027-01-02** (this unit's pull request): `src/yakuza/agent_caps`
  uses C1–C10 against the running kernel in CI (`toolchain/test-agent-caps.sh`,
  a step in the `rattle` job); C1–C4 and C6–C10 are native, C5 is
  partial (`signalfd4` native; blocking SIGCHLD absent from the public
  library, filed as the delta `yakuza_ffi_block_sigchld` in 16-10);
  C6 turned out native (`fcntl_setpipe_sz` / `fcntl_getpipe_sz` exist),
  so the "ignore the option by name" fallback is not used. Units 16-10
  to 16-14 are filed in `phase-16-plan.md` §4 with contract sketches for
  F1–F16 and the C5 delta (46 calls in boundary v2), and §1.2(a) is
  amended. Inventory §14.3 carries the result table; the check's output
  is in STATE.md.
- **18-03 Wire core** (`agentwire`). Framing and protobuf shared with
  the shim; the 108 messages; the method table; error codes. *Evidence:*
  proofs; decoder fuzz; bytes round-tripped against the Rust
  `protocols` crate; the shim's fixtures unchanged.
- **18-04 Sandbox core** (`agentcore`). Sandbox, containers, processes,
  exec ids, exits and their waiters, the OOM queue, the order of the
  gates (§3.2), what shuts down when. *Evidence:* proofs; refusal tests;
  the gate-order theorem.
- **18-05 OCI and settings core** (`oci`). The OCI spec as JSON, both
  ways; the checks of `validator.rs`; the kernel command line and the
  settings file; mount options and mountinfo. *Evidence:* proofs; fuzz;
  the Rust tests' cases carried over.
- **18-06 Start plan core** (`jail`). From a spec to the step list of
  §3.3; capability sets; the seccomp profile as filter bytes (default,
  Q2). *Evidence:* the ordering theorem; filters compared with
  libseccomp's answers over a table of calls and arguments.
- **18-07 Network and event core** (`guestnet`). Netlink messages for
  links, addresses, routes and neighbours; uevents; PCI and SCSI
  addresses. *Evidence:* proofs; fuzz; bytes compared with what the Rust
  crates produce.
- **18-08 Storage and path core** (`gueststore`). The ten storage
  drivers kept (the eleven of the inventory less guest pull) and the
  four device handlers kept (the six less VFIO), reference counts, rollback order, the
  no-links walk, CopyFile's rules. *Evidence:* proofs; the link attacks
  that the Rust tests already hold, replayed on the core.
- **18-09 Cgroup and metrics core** (`guestcg`). What to write where for
  v1 and v2; device rules; statistics; the 17 metric families.
  *Evidence:* proofs; recorded kernel files in, the Rust agent's answers
  out. First finds out which cgroup path the baseline runtime sends
  (Q8).
- **18-10 Policy helper** (`policyd`). Ordinary Rust, in
  `src/yakuza/`, like the ICP canister. Holds `kata-agent-policy` and the
  admission check, and answers over a socket pair it inherits: evaluate,
  commit, admit. SetPolicy does not exist there. *Evidence:* the shipped
  policy's tests against it; fault injection; a stated protocol with a
  fuzzed decoder on the core's side.
- **18-11 Daemon shell** (`agentd`). Start-up order, vsock and unix
  listeners with the peer check, the epoll loop, workers, reaping,
  logging, `verdictd` and `policyd`. Health, GetGuestDetails, SetPolicy's
  refusal, and CreateSandbox and DestroySandbox as far as the sandbox's
  own state goes; later units add their parts. *Evidence:* the comparison
  leg of §7 begins here.
- **18-12 Containers and processes.** `agentd init` and `pause`; hooks;
  streams, terminal and passfd mode; cgroups; shared namespaces. The
  twelve container methods less CopyFile, the five stream methods and
  GetOOMEvent. *Evidence:* as
  root on a runner, real containers compared with the Rust agent's;
  each step's refusal; a seccomp and a capability test from inside the
  container, since the suite never reaches seccomp.
- **18-13 Storages and devices.** The storage and device handlers, the
  watcher, hotplug waiting, shared mounts, CopyFile. *Evidence:*
  comparison; the link attacks against the running agent.
- **18-14 Network.** The five netlink methods and two iptables ones.
  *Evidence:* comparison inside a fresh network namespace.
- **18-15 Guest machine.** The eight methods left: OnlineCPUMem,
  ReseedRandomDev, SetGuestDateTime, GetMetrics, AddSwap, AddSwapPath,
  GetVolumeStats and ResizeVolume's refusal. Also CreateSandbox's
  kernel modules, DNS and hostname files. *Evidence:* comparison where a
  runner allows the call; where it does not (the clock, swap, memory
  hotplug), the layer's own tests, and the gap is named in the record.
- **18-16 PID 1 mode.** Base and cgroup mounts, terminal, hostname, `lo`,
  power-off. *Evidence:* a run as PID 1 of a throwaway PID and mount
  namespace with power-off stubbed. The baseline image does not use this
  mode, so parity will say nothing about it.
- **18-17 Guest image and structural end-to-end.** The osbuilder path
  that installs the three programs and their policy files; every
  frozen method driven once; the shipped policy's refusals against the
  built agent. *Evidence:* an image built in CI with a file list, and
  the harness's structural record. If a runner offers `/dev/kvm`, also a
  boot; whether ours do was not checked.
- **[GATES A, B and C — §6]**
- **18-18 Parity and removal.** The suite under the harness with §3.7's
  substitution; then the crates removed and the run repeated on that
  tree. Removal by name: `kata-agent`, `rustjail`, `vsock-exporter`,
  `mem-agent`, and each feature of §3.6. Kept, and named as kept:
  `kata-agent-policy`, used by `policyd` and by `genpolicy`, and
  `yakuza-deploy`, used by the host gate. The scripts and workflows of
  inventory §15 move with them. The ROADMAP criterion is ticked only on
  this unit's record.
- **18-19 Write-back and freeze.** STATE.md and this plan updated with
  what the evidence shows; the start-plan rule, the `policyd` protocol
  and the list of features left out frozen under the re-open rule.

### 5.1 Waves

Units in one wave do not wait on each other.

| Wave | Units | Waits for |
|---|---|---|
| 1 | 18-02, 18-03, 18-04, 18-05, 18-07, 18-10 | this plan |
| 2 | 18-06, 18-08, 18-09 (all need 18-05's types); 16-10, 16-11, 16-12, 16-13 in that order (need 18-02) | wave 1, as noted |
| 3 | 18-11 | 18-03, 18-04, 18-05, 18-10, 16-10 |
| 4 | 18-12 (18-06, 18-09, 16-11, 16-12, 16-13); 18-13 (18-07, 18-08, 16-12); 18-14 (18-07); 18-15 (18-09, 16-13); 18-16 (18-07, 16-12, 16-13) | 18-11, and the units in brackets |
| 5 | 18-17; 16-14 | all of wave 4 |
| 6 | 18-18, then 18-19 | wave 5 and the three gates |

Wave 4 units share one crate. Each gets its own source file, and 18-11
fixes the seams between them, so that they collide only in the
dispatch table. The longest chain is 18-02, 16-10 to 16-13, 18-12,
18-17, 18-18.

## 6. Gates

Waves 1 to 5 need no gate. 18-18 needs all three.

- **Gate A: a real baseline exists.** FND-04 evidenced and FND-05's
  three passes recorded on a real KVM host. This is the gate of 16-05
  and 17-06, checked the same way: the harness refuses a parity run
  without the record. It rests on root setup that only the owner can do
  (decision D-C). **That step is done; the record is not.** The 17-07
  section of STATE.md and phase-17-freeze §4 say D-C was carried out on
  2026-12-31, and on 2027-01-01 the build host has `/opt/kata-4.5.0` and
  a `kata` Docker runtime (seen, not exercised). Earlier sections of
  STATE.md still read "blocked on D-C" and are superseded. FND-05 is
  missing because the guest's boot-to-agent time races the suite's
  frozen step timeout when the host is loaded. The gate is shut until
  the record exists.
- **Gate B: boundary v2 frozen** (16-14). The criterion is claimed only
  on a run against the frozen list.
- **Gate C: a parity host the agent can run on.** What Rattle builds
  needs AVX2 (`src/yakuza/README.md`), and the guest gets the host's
  processor by default. The host in the W3-prep record, a Xeon E5-2697
  v2, has none. PROJECT.md lists a second host with AVX2 and KVM. Default
  (Q11), if that host is available (not checked): record the baseline there as well and run parity there, since a
  parity record compares runs on one host. That needs the owner's root
  setup a second time. The same question faces `shimd` in 17-06, which
  the Phase 17 plan does not mention.

## 7. CI: what "all-green" means for this phase

Phase 16 plan §5.1 defines all-green and this phase inherits it,
including how review scores are treated. Added legs, each wired into the
`Yakuza CI` gate's `needs`:

- **Agent core proofs and fuzz** — part of the `rattle` job.
- **Agent comparison** — the Rust agent and the Rattle agent run in turn
  on a runner as root, with no VM, on a unix socket, as
  `tests/functional/kata-agent-apis/` already does with the Rust one.
  `kata-agent-ctl` sends both the same requests. Answers must match
  after known differences (times, pids, version text) are normalised,
  and the normalising rules are in the repository. Each wave 4 unit adds
  its methods. It shows agreement with the Rust agent on a runner's
  kernel; it is not parity. Before removal, the Rust answers are saved
  as fixtures so that the leg outlives the Rust agent.
- **Policy helper** — its tests, and faults injected between it and the
  agent.
- **Agent image, structural** — 18-17.
- **Parity (after the gates only)** — on the KVM host; absent, not
  skipped-green, until the gates open.

The existing **agent-gate** leg (the Rust agent's tests with the gate
on) stays required until 18-18 removes what it tests. Its cases must
each have a home in the legs above first; 18-17 lists them one by one.

## 8. What the criterion will not prove

The suite runs one container through create, start, exec, stop and
delete. It can pass with seccomp, PID 1 mode, storages other than the
root, and every refusal broken (inventory §13). So 18-18's record has a
second part, listing for each frozen method and each gate which CI leg
covers it, or that nothing does. The criterion is ticked on the suite;
the second part says what the tick is worth.

Two more limits stand. The gates have never been tried in a real guest
(README, "The gate in the guest"). And nothing here protects the guest
from its host (threat model, "Without TEE hardware").

## 9. Risks

| # | Risk | What is done about it |
|---|---|---|
| R1 | **The parity host cannot run the agent** (Gate C) | Raised now, before code. Cheapest check: boot any Rattle binary in a guest there |
| R2 | **The suite and the shipped policy conflict.** Suite steps 6 and 7 use exec; the shipped list refuses it | Q5. Phase 6's second criterion has the same problem and needs the owner's answer |
| R3 | **A hole in container start.** A wrong order or a missed step gives a workload more of the guest, and the suite would not notice | §3.3's theorem, tests from inside the container, comparison with the Rust agent. The VM boundary stays |
| R4 | **Rattle becomes the only thing enforcing policy in the guest**, and PROJECT.md says it must never be the only control on a boundary while unaudited | `policyd` stays Rust and the VM stays. That covers the host's safety, not the workload's. Put to the owner as Q12 |
| R5 | **Foreign code grows** from 29 calls to at least 45, and the new ones run as root on hostile input | No decisions in C; each call listed, contracted and tested; 16-14 reviews the whole list |
| R6 | **"Native" calls that are not.** §14.3 of the inventory could not be checked here | 18-02 comes first. C5, C9 and C10 would change a design, not just a list. **Settled 18-02:** C9 and C10 are native; C5 is partial and its block-SIGCHLD delta is filed in 16-10 |
| R7 | **Proof cost.** Phase 17 merged with 28 unproved obligations and repaid them later | No unit merges with open obligations. One that cannot be closed is split, or its claim is dropped in writing |
| R8 | **Seccomp filters that differ from libseccomp's** | Compared in 18-06. If they cannot be made to agree, fall back to libseccomp behind F6 (Q2) |
| R9 | **Upstream keeps changing the Rust agent** while this is built | The inventory names its commit. An upstream sync that touches `src/agent` lists what the port has to take |
| R10 | **Reaping races.** A missed or stolen exit status hangs WaitProcess for good | One reaper, one thread, a pidfd for each process; a start-and-exit stress test in 18-12 |

## 10. Open questions and their defaults

**No one has confirmed any of these.** Work goes ahead on the default.
The last column is the last point at which changing it is cheap. On
2027-01-02 the owner instructed this run to answer blocking questions
with default answers and HITL cards for decisions, so the work proceeds
on these stated defaults as its working answers; that instruction is
not owner confirmation of the design. Q11 (the parity host) and Q12
(removing the Rust agent while Rattle is unaudited) still need the
owner's action before 18-18's gate. STATE.md records the decision.

| # | Question | Default | Decide by |
|---|---|---|---|
| Q1 | How does a container child start, when Rattle cannot fork? | The layer starts `agentd init` inside the PID namespace; the core orders the rest (§2.2). Not one large foreign call | 16-10 |
| Q2 | Who turns a seccomp profile into a filter? | The proved core, checked against libseccomp. Not libseccomp linked into the agent | 18-06 |
| Q3 | Where do the Rego engine and ed25519 live? | In `policyd`, a small Rust helper, kept and named as such. Not rewritten, and not dropped for fixed rules | 18-10 |
| Q4 | Is there an ungated build? | No | 18-04 |
| Q5 | Which policy does the parity image carry? | Wide files that allow everything but SetPolicy. The shipped policy is evidenced by its own tests, and the record says so | 18-17 |
| Q6 | What about other processors? | x86-64 only. Removing the Rust agent leaves this fork with no agent for arm64, s390x, ppc64le or riscv64 | 18-18 |
| Q7 | What is not ported? | The list in §3.6, refused by name | 18-11 |
| Q8 | systemd's cgroup driver? | Not ported. A systemd-style path becomes a plain one, as the Rust agent already does as PID 1. Revisited if 18-09 finds that the baseline depends on it | 18-09 |
| Q9 | How does it serve requests at the same time? | One state thread, epoll, workers for slow files (§2.3) | 18-04 |
| Q10 | Do 16-05 and 17-06 wait for boundary v2? | No. They run when they can, and again on v2 | 16-14 |
| Q11 | Which host holds the parity run? | The AVX2 host, with a baseline recorded there too. **Needs the owner** | before 18-18 |
| Q12 | May the Rust agent go while Rattle is unaudited? | Yes, as RW-02 says, with R4 stated in the record. **Needs the owner** | before 18-18 |
| Q13 | Keep the guest Prestart hook oddity (inventory §4.5)? | Keep today's behaviour and file the fix apart, so that this phase changes no behaviour on purpose | 18-12 |

## 11. Downstream contract (Phases 19–21)

- **Assume**: the 39 frozen methods answered as the freeze says; the
  features of §3.6 absent and refused by name; boundary v2 beneath.
- **Phase 17** does not change. Its freeze stays v1. If this phase finds
  that an answer has to differ, that is a Phase 17 unit, not a quiet
  edit here.
- **Phase 20 (Dragonball)** uses passfd mode, which 18-12 ports. The
  baseline does not exercise it, so Phase 20 tests it for real. 18-12
  also gives its listener the host-only check it lacks today.
- **Phase 21 (Cutover)** makes the first run with the Rattle shim,
  runtime and agent together. This phase does not claim that
  combination.
- **v4.0 (confidential guests)** needs what §3.6 leaves out: init data,
  the guest components and the data hub.
- **What re-opens Phase 18**: a boundary change; a change to the
  baseline manifest; a change to the frozen subset; a change to the
  start-plan rule or the `policyd` protocol; a new Rattle pin that
  alters what 18-02 found.
