# Phase 16 inventory: every foreign call the consumers need, from the tree

Unit 16-01 (`.planning/phase-16-plan.md` §4). Method: the plan's §1
sketch made exhaustive against the tree as it stands on main at
`8a74d3277` (2026-12-31). Every consumer area below was scanned in
`src/runtime-rs` (224 Rust files), `src/agent` incl. `rustjail`
(82 files), `src/dragonball` incl. its crates (199 files) and
`src/libs` (107 files). Each entry is classified **NATIVE** (the
pinned Rattle `os::linux` / `std` surface of plan §1.1 provides it
with a contract; the layer adds nothing) or **FFI** (it crosses only
as one listed call in `src/yakuza/ffi_shim/FFI-LIST.txt`, with the
contract stated in `ffi_shim/src/lib.rt` and the §2 rules applied:
integer-only lossless errors, borrow-or-transfer ownership stated
per call, no callbacks, foreign code never traps).

The list as data is `src/yakuza/ffi_shim/FFI-LIST.txt`; the CI list
check (`toolchain/check-ffi-list.sh`) requires the list, the
`extern` declarations and the `ffi_probe` verdict's `.axioms` to
name the same set. This document is the human record behind that
file: what each call is for, which consumer needs it, and what was
checked and found *not* to need the layer.

## 1. Process and namespaces — plan §1.2(a)

Consumer evidence: 91 `Command::new` sites across the three trees;
process work concentrated in `src/agent/rustjail/src/process.rs`,
`container.rs`, and across `src/runtime-rs/crates/{shim,runtimes,
resource,hypervisor}` (the daemon's self-exec, virtiofsd/nydus
daemons, swap and port-forward helpers, the VMM and seam-helper
spawns — enumerated per consumer in the Phase 17 inventory §14).

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_spawn` | FFI | posix_spawn on the foreign side; path/args in the wire form the proved side checks (`ffi::spawn_path_valid`); null standard streams; returns a pidfd handle, never a bare pid. Errors: raw errno (`ENOENT` for a missing program, `EACCES` for a directory). |
| `yakuza_ffi_confine_and_exec` | FFI | One container start as one operation: the shim's one audited order (no-new-privs, user ns + maps, other namespaces, private mounts, privilege drop, PID-ns fork) then exec; flag word admitted by `ffi::confine_flags_valid` (bits 1/2/4/8/16/32 only). Returns a pidfd handle. |
| `yakuza_ffi_wait` | FFI | Reaps the process a pidfd names; fills the 8-byte exit structure `ffi::parse_exit` decodes totally (kind, core bit, code/signal). Wrong length is `EINVAL` before any syscall. |
| `yakuza_ffi_pidfd_signal` | FFI (16-08, delta D2) | `pidfd_send_signal`: signal number in, lossless errno out; a reused pid can never be hit. Signal 0 is the existence probe. |
| `yakuza_ffi_close` | FFI | The one listed close for every handle the layer hands out (§2.3: one owner, closed exactly once; a second close is `EBADF`, a value, never a trap). |
| `pidfd_open`, pipes, `wait`-family plumbing inside the shim | NATIVE / shim-internal | `pidfd_open` is in the native set (§1.1); the shim uses it internally to mint the handles above. Consumers never see a bare pid. |
| cgroup placement | NATIVE | cgroupfs file I/O (`src/agent/rustjail/src/cgroups/`, `resource`): plain file writes on native descriptors; no foreign call. Recorded as a spawn *parameter* concern for Phase 17, not a layer call. |
| seccomp filter install, capability drop | FFI-internal | Performed inside `confine_and_exec`'s audited order on the foreign side (rustjail's `seccomp.rs` / `capabilities.rs` are the consumer evidence); deliberately **not** separate listed calls, so the ordering cannot be reassembled wrongly by a caller (§1.2(a)). A consumer needing a filter outside a container start files a new Phase 16 unit (§6). |

## 2. Mounts and the netns lifecycle — delta D1, unit 16-07

Consumer evidence: 456 mount-family hits across `src/agent` and
`src/runtime-rs/crates`; the runtime's own acts (not container
confinement) in `resource/src/{rootfs,share_fs,network}` (rootfs
assembly, share-fs mounts, volume mounts, hugepages, sandbox bind
mounts, network restore), `virt_container/src/factory/template.rs`,
the shim binary's own startup mount (`MS_SLAVE|MS_REC` on `/`), and
`netns-rs`'s bind-mount that persists a named netns
(`manager.rs` sandbox netns creation). 77 namespace hits
(`unshare`/`setns`/`CLONE_NEW*`) across the same trees.

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_mount` | FFI (16-07) | `mount(2)`: source/fstype/data in wire form, empty where the C call takes NULL; target must name a path; the MS_* flag word passes through uninterpreted. Malformed strings are `EINVAL` before any syscall. |
| `yakuza_ffi_umount` | FFI (16-07) | `umount2(2)` with the caller's flag word; a target that is not a mount point is a named error, never a trap. |
| `yakuza_ffi_setns` | FFI (16-07) | The enter half of the netns lifecycle: the calling process enters the namespace a descriptor names (nstype 0 = the descriptor's own type). One-way act on the caller's own process — named, never folded into a spawn. |
| `yakuza_ffi_netns_persist` | FFI (16-07) | The persist half: bind-mounts a namespace file (`/proc/<pid>/ns/net` or a persisted path) onto an existing file so the namespace outlives its process and can be re-entered by name. |
| netns *create* | covered | Creation is `unshare(CLONE_NEWNET)` inside `confine_and_exec` (bit 2) for container starts, and a spawned holder process + `netns_persist` for the manager's standalone netns — the pair above is the create/persist pair D1 asked for; no fifth call is needed. |
| `pivot_root` | consumer-side | rustjail performs it inside the confined child during container setup (part of the confinement sequence's world, Phase 18's port); it is not a runtime resource act and is **not** listed. Recorded here so the absence is a decision. |

## 3. Memory — plan §1.2(b)

Consumer evidence: 324 mmap-family hits, concentrated inside the
hypervisor crate and Dragonball (`address_space_manager.rs`,
`device_manager/`, `crates/dbs_*`) — i.e. inside the Phase 17 §11
seam helper and Phase 20's VMM, which stay Rust at the seam; the
layer calls below are the surface Phases 19/20 consume.

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_mmap_anon` | FFI | Anonymous mapping, owned by the foreign side until `munmap`; length 0 is `EINVAL`. |
| `yakuza_ffi_mmap_file` | FFI | Shared file mapping at an offset; same ownership. A bad descriptor is `EBADF`. |
| `yakuza_ffi_munmap` | FFI | Unmaps a mapping a map operation made; an unaligned address is `EINVAL`; an aligned unmapped range succeeds (kernel semantics, recorded in `ffi_selftest`). |
| `yakuza_ffi_mprotect` | FFI | Protection change on a layer mapping; an unmapped range is `ENOMEM` by name. |
| `madvise` | checked, no delta | No consumer in the Phase 17 surfaces; its only runtime-rs appearance is a seccomp table entry inside the hypervisor crate's dragonball backend (seam-internal, Phase 20's concern). Confirmed by the 17-01 inventory §14 and re-checked here. |

## 4. KVM and devices — plan §1.2(c)

Consumer evidence: the `KVM_*` ioctl family throughout
`src/dragonball/src` (`kvm_context.rs`, `vcpu/`, `vm/`,
`device_manager/`) via `kvm-bindings`/`kvm-ioctls`. There is no
generic ioctl in the pinned release (gap G1), so the surface is
named operations, one per ioctl family the tree uses:

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_kvm_open` | FFI | Opens `/dev/kvm`; the descriptor is an owned handle. Absence is `ENOENT`/`EACCES`, decoded losslessly. |
| `yakuza_ffi_kvm_api_version` | FFI | `KVM_GET_API_VERSION` (12 on this platform); an unnamed errno (e.g. `ENOTTY` on a non-KVM fd) crosses by number as `Unknown(raw)`. |
| `yakuza_ffi_kvm_create_vm` / `yakuza_ffi_kvm_create_vcpu` | FFI | Each returns a new owned handle. |
| `yakuza_ffi_kvm_set_memory_region` | FFI | The region crosses as the 32 fixed bytes (slot, flags, guest_phys_addr, memory_size, userspace_addr); any other length is `EINVAL` before any ioctl. Paired with §3's mappings. |
| `yakuza_ffi_kvm_run` | FFI | `KVM_RUN` as its own operation (§2.2: it does not return like a normal call); exits cross as the 4-byte structure `ffi::parse_kvm_exit` decodes; an ioctl failure is the errno, not an exit. The run structure is mapped and unmapped inside the call — the shim keeps no state. |
| `yakuza_ffi_kvm_irq_line` | FFI | One IRQ line, level 0 or 1 as the caller states it. |
| `yakuza_ffi_kvm_ioeventfd` | FFI | The registration crosses as 24 fixed bytes (addr, len, flags, datamatch); the eventfd itself is passed separately, never invented by the shim. Wrong length is `EINVAL`. |
| `yakuza_ffi_kvm_irqfd` | FFI | Registers a caller-owned eventfd as an irqfd for one GSI. |
| vCPU get/set state (regs, sregs, cpuid, msrs, events), device create, irq-chip create | FFI — **not yet listed** | Used by Dragonball's `vcpu/` and `device_manager/`; they are Phase 19/20's build surface, not Phase 17's. Under §6 they enter through a Phase 16 unit when those phases build, never directly in the consumer. Recorded here as the known, bounded remainder of this section — the inventory is exhaustive about what is *not* yet in the layer as well as what is. |
| tun/tap setup | checked, no delta | No `TUNSETIFF` in `resource`; tap devices are created over netlink (§6). VFIO ioctls appear only inside Dragonball's `vfio_dev_mgr` (seam-internal until Phase 20; same §6 route as vCPU state). |
| vhost ioctls | checked, no delta | No vhost ioctl call sites in the Phase 17 surfaces; the hypervisor seam helper drives vhost from Rust. Same §6 route if a consumer appears. |

## 5. Agent transport and fd passing — plan §1.2(d)

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_send_fds` / `yakuza_ffi_recv_fds` | FFI | SCM_RIGHTS over a native socket (gap G4: no `sendmsg`/`recvmsg` in the pinned release). The receiver owns what it receives; the sender keeps its own. Zero or >253 descriptors is `EINVAL`. Consumer evidence: `src/agent/src/passfd_io.rs`, rustjail `pipestream.rs`, QMP inside the seam. |
| vsock socket itself | NATIVE | `os::linux`'s `socket` takes a numeric family, so `AF_VSOCK` is native; `sockaddr_vm` marshalling is proved byte work in `ffi::sockaddr_vm` (gap G5), no axiom added. |
| ttrpc framing | not an FFI item | Byte work in the proved cores (Phases 17/18), per §1.2(f). |

## 6. Netlink and network setup — plan §1.2(e)

Consumer evidence: `src/agent/src/netlink.rs`, `network.rs`;
`resource/src/network` via `rtnetlink`/`netlink-packet-route`.
Disposition, per call site: netlink is a socket protocol — sockets
are NATIVE, message build/parse is byte work for the proved core,
and the parts that are ioctls or namespace operations fall under
§1/§2 above (`setns` for network restore is 16-07's listed call).
**No netlink-specific foreign call exists, and none is needed** —
this is the per-call-site confirmation §1.2(e) asked 16-01 for.

## 7. Core scheduling — delta D3, unit 16-09

Consumer evidence: `src/runtime-rs/crates/shim/src/core_sched.rs`
— `prctl(PR_SCHED_CORE, …)` with `PR_SCHED_CORE_CREATE`,
`PR_SCHED_CORE_SHARE_FROM` and `PR_SCHED_CORE_GET` at daemon start.
The pinned native prctl subset covers name/dumpable/no-new-privs
only (§1.1), so:

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_sched_core_create` | FFI (16-09) | Creates a cookie for a scope word (0 thread, 1 thread group, 2 process group — the kernel's pid_type words); any other word is `EINVAL` before the syscall. A kernel without core scheduling answers a named error, decoded losslessly. |
| `yakuza_ffi_sched_core_share_from` | FFI (16-09) | Adopts the cookie of the named process for the caller's scope. The kernel act is thread-typed and lands on the calling task alone (a group-wide adoption is each task's own share_from); there is no `EBUSY` in this interface — sharing from a process whose cookie the caller already holds succeeds and changes nothing. (Amended 2027-01-01, the sched_core red-on-main fix.) |
| `yakuza_ffi_sched_core_get` | FFI (16-09) | Reads the caller's cookie into 16 opaque bytes; a short buffer is `EINVAL`; a zero cookie means none exists. The kernel read is thread-typed (the named task's own cookie), which is the value for every admitted scope because a group create installs its cookie on every task in the group. (Amended 2027-01-01, the sched_core red-on-main fix.) |

## 8. The layer's own call

| Call | Class | Contract sketch |
| --- | --- | --- |
| `yakuza_ffi_version` | FFI | Returns 1. The one clause the proved side checks the shim against directly; the boundary version frozen in 16-06 is the FFI-LIST state, not this number. |

## 9. What was checked and is not in the layer

- **io_uring**: no call sites in the three consumer trees (0 hits);
  the pinned release lacks it (gap G1) and no consumer needs it.
- **Generic ioctl**: deliberately absent (gap G1) — every device
  operation is a named call above, so the axiom set stays auditable.
- **`fork`/`clone`/`execve` as raw calls**: absent by design (gap
  G6) — process start is spawn-from-the-shim and
  confine-and-exec, never a fork that returns into Rattle code.
- **Callbacks into Rattle**: prohibited for proved consumers (gap
  G2); the containerd-called shim is a boundary *shape* constraint
  on Phase 17 (§1.2(f)), not an FFI item.
- **`madvise`, tun/tap ioctls, vhost ioctls**: §3/§4 above.

## 10. Count

28 foreign calls are listed once this wave's units have all landed
(the 21 of 16-02/16-08 plus 16-07's four and 16-09's three), each with its
contract in `ffi_shim/src/lib.rt`, its real-call cases in
`ffi_selftest`, and its entry in `FFI-LIST.txt` — the three-way
agreement `check-ffi-list.sh` enforces in CI (§2.4's four
obligations; the `.axioms` leg covers the proved probe's subset,
the selftest covers the rest against the real foreign side).
