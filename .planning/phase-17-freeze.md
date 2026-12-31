# Phase 17 — downstream freeze (unit 17-07)

Frozen by unit 17-07 on the evidence of units 17-01 to 17-05. The
three contracts below are **v1** of their kind. The re-open rule is
the phase plan's §7: a change to any frozen contract re-opens this
phase's parity for the affected areas, and a change is made by a
Phase 17 unit that amends this file in the same commit — never by
silent drift in a downstream phase.

## 1. The agent-protocol subset — FREEZE v1

Source of record: `.planning/phase-17-inventory.md` §12 (from
`crates/agent/src/kata/agent.rs`, the `impl_agent!` /
`impl_health_service!` macro tables, against
`src/libs/protocols/protos/agent.proto` — 42 Agent rpcs plus Health's
2).

The runtime's callable surface, and the whole of what Phase 18's
guest agent must keep answering:

- **Agent (37):** CreateContainer, StartContainer, RemoveContainer,
  ExecProcess, SignalProcess, WaitProcess, UpdateContainer,
  StatsContainer, PauseContainer, ResumeContainer, WriteStdin,
  ReadStdout, ReadStderr, CloseStdin, TtyWinResize, UpdateInterface,
  UpdateRoutes, ListInterfaces, ListRoutes, AddARPNeighbors,
  GetIPTables, SetIPTables, GetMetrics, CreateSandbox,
  DestroySandbox, OnlineCPUMem, ReseedRandomDev, GetGuestDetails,
  SetGuestDateTime, CopyFile, GetOOMEvent, AddSwap, AddSwapPath,
  GetVolumeStats, ResizeVolume, SetPolicy, GetDiagnosticData.
- **Health (2):** Check, Version.
- **Not in the subset (5):** UpdateEphemeralMounts,
  RemoveStaleVirtiofsShareMounts, MemAgentMemcgSet,
  MemAgentCompactSet, MemHotplugByProbe. The guest agent may serve
  them; the runtime never calls them, and Phase 18 may not infer a
  runtime dependency on them from the protocol alone.

Client behaviour frozen with the subset (plan §7): the request
translations of `crates/agent/src/kata/trans.rs`; the
connection/reconnection behaviour driven by the agent timeouts of
inventory §10 (`WaitProcess`, `WriteStdin`, `ReadStdout`,
`GetOOMEvent` carry the no-timeout override); the OOM event watch
behind `TaskOOM`; the log forwarder's stream. Error expectation of
record: an agent `NOT_FOUND` on a process surfaces to the Task
service as `ProcessAlreadyTerminated` (plan §3.3). fd passing: the
runtime side has none — guest stdio crosses as ttrpc stream data;
the layer's send-fds/receive-fds operations have no Phase 17
consumer outside the seam helper (inventory §12, stated precisely
there).

## 2. The hypervisor seam protocol — FREEZE v1

Source of record: the proved core `//seam` (`src/yakuza/seam/`,
unit 17-04, PR #52), whose operation set is inventory §11.1.

- **Transport:** a unix stream socket between the Rattle runtime
  (client) and the helper process (server). The helper is spawned
  through the Phase 16 layer's spawn; the runtime never forks it.
- **Frame:** a four-byte big-endian payload length (payload capped
  at 4 MiB, the ttrpc maximum), then kind (1 request, 2 response,
  3 event), method (two bytes, big-endian), status (one byte; 0 in
  requests and events), then the body as an exact byte span. A frame
  that does not parse is refused by closing the connection.
- **Methods:** 1 Create (construction; the per-hypervisor config
  rides as the request body span), 2 PrepareVm, 3 StartVm (timeout
  as an eight-byte big-endian body), 4 StopVm, 5 WaitVm, 6 PauseVm,
  7 SaveVm, 8 ResumeVm, 9 ResizeVcpu, 10 ResizeMemory, 11 AddDevice,
  12 RemoveDevice, 13 UpdateDevice (device payloads as
  `DeviceType` byte spans), 14 GetAgentSocket, 15 Disconnect,
  16 HypervisorConfig, 17 NetworkQueueLimit, 18 GetThreadIds,
  19 GetPids, 20 GetVmmMasterTid, 21 GetNsPath, 22 Cleanup,
  23 Check, 24 GetJailerRoot, 25 SaveState (returns the
  `HypervisorState` span §3 persists), 26 Capabilities,
  27 GetHypervisorMetrics, 28 SetCapabilities, 29
  SetGuestMemoryBlockSize, 30 GuestMemoryBlockSize,
  31 GetPassfdListenerAddr, 32 SetRootlessUser,
  33 TdxQuoteSocketPath. Event method 256: VmmExited, body the exit
  status as eight big-endian bytes. A method number the table does
  not name is refused Malformed.
- **Lifecycle:** the core's one `admits` table — Absent, Created,
  Prepared, Running, Paused, Stopped, Failed — decided identically
  by both sides. The protocol is serial: one call in flight.
  Cleanup and Disconnect are idempotent in every state.
- **Status table:** 0 success; 2 VmmFailure, 3 Malformed,
  9 WrongState, 12 Unimplemented, 13 HelperDied, 14 HelperAbsent
  (`src/yakuza/seam/specs/Lib.antt`).
- **Failure modes (fail closed):** no helper → HelperAbsent, nothing
  sent; helper dies mid-lifecycle → HelperDied, the lifecycle stands
  at Failed and admits only Cleanup, Disconnect and Check until a
  fresh Create succeeds against a respawned helper; a response that
  does not answer the call in flight, or a frame that is not the
  protocol's shape → Malformed and Failed.
- **The stand-in:** `//seamd` serves the protocol with canned
  answers today (its socket file is owner-only, 0o600). Phase 19
  replaces the helper behind this protocol: it may keep the
  protocol (and this phase's parity stands) or change it (and
  parity re-opens for the affected areas). It may not reach around
  the seam into the runtime (plan §7). The only `SCM_RIGHTS` sends
  in the baseline tree are inside the seam (the hypervisor crate's
  QMP client, inventory §12) — fd passing, where Phase 19 needs it,
  is the helper's internal affair or a protocol change under the
  re-open rule.

## 3. The persisted state format — FREEZE v1

Source of record: inventory §9 and plan §3.4; the format is KEPT
from the baseline, unchanged.

- **Path and write shape:** `<KATA_PATH>/<sid>/state.json`, written
  atomically (tempfile plus rename), directory mode 0o750.
- **Encoding:** the baseline writer's pretty JSON, field order as
  inventoried in §9. `resource` and `hypervisor` are sub-records
  owned by the resource manager and the seam helper respectively
  and carried by the runtime core as exact recorded spans.
- **Compatibility rule (serde's, as the proved codec implements
  it):** missing `Option` fields read as absent; duplicate known
  fields, wrong types and trailing bytes are refused; nesting is
  bounded (fuel 64 in the runtime core's codec).
- **Version field:** there is none — recorded at 17-01 and kept as
  a fact of v1. Any future versioning is a format change under the
  re-open rule, not an addition slipped into an unversioned file.
- The shim core's compact bootstrap record decodes under the same
  codec (pinned by test in 17-03): one format, two cores.

## 4. What stands behind this freeze

Units 17-01 (inventory, PR #40), 17-02 (the shim, PR #41), 17-03
(the runtime core, PR #42), 17-04 (the seam, PR #52, merged
1948a5e55) and 17-05 (structural end-to-end, PR #55, merged
319b50414) are landed. The 28 `//shim:shim.tests` theorem
obligations carried as debt past PR #41's waiver merge, and the
`//runtime` proof leg owed to CI past PR #42's, were discharged by
PR #43 ("make main green again", merged 2f4569a3b): the shim and
runtime theorems prove, the shim protocol fixtures run and pass,
and the Rattle leg has run green on main since (STATE.md's Wave 0
section; the per-obligation dispositions are in the W5 build
record in the programme folder and in STATE.md's 17-07 section).

**Not frozen, because not yet true:** parity. Unit 17-06 stands
behind Gate A (a real baseline exists — FND-05's three consecutive
passes recorded; D-C itself was executed 2026-12-31 and the record
is outstanding on host load) and Gate B (boundary v1 frozen by
16-06, owned by the Phase 16 lane). Nothing in this freeze is
parity evidence, and no frozen contract above depends on 17-06's
outcome.
