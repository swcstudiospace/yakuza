# Phase 16 plan: Foreign-function layer and parity harness

Status: plan only (W4 plan-first, 2026-12-30). No FFI code and no harness code
exist yet; this plan is the phase's first unit. It is written against the tree
as it stands on main at `2d1c36ca`, the pinned Rattle release
(`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`, the HEAD of the local rattle repo),
and the Phase 2 baseline work in flight in W3. Where this plan names a fact
about the tree or the toolchain, the artefact it came from is named with it.

Phase 16 in ROADMAP.md: **Goal** — the system calls Rattle lacks are available
behind one audited layer. **Requirements** — RTL-03, RW-01. **Success
criterion** — process start, mmap and KVM ioctls work from Rattle and are
tested. **Depends on** — Phases 2 and 3. Phase 3 is landed in CI; Phase 2 is
owner-gated on D-C, and §5 draws that gate inside this phase rather than in
front of it: units 16-01 to 16-04 do not need the baseline, unit 16-05 does.

## 1. What the layer must cross: the FFI inventory

The inventory is derived from the upstream components Phases 17-20 will
replace, as they exist in this tree, and from what the pinned Rattle standard
library already provides natively (§7). Every interface is classified:

- **NATIVE** — Rattle's `os::linux` / `std` already provides it with a
  contract; no foreign call is added for it.
- **FFI** — Rattle lacks it; it may cross only through this layer, as one
  listed foreign call with a stated contract (RTL-03).

### 1.1 Already native (no FFI)

From `library/std/src/os/linux.rt` in the pinned release (~289 functions):
file I/O (`openat`, `read`, `write`, `pread64`/`pwrite64`, `close`, `dup`,
`fcntl` variants, `lseek`, `ftruncate`, `fsync`/`fdatasync`), directory and
metadata calls, pipes (`pipe2`), `socket`/`socketpair`/`bind`/`connect`/
`listen`/`accept4`/`sendto`/`recvfrom` and the typed `setsockopt`/`getsockopt`
families, `epoll_create1`/`epoll_ctl`/`epoll_pwait2`, `eventfd2`,
`signalfd4`, `timerfd_*`, `inotify_*`, `memfd_create`, `pidfd_open`,
`splice`/`tee`/`sendfile`/`copy_file_range`, a `prctl` subset (name,
dumpable, no-new-privs), `landlock_*`, `getrandom`, clocks, and identity
getters. `std` adds files, TCP/UDP sockets, threads and synchronisation.
Consumers use these directly; the layer adds nothing here.

### 1.2 FFI-required, by consumer area

**(a) Process and namespaces** — needed by the shim/runtime (Phase 17,
`src/runtime-rs/crates/shim`, `.../runtimes`, `.../resource`) and by the
guest agent's container work (Phase 18, `src/agent/rustjail`: `process.rs`,
`container.rs`, `mount.rs`, `namespace.rs`, `capabilities.rs`, `seccomp.rs`,
`confine.rs`). Rattle cannot start a process at all (§7, gap G1). The layer
must provide, as coarse operations implemented on the foreign side, not as
raw syscalls exposed one by one:

- spawn a process with a stated argv/env, descriptor table and namespace /
  cgroup placement, returning a pidfd-style handle (never a bare pid the
  caller can confuse with another process);
- wait / reap and read the exit status losslessly (exit code, signal,
  core-dump bit as separate fields);
- create and enter namespaces and apply the confinement set the agent uses
  today (`unshare`/`setns`/`mount`/`pivot_root`, capability drop,
  `seccomp` filter install, cgroup placement) as one audited
  "confine-and-exec" operation per container start, so the ordering the
  Rust code gets right today cannot be reassembled wrongly by a caller.

**Amendment (Phase 18 unit 18-02, 2027-01-02).** The third bullet — one
"confine-and-exec" call per container start — is not the shape Phase 18
uses. An OCI container start has hooks, a wait for StartContainer and a
choice of seccomp point in the middle (`.planning/phase-18-plan.md`
§2.2, inventory §4.2), which one call cannot express. The layer
provides named operations instead: start a program with stated
descriptors, environment, directory, session and PID namespace (F1),
then the confinement steps as separate calls (F3, F5, F6, F7, F16),
and the proved `jail` core orders the step list under a stated rule and
proves the order (phase-18-plan §3.3). `yakuza_ffi_confine_and_exec`
stays in v1 for its existing consumer and is not the agent's path. The
contract sketches of F1–F16 and the C5 delta are filed as units 16-10
to 16-14 below.

**(b) Memory** — needed by Dragonball (Phase 20, `src/dragonball`, via
`vm-memory` `backend-mmap`) and by the runtime's shared filesystems
(Phase 17, `share_fs`). `mmap`, `munmap`, `mprotect` (and `madvise` where
the tree uses it) over files and anonymous memory, with the mapping owned
by the side that created it (§2.3).

**(c) KVM and devices** — needed by hypervisor control (Phase 19) and
Dragonball (Phase 20, `src/dragonball/src/kvm_context.rs`, `vcpu/`, `vm/`,
`device_manager/`, via `kvm-bindings`/`kvm-ioctls`). There is no generic
`ioctl` in the pinned release (§7, gap G1), so the layer provides the KVM
surface as named operations, one per ioctl family the tree actually uses:
open `/dev/kvm` and check API version; create VM; create/irq-chip and
device create; register guest memory regions (paired with (b)); create
vCPU, get/set vCPU state (regs, sregs, cpuid, msrs, events) as byte-exact
structures; `KVM_RUN` as its own operation (it does not return like a
normal call — exits are data, §2.2); IRQ line and ioeventfd/irqfd
registration; coalesced-mmio and memory-slot flags exactly as
`kvm-bindings` lays them out. The same named-operation treatment covers
the non-KVM device ioctls the tree uses (tun/tap setup, VFIO where the
hypervisor crates use it, vhost ioctls) — each is inventoried in 16-01
from the crates, not assumed.

**(d) Agent transport and fd passing** — needed by Phase 18. The agent
speaks ttrpc (`AgentService`, 42 methods in
`src/libs/protocols/protos/agent.proto`, plus `Health`) over vsock, and
passes descriptors (console, stdio, storage) between processes
(`src/agent/src/passfd_io.rs`, `pipestream.rs` in rustjail). The pinned
release has no `sendmsg`/`recvmsg`, so ancillary data (SCM_RIGHTS) cannot
cross natively (§7, gap G4). The layer provides send-fds / receive-fds as
named operations. Vsock itself needs no new axiom: `os::linux`'s `socket`
takes a numeric family, so an `AF_VSOCK` socket is created natively and
the `sockaddr_vm` bytes are marshalled by proved code (§7, gap G5).

**(e) Netlink and network setup** — needed by Phases 17/18
(`src/agent/src/netlink.rs`, `network.rs`; `src/runtime-rs/crates/resource/src/network`,
via `rtnetlink`/`netlink-packet-route`). Netlink is a socket protocol:
sockets are native (a), but the message build/parse is byte work the
proved core does; only the parts that are ioctls or namespace operations
fall under (a)/(c). 16-01 confirms per call site which side each falls.

**(f) containerd shim protocol** — needed by Phase 17. The shim is
*called by* containerd (`containerd-shim` / `containerd-shim-protos`,
sandbox API). Foreign code calling into Rattle is the one direction a
proved program cannot take (§7, gap G2), so this is **not** an FFI item:
it is a boundary-shape constraint recorded here and binding on Phase 17
(§6). The shim's outward calls (starting the runtime, signalling,
cgroup and mount work) are items (a)-(c).

### 1.3 The established Rattle pattern this layer follows

The security core sets the shape (`src/yakuza/verdict`, `ledger`,
`admission`, `anchor`, and the `verdictd` shell):

- a proved core crate: `#![total]`, pure, with `specs/*.antt` stating the
  rule and `proofs/*.antt` discharging the contracts on each function
  (`ensures { result ≡ specs.… }`);
- an I/O shell in the Rust dialect (`#![dialect(Rust)]`, as
  `verdictd/src/main.rt`), checked for memory safety, with no contract —
  "only its tests say what it does" — kept thin, with every decision
  delegated to the proved core;
- one Bazel target set per crate (`BUILD.bazel`, `rattle_library` +
  `rattle_test`), built and proved by the CI `rattle` job (§5.2).

The FFI layer is the same shape with one addition the core never needed:
the foreign side. Per PROJECT.md, foreign calls take their contract as an
axiom and the layer "is unverified and must stay small and audited"; per
the threat model, "foreign calls are kept few and tested". So the layer
is three parts, and only three:

1. **FFI-PROVED** (Rattle, `#![total]`): argument marshalling, result and
   error decoding, state machines for multi-call operations. This is
   where correctness lives and it is proved like the verdict core.
2. **FFI-SHIM** (Rust dialect / C, foreign side): the listed foreign
   calls themselves — the smallest code that can perform them, no
   decisions, no retries, no policy. Every function in it appears in the
   inventory (§1.2) with its contract stated as the axiom the proved side
   assumes.
3. **FFI-LIST**: the inventory as data in the repo (one entry per foreign
   call: name, contract reference, test reference), with a CI check that
   the list, the `extern` declarations and the verdict's `.axioms` output
   name exactly the same set (RTL-03 made mechanical).

## 2. Boundary rules

These rules bind every function that crosses the boundary, in both
directions, for the whole of v5.0. They are stated here once; Phases
17-20 inherit them (§6).

### 2.1 Totality

- No abort crosses the boundary in either direction. The proved side is
  `#![total]`; its marshalling and decoding functions return a value for
  every input, including malformed replies from the foreign side.
- The foreign side must not panic, unwind or `longjmp` past a Rattle
  frame (the pinned FFI rules forbid it: a panic in foreign code aborts
  the process, and a Rattle panic is a `SIGILL` process death). FFI-SHIM
  functions are written to the same standard as `verdictd`'s shell:
  every failure is a returned error (§2.2), never a trap.
- Totality has one named outside: the process can still die (OOM,
  `SIGKILL`, a fault in foreign code). That is a supervision fact, not a
  boundary result: consumers treat a dead FFI process exactly as the
  agent treats a lost verdict today — as failure, fail-closed, never as
  a default answer.

### 2.2 Error model (lossless)

- Errors cross as integer codes in a `repr(u32)`-style encoding, never
  as Rattle or Rust enums and never as `bool`-adjacent layouts: the
  pinned FFI rules state that foreign code's stray high bits in an enum
  make the import's axiom false, and layouts behind raw pointers are not
  checked (§7, gap G3).
- An OS error crosses as its raw `errno` value, unmapped. The proved
  side decodes exhaustively: each errno the operation can produce has a
  named case, and any other value decodes to `Unknown(errno)` carrying
  the number. No error is ever collapsed to a generic failure, and no
  success path may swallow one: a call that returns a value also returns
  the error slot, and the proved side must account for both.
- Structured results with more than one failure field (process exit:
  code / signal / core bit; `KVM_RUN` exits: reason plus the
  architecture payload) cross as fixed-layout byte structures the proved
  side parses totally — the verdict frame parser (Phase 5, fuzzed over
  its whole input space) is the model.

### 2.3 Ownership and lifetimes

- Each side frees only what it allocated (the pinned release gives each
  shared object its own heap; "free memory through the one that
  allocated it"). Buffers therefore cross as borrow-or-transfer, stated
  per call in the inventory: a borrowed buffer is valid only for the
  call; a transferred buffer names its one freeing operation, on the
  allocating side.
- Descriptors and handles are owned values on the proved side: one
  owner, closed exactly once by a listed close operation, and the proved
  state machine makes a second close or a use-after-close
  unrepresentable in the same way `verdict` makes a malformed frame a
  `Deny` rather than a trap. The foreign side never closes a descriptor
  it was lent.
- No reference, borrow or callback pointer crosses into foreign code and
  outlives the call. Callbacks into Rattle are prohibited for proved
  consumers (§7, gap G2); where a consumer genuinely needs one it is
  unproved by definition and is recorded as such in its own phase, never
  silently inside this layer.
- Foreign code runs on its caller's stack within the link's
  `--foreign-stack` allowance (default 100 KiB in the pinned release).
  The inventory states, per call, that the foreign implementation fits
  that allowance; deep or recursive foreign work is out of the layer by
  rule.

### 2.4 Proof obligations per boundary function

For each listed foreign call, 16-02 lands all of:

1. the contract stated in the crate's `specs/`, written as the axiom the
   verdict will list — read as the logic reads it (the pinned FFI guide's
   warning: a clause about state foreign code keeps in its own statics
   is easily false; state lives in a caller-owned struct);
2. the proved marshalling/decoding around it, with `ensures` tying the
   decoded result to the spec for every input, including foreign replies
   that are short, long or malformed;
3. a test in CI that calls the real foreign function (not a stand-in)
   and checks the contract's observable cases, including each named
   error;
4. the `.axioms` entry present in the built artefact's verdict output,
   so the set of assumptions a shipped binary rests on is a file a
   reviewer can diff (§5.2, the FFI list leg).

A foreign call missing any of the four is not part of the layer, and a
consumer calling one is a phase-16 defect, not a consumer shortcut.

## 3. Parity harness design

The harness exists to make RW-01 checkable: each replaced component
passes the baseline suite before the Rust one is removed. Its design
rules are fixed here so that no later phase can soften them.

### 3.1 Bound to the baseline suite as an artefact

- The harness runs **the Phase 2 baseline suite itself** — the suite
  authored from FND-04/FND-05 in W3-prep and frozen under version
  control, identified by its path in the repo and its frozen manifest
  (the manifest version recorded in `.planning/STATE.md` when the suite
  freezes, and re-checked at every harness run).
- The harness contains no copy, subset or re-implementation of the
  suite. A run names the suite's manifest version and the tree commit;
  a run against any other version is not a parity run.
- If the suite ever changes, its manifest version changes, and every
  parity claim made against the earlier version is re-opened (§6) —
  the comparison can never weaken by editing the yardstick.

### 3.2 Environment construction

A parity run builds the environment the suite was recorded in, with
exactly one substitution: the component under test is the Rattle one,
reached through this FFI layer. Concretely, per run the harness records:
the guest image identity (the measured image of Phase 8), the host and
kernel, the suite manifest version, the FFI boundary version (§6), and
the component substitution being tested. Everything else — guest
configuration, workload set, suite invocation — is the baseline's own,
invoked the baseline's own way.

### 3.3 Result recording

- Results are recorded per area, where the areas are the suite's own
  divisions as frozen in its manifest (lifecycle, exec, stdio, network,
  storage, signals, exit status — whatever the frozen manifest names;
  the harness does not invent areas).
- For each area the record states: baseline result (from the FND-05
  record, three consecutive passes), result with the substitution,
  and pass/fail against the baseline — not against an absolute
  expectation written in the harness.
- The record is written into the repo (path fixed in 16-04, under
  `.planning/` evidence or the suite's own evidence location, matching
  where W3 records the baseline) and cited by the consuming phase's
  write-back. A parity claim without this record does not exist.

### 3.4 Fixture runs are not parity

Before the gate (§4), the harness is exercised with fixture guests and
fixture workloads to prove its mechanics: environment construction,
suite invocation, per-area recording, failure reporting. Those runs are
**structural runs**. They are recorded as structural, in a record that
cannot be mistaken for a parity record (different heading, no baseline
comparison section), and they are never evidence for RW-01, for the
phase criterion, or for any later phase. The first record that may be
called parity is the first run, after the gate, against the real frozen
baseline in the environment of §3.2.

## 4. Build sequence, with the gate inside the phase

- **16-01 Inventory and boundary design.** The §1 inventory made
  exhaustive from the tree (every consumer call site in `src/runtime-rs`,
  the shim crates, `src/agent` incl. rustjail, `src/dragonball` incl.
  its crates), each entry classified NATIVE or FFI with its contract
  sketched; the FFI-LIST data file and its format; the §2 rules applied
  per entry. Docs + list only; no code beyond the list's schema check.
- **16-02 FFI scaffolding and proofs in CI.** The `ffi` crate set in
  `src/yakuza/` following §1.3: proved marshalling core, the FFI-SHIM
  implementations of the listed calls, Bazel targets, the CI legs of
  §5.2 green — including the deliberately-false-contract leg failing as
  designed (the Phase 3 pattern) and the axioms-diff leg.
- **16-03 Boundary tests.** Totality and error-losslessness tests over
  every boundary function: exhaustive or fuzzed marshalling inputs (the
  Phase 5 standard), each named error produced and decoded, ownership
  tests (double-close, use-after-close, transferred-buffer freed once)
  run against the real foreign side in CI.
- **16-04 Harness mechanics and fixture runs.** The harness of §3 built;
  structural runs only, recorded as structural (§3.4). At the end of
  this unit the phase is mechanically complete and evidentially empty,
  and says so in its write-back.
- **[GATE: a real baseline exists]** — FND-04 evidenced and the baseline
  suite frozen with three consecutive passes recorded (FND-05, W3-exec,
  owner-gated on D-C). The gate is checked, not assumed: the harness
  refuses a parity run unless the manifest version it is handed matches
  the frozen record in `.planning/STATE.md`. No unit after this gate
  starts before it, and no earlier unit's output is described as parity
  evidence while it is shut.
- **16-05 Parity execution.** The phase criterion run: process start,
  mmap and KVM ioctls exercised from Rattle through the layer in the
  §3.2 environment, and the baseline suite run against the FFI-layer
  environment, recorded per §3.3. This is the first parity record of
  v5.0 and the template Phases 17-20 copy.
- **16-07 Mount and namespace operations** (filed by 17-01, inventory §14 D1).
  `yakuza_ffi_mount` / `yakuza_ffi_umount` (the runtime's own resource
  mounts, under the §2 rules) and the netns pair `yakuza_ffi_netns_persist`
  / `yakuza_ffi_setns` (create is confine bit 2 or a spawned holder plus
  persist). Landed with its real-call cases in `ffi_selftest`.
- **16-08 Signal a process by pidfd** (filed by 17-01, inventory §14 D2).
  `yakuza_ffi_pidfd_signal`: signal number in, lossless errno out, never
  a bare pid. Landed with its real-call cases in `ffi_selftest`.
- **16-09 Core-scheduling prctl** (filed by 17-01, inventory §14 D3).
  `yakuza_ffi_sched_core_create` / `yakuza_ffi_sched_core_share_from` /
  `yakuza_ffi_sched_core_get`: PR_SCHED_CORE as three named operations,
  scope words admitted by the shim. Landed with its real-call cases
  in `ffi_selftest`: get/create at every admitted scope (1
  cross-thread; 0 and 2/PGID each in a fresh process,
  where create must succeed and
  share_from succeeding into a fresh process, which adopts the
  source process's cookie), the
  create call's target (pid 0, the calling process) and the
  single-u64 cookie layout are as landed in `ffi_shim.c` / `lib.rt`.
  **Correction (2027-01-01, the sched_core red-on-main fix):** as
  originally landed this bullet also claimed a session scope
  (3/SID) and an EBUSY answer for share_from against a
  cookie-holding caller. Neither exists in the kernel interface:
  the kernel answers EINVAL to any PR_SCHED_CORE type word above
  PIDTYPE_PGID (there is no session scope), GET and SHARE_FROM
  are defined only at PIDTYPE_PID (the shim now passes the
  thread type for both; a group scope's cookie is installed on
  every task in the group, so the caller's task read is the
  value for every admitted scope), and the documented error set
  has no EBUSY — sharing from a process whose cookie the caller
  already holds succeeds and changes nothing. Cookies are also
  inherited across fork and exec, so the fresh-process probes
  assert cookie *changes*, never a zero start. The admitted
  scope set is 0..2; scope 3 is EINVAL from the shim, pinned by
  new selftest cases.
- **16-06 Evidence write-back and downstream freeze.** STATE.md and this
  plan updated with what the evidence shows; the boundary version (§6)
  frozen as v1 with its FFI-LIST hash; the ROADMAP Phase 16 criterion
  ticked only on 16-05's record. **Landed 2027-01-01**: the freeze
  record is at the end of §6; the STATE.md W4 section for this unit
  carries the evidence summary. With this unit, every Phase 16 unit
  except 16-05 is landed; 16-05 stays gated on the in-phase gate
  (FND-04/FND-05, W3 execution), and the Phase 16 success criterion
  stays unticked until 16-05's record exists, as this bullet
  provides.

### Units filed by Phase 18 unit 18-02 (2027-01-02)

The capability check (`src/yakuza/agent_caps`, CI leg
`toolchain/test-agent-caps.sh`; output in STATE.md's 18-02 section)
settled inventory §14.3: C1–C4 and C6–C10 are native in the pinned
release (C6's `fcntl_setpipe_sz` / `fcntl_getpipe_sz` exist, so the
"ignore the option by name" fallback is not needed), and C5's
block-SIGCHLD half is absent from the public library. The seventeen
new calls — F1 to F16 and the C5 delta — make boundary v2 and obey §2.2
and §2.4 like every listed call (raw errno in a `u32`, 0 success,
output slots untouched unless the call succeeds; no callbacks; no
decisions in the shim). Names are working names from inventory §14.2.
Each unit lands all four §2.4 obligations and its `ffi_selftest`
real-call cases; a case a runner's privileges cannot perform records
the decoded refusal and names the gap (the 16-09 pattern).

- **16-10 Start and reap** (needs 18-02; blocks 18-11 and all after it).
  - `yakuza_ffi_start(path, argv, env, cwd, descriptors, flags,
    pidns_fd, out_pidfd, out_pid) -> u32` (F1). `path` is the layer's
    NUL-terminated wire form (at most 4096 bytes); `argv` is the wire
    form `spawn` takes (argv[0] is the path, then NUL-terminated
    arguments, ended by an empty string or the end); `env` is the same
    list form with no argv[0] prefix — the empty buffer is the empty
    environment, never the caller's (unlike spawn). `cwd` is a
    NUL-terminated directory path, or the empty buffer for the caller's
    directory (a lone NUL is EINVAL). `descriptors` is a span of
    little-endian u32 pairs (source fd, target fd), at most 1024 pairs,
    no duplicate target and no value above INT_MAX. `flags` bits: 1
    new session (`setsid`), 2 new PID namespace, 4 new mount
    namespace, 8 restore default signal handling (empty mask, SIG_DFL
    for every catchable signal); any other bit is EINVAL. `pidns_fd
    >= 0` joins that PID namespace through a short-lived intermediate
    that calls `setns(CLONE_NEWPID)` and clones the child with
    `CLONE_PARENT`, passing the child's pidfd back over SCM_RIGHTS, so
    the child remains the caller's own child; -1 is none, below -1 or
    together with bit 2 is EINVAL. The shim's child (never Rattle code
    after the clone, gap G6) resets signals with raw syscalls, sets the
    session, duplicates the listed sources to their targets through
    high temporaries, closes every unlisted descriptor with
    `close_range(2)`, changes directory and execs; the environment is
    exactly the one given. Returns the pidfd-style handle in
    `out_pidfd` and the child's pid in `out_pid` (for opening
    `/proc/<pid>/ns/*`); on error no child is left running and both
    slots are untouched.
  - `yakuza_ffi_reap_any(out_reaped, out_pid, out_status) -> u32`
    (F2). Non-blocking `waitpid(-1, WNOHANG | __WALL)`: result 0
    writes `out_reaped` (1 a child was reaped, 0 when nothing was ready
    or there are no children), and, only when 1, `out_pid` and the same
    8-byte exit structure `ffi::parse_exit` decodes (`WCOREDUMP` maps
    to the core bit); on an errno no slot is written. `out_status`
    must have room for exactly 8 bytes (EINVAL otherwise). Needed
    because v1 `wait` takes one pidfd and cannot reap reparented
    orphans.
  - `yakuza_ffi_set_subreaper() -> u32` (F4).
    `prctl(PR_SET_CHILD_SUBREAPER, 1)` in the calling process; raw
    errno; no output slots.
  - `yakuza_ffi_block_sigchld() -> u32` (C5 delta, found by 18-02).
    Blocks SIGCHLD in the calling thread (threads started afterwards
    inherit the mask), so the public `os::linux::signalfd4` can deliver
    exits; raw errno; no output slots. Called once before the daemon
    starts any thread (18-11). Needed because `std::signal::Signal`
    has no SIGCHLD and `rt_sigprocmask_block` is `pub(crate)`.
  - Tests: `ffi_selftest` real-call cases — start a program with a pipe
    descriptor pair and check the child's fd table, environment,
    directory, session and PID namespace; reap it through
    `reap_any`; a subreaper receives a grandchild reparented after its
    parent exits; `block_sigchld` plus `signalfd4` observes a child's
    exit.
  - **Landed (this unit's pull request, 2027-01-02):** all four calls
    are in `ffi_shim.c`, declared with contracts in `lib.rt`,
    `FFI-LIST.txt` now lists 33 calls (the 29 of v1 plus these four;
    v2 stays open until 16-11 to 16-13 add the remaining F calls and
    16-14 freezes it). `ffi_selftest` real-call cases cover invalid
    flags/spans/duplicates/outputs-untouched, the full start
    (descriptors, exact env, cwd, new session), given and new PID
    namespaces (the runner's decoded refusal when unprivileged), reap
    any, subreaper reparenting and blocked SIGCHLD on the public
    signalfd4. Verified locally with `bazel build
    //ffi_selftest:ffi_selftest` and the selftest under qemu-x86_64:
    every new case passes except the new-PID-namespace case, which the
    emulator refuses with EINVAL (native unprivileged returns EPERM;
    the case records the decoded refusal as a SKIP). CI on the
    GitHub-hosted runner is the native execution surface. Structural
    evidence, never parity.
- **16-11 Confinement** (needs 18-02; blocks 18-12).
  - `yakuza_ffi_unshare(namespaces: u32) -> u32` (F3). `unshare(2)`
    for the named namespace bits (user, mount, uts, ipc, net, cgroup,
    pid); raw errno.
  - `yakuza_ffi_set_identity(identity: &[u8]) -> u32` (F5). Takes the
    gid, supplementary groups, uid and the five capability sets
    (bounding, effective, permitted, inheritable, ambient) in one
    fixed-layout byte span; the shim applies them in the kernel's
    order with no decisions; raw errno. `no_new_privs` and dumpability
    stay native (`prctl` is in the pinned release's subset).
  - `yakuza_ffi_seccomp_load(filter: &[u8]) -> u32` (F6). Loads a
    seccomp-BPF program given as `struct sock_filter` bytes (8 bytes an
    instruction): the shim fills `struct sock_fprog` and calls
    `seccomp(SECCOMP_SET_MODE_FILTER, 0, &prog)`; raw errno. The bytes
    come from the proved `jail` core (18-06).
  - `yakuza_ffi_exec(path: &[u8], argv: &[u8], env: &[u8], dirfd: i32,
    flags: u32) -> u32` (F7). Replaces the caller with the program by
    path or by descriptor (`execveat` with an empty path and `dirfd`
    when the flag selects by-descriptor; `execve` otherwise); returns
    only on failure: raw errno.
  - `yakuza_ffi_setrlimit(resource: u32, soft: u64, hard: u64) -> u32`
    (F16). `prlimit64(0, resource, &{soft, hard}, NULL)` on the calling
    process; raw errno.
  - Tests: `ffi_selftest` real-call cases as root on a runner — a child
    unshares a namespace and observes it; identity and capability sets
    are read back inside a child; a seccomp filter refuses one named
    syscall from inside a child; exec replaces a child; setrlimit
    lowers and reads back. A runner that refuses a case records the
    decoded refusal and names the gap.
- **16-12 Mounts and root** (needs 18-02; blocks 18-12, 18-13).
  - `yakuza_ffi_switch_root(mode: u32, new_root: &[u8], put_old:
    &[u8]) -> u32` (F8). Mode 0: `pivot_root(new_root, put_old)`;
    mode 1: `chroot(new_root)` for an initramfs (`put_old` ignored);
    raw errno.
  - `yakuza_ffi_set_hostname(name: &[u8]) -> u32` (F9).
    `sethostname(name, len)`; raw errno.
  - `yakuza_ffi_mount_overlay(target: &[u8], lower: &[u8], upper:
    &[u8], work: &[u8]) -> u32` (F10). Mounts an overlay at target
    with the long options (lowerdir list, upperdir, workdir) through
    the newer mount API (fsopen/fsconfig/fsmount/move_mount), avoiding
    the `mount(2)` option-page limit; raw errno.
  - `yakuza_ffi_copy_mount_tree(source: &[u8], target: &[u8],
    flags: u32) -> u32` (F11). Copies the mount tree at source out of
    one namespace and attaches it at target in the caller's
    (`open_tree` with `OPEN_TREE_CLONE`, then `move_mount` with
    `MOVE_MOUNT_F_EMPTY_PATH`); flags carry recursion/ownership
    options; raw errno.
  - Tests: `ffi_selftest` real-call cases in an unshared mount
    namespace (root on a runner): pivot_root/chroot switch the root; a
    hostname change reads back; an overlay with long options mounts
    and shows both layers; a copied mount tree appears at target;
    every refusal decoded losslessly.
- **16-13 Terminal and machine** (needs 18-02; blocks 18-12, 18-15,
  18-16).
  - `yakuza_ffi_terminal(op: u32, fd: u32, arg0: u32, arg1: u32,
    out_a: &mut u32, out_b: &mut u32) -> u32` (F12). One operation
    with three named op codes: 0 opens a pty pair (`openpty`; master
    in `out_a`, slave in `out_b`), 1 sets the terminal size
    (`TIOCSWINSZ`; cols/rows in `arg0`/`arg1`), 2 makes `fd` the
    controlling terminal (`TIOCSCTTY`, steal flag in `arg0`); raw
    errno; output slots untouched unless that op succeeds.
  - `yakuza_ffi_reseed_entropy(bytes: &[u8]) -> u32` (F13). Credits
    entropy and reseeds the kernel generator (the Rust agent's
    `RNDADDENTROPY` ioctl, inventory §2.4); raw errno.
  - `yakuza_ffi_swapon(path: &[u8], flags: u32) -> u32` (F14).
    `swapon(path, flags)`; raw errno.
  - `yakuza_ffi_power_off() -> u32` (F15). Flushes and powers off
    (`sync` + `reboot(LINUX_REBOOT_CMD_POWER_OFF)`); returns only on
    failure: raw errno. Its real-call test runs in an unprivileged
    child (so it gets the decoded EPERM refusal and can never power
    the runner off).
  - Tests: `ffi_selftest` real-call cases: a pty pair opens, its size
    is set and read back and a fresh session makes it controlling;
    entropy credit succeeds as root or records the decoded refusal;
    swapon on a throwaway swap file succeeds as root or records the
    refusal; power-off's refusal path is exercised in an unprivileged
    child.
- **16-14 Boundary v2 frozen** (needs all of wave 4; blocks 18-18).
  - Lands the §6 freeze record for boundary v2: FFI-LIST v2 with the
    29 v1 calls unchanged plus F1–F16 and the C5 delta (46 calls),
    each with the four §2.4 obligations (contract in
    `ffi_shim/src/lib.rt` / specs, proved marshalling in `ffi`,
    real-call cases in `ffi_selftest`, `.axioms` in the probe verdict),
    and the v2 FFI-LIST SHA-256.
  - Records the re-open: v2 re-opens parity for every consumer under
    §6. Per default Q10 (phase-18-plan §10) 16-05 and 17-06 are not
    held back for v2; a parity run recorded on v1 runs again on v2.
  - Records the §14.3 results (C1–C4 and C6–C10 native; C5's
    block-SIGCHLD delta filed in 16-10) in the freeze.

## 5. CI legs: what "all-green" means for this phase

### 5.1 The standing legs

"All-green CI" for any Phase 16 pull request is the repo's existing
definition: the `CI` workflow (`.github/workflows/yakuza-ci.yml`) with
its final `gate` job ("Yakuza CI") requiring success from every leg it
needs — `build-checks`, `govulncheck`, `agent-gate` ("Agent tests with
the verdict gate"), `repo-checks` ("Policy coverage and protocol
bindings"), `rattle` ("Rattle build and proofs", on GitHub-hosted
AVX2 runners per RTL-01 as amended), `ledger-proof` ("Expander proof of
the ledger"), `solana-anchor`, `icp-anchor`, `evm-witness` and
`runtime-gate` ("Runtime admission gate") — plus the pull-request
workflows that apply to the touched paths (`cargo-deny`, OSV-Scanner
(PR), CodeQL and the lint workflows) passing as branch protection
requires. Per the owner's variation for this programme, pull requests
skip Muse Code Actions: no review leg runs and no score is
claimed; merge is on all-green CI as defined here. (Restored
2027-01-02 by the owner's instruction: PRs run Muse Code Actions
again, up to five rounds, and merge only on all-green CI.)

### 5.2 Legs this phase adds

Each is added to the `rattle` job's family or as a sibling job wired
into the same `gate` job's `needs`, so the definition above absorbs
them rather than growing a second one:

- **FFI build and proofs** — the `ffi` crates build and prove like the
  other security-core crates, false contract included.
- **FFI list check** — FFI-LIST, the `extern` declarations and the
  built artefacts' `.axioms` output name the same set; any drift fails.
- **Boundary tests** — §2's tests (16-03) run against the real foreign
  side on the GitHub-hosted runners.
- **Harness structural check** — the harness's fixture run (16-04)
  executes and its record is produced as a structural record; this leg
  exists before the gate and asserts mechanics only.
- **Parity leg (post-gate only)** — added in 16-05, running on the
  KVM-capable host the baseline runs on (not the GitHub-hosted
  runners), and absent — not skipped-green — until the gate opens.

## 6. Downstream contract (Phases 17-20)

What later phases may assume, and what they may not:

- **Assume**: the §1.2 operations exist behind the §2 rules; the proved
  marshalling pattern of §1.3; the harness of §3 runs the frozen suite
  and records per-area results; boundary version v1 (the FFI-LIST as
  frozen in 16-06) is stable.
- **Boundary versioning rule**: any change to the boundary — a call
  added, removed, or a contract, encoding or ownership rule changed —
  increments the boundary version and **re-opens parity for every
  consumer**: each of Phases 17-20 that has recorded parity against the
  earlier version must re-run §3 against the new version before its
  RW-01 claim stands again. There is no "minor" boundary change.
- **The shim shape constraint (from gap G2)**: a component that foreign
  code calls into cannot be a proved Rattle program. Phase 17's shim
  must therefore be shaped as a Rattle *process* speaking the shim
  protocol, behind the thinnest unproved adapter, or be recorded as
  unproved — Phase 16 names the constraint; Phase 17's plan must answer
  it explicitly.
- **What re-opens Phase 16**: a boundary-version change (above); a
  baseline-suite manifest change (§3.1); a Rattle toolchain pin change
  that alters the §7 capability facts (each gap is stated against the
  pinned release, and a new pin requires the note to be re-derived);
  or a consumer needing a foreign call the inventory did not list —
  that call enters through a Phase 16 unit, never directly in the
  consumer.

**Freeze record (unit 16-06, 2027-01-01).** Boundary version **v1**
is frozen as of this record. The frozen boundary is `FFI-LIST.txt`
at SHA-256
`9f7736e2d724a277573ff250a69c379f92873c7f35f3804ca86e87b122a9007a`,
the list as it stands on main at merge commit `1e21e3415` (PR #66,
the 16-09 sched_core kernel-ABI fix — a contract correction inside
two listed operations; no call was added, removed or renamed, so
the list itself is unchanged by it). The freeze is recorded with
every Phase 16 unit except 16-05 landed (16-05 is an execution
record against this boundary, not a boundary change; its landing
does not alter v1). Any later change to a listed call, contract,
encoding or ownership rule increments the boundary version under
the rule above and re-opens parity for every consumer.

## 7. Rattle capability research note (pinned release)

Derived from the pinned release's own artefacts: `rattle/docs/GUIDE.md`
("What is missing"), `rattle/docs/THREAT_MODEL.md` and
`THREAT_MODEL_DETAILS.md` ("With foreign code"),
`rattle/compiler/backend/abi/ffi/README.md`, and
`rattle/library/std/src/os/linux.rt` / `process.rt`. The local rattle
repo HEAD is the pinned commit, so these are the artefacts
`fetch-rattle.sh` builds against.

**What the pinned release provides**

- A broad contracted syscall surface in `os::linux` (§1.1), a full
  `std` (files, sockets, threads, synchronisation), and a proved-core +
  Rust-dialect-shell split that the security core already uses.
- A real FFI: `extern "C"` and `extern "Rust"` blocks, `safe`/`unsafe`
  imports with contracts, generated Rust shims (`rattle shims`), Bazel
  `cc_deps`/`rust_deps`, and a verdict that lists every foreign contract
  it assumed in a `.axioms` file beside the executable.

**Gaps that shape this design**

- **G1 — The criterion calls are exactly the missing ones.** The guide
  states the library "can't start a process" and `os::linux` "doesn't
  have `mmap` or `io_uring`"; the source confirms no `clone`/`fork`/
  `execve`, no `mmap`/`munmap`/`mprotect`, no `mount`/`unshare`/`setns`,
  and no generic `ioctl` (only six fixed ones: `ioctl_ficlone`,
  `ioctl_fionbio`, `ioctl_fionread`, `ioctl_tcgets`, `ioctl_tiocgwinsz`,
  `ioctl_tiocoutq`). Process start, mmap and KVM ioctls — the phase's
  own criterion — are all foreign calls. Consequence: §1.3's discipline
  (few, coarse, listed, tested) is not optional; the axiom set *is* the
  layer's trusted base, and 16-01's job is to make it small.
- **G2 — No proved callbacks.** "A program that foreign code calls into
  needs `proved = False`"; a verdict with axioms refuses an
  `extern "C" fn` and pointers to one; `rattle_join` builds are
  unproved. Consequence: the boundary is one-way for proved code
  (Rattle calls out; nothing calls in), and the containerd-called shim
  inherits the shape constraint recorded in §1.2(f) and §6.
- **G3 — Layout and enum hazards are the caller's problem.** Foreign
  `bool`s are masked, enums are not; nothing checks a type's layout
  behind a raw pointer. Consequence: §2.2's integer-only error encoding
  and fixed-layout byte structures.
- **G4 — No ancillary data.** No `sendmsg`/`recvmsg` in `os::linux`, so
  descriptor passing (SCM_RIGHTS) — which the agent and rustjail use —
  must be a listed foreign operation (§1.2(d)), not an assumption.
- **G5 — Vsock is half-native.** `socket` takes a numeric family, so
  `AF_VSOCK` works at the raw layer, but `std`'s net has no vsock
  address type. Consequence: `sockaddr_vm` marshalling is proved byte
  work in FFI-PROVED; no new axiom is needed for the socket itself.
- **G6 — Foreign execution conditions.** Foreign code runs on the
  caller's stack (`--foreign-stack`, 100 KiB default), must not unwind
  or return twice (`setjmp`/`vfork` class imports are excluded), a
  `fork`ed child may not return into Rattle code, and each linked
  shared object owns its heap. Consequence: §2.1/§2.3 as written, and
  process start is designed as spawn-from-the-shim (the foreign side
  performs the clone/exec sequence), never as fork-from-Rattle.

No gap found makes the phase impossible as ROADMAP states it. G1 and G2
together fix its shape: a small, coarse, one-way, fully listed foreign
surface, with proved code doing everything except the listed calls
themselves.
