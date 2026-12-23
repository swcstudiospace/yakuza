# Yakuza

Yakuza is the runtime that Realms will deploy into: Kata Containers, hardened with
verifiable policy, attested images and multi-chain governance, with its code moved to
Rattle. The goal is to be stronger than Confidential Containers for this use.

Status: specification agreed on 22 December 2026 (see "Decisions").

## Baseline (checked 22 December 2026, Sydney time)

- This repository is a public fork of `kata-containers/kata-containers`. The baseline is
  upstream `main` at `883079d18`, after the 4.5.0 release.
- Kata 4.x ships the Rust runtime (`runtime-rs`) as the default; the Go runtime is
  deprecated. The rewrite targets the Rust code, not the Go code:
  `dragonball` 99k lines, `runtime-rs` 74k, `agent` 42k, `libs` 26k, `tools` 23k.
- The repository ships an allow-all agent policy (`src/kata-opa/allow-all.rego`), agent
  policy enforcement is off by default at build time (`AGENT_POLICY ?= no`), and
  Kata's own threat model protects the host from the workload. Yakuza must also
  protect the workload from the host.
- Build hosts: Xeon E5-2697 v2 (no AVX2) and Xeon E5-2667 v4 (AVX2). Both have KVM.
  Neither has Intel TDX or AMD SEV-SNP.

## What can and cannot be claimed

| Claim | Needs |
|---|---|
| Host requests are denied unless a policy allows them | Software |
| Every sandbox action is recorded and tampering is detectable | Software and two chains |
| A deploy runs only with on-chain authorisation, and can be revoked | Software and chains |
| Secrets are released only by t of n independent verifiers | Software |
| The host's administrator cannot read the guest's memory | TDX or SEV-SNP hardware |
| A remote party can prove what code is running | TDX or SEV-SNP hardware |

A blockchain records and governs. It does not encrypt memory. No release may claim
the last two rows until they pass on TEE hardware.

## Rattle constraints

Source: `rattle/README.md`, `rattle/docs/GUIDE.md`, `rattle/docs/THREAT_MODEL.md`.

- Research preview. Its authors say it has known holes, is not security audited, and
  should not be used in production or with untrusted or malicious code.
- x86-64 Linux only, x86-64-v3 (AVX2) assumed. No `asm!`, no `union`, no package
  manager. The standard library cannot start a process and has no `mmap`.
- Foreign calls take their contract as an axiom. A Rattle program that foreign code
  calls into cannot be proved.

Consequences for the design:

- Proven Rattle code runs as its own process and is asked for verdicts over a local
  socket. It is not linked into Rust code, so its proofs stay valid.
- Rewriting the agent, runtime or VMM needs a foreign-function layer for the system
  calls Rattle lacks. That layer is unverified and must stay small and audited.

## Principles

- Deny by default, fail closed.
- Behaviour parity is proven against the Kata baseline before any component is
  replaced.
- Defence in depth: Rattle is never the only control on a security boundary while it
  is unaudited. The hardware VM boundary stays.
- Every change lands by pull request with green CI and a 5/5 review score.

## Decisions

Agreed by the owner on 22 December 2026.

| Key | Decision | Choice |
|---|---|---|
| D1 | Rewrite order | Security core in Rattle first, then replace Kata component by component. |
| D2 | TEE hardware | Build on the current hosts. Add TDX or SEV-SNP later. |
| D3 | Repository | Public `swcstudiospace/yakuza`, forked from upstream Kata. |
| D4 | Zero-knowledge and chain ecosystem | Use Polyhedra Network's product suite ([polyhedra.md](polyhedra.md)); agreed 23 December 2026. |

Until D2 changes, v4.0 is deferred and no release claims confidentiality from the host.
