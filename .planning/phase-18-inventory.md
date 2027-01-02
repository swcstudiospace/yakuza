# Phase 18 inventory: what the Rust guest agent does (unit 18-01)

Status: unit 18-01 of the Phase 18 plan (`.planning/phase-18-plan.md`
§5). Documents only. Written against the tree at `dda82d362` (the
checkout's `main`), the pinned Rattle release
(`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), the frozen agent-protocol
subset (`.planning/phase-17-freeze.md` §1) and the frozen boundary v1
(`src/yakuza/ffi_shim/FFI-LIST.txt`).

**How to read it.** Paths without a prefix are under `src/agent/src/`;
`jail:` means `src/agent/rustjail/src/`. Counts were taken from the tree
by script, and the rule for each count is given beside it. Nothing here
was run: no agent, no guest, no Rattle build. "Not verified" marks what
was not checked.

**How each operating-system need is classified:**

| Mark | Meaning |
|---|---|
| **v1** | One of the 29 calls in `FFI-LIST.txt` does it as it stands |
| **native** | Named in phase-16-plan §1.1 as part of the pinned `os::linux` / `std` surface |
| **C1–C10** | Settled by 18-02 against the pinned release (§14.3): C1–C4 and C6–C10 are native; C5 is partial — `signalfd4` is native, blocking SIGCHLD is not public, filed as an FFI delta in 16-10 |
| **F1–F16** | A new foreign call: a delta against boundary v1 (§14.2) |

## 1. Size and shape

| Crate | `.rs` files | Lines | Lines outside test code |
|---|---:|---:|---:|
| `src/agent/src` (`kata-agent`) | 45 | 31,045 | 17,029 |
| `src/agent/rustjail/src` | 33 | 12,521 | 9,640 |
| `src/agent/policy/src` (`kata-agent-policy`) | 2 | 733 | 733 |
| `src/agent/vsock-exporter/src` | 1 | 200 | 200 |
| **Agent crates** | **81** | **44,499** | **27,602** |
| `src/libs/mem-agent/src` (used only by the agent) | 10 | 3,994 | 2,971 |

"Outside test code" cuts each file at its `mod tests` block and leaves
out `verdict_gate/rules_tests.rs` and `jail:cgroups/mock.rs`.
1,982 of the rustjail lines are the generated systemd D-Bus interfaces
(`jail:cgroups/systemd/interface/session.rs`, `system.rs`).

Three binaries are really one: `main.rs` runs `kata-agent` as the
daemon, `kata-agent init` as the container-setup child
(`jail:container.rs`, `init_child`), and `kata-agent pause` as the
shared PID-namespace keeper (`namespace.rs`, `run_pidns_keeper`).

The agent also leans on shared crates that stay in the tree for other
users: `protocols`, `kata-types`, `kata-sys-util` (mounts, hooks,
validation), `safe-path`, `runtime-spec`, `logging`, `yakuza-deploy`.
What the agent uses of them is part of what has to be replaced.

Build features (`src/agent/Cargo.toml`): `seccomp`, `agent-policy`,
`init-data`, `devicemapper`, `yakuza-verdict` (turns on `agent-policy`
and `rustjail/refuse-links`) and `yakuza-admission` (turns on
`yakuza-verdict`). `Makefile` defaults: seccomp and init-data on, the
others off. The release packaging defaults `AGENT_POLICY` to `yes`
(`tools/packaging/kata-deploy/local-build/kata-deploy-binaries.sh:63`)
and `USE_DEVMAPPER` to `no`.

## 2. The served protocol: every frozen method

`rpc.rs` implements both services; `verdict_gate.rs` wraps the agent
one. `src/libs/protocols/protos/agent.proto` has 42 rpcs and
`health.proto` has 2. The freeze names **37 Agent + 2 Health**. "Line"
is the trait method in `rpc.rs`.

"Shipped" is whether `src/yakuza/policy/methods` lets a gated guest run
the method. That file allows 31 of the 42.

### 2.1 Containers and processes (12)

| Method | Line | What it does in the guest | Needs | Shipped |
|---|---:|---|---|---|
| CreateContainer | 967 | `do_create_container`: takes passfd streams if that mode is on; checks the id; resolves devices (`device/mod.rs`); CDI edits; sealed secrets and trusted storage through CDH; mounts storages (`storage/mod.rs`); shared PID namespace; namespace paths; guest hooks; bundle directory, `config.json` and rootfs bind mount (`setup_bundle`); cgroup manager; starts the container child (§4) up to the exec FIFO. On failure it destroys the container and removes its resources | everything in §§4–8 | yes |
| StartContainer | 981 | Starts the OOM watch (not for the sandbox's own container), then writes one byte to `exec.fifo` and runs Poststart hooks (`jail:container.rs`, `exec`) | native, C1, F1 (hooks) | yes |
| RemoveContainer | 992 | Stops the bind watcher for the container, kills its processes, Poststop hooks, deletes the cgroup, detaches the rootfs, removes `/run/kata-containers/<id>`, drops storage references. Works when the container was never registered | v1 `umount`, `pidfd_signal`; native; F1 (hooks) | yes |
| ExecProcess | 1004 | `do_exec_process`: corrects PCI addresses in the environment, unseals secrets, starts a second child in the container's namespaces (§4) | as CreateContainer, no storage | **no** |
| SignalProcess | 1016 | One process: signals it, but turns SIGTERM into SIGKILL for an init process that has no handler (read from `/proc/<pid>/status`); `ESRCH` is success. Empty exec id plus SIGKILL: freezes the cgroup, kills every pid in it, thaws | v1 `pidfd_signal`; native `pidfd_open`, files | yes |
| WaitProcess | 1027 | Parks until the process's exit arrives from the reaper (§3.3), closes its streams, returns the code, forgets the process; parallel waiters all get the code | no call of its own | yes |
| UpdateContainer | 1037 | Applies new cgroup limits | native (cgroup files), or D-Bus | yes |
| StatsContainer | 1057 | Reads cgroup statistics on a blocking thread, with the sandbox lock already released | native | yes |
| PauseContainer | 1096 | Checks the state, freezes the cgroup | native, or D-Bus | yes |
| ResumeContainer | 1112 | Checks the state, thaws the cgroup | native, or D-Bus | yes |
| GetDiagnosticData | 1910 | Only `termination_log`: finds the mount behind the Kubernetes termination path and returns at most 4,096 bytes of it. Other types are `INVALID_ARGUMENT` | native | **no** |
| CopyFile | 1754 | `do_copy_file`: writes a file, directory or link under `/run/kata-containers/shared/containers/`, in chunks, through a root handle that cannot be climbed out of (`pathrs`); owner, mode, rename into place | C2, C9 | yes |

### 2.2 Streams and terminal (5)

| Method | Line | What it does | Needs | Shipped |
|---|---:|---|---|---|
| WriteStdin | 1150 | Writes to the process's pipe or terminal; empty data closes stdin | native | **no** |
| ReadStdout | 1159 | Reads from the pipe or terminal; parks until data. After the process exits it keeps reading for up to 500 ms. **The policy is asked after the read**, and a refusal returns empty data, not an error | native | yes |
| ReadStderr | 1172 | The same for stderr | native | yes |
| CloseStdin | 1185 | Closes stdin. The comment there says runtime-rs no longer calls it | native | yes |
| TtyWinResize | 1209 | `TIOCSWINSZ` on the terminal; `UNAVAILABLE` without one | F12 | yes |

### 2.3 Network (7)

| Method | Line | What it does | Needs | Shipped |
|---|---:|---|---|---|
| UpdateInterface | 1240 | Waits for the PCI device to appear, sets the MAC by name if needed, then addresses, name, MTU, ARP flag and link up (`netlink.rs`) | native netlink socket and sysfs; C8 | yes |
| UpdateRoutes | 1330 | Adds or replaces routes, those without a gateway first; returns the list | same | yes |
| ListInterfaces | 1510 | Dumps links and addresses | same | yes |
| ListRoutes | 1533 | Dumps IPv4 then IPv6 routes | same | yes |
| AddARPNeighbors | 1644 | Adds or replaces neighbours | same | yes |
| GetIPTables | 1378 | Runs `iptables-save` or `ip6tables-save` from `/usr/sbin` or `/sbin`, returns its output | F1 | **no** |
| SetIPTables | 1414 | Runs the `-restore` program with `--wait 5`, feeding it the request | F1 | **no** |

### 2.4 Sandbox and guest machine (13)

| Method | Line | What it does | Needs | Shipped |
|---|---:|---|---|---|
| CreateSandbox | 1556 | Empties `/run/kata-containers`; runs `modprobe`; makes persistent IPC and UTS namespaces; mounts sandbox storages; scans guest hooks; writes the hostname and DNS files | F1, F3, F9, v1 `mount` | yes |
| DestroySandbox | 1616 | Destroys every container, stops the PID-namespace keeper, closes the OOM queue, tells the daemon to exit | as RemoveContainer | yes |
| OnlineCPUMem | 1672 | Writes `1` to sysfs `online` files, up to 100 tries 50 ms apart for CPUs, then widens container cpusets | native | yes |
| ReseedRandomDev | 1686 | Writes to `/dev/random`, credits the entropy, forces a reseed (`random.rs`) | F13 | yes |
| GetGuestDetails | 1699 | Memory block size, hotplug probe support, and the agent's version, features, storage handlers and whether it is PID 1 | native | yes |
| SetGuestDateTime | 1741 | `settimeofday` | C7 | yes |
| GetMetrics | 1778 | Prometheus text (§9.2); a second caller during a slow read gets the last result, or `UNAVAILABLE` if there is none | native, C3 | yes |
| GetOOMEvent | 1798 | Parks until a container is killed for memory, returns its id | no call of its own | yes |
| AddSwap | 1871 | Finds the virtio disk by PCI path, `swapon` | F14 | **no** |
| AddSwapPath | 1884 | `swapon` on a path | F14 | **no** |
| GetVolumeStats | 1822 | Opens the path, then `statfs` for bytes and inodes | C3 | yes |
| ResizeVolume | 1857 | Always `UNIMPLEMENTED` | none | yes |
| SetPolicy | 1898 | Replaces the Rego policy. A gated agent refuses it without asking anyone | none | **no** |

12 + 5 + 7 + 13 = 37. Six frozen methods park a request with no
deadline of the agent's own or a long one: WaitProcess, GetOOMEvent,
ReadStdout, ReadStderr, and CreateContainer or UpdateInterface while
they wait for a device.

### 2.5 Health (2)

`check` (line 1986) always answers `SERVING`. `version` (line 1997)
returns the agent and API versions. Both are registered outside the
verdict gate on purpose (`rpc.rs`, `start`).

### 2.6 The five methods outside the freeze

UpdateEphemeralMounts (line 1364), RemoveStaleVirtiofsShareMounts
(1128), MemAgentMemcgSet (1930), MemAgentCompactSet (1955) and
MemHotplugByProbe (1728). The runtime never calls them
(phase-17-freeze §1). Each has a request message of its own that no
frozen method uses. The shipped method list allows the first two.

### 2.7 Messages

The 39 frozen methods reach **108 message types and 4 enums** in
`agent.proto` (67), `oci.proto` (31), `types.proto` (4), `health.proto`
(3) and `csi.proto` (3), plus the well-known `Empty`. Counted by
following type names from each request and response; 80 of the messages
are on the request side and 32 on the response side (some are on both).
The shim's decoder (`src/yakuza/shim/src/lib.rt`) already has the ttrpc
header, the envelope and the protobuf wire reader and writer, so only
the message shapes are new.

Error codes that callers rely on (`rpc.rs`, `sandbox_err_to_ttrpc` and
`map_ttrpc_err`): an unknown process or exec id is `NOT_FOUND`, an
unknown container is `INVALID_ARGUMENT`, a policy refusal is
`PERMISSION_DENIED`, and anything else is `INTERNAL` with its text. Not
every handler uses the mapping: StartContainer, WriteStdin and
ExecProcess answer `INTERNAL` for an unknown container. The freeze's
error rule depends on `NOT_FOUND`.

## 3. The daemon

### 3.1 Start-up order (`main.rs`, `real_main` and `start_sandbox`)

1. Log pipe. In PID 1 mode, also the base mounts and §3.4.
2. Configuration (§9.3), then the log writer and its vsock port.
3. Tracing, if asked for. Passfd listener, if a port is set.
4. Debug console, unless gated. Owner file for admission.
5. Sandbox state, including a netlink handle. In PID 1 mode, `lo` up.
6. Rego policy. **A failure aborts the process**, which stops the VM.
7. Signal task, then uevent task.
8. Init data (§9.4), guest components (§9.5), policy from init data
   (a gated agent refuses to start on one that has a policy).
9. Memory agent, if enabled.
10. The ttrpc server, with the verdict gate around the agent service.
11. Waits for DestroySandbox, then shuts down and flushes the log.

### 3.2 Transport (`vsock.rs`, `passfd_io.rs`, `util.rs`)

The default address is `vsock://-1:1024`. A connection whose peer is
not the host's CID is dropped, and the log listener does the same.
`unix://` addresses work too, which the tests in
`tests/functional/kata-agent-apis/` use to run an agent with no VM.

Passfd mode is a second vsock listener: the runtime connects once per
stream and names the port in the request. Its name suggests descriptor
passing, but it is not: **there is no `sendmsg`, `recvmsg` or
`SCM_RIGHTS` anywhere in `src/agent` or `src/libs`.** So
`yakuza_ffi_send_fds` and `yakuza_ffi_recv_fds` have no consumer in
this phase, contrary to the evidence given in phase-16-inventory §5.
The mode is on in
`configuration-dragonball.toml.in` and the QEMU backend answers "Not yet supported", so the baseline does not use it.

Needs: native sockets and epoll; C8 for the address bytes (the proved
`ffi::sockaddr_vm` already builds the vsock one).

### 3.3 Signals and reaping (`signal.rs`)

The agent makes itself a child subreaper, listens for SIGCHLD, and on
each one loops `waitpid(-1, WNOHANG | __WALL)` until nothing is left.
For a container process it waits for the copy tasks in passfd mode,
stores the code (`128 + signal` when killed) and wakes the waiters.
Anything else it reaps and logs.

Code that waits for its own child holds `WAIT_PID_LOCKER` so the reaper
does not take the status first. Three places do (`namespace.rs`,
`console.rs`, `storage/block_handler.rs`). The `iptables` and
`modprobe` handlers and the hook runner do not.

Needs: native `signalfd4`; C5 to block SIGCHLD; F4 subreaper; F2 to
reap any child, because v1 `wait` takes one pidfd.

### 3.4 PID 1 (`main.rs`, `init_agent_as_init`; `mount.rs`)

Used only when the agent is `/sbin/init`, which the vanilla initrd and
the Substrate image build and the disk image does not
(`kata-deploy-binaries.sh`, `AGENT_INIT`). Six mounts: `/proc`, `/sys`,
`/dev`, `/dev/shm`, `/dev/pts`, `/run`. Then cgroup v2, or v1 with one
mount per enabled controller; `/dev/ptmx` as a link; `setsid`;
controlling terminal; `PATH`; hostname from `/etc/hostname`; and at the
end `sync` and power-off. Otherwise systemd starts the agent from
`kata-agent.service.in`, and powers off when it stops.

Needs: v1 `mount`, `setsid`; native; F9 hostname; F12 controlling
terminal; F15 power-off.

### 3.5 Debug console (`console.rs`)

A shell on a vsock port or `/dev/console`: pty, `fork`, `dup2`,
`setsid`, controlling terminal. A gated agent never starts it.

## 4. Starting a container process

This is the centre of the agent and its hardest part. The parent half
is `jail:container.rs` `start` and `join_namespaces`; the child half is
`do_init_child`.

### 4.1 Parent

Makes `exec.fifo` and opens it by path only; makes a log pipe and two
sync pipes; makes a pty, or three pipes (with `F_SETPIPE_SZ` if asked);
starts `kata-agent init` with those descriptors and six to eight
environment variables; reads the child's pid; sends it the OCI spec,
the process, the state and the cgroup manager as JSON; writes the uid
and gid maps; puts the pid in the cgroup and sets limits; runs Prestart
hooks; opens the new namespaces so that a reused pid cannot redirect a
later exec; and records the process.

Needs: native pipes and files; C1, C6; F1; F12.

### 4.2 Child, in order

1. Join or unshare the PID namespace, then `fork`, so that the
   grandchild is inside it. The grandchild does the rest.
2. Read the four messages.
3. OOM score, resource limits, non-dumpable.
4. Unshare the user namespace; wait for the parent to write the maps;
   become uid 0 and gid 0 in it.
5. Join the other named namespaces; unshare the new ones (and a cgroup
   namespace on cgroup v2); set the hostname.
6. Root file system (§5.1).
7. Tell the parent, which runs Prestart hooks; then CreateContainer
   hooks here.
8. `pivot_root`, or a moved mount and `chroot` when the guest root is
   an initramfs; sysctls; masked and read-only paths; working directory
   (checked to be inside the container).
9. `setsid`; owner of the standard streams; gid, uid, extra groups.
10. No-new-privileges; SELinux label; capability bounding set.
11. Seccomp now if no-new-privileges is **off**. Then drop the other
    capability sets.
12. Environment, `HOME`, and find the program.
13. Tell the parent it is ready; controlling terminal; wait on the
    FIFO for StartContainer.
14. StartContainer hooks.
15. Seccomp now if no-new-privileges is **on**.
16. Start `kata-envd` if the sandbox asks for it (`jail:envd.rs`, a
    second `fork` and an exec by descriptor). Then exec the program.

The order of steps 9 to 15 is a security property: the comments there
say why the bounding set comes before the filter, and why the filter
moves with no-new-privileges.

### 4.3 What boundary v1 gives for this

`yakuza_ffi_spawn` gives the new process `/dev/null` as all three
standard streams, the caller's whole environment, no other descriptors
and no choice of directory (`ffi_shim.c`, `null_streams`).
`yakuza_ffi_confine_and_exec` knows six flags: mount, network, PID and
user namespace, no-new-privileges, and a drop to uid 65534. It inherits
the caller's streams, and cannot express any of steps 3, 5 (joining,
IPC, UTS, cgroup), 6 to 12 or 13 to 16. **Neither can start an OCI
container, and neither can feed or read a helper program.**

`yakuza_ffi_setns`, `setsid`, `mount` and `umount` fit as they are.

Rattle cannot `fork` and carry on (phase-16-plan §7, G6), so step 1's
shape cannot be kept. The plan answers this (§2 there).

Needs: F1, F3, F5, F6, F7, F8, F9, F12, F16; C1, C2, C4, C10.

### 4.4 Checks on the spec (`jail:validator.rs`)

Rootfs is absolute and has no link; hostname needs a UTS namespace;
masked paths and labels need a mount namespace; user and cgroup
namespace rules; cgroup path; sysctls match their namespaces; rootless
mappings. Pure decisions plus a few `/proc` reads.

### 4.5 Hooks (`src/libs/kata-sys-util/src/hooks.rs`)

Five kinds run: Prestart, CreateContainer, StartContainer, Poststart,
Poststop. Each is a program with arguments and environment, the state
as JSON on its input, captured output and a timeout (10 s by default).
**A failing hook is logged, also to `/dev/kmsg`, and the container
starts anyway.**

Finding: when the spec already has hooks, `append_guest_hooks` adds the
image's Prestart hooks to the Poststart list (`rpc.rs:2256`). It looks
like a mistake. The shipped policy refuses a spec with hooks, so a
gated guest does not reach it.

### 4.6 Seccomp, capabilities, SELinux

`jail:seccomp.rs` turns the OCI profile into a filter with libseccomp
(a C library): default action, architectures, per-call actions and
argument rules, three flags, unknown calls skipped.
`jail:capabilities.rs` sets all five capability sets and checks the
bounding set afterwards. `jail:selinux.rs` writes a label file and adds
mount contexts.

**The baseline does not exercise seccomp:** the runtime strips the
profile by default (`src/runtime-rs/Makefile:258`,
`DEFDISABLEGUESTSECCOMP := true`).

## 5. Mounts and files

### 5.1 Container root (`jail:mount.rs`)

Propagation on `/`; the parent mount made private; the rootfs bound on
itself; then each OCI mount, including cgroup v1 and v2 trees, `/dev`,
bind remounts for flags that a bind ignores, and SELinux contexts.
Then `/dev` links and nodes (six default devices, or binds in a user
namespace), `ptmx`, and after the root switch the masked paths
(`/dev/null`, or one shared read-only tmpfs) and read-only paths.

Needs: v1 `mount`, `umount`; native; F8; C1, C2, C4.

### 5.2 Refusing links (`jail:confine.rs`, feature `refuse-links`)

The host fills the shared directory, so it can put a link anywhere in
it. A gated agent walks every path under `/run/kata-containers` one
name at a time with `O_PATH | O_NOFOLLOW`, holds what it finds, and
mounts through `/proc/self/fd/<n>`. Overlay directories inside mount
options are handled the same way. Creation goes by directory handle.
`safe-path` and `pathrs` do related work for the rootfs and CopyFile.

Needs: C9 (the handle-relative calls). Mounting by held name works with
v1 `mount`.

### 5.3 Storages (`storage/`)

Eleven handlers on x86-64, by driver name: `mmioblk`, `blk`,
`ephemeral`, `local`, `nvdimm`, `overlayfs`, `scsi`, `virtio-fs`,
`watchable-bind`, `image_guest_pull`, `erofs.multi-layer`. A twelfth,
`blk-ccw`, is s390x only.

Common behaviour: reference counts by mount point, with shared storages
kept until the sandbox ends; a lock per canonical target; rollback if a
later step fails; group ownership changes that do not follow links;
`mkfs.ext4` for fresh block volumes; huge pages through sysfs; LUKS
through CDH.

Two things go past `mount(2)`. An overlay whose options are too long
uses the newer `fsopen`, `fsconfig`, `fsmount` and `move_mount` calls
(`mount_overlay_new_api`): F10. Mounts shared between containers use
`unshare`, `setns`, `open_tree` and `move_mount` from a thread
(`sandbox.rs`, `setup_shared_mounts`): F3, F11, v1 `setns`.

dm-verity for erofs layers needs the device-mapper ioctls
(`src/libs/kata-types/src/dmverity.rs`), and is compiled out by default.

### 5.4 Watched volumes (`watcher.rs`)

virtio-fs gives no inotify events, so the agent copies small volumes
(at most 16 entries and 1 MiB) to a tmpfs and re-scans every 2 seconds.

Needs: native; C2; v1 `mount`, `umount`.

## 6. Namespaces shared by a sandbox (`namespace.rs`)

IPC and UTS: a thread unshares one, sets the hostname, and binds
`/proc/<pid>/task/<tid>/ns/<type>` onto a file under
`/var/run/sandbox-ns`. F3, F9. The binding itself can use v1
`netns_persist`, whose code is a plain bind mount with no check of the
namespace type, or v1 `mount`.

PID: when no infra container exists, `kata-agent pause` becomes PID 1
of a new PID namespace. It starts from a throwaway thread that unshared
first; is held by pidfd; reports ready over a pipe within 5 seconds;
then gives up its root, every inherited mount, all capabilities and its
dumpability, and reaps orphans. F1, F2, F3, F5, F8; v1 `mount`,
`umount`, `pidfd_signal`.

## 7. Cgroups (`jail:cgroups/`)

**Files** (`fs/mod.rs`, over the vendored `cgroups-rs`): create, join,
set and delete for v1 and v2; CPU, cpuset, memory, pids, block I/O,
huge pages and network classes; device rules on v1, with a pod-level
group; freezer; statistics for the `CgroupStats` message; a nested
`init` group on v2. All of it is file reads and writes: **native**.

**systemd** (`systemd/`): eight operations over D-Bus (start a unit,
set properties, kill, freeze, thaw, version, exists, add a process).
Used only when systemd runs the guest and the host sends a
`slice:prefix:name` path. Whether the baseline sends one was not
traced. D-Bus is bytes on a unix socket: **native**, no foreign call.

**OOM** (`notifier.rs`): v2 watches `memory.events` and `cgroup.events`
with inotify; v1 registers an eventfd. **native**.

## 8. Devices and hotplug

**Uevents** (`uevent.rs`): a netlink socket for kernel device events;
new memory is brought online at once; other events are kept in a map
and wake whoever waits, with a default limit of 3 seconds. Native, C8.

**Handlers** (`device/`): six on x86-64 (virtio-mmio block, virtio-PCI
block, NVDIMM, SCSI, VFIO PCI, VFIO AP), covering eight device types,
plus one for s390x. Each finds the guest node from a PCI, SCSI or name
address and rewrites the OCI devices, cgroup rules and PCI addresses in
the environment. VFIO rebinds drivers through sysfs. Native.

**CDI** (`device/mod.rs`): reads YAML device specs from `/var/run/cdi`
through an outside crate, for GPUs. Native files, but a YAML parser and
the CDI rules have to come from somewhere.

**Addresses** (`pci.rs`, `linux_abi.rs`): pure parsing. `ap.rs` and
`ccw.rs` are s390x only.

## 9. The rest of the daemon

### 9.1 Logging (`main.rs`, `util.rs`, `src/libs/logging`)

JSON lines through a pipe to vsock port `agent.log_vport`, or standard
output. Only the host may connect; a record cut off by a lost
connection is sent again to the next one; shutdown allows 2 seconds to
flush. The runtime turns the port on only in debug mode
(`src/runtime-rs/crates/hypervisor/src/kernel_param.rs`, `new`). Native.

### 9.2 Metrics (`metrics.rs`)

17 Prometheus families: 8 about the agent, 9 about the guest, from
`/proc` and `statfs`. File-system reads may block, so they run apart
from request handling. Native, C3.

### 9.3 Configuration (`config.rs`)

38 kernel command-line options (36 `agent.*`, `cgroup_no_v1` and
`systemd.unified_cgroup_hierarchy`), of which 16 tune the memory agent;
a TOML file by `--config` or `agent.config_file`; four environment
variables. A file named on the command line replaces the other options.
**The host writes the command line**, so a gated agent ignores
`agent.debug_console` and `agent.policy_file`. Native.

### 9.4 Init data (`initdata.rs`)

Scans `/dev/vd*` and `/dev/sd*` for a magic number, unpacks gzip,
parses TOML, hashes it, and writes configuration for the guest
components. Native files, but it needs gzip, TOML and SHA-256, 384 and
512. `ledger/src/sha256.rt` covers only SHA-256.

### 9.5 Guest components (`main.rs`, `guest_extension_image.rs`, `confidential_data_hub/`)

Starts up to three programs (attestation agent, confidential data hub,
API server) if they are in the image, from a built-in plan or an
extension's manifest, and waits for their sockets. Then it is a ttrpc
client of the data hub for four services: unseal, secure mount, get
resource, pull image. F1; native.

### 9.6 Tracing (`tracer.rs`, `vsock-exporter/`)

OpenTelemetry spans as length-prefixed JSON over vsock. Off unless
`agent.trace` is set; the baseline configuration leaves it off.

### 9.7 Memory agent (`src/libs/mem-agent`)

Reclaims and compacts guest memory on a timer, through cgroup, `/proc`
and debugfs files, and starts a shell to trigger compaction. Off unless
`agent.mem_agent_enable` is set; off in the baseline configuration. Its
two rpcs are outside the freeze.

## 10. The Yakuza gates

| Gate | File | What it does |
|---|---|---|
| Verdict | `verdict_gate.rs` | Wraps every AgentService method. Starts `/usr/bin/yakuza-verdictd` on a socket pair with an empty environment and every other descriptor closed on exec. One question at a time: 4 bytes out, 2 back, 5 seconds. Any fault drops the channel for good and denies everything. SetPolicy and unknown methods are denied without asking |
| Policy | `policy.rs`, `src/agent/policy/src/policy.rs` | Judges the request's content in Rego, with the `regorus` crate. Four requests change policy state (CreateContainer, CreateSandbox, ExecProcess, RemoveContainer): the change is applied only after the request succeeds, and a failure to apply it aborts the agent |
| Admission | `yakuza_admission.rs`, `src/libs/yakuza-deploy` | CreateContainer only. Checks the owner's ed25519 signature of the deploy, that the image is one it names, and that the whole sandbox runs one deploy |
| Links | `jail:confine.rs` | §5.2 |

Order for CreateContainer: verdict, policy, admission, work, policy
state. ReadStdout and ReadStderr ask the policy after reading (§2.2).

The shipped content rules are `src/yakuza/policy/agent-policy.rego`
(494 lines), held by the 10 tests in `verdict_gate/rules_tests.rs`.

Needs: F1 (v1 `spawn` cannot hand `verdictd` its channel); native. The
Rego engine and ed25519 have no Rattle counterpart in the tree.

**Finding, for the parity run:** the shipped list refuses ExecProcess,
and baseline suite steps 6 and 7 both run `docker exec` in the guest
(`tests/baseline/baseline_suite.sh`, lines 153 and 162). Read that way,
a guest image with the shipped policy cannot pass the suite as it is
frozen, which is also Phase 6's second success criterion.

## 11. Programs the agent starts

Nine `Command::new` sites outside test code in the agent crates:

| Site | Program | Streams |
|---|---|---|
| `jail:container.rs:1177` | itself, `init` | container's own, plus 3–5 more descriptors |
| `namespace.rs:44` | itself, `pause` | one pipe out |
| `verdict_gate.rs:204` | `yakuza-verdictd` | socket pair in and out |
| `main.rs:851` | guest components | inherited |
| `rpc.rs:1405`, `:1441` | `iptables-save`, `-restore` | output; input and output |
| `rpc.rs:2655` | `modprobe` | output |
| `storage/block_handler.rs:151` | `mkfs.ext4` | output |
| `console.rs:264` | a shell | the console |

Hooks (§4.5) and one shell in the memory agent are outside these
crates. There are also three `fork` calls: `jail:container.rs:383`,
`jail:envd.rs:101` and `console.rs:254`. Every one of these needs F1.

## 12. Raw kernel calls, counted

Outside test code, in the two main crates: 8 `unshare`, 6 `setns`,
5 raw `syscall`, 6 `ioctl`, 2 `openpty`, 3 `fork`, 7 `kill`. The five raw
calls are `close_range`, `pidfd_open`, `pidfd_send_signal`, `open_tree`
and `move_mount`.

## 13. What the frozen suite does not show

The suite (`tests/parity/baseline-manifest.txt`, 13 steps) creates,
starts, execs into, stops and deletes one Alpine container. By reading
the code and default configuration, it does not reach: seccomp (§4.6),
PID 1 mode (§3.4), passfd mode (§3.2), tracing, the memory agent, guest
pull, dm-verity, CDI and VFIO, or any refusal by the gates. Step 10,
the SetPolicy check, is a skip on the stock image. Which of the 39
frozen methods the suite reaches was **not traced**. Passing it is
necessary and far from enough; the plan gives the rest its own evidence.

## 14. The boundary, need by need

### 14.1 Already in v1

Of 29 calls, this phase uses nine: `wait`, `mount`, `umount`, `setns`,
`setsid`, `netns_persist`, `close`, `pidfd_signal`, plus `version`.
`spawn` suits only a program that needs no streams, and no site in §11
is one. `confine_and_exec`, the three core-scheduling calls, the four
memory calls, the nine KVM calls and the two descriptor-passing calls
have no consumer here.

(phase-16-inventory §10 says 28 calls. The file has 29; `setsid` came
with 16-09. `src/yakuza/ffi/README.md` still says the boundary is not
frozen. Both are stale, and neither is changed here.)

### 14.2 New foreign calls

"Confirmed" means the pinned release is recorded as lacking it: G1 in
phase-16-plan §7 (no process start, no `unshare`, only six fixed
ioctls), or the `prctl` subset in §1.1 (name, dumpable, no-new-privs).
"Presumed" means §1.1 does not name it and it is unlikely to be there;
18-02 confirms it. Names are working names.

| Id | Operation | Used by | Status |
|---|---|---|---|
| F1 | Start a program with stated descriptors, environment and directory, everything else closed, in a new session if asked, in a given or new PID namespace; default signal handling restored | §11, §4, §6, §10 | confirmed |
| F2 | Reap any finished child without blocking: pid and exit structure | §3.3, §6 | presumed |
| F3 | `unshare` named namespaces in the caller | §4, §5.3, §6 | confirmed |
| F4 | Become a child subreaper | §3.3 | confirmed |
| F5 | Take an identity: gid, groups, uid and the five capability sets, as one call | §4, §6 | confirmed for the `prctl` parts |
| F6 | Load a seccomp filter given as bytes | §4 | presumed |
| F7 | Replace the caller with a program, by path or descriptor | §4 | confirmed |
| F8 | Switch root: `pivot_root`, and `chroot` for an initramfs | §4, §6 | presumed |
| F9 | Set the hostname | §3.4, §4, §6 | presumed |
| F10 | Mount an overlay with long options through the newer mount calls | §5.3 | presumed |
| F11 | Copy a mount tree out of one namespace and attach it in another | §5.3 | presumed |
| F12 | Terminal: open a pair, set its size, make it controlling | §2.2, §3.4, §4 | confirmed |
| F13 | Credit entropy and reseed the kernel's generator | §2.4 | confirmed |
| F14 | `swapon` | §2.4 | presumed |
| F15 | Flush and power off | §3.4 | presumed |
| F16 | Set a resource limit | §4 | presumed |

Sixteen deltas: seven confirmed, nine presumed. Left out on purpose:
the device-mapper ioctls (§5.3), because the feature is off by default.
phase-16-plan §6 says any added call raises the boundary version and
re-opens parity for every consumer, so these make **boundary v2**. The
18-02 capability check found one more delta — C5's block-SIGCHLD,
filed with 16-10 in phase-16-plan §4 — so boundary v2 is the 29 v1
calls plus 17 new ones (F1–F16 and `yakuza_ffi_block_sigchld`, 46 in
total).

### 14.3 To check against the pinned library — settled by 18-02 (2027-01-02)

The check is the Rattle program `src/yakuza/agent_caps`
(`toolchain/test-agent-caps.sh`, wired into the `rattle` job of the
Yakuza CI gate). It calls each capability that the pinned release
exposes against the running kernel and prints one TAP line per
capability; the run's output is recorded in STATE.md. Nine capabilities
are fully native; C5 is partial.

| Id | Calls | If missing | Result (18-02) |
|---|---|---|---|
| C1 | `mknod`, `mkfifo` | a delta | **native**: `mknod`, `mknodat`; `mkfifo` is `mknod` with `S_IFIFO` (the check creates both FIFO and regular file and reads the mode back) |
| C2 | `chown` family, `setxattr` | a delta | **native**: `chown`, `lchown`, `fchown`, `fchownat`; `setxattr`, `lsetxattr`, `fsetxattr` (xattr test skips only on a filesystem's EOPNOTSUPP) |
| C3 | `statfs` | a delta | **native**: `statfs`, `fstatfs` |
| C4 | `chdir`, `fchdir`, `getcwd`, `umask` | fold into F1, F7, F8 | **native**: all four |
| C5 | Blocking SIGCHLD for `signalfd` | a delta; reaping depends on it | **partial**: `signalfd4` is public and handled in the check; blocking SIGCHLD is not public (`std::signal::Signal` has no SIGCHLD; `rt_sigprocmask_block` is `pub(crate)`) → **delta `yakuza_ffi_block_sigchld` filed in 16-10** |
| C6 | `F_SETPIPE_SZ` | ignore the option by name | **native**: `fcntl_setpipe_sz` and `fcntl_getpipe_sz` exist; the fallback is not needed |
| C7 | Setting the clock (§1.1 says only "clocks") | a delta | **native**: `clock_settime`, `settimeofday`, `clock_adjtime` (checked with refusable arguments so no clock is changed) |
| C8 | Binding a socket to raw address bytes (netlink, vsock) | a delta | **native**: `socket` and `bind` with `sockaddr` bytes |
| C9 | Handle-relative create, link, rename, remove and `O_PATH` opens | a delta; the link rule depends on it | **native**: `openat` (including `O_PATH`), `openat2`, `linkat`, `renameat`, `renameat2`, `fchmodat`, `symlinkat`, `unlinkat` |
| C10 | That a Rattle program has one thread until it starts another | the container child needs a different shape: `setns` into a user namespace needs a single thread | **native**: `/proc/self/status` holds the baseline before spawn, reads exactly one more while a spawned thread is held at a barrier, and returns to the baseline after join (on a native runner the baseline is 1; the log records it) |

## 15. Who else uses these crates

- `src/tools/genpolicy` depends on `kata-agent-policy`. That crate
  outlives the agent.
- `src/libs/yakuza-deploy` is shared with the host gate in runtime-rs.
- `src/tools/agent-ctl` is a client of the protocol, not of the crates.
  It is the ready-made driver for comparing two agents.
- `ci/check_agent_policy_coverage.sh` reads `rpc.rs` by name;
  `.github/workflows/yakuza-agent-gate.yaml` runs the crate's tests
  three times; `build-checks.yaml`, `tools/osbuilder` and
  `tools/packaging` build it. All change when it goes.
- `tools/osbuilder/rootfs-builder/rootfs.sh` already takes a ready
  binary through `AGENT_SOURCE_BIN`, strips it, and looks inside it for
  the text `/usr/bin/yakuza-verdictd`.

## 16. Findings for the plan

1. v1 cannot start a container or a helper with streams (§4.3).
2. Sixteen new calls mean boundary v2, which re-opens the parity of
   Phases 16 and 17 under their own rule (§14.2).
3. Descriptor passing is not needed (§3.2).
4. The Rego engine and ed25519 are the two pieces with no Rattle
   counterpart (§10).
5. The shipped policy and the frozen suite cannot both hold for one
   image (§10).
6. The suite leaves the most security-sensitive code unexercised (§13).
7. Rattle targets x86-64 only, and needs AVX2 (`src/yakuza/README.md`).
   The agent also builds for other processors. The host in the W3-prep
   record (`STATE.md`) has no AVX2, and a guest's processor is the
   host's by default (`cmdline_generator.rs:409`). A Rattle agent is
   expected to die there. Nobody has tried it.
