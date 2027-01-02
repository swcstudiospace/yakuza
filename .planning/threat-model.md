# Yakuza threat model

Phase 4, requirement SEC-01. It extends Kata's threat model
(`docs/threat-model/threat-model.md`), which protects the host from the workload, to also
cover a host or control plane that attacks the workload.

## What exists today

Checked against upstream Kata at `883079d18`.

- The guest agent serves 42 host-to-guest requests over ttrpc on vsock
  (`src/agent/src/rpc.rs`).
- Policy checking is a compile-time feature that is off by default
  (`AGENT_POLICY ?= no` in `src/agent/Makefile`). Built that way, the agent allows every
  request.
- With the feature on, a policy can set `AllowRequestsFailingPolicy`, which lets refused
  requests through (`src/agent/policy/src/policy.rs`).
- The repository ships an allow-all policy (`src/kata-opa/allow-all.rego`).

## Assets

1. The host and other tenants.
2. Workload code, data and secrets.
3. The integrity of what runs: kernel, guest image, agent, container image.
4. The record of what happened in a sandbox.
5. The authority to start, change and stop a sandbox.

## Adversaries

| Id | Adversary | Can |
|---|---|---|
| A1 | Malicious workload | Run any code inside the container, attack the guest kernel and virtual devices |
| A2 | Malicious host administrator | Read and write guest memory, disks and vsock; replace binaries and images |
| A3 | Compromised runtime or control plane | Send any agent request, start or alter sandboxes |
| A4 | Network attacker | Observe and alter traffic to verifiers, registries and chains |
| A5 | Compromised verifier or signing key | Vouch for something false, within the powers of one verifier |
| A6 | Supply-chain attacker | Poison a dependency, image or build |

## Boundaries

1. **Workload to guest:** namespaces, cgroups and seccomp inside the guest.
2. **Guest to host:** the hardware virtual machine boundary and the virtual devices.
3. **Host to agent:** the ttrpc channel. Yakuza treats the host as untrusted here.
4. **Sandbox to control plane:** admission, revocation, ledger and secret release.

## Without TEE hardware

A2 owns the machine. It can read guest memory and can replace any software check,
including Yakuza's. Yakuza therefore claims nothing against A2 until milestone v4.0.
What the ledger and chains give against A2 is detection from outside: a record already
anchored cannot be rewritten without the two chains disagreeing with it. It cannot prove
that the host recorded everything.

## Claims and their evidence

Each claim becomes true only when its test passes in CI. None passes yet.

| Claim | Against | Test (phase) |
|---|---|---|
| The workload cannot reach the host | A1 | Escape and device-fuzz suite (2, 20) |
| Every agent request is denied unless a rule allows it, and policy cannot be compiled out or bypassed | A3 | One deny test per request type; build test that fails without enforcement (6) |
| A lost, late or malformed verdict is a denial | A3 | Fault injection on the verdict socket (5) |
| An edited, dropped or reordered anchored record is detected | A2, A3 | Ledger mutation tests (7, 9) |
| Only the measured guest image starts, on an honest host | A3, A6 | One-byte image change is refused (8) |
| A sandbox runs only with a valid on-chain authorisation and stops when it is revoked, on an honest host | A3 | Admission and revocation tests (10) |
| Fewer than t verifiers cannot release a secret | A5 | Threshold release tests (11, 15); Phase 11's are `//threshold_verify:threshold_verify_test` |
| Dependencies are screened for known vulnerabilities and licences | A6 | `cargo-deny` and OSV-Scanner on every pull request (1) |
| The host administrator cannot read guest memory | A2 | Needs TDX or SEV-SNP hardware (14) |
| A remote party can prove what code is running | A2, A4 | Needs TDX or SEV-SNP hardware (13, 15) |

## Accepted risks

- Rattle is an unaudited research preview. Its proofs are evidence, not the only control:
  the virtual machine boundary stays, and foreign calls are kept few and tested.
- Side channels, denial of service by the host, and physical attacks are out of scope.
