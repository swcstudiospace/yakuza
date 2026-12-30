# Phase 17 inventory: the replacement surface, made exhaustive (unit 17-01)

Status: unit 17-01 of the Phase 17 plan (`.planning/phase-17-plan.md`
§5). Docs and data only — no code is written by this unit. Written
against the tree on main at `3b5db68d` (the W5 plan merge), the pinned
Rattle release (`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), the Phase 16 plan and the
landed FFI list (`src/yakuza/ffi_shim/FFI-LIST.txt`, 20 calls). Every
fact below names the artefact it was read from. Where the tree
contradicts the Phase 17 plan's §1 sketch, the tree wins and the
contradiction is recorded as a finding (§19).

## 1. Registration verification (plan §1, first obligation)

The D-C registration (programme record `DC-SWITCH.md`, steps 5–6)
points both consumers at the runtime-rs binary, verified from that
artefact:

- containerd: drop-in `/etc/containerd/conf.d/kata.toml` registers
  runtime `kata`, `runtime_type = "io.containerd.kata.v2"`,
  `runtime_path = "/opt/kata-4.5.0/runtime-rs/bin/containerd-shim-kata-v2"`,
  `ConfigPath = "/opt/kata-4.5.0/share/defaults/kata-containers/runtime-rs/configuration-qemu-runtime-rs.toml"`.
- Docker: runtime `kata` registered at the same binary (DC-SWITCH
  step 6).

**Finding 1.1 — the Go tree is not on the baseline path.** No part of
the registration names `src/runtime` (the Go runtime) or any Go-built
binary; both registrations name the runtime-rs shim and the runtime-rs
configuration. The replacement target is therefore exactly
`src/runtime-rs`, as the plan assumed — now verified, not assumed.

**Finding 1.2 — the tree carries more than the plan's §1 named.** The
runtime-rs workspace (`src/runtime-rs/Cargo.toml`, two `[[bin]]`
targets: `containerd-shim-kata-v2`, `shim-ctl`) holds eight crates —
`shim`, `shim-ctl`, `service`, `runtimes` (with `common`,
`virt_container`, `linux_container`, `wasm_container`), `persist`,
`agent`, `hypervisor`, `resource` — 222 `.rs` files, ~74.5k lines. The
plan's §1 did not name the **`resource` crate** (85 files: rootfs,
volumes, network, cgroups, share-fs, cpu/mem) or the **`shim-ctl`**
binary. Both are in the replacement surface: §13 (resource) and §4.3
(shim-ctl) inventory them. The `hypervisor` crate is inventoried only
as the §11 seam's far side, per the plan.

## 2. The shim binary and its process shapes

Crate `shim` (`src/runtime-rs/crates/shim`), binary
`containerd-shim-kata-v2` (`crates/shim/src/bin/main.rs`). Actions are
selected by the first positional argument after go-flag-compatible
flag parsing (`go_flag` crate; flags `-address`, `-bundle`, `-debug`,
`-id`, `-namespace`, `-publish-binary`, `-help`, `-version`, `-info`;
`crates/shim/src/args.rs`: `id`, `namespace`, `publish_binary` are
mandatory for Start/Run/Delete; `address` defaults to `containerd`'s
publisher binary name handling in `Args::validate`).

Before any action runs, `main.rs` puts the process in its own mount
namespace: `sched::unshare(CLONE_NEWNS)` then makes `/` recursively
slave (`mount` with `MS_SLAVE | MS_REC`) so the daemon's mounts never
propagate back to the host's peer group. This is the shim's own
outward call, counted in §14.

- **Start** (`shim_start.rs`): validates args; `start_new_shim` creates
  the daemon's unix listener itself (or finds the socket already
  bound), writes the socket address into the bundle (`write_address`)
  and to **stdout — the only thing containerd reads from the Start
  process** — and spawns the daemon by **re-executing its own binary**
  (`std::process::Command` on `current_exe`, Run arguments) with the
  listener's descriptor passed by inheritance, its number published
  in the environment variable `ENV_KATA_RUNTIME_BIND_FD`
  (`kata_types::shim::ENV_KATA_RUNTIME_BIND_FD`). Start then exits.
  Replacement shape per plan §2: the layer's spawn operation performs
  the exec; the descriptor crosses as a handle, never a code pointer.
- **Run** (`shim_run.rs`): the daemon. `get_server_fd` reads
  `ENV_KATA_RUNTIME_BIND_FD`, parses the descriptor number, sets
  close-on-exec on it, and builds the containerd-shim `ShimServer`
  over it, serving §3's two ttrpc services plus the events forwarder
  (§5) until Shutdown or death. If the variable is absent the daemon
  binds the socket path itself (`socket_path`). Socket-file hygiene:
  the daemon removes its socket file on exit only if the file's
  identity (device+inode, `file_id`) is unchanged since bind
  (`remove_socket_if_unchanged`) — a replacement daemon's socket is
  never deleted by a dying predecessor. This behaviour is contract,
  and 17-02's fixtures must cover it.
- **Delete** (`shim_delete.rs`): `enter_bundle_dir`, then `do_cleanup`
  builds a `RuntimeHandlerManager` with no daemon state and calls its
  `cleanup` path, which reads only the persisted state (§9) — the
  manager's `cleanup` loads `persist::from_disk::<SandboxState>` and
  the bootstrap state, stops the VMM through the recorded identity
  (§11.3), and releases resources. Delete constructs the full manager
  in-process: no replacement behaviour may live only in daemon memory
  (plan §1.1), and this inventory confirms none does — every input to
  cleanup is the persisted state plus the configuration reloaded from
  the path recorded in that state (`cleanup_config` in
  `runtimes/src/manager.rs`: a state saved before the path was
  recorded falls back to the default configuration; a configuration
  that no longer loads does not block cleanup, because the persisted
  state alone is enough to stop the VMM).
- **Version / Info**: `Version` prints the crate version; `Info`
  marshals `containerd_shim_protos::types::introspection::RuntimeInfo`
  (with `RuntimeVersion`) as protobuf to stdout. Callers parse both;
  they are surface.

Named small files, with their replacement dispositions:

- `config.rs` (+ `config.rs.in`): the shim-side entry to configuration
  loading; the actual parse is `runtimes/common/src/config.rs` over
  `kata_types::config::TomlConfig` (§10).
- `core_sched.rs`: core-scheduling cookies via `prctl(PR_SCHED_CORE)`
  (`core_sched_create`, `core_sched_share_from`), used at daemon start
  so the daemon and its children share a core-scheduling domain.
  Counted as an outward call in §14 (delta D3).
- `logger.rs`: `slog` structured logging to the shim's log path (the
  containerd shim log pipe), level from `-debug`. Shell concern in
  the replacement; no decisions live in it.
- `panic_hook.rs`: installs a hook that logs the panic. **Replacement
  contract (plan §8 obligation, stated here):** the proved core does
  not panic and the shell returns errors, so the hook's *contract* —
  (a) the failure is recorded in the daemon's log with its identity,
  (b) the persisted state is left in a shape Delete can clean up
  (guaranteed structurally: state is rewritten atomically on every
  save, §9, never held only in memory), (c) the process exits rather
  than serving on in a half state — is discharged by the shell's
  error path, and 17-02's fixtures include a killed-daemon Delete run
  proving (b) end to end.

## 3. The served protocol surface: every method's path

Transport facts first. The daemon's two ttrpc services are the
`containerd-shim-protos` **0.11.0** crate (repo-root `Cargo.lock`,
checksum `f714d7ff…`), features `async` + `sandbox`
(`crates/service/Cargo.toml`). Both services are macro tables in
`crates/service/src/` (`task_service.rs`, `sandbox_service.rs`): every
method funnels into one `handler_message`, which translates the
protobuf request into the `common` request type
(`crates/runtimes/common/src/types/trans_from_shim.rs`), passes it to
the `RuntimeHandlerManager`, and translates the response back
(`trans_into_shim.rs`). The manager's message loop is
`crates/service/src/manager.rs` (`ServiceManager`): requests arrive on
an mpsc channel (`MESSAGE_BUFFER_SIZE` messages) as
`common::message::Message { action, resp_sender }` values and are
handled **serially**; events (§5) leave through the same loop's
`Action::Event` arm. The manager proper is
`crates/runtimes/src/manager.rs` (`RuntimeHandlerManager`, 2,153
lines): `handler_task_message` / `handler_sandbox_message` perform
first-request initialisation, then `handler_task_request` /
`handler_sandbox_request` dispatch on the request enum to the
per-sandbox `Sandbox` / `ContainerManager` pair (§7).

Two structural facts the replacement must keep:

- **Create is special.** `TaskRequest::CreateContainer` and
  `SandboxRequest::CreateSandbox` are intercepted before the request
  dispatch (both dispatch functions match them as `Unreachable`):
  CreateContainer runs `task_init_runtime_instance` (OCI spec load
  from the bundle, netns determination/creation, bootstrap persist),
  the admission check (§8), `sandbox.start()`, then
  `ContainerManager::create_container`. CreateSandbox runs
  `sandbox_init_runtime_instance` (handler selection and instance
  construction from `SandboxConfig`). A replacement that routes
  create through the ordinary dispatch has changed the architecture.
- **`pids` is lossy today.** `api::PidsRequest` translates to
  `TaskRequest::Pid`, and the response is a `PidsResponse` carrying
  exactly one `ProcessInfo` — the sandbox (shim) pid
  (`trans_into_shim.rs`). The replacement reproduces this; widening it
  would be a behaviour change the suite does not ask for.

### 3.1 Task service — 16 methods

Path notation: service → translation → manager → handler call →
surfaces reached (A = agent client §12, H = hypervisor seam §11,
R = resource crate §13, P = persist §9). All handler calls land on
the `virt_container` implementations in the baseline configuration.

| # | Method (req → resp) | Manager path | Handler call | Surfaces |
|---|---|---|---|---|
| 1 | `state` (StateRequest → StateResponse) | `TaskRequest::StateProcess` | `cm.state_process` | A (process state from guest) |
| 2 | `create` (CreateTaskRequest → CreateTaskResponse) | intercepted (§3) | `cm.create_container` after init + admission + `sandbox.start()` | A, H, R, P |
| 3 | `start` (StartRequest → StartResponse) | `TaskRequest::StartProcess` | `sandbox.rescan_network` (containers only), `cm.start_process`; spawns the exit waiter for exec processes; emits `TaskStart` | A, R |
| 4 | `delete` (DeleteRequest → DeleteResponse) | `TaskRequest::DeleteProcess` | `cm.delete_process`; emits `TaskDelete` for containers | A, H, R, P |
| 5 | `pids` (PidsRequest → PidsResponse) | `TaskRequest::Pid` | `cm.pid` — the lossy single-pid shape above | — |
| 6 | `pause` (PauseRequest → Empty) | `TaskRequest::PauseContainer` | `cm.pause_container` | A, H (`pause_vm` for the sandbox container) |
| 7 | `resume` (ResumeRequest → Empty) | `TaskRequest::ResumeContainer` | `cm.resume_container` | A, H |
| 8 | `kill` (KillRequest → Empty) | `TaskRequest::KillProcess` | `cm.kill_process` | A (`SignalProcess`); H via sandbox stop for the sandbox container |
| 9 | `exec` (ExecProcessRequest → Empty) | `TaskRequest::ExecProcess` | `cm.exec_process` | A |
| 10 | `resize_pty` (ResizePtyRequest → Empty) | `TaskRequest::ResizeProcessPTY` | `cm.resize_process_pty` | A (`TtyWinResize`) |
| 11 | `update` (UpdateTaskRequest → Empty) | `TaskRequest::UpdateContainer` | `cm.update_container` | A, R (cgroup resource update) |
| 12 | `wait` (WaitRequest → WaitResponse) | `TaskRequest::WaitProcess` | `cm.wait_process`; for the sandbox container also `sandbox.wait_exit_published` — the reply must not run ahead of the `TaskExit` event | A |
| 13 | `stats` (StatsRequest → StatsResponse) | `TaskRequest::StatsContainer` | `cm.stats_container` | A (`StatsContainer`), R (cgroup stats) |
| 14 | `connect` (ConnectRequest → ConnectResponse) | `TaskRequest::ConnectContainer` | `cm.connect_container` (the shim pid) | — |
| 15 | `shutdown` (ShutdownRequest → Empty) | `TaskRequest::ShutdownContainer` | `cm.need_shutdown_sandbox` → `sandbox.shutdown` when true | A, H, P |
| 16 | `close_io` (CloseIORequest → Empty) | `TaskRequest::CloseProcessIO` | `cm.close_process_io` | A (`CloseStdin` + stream teardown) |

### 3.2 Sandbox service — 8 methods

| # | Method (req → resp) | Manager path | Handler call | Surfaces |
|---|---|---|---|---|
| 1 | `create_sandbox` (CreateSandboxRequest → CreateSandboxResponse) | intercepted (§3) | `sandbox_init_runtime_instance` | H, R (instance construction) |
| 2 | `start_sandbox` (StartSandboxRequest → StartSandboxResponse{pid, create_time}) | `SandboxRequest::StartSandbox` | **admission `gate.check()` first (§8)**, then `sandbox.start()`; pid returned is the daemon's own pid | A, H, R, P |
| 3 | `platform` (PlatformRequest → PlatformResponse) | `SandboxRequest::Platform` | answered from `std::env::consts` (OS, ARCH) in the manager | — |
| 4 | `stop_sandbox` (StopSandboxRequest → StopSandboxResponse) | `SandboxRequest::StopSandbox` | `sandbox.stop()` | A, H, R, P |
| 5 | `wait_sandbox` (WaitSandboxRequest → WaitSandboxResponse) | `SandboxRequest::WaitSandbox` | `sandbox.wait()` | H (VMM exit) |
| 6 | `sandbox_status` (SandboxStatusRequest → SandboxStatusResponse) | `SandboxRequest::SandboxStatus` | `sandbox.status()` (`exited_at` is always `None` today — recorded as current behaviour) | — |
| 7 | `ping_sandbox` (PingRequest → PingResponse) | `SandboxRequest::Ping` | answered in the manager; no handler call | — |
| 8 | `shutdown_sandbox` (ShutdownSandboxRequest → ShutdownSandboxResponse) | `SandboxRequest::ShutdownSandbox` | `sandbox.shutdown()` | A, H, P |

### 3.3 Error mapping (plan §3.3, inventoried)

Task service (`task_service.rs::task_error_to_ttrpc`, with the two
tests the plan names — `missing_tasks_keep_not_found_status`,
`other_task_errors_keep_generic_status` — present at
`task_service.rs:110,133`): an error chain containing
`RuntimeError::ContainerNotFound`, `ProcessNotFound` or
`ProcessAlreadyTerminated` (the last is what an agent `NOT_FOUND`
becomes) maps to ttrpc status `NOT_FOUND` with the full chain in the
message; **every other error maps to `ttrpc::Error::Others("failed to
handle message …")`** — the generic status, chain carried in text.
Sandbox service: all errors map to `Others("failed to handle sandbox
message …")`, and a response-translation failure maps to
`Others("failed to translate to shim …")`. There is no third shape.
The §3.3 rule for the replacement stands as the plan states it, with
this inventory as its evidence: NOT_FOUND for the three named
not-found kinds, generic-with-chain for everything else, on both
services.

## 4. The management server (plan §1.2 bullet 4, made exhaustive)

### 4.1 Transport and lifecycle

`crates/runtimes/src/shim_mgmt/` (`mod.rs`, `server.rs`,
`handlers.rs`). An HTTP/1 server (hyper `http1`, one tokio task per
connection) on a **unix socket** at
`unix://<sb_storage_path>/<sid>/mgmt.sock` (path built from
`shim_interface::sb_storage_path()` + `SHIM_MGMT_SOCK_NAME`). It is
started by the runtimes manager at sandbox setup
(`runtimes/src/manager.rs:378-384`, `MgmtServer::new` +
`tokio::task::spawn(server.run())`) — i.e. it lives in the daemon,
bound to the sandbox instance (`Arc<dyn Sandbox>`), and dies with it.
Requests are routed by `(method, path)` in `handlers.rs::handler_mux`;
an unmatched route is a plain HTTP 404. This is a third inbound
surface of foreign-controlled bytes (the callers are host-side
tooling with filesystem access to the socket), and per plan §2 its
messages are decided in the proved core like the ttrpc requests;
§6 counts them in the message set.

### 4.2 Operations — the complete set (7 routes, 9 operations)

URL constants are `src/libs/shim-interface/src/shim_mgmt/mod.rs`.

| Route | Method | Handler → Sandbox call | Request body | Response body |
|---|---|---|---|---|
| `/agent-url` | GET | `agent_url_handler` → `sandbox.agent_sock()` | — | agent socket address, plain text |
| `/iptables` | GET | `sandbox.get_iptables(false)` | — | raw bytes (iptables rules) |
| `/iptables` | PUT | `sandbox.set_iptables(false, body)` | raw bytes | raw bytes (as returned by the agent) |
| `/ip6tables` | GET | `sandbox.get_iptables(true)` | — | raw bytes |
| `/ip6tables` | PUT | `sandbox.set_iptables(true, body)` | raw bytes | raw bytes |
| `/direct-volume/stats` | GET | `sandbox.direct_volume_stats(path)`; path from the `DIRECT_VOLUME_PATH_KEY` query key | query string | JSON string produced by the guest agent (`GetVolumeStats`) |
| `/direct-volume/resize` | POST | `sandbox.direct_volume_resize(req)` | JSON `agent::ResizeVolumeRequest` | empty on success |
| `/metrics` | GET | `metrics_url_handler` → `get_shim_metrics()` + `sandbox.agent_metrics()` + `sandbox.hypervisor_metrics()`, concatenated | — | Prometheus text (§15) |
| `/policy` | PUT | `set_agent_policy_handler` → `sandbox.set_policy(body as &str)` | policy text (raw bytes) | empty on success |

Handler error shape: a failed Sandbox call becomes an HTTP 500 with
the error text; a malformed resize JSON or a missing volume-path key
is answered in-handler (400-class response built by the handler, not
a panic). No other routes exist; `handlers.rs` is the whole router.

### 4.3 shim-ctl — a finding, not a client

**Finding 4.1.** The plan (§1.2, §5/17-06) treats `shim-ctl` as a
management-server consumer. The tree says otherwise:
`crates/shim-ctl/src/main.rs` is a 48-line stub that constructs a
`RuntimeHandlerManager` **in-process** with a hardcoded sandbox id
(`"xxx"`), an mpsc channel whose receiver is dropped, and issues one
`TaskRequest::CreateContainer` for a hardcoded `"."` bundle, ignoring
the result. It opens no management socket and speaks no HTTP. The
management server's real consumers are external host tooling (the
routes exist for `kata-runtime`-style direct calls and the runtime's
own operators), not this binary. Consequences, recorded for 17-06:
the removal enumeration names `shim-ctl` as a stub binary whose
removal is trivially safe, and no parity behaviour depends on it.

## 5. Events (outbound only)

`crates/service/src/event.rs`: the daemon is a client of the upper
runtime's event exchange. `new_event_publisher(namespace)` builds a
`RemotePublisher` (`containerd_shim::publisher`) against the address
in the **`TTRPC_ADDRESS`** environment variable; if that variable is
unset it falls back to a `LogForwarder` that only logs events. Events
are `containerd_shim_protos::events::task` protobuf types wrapped in
a Forward request (namespace, topic, protobuf `Any`-style type URL).
The complete envelope set — the `Event` trait implementations in
`crates/runtimes/common/src/message.rs` — is five types, no more
exist in the tree:

| Type | Topic | Type URL | Emitted from |
|---|---|---|---|
| `TaskCreate` | `/tasks/create` | `containerd.events.TaskCreate` | manager, on container create |
| `TaskStart` | `/tasks/start` | `containerd.events.TaskStart` | `handler_task_request`, StartProcess for containers |
| `TaskExit` | `/tasks/exit` | `containerd.events.TaskExit` | the process waiter (`Sandbox::wait_process` path) |
| `TaskDelete` | `/tasks/delete` | `containerd.events.TaskDelete` | `handler_task_request`, DeleteProcess for containers |
| `TaskOOM` | `/tasks/oom` | `containerd.events.TaskOOM` | the agent OOM watcher (`GetOOMEvent` stream, §12) |

Encoding is total (protobuf serialisation of already-typed values);
nothing is decoded on this channel. Ordering fact the replacement
keeps (§3.1 row 12): for the sandbox container, `TaskExit` is
published by the waiter before `wait` replies — `wait_exit_published`
exists precisely to hold the reply until publication.

## 6. The message set and the decoder strategy (plan §3.1)

The full set the proved core must frame and decode totally, counted
from the artefacts above — **not** sized by 24:

| Family | Requests decoded | Responses encoded | Notes |
|---|---|---|---|
| Task ttrpc | 16 (§3.1) | 9 distinct (8 named + shared `Empty`) | request/response types from `containerd-shim-protos` 0.11.0 `api` |
| Sandbox ttrpc | 8 (§3.2) | 8 | `sandbox_api` of the same crate |
| Events | 0 (encode only) | 5 envelopes + the Forward wrapper (§5) | protobuf serialisation |
| Management HTTP | 9 operations (§4.2) | same 9 | bodies: raw bytes ×5 (iptables ×4, policy), JSON ×2 (resize in, stats out), text ×2 (agent-url, metrics) |
| Version/Info | 0 | 2 (`RuntimeInfo`, `RuntimeVersion`, protobuf to stdout) | §2 |

Shared types the decoders must also cover, as they appear inside the
above: `api::Mount`, `api::ProcessInfo`, the OCI spec carried as
protobuf bytes inside `CreateTaskRequest.options`/annotations flow,
`agent::ResizeVolumeRequest` (management resize), and the sandbox
API's `SandboxConfig`-adjacent types. Total distinct message types:
**24 ttrpc requests, 17 ttrpc responses, 5 event envelopes, 9
management operations, 2 introspection types — 57 protocol types**,
plus their nested shared types.

**Decoder strategy — decided: hand-written per message.** 17-01
states it as the plan requires, with the reason on the record: the
Rattle toolchain has no protobuf runtime and no protoc step; code
generated from the `.proto` files at build time would land as
Rust-dialect output whose decisions (field handling, unknown-field
policy, malformed-input behaviour) sit in the *unproved* shell —
exactly backwards for §3.1's totality standard. Hand-written total
decoders in SHIM-PROVED, one per message type, each returning a value
or a named refusal, fuzzed in CI per the Phase 5 standard. The
`containerd-shim-protos` type definitions remain the normative
reference for field numbers and wire types; a field the hand decoder
does not know is skipped as protobuf requires, never an error and
never a trap. This decision is data for 17-02; changing it re-opens
this unit.

## 7. The runtime: manager, handlers, traits

### 7.1 Shape

One daemon serves **one sandbox**. `RuntimeHandlerManager`
(`runtimes/src/manager.rs`) holds `inner: Arc<RwLock<…Inner>>` whose
`runtime_instance: Option<RuntimeInstance>` is built once, on the
first create (§3); `RuntimeInstance` is the pair
`sandbox: Arc<dyn Sandbox>` + `container_manager: Arc<dyn ContainerManager>`
produced by the selected handler's `new_instance`. Requests are
serialised twice over: the `ServiceManager` mpsc loop (§3) and the
manager's own async dispatch onto that single instance. The
replacement keeps this shape (plan §8): proved core single-threaded
per sandbox instance, shell concurrency = threads + epoll, manager
dispatch serialised as today.

### 7.2 The handler trait and the three handlers

`RuntimeHandler` (`runtimes/common/src/runtime_handler.rs`): `init`,
`name`, `new_handler`, `new_instance`, `cleanup`. Registered by
`init_runtime_handlers()` under cargo features:

| Handler | Crate | Lines | Feature | Baseline status |
|---|---|---|---|---|
| `virt_container` | `crates/runtimes/virt_container` | ~9,664 | `virt` (**in default**) | **the baseline's handler** — the only one FND-05 exercises |
| `linux_container` | `crates/runtimes/linux_container` | — | `linux` (not in default) | not built by the baseline configuration |
| `wasm_container` | `crates/runtimes/wasm_container` | — | `wasm` (not in default) | not built by the baseline configuration |

(Features from `crates/runtimes/Cargo.toml`: `default = [cloud-hypervisor,
firecracker, qemu, remote, virt]`; `linux`/`wasm` are opt-in and off
in the packaged configuration.) For 17-03/17-06 this sharpens the
plan's §1.3: linux/wasm are not merely unexercised, they are **not in
the baseline build at all** — their 17-06 removal-by-name is a
feature-and-crate removal, and no parity evidence is owed for them.

### 7.3 The two per-sandbox traits (the handler surface)

`ContainerManager` (`runtimes/common/src/container_manager.rs`), 17
methods: `create_container`, `pause_container`, `resume_container`,
`stats_container`, `update_container`, `connect_container`,
`close_process_io`, `delete_process`, `exec_process`, `kill_process`,
`resize_process_pty`, `start_process`, `state_process`,
`wait_process`, `pid`, `need_shutdown_sandbox`, `is_sandbox_container`.
Every Task method's path terminates here (§3.1).

`Sandbox` (`runtimes/common/src/sandbox.rs`), 22 methods: `start`,
`start_template`, `stop`, `cleanup`, `shutdown`, `status`, `wait`,
`save_state`, `save_container_intents`, `set_iptables`,
`get_iptables`, `direct_volume_stats`, `direct_volume_resize`,
`agent_sock`, `wait_process`, `wait_exit_published`, `rescan_network`,
`agent_metrics`, `hypervisor_metrics`, `set_policy`, plus the
persist `save`/`restore` pair it composes. The Sandbox-service and
management paths terminate here (§3.2, §4.2). The `virt_container`
implementation is `crates/runtimes/virt_container/src/sandbox.rs`
(2,754 lines) + `container_manager/` (`manager.rs`, `container.rs`,
`container_inner.rs`, `process.rs`, `io/`).

### 7.4 The lifecycle state machine's inputs (plan §3.2)

States are currently implicit in the `Container`/`Process` types and
the agent's own state; the transitions the baseline's refusals pin
are, with their code points:

- exec into a created (not started) container → refused
  (manifest step 3; surfaces as the agent's refusal via
  `cm.exec_process` on a container whose process state is Created).
- duplicate create → refused (step 4; the container map in
  `container_manager/manager.rs` — `containers: Arc<RwLock<HashMap<String, Container>>>` — already holds the id).
- delete of a running container → refused (step 8;
  `cm.delete_process` state check).
- run with an unregistered runtime → refused (step 9; at the
  registration layer above the shim — containerd/Docker refuse before
  the shim is invoked; recorded here so 17-02 does not try to own it).
- exec into a stopped container → refused (step 12).

The proved machine of 17-02/17-03 takes these five as its named
negative transitions, plus the positive lifecycle the §3 tables
enumerate (create → start → {exec, pause/resume, kill, update,
resize, stats, wait} → delete; sandbox: create → start → {status,
ping, platform} → stop/wait → shutdown).

## 8. The admission rider (plan §3.5, inventoried in full)

`crates/runtimes/src/admission.rs` (550 lines), behind cargo feature
**`yakuza-admission`** (`crates/runtimes/Cargo.toml`: `dep:yakuza-deploy`,
`tokio/process`, `tokio/time` — **not in the default feature set**;
the baseline build that carries the rider is the yakuza build, and
17-03 must build it the same way). Semantics, from the file:

- **What is admitted:** a deploy named by the pod annotation
  `io.katacontainers.yakuza.deploy` (`src/libs/yakuza-deploy`,
  `DEPLOY_ANNOTATION`), parsed by `yakuza_deploy::Deploy`. The gate
  admits a sandbox only for the images that deploy names.
- **Evidence:** statement files fetched from the chains by a separate
  reader into a fixed host directory; the gate decides by running
  the external verifier binary `admission_verify` (the Phase 10
  proved program, `src/yakuza/admission_verify`) as a subprocess over
  those files. Host paths are **compiled in, not configurable**:
  verifier `/usr/libexec/yakuza/admission_verify`, authority
  `/etc/yakuza/admission/authority`, witnesses
  `/etc/yakuza/admission/witnesses`, statements
  `/var/lib/yakuza/admission` (`solana`, `icp`, optionally `expchain`,
  `bridge`). Every statement file and every directory above it must
  be writable only by root or the shim's user — the gate checks
  ownership/mode and refuses otherwise.
- **Bounds (the stated bound §3.5 protects):** statement freshness
  `MAX_AGE = 300s` (a file older than that counts for nothing — a
  stopped reader closes the gate); verifier answer timeout
  `CHECK_TIMEOUT = 10s`; running-sandbox re-check `CHECK_EVERY = 10s`.
- **Call sites (exactly three):** (1) `handler_sandbox_request`
  StartSandbox — `gate().check()` before `sandbox.start()`;
  (2) `handler_task_message` CreateContainer — `admit_container(id,
  annotations)` before the sandbox starts; (3) the standing watch —
  `RuntimeHandlerManagerInner::guard()` spawns `admission::watch`
  at instance init, which re-checks every `CHECK_EVERY` and calls
  `sandbox.stop()` whenever the deploy is no longer admitted, retrying
  until the stop takes (a revocation is final; a failed stop is
  retried, never dropped).
- **Process surface:** the verifier invocation is a `tokio::process::Command`
  spawn — an outward call, counted in §14 under the listed spawn
  operation. The gate itself does no network or chain I/O.

Phase 10's tests plus this inventory are the rider's evidence base
for 17-06's policy area, per plan §3.7.

## 9. Persistence (plan §3.4) — decision: KEEP the format

`crates/persist` (2 files). Mechanics (`persist/src/lib.rs`):

- One file per sandbox: **`<KATA_PATH>/<sid>/state.json`**
  (`KATA_PATH` from `kata_types::config` — `/run/kata`), directory
  created mode `0o750`, `sid` validated (`verify_id`) and path-joined
  under scope checks (`safe_path::scoped_join`) because root
  recovery trusts this file.
- Format: **JSON, pretty-printed** (`serde_json::to_writer_pretty`).
- Writes are **atomic**: write to a tempfile in the same directory,
  flush, rename over `state.json` (`NamedTempFile::persist`) — a
  crash leaves the old or the new state, never a truncated one.
- API: `to_disk` / `from_disk` / `remove_from_disk` (+ `_in` variants
  taking an explicit root), generic over any serde type.

The persisted type on the baseline path is
`virt_container::sandbox_persist::SandboxState`:
`sandbox_type: String`, `resource: Option<ResourceState>`,
`hypervisor: Option<HypervisorState>`, `vmm_exit_confirmed: bool`,
`config_path: Option<PathBuf>`, `created_netns: Option<String>`,
`bootstrap: bool`, `keep_abnormal: Option<bool>` — plus the
bootstrap save during setup (`manager.rs` `save_bootstrap_state`,
recording the network env before the netns exists) and the
container-intent records the resource manager saves
(`register_container_intents`, §13).

Readers/writers: `virt_container/src/sandbox.rs` saves on lifecycle
progress (`persist::to_disk`, sandbox.rs:2239); the manager loads at
cleanup (`persist::from_disk::<SandboxState>`, manager.rs:449) and
saves the bootstrap state at setup (manager.rs:1363);
`Sandbox::save_state` is the trait entry. Delete (§2) and a restarted
daemon are the readers that matter.

**Decision (the §3.4 decision 17-01 owes): keep the format** — same
file, same JSON shape, same atomic-write discipline. Reason: Delete
and the daemon are separate processes built at separate times; during
the 17-05/17-06 transition a host can hold a state file written by
the Rust build and a Delete from the Rattle build (and vice versa),
and a format only one build can read turns a routine cleanup into a
leaked sandbox. The format carries **no explicit version field
today**; serde's field handling is the compatibility rule (missing
`Option` fields read as `None`). 17-07 freezes it as-is and records
that absence as a known property, not a defect to fix mid-phase.

## 10. Configuration (plan §3.6)

Loading: the daemon resolves the configuration path from the shim's
options (the registration's `ConfigPath`), parses with
`runtimes/common/src/config.rs` (`load_config` / `load_config_from` /
`load_config_with_path`) into `kata_types::config::TomlConfig`
(`src/libs/kata-types`). Behaviour for the replacement to match:

- **Missing fields** take the kata-types serde defaults — the
  packaged file (`src/runtime-rs/config/configuration-qemu-runtime-rs.toml.in`,
  the template of the registered file) is mostly explicit, but a
  field absent from an operator's file silently takes the type's
  default; there is no "required field" failure for the sections
  below.
- **Unknown fields**: the hypervisor and agent config structs carry
  `#[serde(deny_unknown_fields)]` (`kata-types/src/config/hypervisor/mod.rs`,
  `config/agent.rs`, incl. the rate-limiter struct) — an unknown key
  in those sections is a **parse error**, not a warning. A
  replacement that accepts-and-ignores has loosened the contract.
- **A configuration that fails to load** fails sandbox setup (and,
  per §2, does *not* fail Delete's cleanup, which falls back to the
  persisted state alone).

Fields the baseline path actually depends on (from the registered
file + the code that reads them):

- `[hypervisor.qemu]` `path`, `kernel`, `image`, `machine_type`,
  `rootfs_type` (packaged default `erofs`), `vm_rootfs_driver`,
  `shared_fs` (packaged default `virtio-fs`) + `virtio_fs_daemon`,
  `default_vcpus` / `default_maxvcpus` / `default_memory` /
  `default_maxmemory` / `memory_slots`, `kernel_params`, `firmware`,
  `block_device_driver`, `enable_annotations` +
  `valid_hypervisor_paths` (annotation gating), `rootless`,
  `guest_hook_path`, `entropy_source`; `[hypervisor.qemu.factory]`
  `enable_template` (packaged `false`).
- `[agent.kata]` (the `@PROJECT_TYPE@` section) `enable_debug`,
  `enable_tracing`, `kernel_modules`, `debug_console_enabled`,
  `dial_timeout_ms` (default 10), `reconnect_timeout_ms` (default
  3000), `create_container_timeout`, and the mem-agent subsection
  (all packaged off).
- `[runtime]` `name`, `hypervisor_name`, `agent_name`,
  `internetworking_model`, `disable_guest_seccomp` (packaged default
  true), `disable_new_netns`, `sandbox_cgroup_only`,
  `static_sandbox_resource_mgmt`, `enable_tracing` + `otlp_endpoint`,
  `vfio_mode`, `emptydir_mode`, `experimental`, `dan_conf`.

Per plan §3.6 the shell parses this file and hands it to the core as
data; the core reads no files for policy. The admission host paths
(§8) are *not* in this file and cannot be moved into it.

## 11. The hypervisor seam (plan §4) — decision: the plan's default, confirmed

**Decision: 17-01 confirms the plan's default.** The Rust
`hypervisor` crate stays Rust, hosted in a helper process the Rattle
runtime spawns through the Phase 16 layer and drives over a stated
socket protocol. Neither alternative survives this inventory: the
crate is 61 files including four VMM backends (qemu, cloud-hypervisor,
firecracker, dragonball, openvmm, remote) — absorbing its control
surface into the runtime through the layer's KVM operations would
import all of Phase 19 into this phase, and hosting it in the shim's
shell would put the runtime's centre of gravity in the unproved
shell. The inventory found no call pattern that forces either
alternative: every runtime→hypervisor interaction is a method call on
one trait object (below), i.e. already shaped like a protocol.

### 11.1 The seam protocol's input: the Hypervisor trait

`crates/hypervisor/src/lib.rs`, trait `Hypervisor` — the complete
method set the seam protocol must carry (17-04 states the wire form;
this is the operation set it is derived from, and 17-07 freezes it):

`prepare_vm`, `start_vm(timeout)`, `stop_vm`, `wait_vm`,
`pause_vm`, `save_vm`, `resume_vm`, `resize_vcpu`,
`resize_memory`, `add_device`, `remove_device`, `update_device`,
`get_agent_socket`, `disconnect`, `hypervisor_config`,
`network_queue_limit`, `get_thread_ids`, `get_pids`,
`get_vmm_master_tid`, `get_ns_path`, `cleanup`, `check`,
`get_jailer_root`, `save_state`, `capabilities`,
`get_hypervisor_metrics`, `set_capabilities`,
`set_guest_memory_block_size`, `guest_memory_block_size`,
`get_passfd_listener_addr` — plus, called on the concrete
instance/factory side by `virt_container`: `set_rootless_user`,
`tdx_quote_socket_path`, and construction itself (factory
`crates/runtimes/virt_container/src/factory/`, per-hypervisor config
from §10). Device payloads ride as the `hypervisor` crate's
`DeviceType` values; `save_state` returns the `HypervisorState` that
§9 persists.

### 11.2 What the baseline actually calls

From `virt_container/src/sandbox.rs`: `start_vm`, `stop_vm`,
`wait_vm`, `prepare_vm` (via factory/start path), `save_state`,
`get_hypervisor_metrics`, `get_vmm_master_tid`, `hypervisor_config`,
`guest_memory_block_size`, `set_rootless_user`,
`tdx_quote_socket_path`; device add/remove/update from the container
manager's device handling. The seam must carry the full trait
regardless — a subset protocol would silently strand the unlisted
methods — but 17-04's fixtures should be built from this called
subset first.

### 11.3 The VMM process itself

`virt_container` does not spawn QEMU directly: the hypervisor crate
spawns it, and `crates/runtimes/virt_container/src/vmm_process.rs`
tracks the result as a `VmmProcessIdentity` — pid + start-time +
cmdline identity read from `/proc/<pid>/stat`, captured so a later
process (Delete, a restarted daemon) can signal **only the process
it means**: it opens a pidfd (`SYS_pidfd_open` via raw syscall),
verifies the identity still matches, and signals through
`SYS_pidfd_send_signal`. It refuses to signal the shim's own process
or a mismatched identity (tests: `refuses_shim_process_and_thread_identities`,
`never_signals_the_shim_process`, `recovered_identity_stops_only_the_matching_process`).
In the replacement this identity tracking is runtime-core state
(it is what §9's `vmm_exit_confirmed` and cleanup rely on), the
spawn is the layer's listed spawn (performed by the seam helper for
the VMM itself), and the signal operation is **not on the FFI list**
— delta D2, §14.

## 12. The agent seam (plan §4) — the frozen subset

Transport: the runtime-side client is `crates/agent` — `KataAgent`
(`crates/agent/src/kata/agent.rs`) over ttrpc, on sockets from
`crates/agent/src/sock/` (`vsock.rs` — `AF_VSOCK` with a
`sockaddr_vm`; `hybrid_vsock.rs`; `remote.rs`), plus
`log_forwarder.rs` (the guest log stream). Per plan §4 and
phase-16-plan G5 this needs no helper: the socket is native, the
address marshalling is proved byte work, and fd passing for stdio
rides the layer's send-fds/receive-fds where descriptors cross (§14).

The protocol is `src/libs/protocols/protos/agent.proto`: service
`AgentService`, **42 rpcs**, plus service `Health` in
`health.proto` (`Check`, `Version`). The runtime's client implements
a subset — **the implemented subset is the runtime's callable
surface, and it is the subset 17-07 freezes for Phase 18**:

**Implemented (37 Agent + 2 Health):** CreateContainer,
StartContainer, RemoveContainer, ExecProcess, SignalProcess,
WaitProcess, UpdateContainer, StatsContainer, PauseContainer,
ResumeContainer, WriteStdin, ReadStdout, ReadStderr, CloseStdin,
TtyWinResize, UpdateInterface, UpdateRoutes, ListInterfaces,
ListRoutes, AddARPNeighbors, GetIPTables, SetIPTables, GetMetrics,
CreateSandbox, DestroySandbox, OnlineCPUMem, ReseedRandomDev,
GetGuestDetails, SetGuestDateTime, CopyFile, GetOOMEvent, AddSwap,
AddSwapPath, GetVolumeStats, ResizeVolume, SetPolicy,
GetDiagnosticData; Health: Check, Version. (Client macro table:
`crates/agent/src/kata/agent.rs::impl_agent!` /
`impl_health_service!`. Timeouts: per-call ttrpc context from the
agent config; `WaitProcess`, `WriteStdin`, `ReadStdout`,
`GetOOMEvent` carry an explicit no-timeout override in the table.)

**In the protocol, not implemented by the runtime client (5):**
UpdateEphemeralMounts, RemoveStaleVirtiofsShareMounts,
MemAgentMemcgSet, MemAgentCompactSet, MemHotplugByProbe. The guest
agent may serve them; the runtime never calls them. Phase 18 may not
infer a runtime dependency on them from the protocol alone.

Client behaviour Phase 18 must keep answering (plan §7): the request
translations in `crates/agent/src/kata/trans.rs` (the client's own
types ↔ the wire types, including the stats type family), the
connection/reconnection behaviour driven by the §10 agent timeouts,
the OOM event watch behind `TaskOOM` (§5), and the log forwarder's
stream. Error expectation of record: an agent `NOT_FOUND` on a
process surfaces to the Task service as `ProcessAlreadyTerminated`
(§3.3).

**fd passing, stated precisely (plan §8 G4 obligation):** on the
runtime side there is **no** passfd mechanism in `crates/agent` —
guest stdio crosses as ttrpc stream data (`WriteStdin`/`ReadStdout`/
`ReadStderr`), and console descriptors are the agent's own guest-side
concern (Phase 18's `passfd_io`, inventoried by phase-16-plan
§1.2(d)). The only `SCM_RIGHTS` sends in the whole runtime-rs tree
are two `sendmsg` sites in the hypervisor crate's QMP client
(`crates/hypervisor/src/qemu/qmp.rs:990,1021`, passing descriptors to
QEMU) — inside the §11 seam, not the agent seam. The layer's
send-fds/receive-fds operations therefore have **no Phase 17
consumer outside the seam helper**; if the helper stays Rust they
have no Phase 17 consumer at all, and 17-04's record should say so.

## 13. The resource crate (plan §1.3's unnamed surface)

`crates/resource` (85 files) is the runtime's hands: everything the
handlers do to the host that is neither hypervisor nor agent.
`ResourceManager` (`crates/resource/src/manager.rs` +
`manager_inner.rs`) is constructed per sandbox and offers:
`prepare_before_start_vm`, `create_network`, `attach_network`,
`network_pending_attach`, `setup_after_start_vm`,
`rescan_found_interfaces`, `apply_rescanned_network`,
`get_storage_for_sandbox`, `handler_rootfs`, `handler_volumes`,
`handler_devices`, `register_container_intents` /
`container_intents_saved` (the §9 intent records),
`update_linux_resource`, `cleanup`, `kill_sandbox_processes`,
`direct_volume_guest_path`, `get_device_manager`, and its own
persist `save`/`restore` (`resource_persist.rs` → `ResourceState`,
the §9 embedded state). Sub-areas:

- **rootfs** (`rootfs/`): erofs (the packaged default), nydus,
  block-device rootfs assembly — mount work.
- **volume** (`volume/`): shared-fs volumes, block emptydir,
  hugepages, direct volumes (the §4.2 stats/resize targets).
- **share_fs** (`share_fs/`): virtio-fs (standalone daemon spawn),
  nydus daemon, share mounts — mount work + helper spawns (§14).
- **network** (`network/`): netns-attached networking — models
  `tcfilter` (the packaged default family), `macvtap`, `none`,
  `l3forwarding`; DAN (directly attachable network) config;
  endpoints; netlink via `rtnetlink` (native socket + byte work,
  phase-16-plan §1.2(e)); network state is part of `ResourceState`.
- **cgroups** (`cgroups/`): sandbox/container cgroup creation,
  resource limits, stats — filesystem writes under the cgroupfs
  (native file I/O) plus placement at spawn (§14).
- **cpu_mem** (`cpu_mem/`): initial sizing (the §10 static-resource
  arithmetic), swap setup (helper spawns).

Disposition for the replacement: the resource manager's *decisions*
(what to mount, which model, what limits) are runtime-core logic in
17-03; its *acts* cross the layer per §14 — and §14's delta D1 exists
precisely because those acts include mounts the current FFI list
does not carry.

## 14. Outward calls vs the FFI list, and the delta (plan §4 obligation)

Method: every outward act found in §§2–13 was checked against
`src/yakuza/ffi_shim/FFI-LIST.txt` (20 calls: `version`, `spawn`,
`confine_and_exec`, `wait`, `close`, `mmap_anon`, `mmap_file`,
`munmap`, `mprotect`, `kvm_open`, `kvm_api_version`,
`kvm_create_vm`, `kvm_create_vcpu`, `kvm_set_memory_region`,
`kvm_run`, `kvm_irq_line`, `kvm_ioeventfd`, `kvm_irqfd`,
`send_fds`, `recv_fds`) and against phase-16-plan §1.1's native set.

**Covered, with their Phase 17 consumers:**

- `spawn` — the daemon's self-exec at Start (§2); the admission
  verifier (§8); virtiofsd and the nydus daemon (`resource/share_fs`);
  `unshare(1)` invoked as a helper by two share-fs paths to obtain a
  private mount namespace (`share_virtio_fs_nydus.rs:286`,
  `virtio_fs_share_mount.rs:295` — recorded as spawn consumers, not
  as a namespace operation); swap and port-forwarding helpers
  (`resource`); the VMM and the §11 seam helper (spawned by the
  runtime; the VMM's own spawn is performed inside the helper).
  51 `Command::new` sites exist across runtime-rs; the ones outside
  the hypervisor crate are these.
- `wait` / `close` — the same consumers' handles; the exit status is
  read losslessly per phase-16-plan §1.2(a) (the VMM identity path,
  §11.3, depends on it).
- `confine_and_exec` — container-start confinement belongs to the
  guest-side container work (Phase 18); Phase 17 itself confines
  only via spawn placement (cgroup placement for the VMM/helper is a
  spawn parameter).
- `mmap_*` / `munmap` / `mprotect` — no consumer in the shim or
  runtime crates; consumers exist only inside the hypervisor crate
  (guest memory), i.e. inside the §11 seam helper, which stays Rust.
  No Phase 17 delta.
- `kvm_*` (8 calls) — likewise seam-internal only: nothing in
  `shim`, `service`, `runtimes` or `resource` opens `/dev/kvm` (the
  one textual reference outside the hypervisor crate is a comment in
  `manager.rs` about device authorisation for rootless mode). No
  Phase 17 delta; Phase 19 inherits the list as-is.
- `send_fds` / `recv_fds` — QMP only, seam-internal (§12). No delta.
- Native (no FFI, per phase-16-plan §1.1) — unix/TCP/vsock sockets
  (ttrpc servers, events publisher, agent transport, management
  server), netlink sockets + message byte work (§13), cgroupfs and
  `/proc` file I/O (including `shim_metrics`' procfs reads, §15),
  pipes for container stdio plumbing, epoll/threads.

**The delta — calls the list lacks, filed as Phase 16 units.** Per
plan §4 these are filed, never built in this phase; the affected
Phase 17 build units wait for the Phase 16 units that carry them.

- **D1 → filed as Phase 16 unit 16-07 (mount operations for resource
  management).** The runtime mounts and unmounts in its own process,
  outside any container confinement: ~100 `nix::mount` call sites
  across `resource` (rootfs assembly, share-fs mounts, volume mounts,
  hugepages, sandbox bind mounts, network restore) and
  `virt_container/src/factory/template.rs`, plus the shim binary's
  own startup mount (`MS_SLAVE|MS_REC` on `/`, §2) and the bind-mount
  that persists a named netns (`netns-rs`, used at manager.rs:269,699
  for sandbox netns creation). `confine_and_exec` does not cover
  these: they are not the confinement set of a container start, they
  are the runtime's own resource acts, interleaved with its decisions.
  The unit is asked to provide mount/umount (and the netns
  create/persist pair) as named layer operations with the Phase 16
  error model, or to record a decision that they belong to a stated
  unproved resource shell — either way the decision is Phase 16's to
  record and Phase 17 waits for it. **Blocks:** 17-03 (resource
  decisions cannot be wired to acts), parts of 17-05.
- **D2 → filed as Phase 16 unit 16-08 (signal a process by pidfd).**
  `vmm_process.rs` signals the VMM via raw
  `libc::syscall(SYS_pidfd_send_signal)` (§11.3). `pidfd_open` is
  native (phase-16-plan §1.1) but no listed operation sends a signal
  through the handle, and the layer's `wait`/`close` do not subsume
  it — the runtime must be able to *stop* what it spawned, with the
  identity check the current code performs. Asked as one named
  operation (`pidfd_send_signal` semantics: signal number in, lossless
  error out). **Blocks:** 17-03 (sandbox stop/shutdown/cleanup
  paths), 17-05.
- **D3 → filed as Phase 16 unit 16-09 (core-scheduling prctl, or a
  native-set extension).** `core_sched.rs` uses
  `prctl(PR_SCHED_CORE, …)` (create/share cookie) at daemon start.
  The pinned native set's prctl subset (phase-16-plan §1.1) covers
  name/dumpable/no-new-privs only. Small, but unlisted is unlisted:
  asked as either a one-operation FFI addition or a recorded
  extension of the native prctl subset. **Blocks:** 17-02 (daemon
  start fidelity only — the shim serves without it, in a different
  scheduling domain; recorded here so the difference is a decision,
  not a drift).

**Checked, no delta:** `madvise` (phase-16-plan §1.2(b)'s "where the
tree uses it") — no consumer in the Phase 17 surfaces; its only
runtime-rs appearance is a seccomp table entry inside the
hypervisor crate's dragonball backend (seam-internal, and Phase 20's
concern besides). Tun/tap creation — no `TUNSETIFF` in `resource`;
tap devices are created over netlink. Namespace entry for the
daemon's own netns work — `setns` appears in network restore paths
inside `resource` as part of the netns lifecycle D1 now covers.

## 15. Metrics and tracing — disposition

- **Metrics: CARRIED.** `runtimes/src/shim_metrics.rs` builds the
  shim's Prometheus exposition from procfs (`/proc/self` stat/status/io
  + per-process gauges) on demand; the management `/metrics` route
  (§4.2) concatenates shim metrics + `agent_metrics()` (the agent's
  `GetMetrics`) + `hypervisor_metrics()`. The exposition format and
  the route are contract (host tooling scrapes them); the procfs
  reads are native file I/O. No decisions live here.
- **Tracing: CARRIED as a shell concern.** `runtimes/src/tracer.rs`
  (`KataTracer`, OpenTelemetry, OTLP endpoint from §10 config) plus
  per-request spans, including the detached wait spans and the
  shutdown drain's span export (`finish_shutdown` exports open spans
  before exit — a behaviour, recorded here so the shell keeps it).
  Spans carry no decisions; the proved core is untraced internally,
  and trace context crosses the agent seam only as the current
  client's span naming does (`agent.<method>` spans in
  `crates/agent`).

## 16. Concurrency inventory (plan §8 obligation)

- Daemon threading: tokio multi-thread runtime,
  `TOKIO_RUNTIME_WORKER_THREADS` env, **default 2** (`shim/src/bin/main.rs`).
- Request serialisation: the `ServiceManager` mpsc loop (§3) handles
  one message at a time; the manager dispatches onto a single
  per-sandbox instance behind `Arc<RwLock<…>>`.
- **Shared mutable state that genuinely exists** (recorded per the
  plan, not discovered later): the container map
  (`Arc<RwLock<HashMap<String, Container>>>`); the sandbox interior
  (`Arc<RwLock<SandboxInner>>`); and five single-purpose guard
  mutexes in `virt_container/src/sandbox.rs` — `stopping`,
  `rescan_lock`, `cleanup_steps`, `publishing_exit`, `saving_state`
  (each an `Arc<Mutex<()>>` serialising one multi-step operation),
  plus `vmm_process: Arc<RwLock<Option<VmmProcessIdentity>>>` and
  the message sender (`Arc<Mutex<Sender<Message>>>`). Every one of
  these guards a *sequence*, not a decision: the decisions they
  protect are the §7.4 state machine's. The replacement's shape
  follows: proved core single-threaded per sandbox; the shell
  reproduces the guard discipline around the same five sequences
  (stop, network rescan, cleanup, exit publication, state save) —
  named here so 17-02/17-03 implement guards for exactly these, no
  more, no fewer.

## 17. Inputs from Phases 5–8 (plan §1.4, verified)

The plan says the measured guest image, the verdict gate and the
ledger are inputs the runtime consumes, with call sites to inventory.
Verified by search over `src/runtime-rs`: the only yakuza-specific
code in the tree is the admission rider (§8 — `admission.rs`,
its manager call sites, and the feature wiring in
`runtimes/src/lib.rs`). **There are no verdict-gate or ledger call
sites in runtime-rs**, and the guest image enters only as
configuration (`[hypervisor.qemu] kernel/image`, §10). The
replacement therefore wires exactly one such input — admission —
and 17-06's record must not claim verdict/ledger integration for
this phase. (The guest-side policy refusal, manifest step 10, is the
agent's `SetPolicy` behaviour — Phase 18's surface, reached from the
runtime only through the §4.2 `/policy` route and §12's client.)

## 18. Callback audit (plan §2 obligation)

17-01 was required to find any protocol element that genuinely
requires a callback, or record that none exists. Audit of every
inbound surface in this inventory: argv (§2), the inherited bind
descriptor (§2 — a handle; acquiring it is shell mechanics), ttrpc
request bytes (§3), management HTTP bytes (§4), and nothing else —
the events channel is outbound (§5), the admission verifier is an
outbound spawn (§8), the agent channel is outbound (§12). **No
surface takes a code pointer, registers a callback, or calls back
into foreign code; no element is recorded as unproved on this
account, and the Phase 17 plan needs no amendment before the build
units start.** The §2 fallback (an unproved shim as a whole) remains
what the plan made it: a named decision available if the build
fails, not a finding of this inventory.

## 19. Findings against the plan's §1 sketch (for the 17-07 write-back)

1. The `resource` crate and the `shim-ctl` binary were unnamed in
   §1; both are inventoried here (§1, §13, §4.3). §1's handler and
   surface lists are otherwise exact.
2. `shim-ctl` is a stub, not a management client (§4.3).
3. The linux/wasm handlers are not merely unexercised — they are
   outside the baseline build's default features (§7.2).
4. The admission rider is feature-gated off in the *upstream
   default* feature set; the yakuza build carries it (§8). 17-03
   must not inherit an upstream-default build.
5. The persisted format has no version field (§9) — recorded as a
   property to freeze, not to fix.
6. Three FFI deltas exist (§14); the plan's §4 expectation that the
   inventory might produce some is confirmed, and D1 is material to
   17-03's shape.

## 20. What 17-02 takes from this unit

The shim's working names are settled by 17-02 per the plan; this
inventory fixes its inputs: the §3 method tables and §3.3 error
rules as the fixture list (every method gets a fixture request, its
recorded response, and its event envelopes where §5 applies); the §6
message set and hand-written decoder decision; the §2 process shapes
(Start/Run/Delete/Version/Info, the bind-descriptor contract, the
socket-hygiene rule, the panic-hook contract); the §7.4 refusal set
as the refusal leg; and delta D3 as its only filed dependency.
17-03 additionally waits on D1 and D2 (§14).
