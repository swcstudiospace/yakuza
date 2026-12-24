# Polyhedra Network in Yakuza

Decision D4: Yakuza uses Polyhedra Network's product suite. This file says where each part
goes and what limits it. Facts were read on 23 December 2026 (Sydney time) and must be checked
again when a phase starts.

## Where each product goes

| Product | Role in Yakuza | Phase | Source and licence |
|---|---|---|---|
| Expander and ExpanderCompilerCollection | Prove that a ledger segment chains correctly, so a checkpoint can be checked without the whole ledger | 7, 9 | Open source, AGPL-3.0 |
| EXPchain | Third anchor for ledger checkpoints, beside Solana devnet and ICP | 9 | Testnet only (chain ID 18880), EVM |
| zkBridge | Copy an EXPchain checkpoint to a second EVM chain as an extra witness | 9, 10 | Hosted contracts; testnets listed: EXPchain, Sepolia, BSC testnet |
| Proof Cloud | Optional hosted proving when local proving is too slow | 9 | Hosted service; no public documentation found |
| zkPyTorch (zkML) | Prove a model's inference for a workload that asks for it | 23 | Availability and licence not stated |
| Ocash | Private settlement for paid Realm work | 23 | SDK is MIT |
| ZKJ | Gas on EXPchain | 9 | Testnet gas comes from the faucet |

## Rules for using them

- **Keep Apache-2.0.** Expander and its compiler are AGPL-3.0. Yakuza runs them as separate
  programs and links none of their code. A change to that needs the owner's decision.
- **Deny by default still holds.** A missing, late or invalid proof or anchor never admits
  anything. Proofs add evidence; they do not replace the verdict core or the VM boundary.
- **A testnet is not a guarantee.** EXPchain checkpoints are extra evidence. Verification
  still needs Solana devnet and ICP to match (W3-01), and no release claims more.
- **zkBridge does not reach Solana or ICP** in what was read, so it cannot replace either anchor.
- **Nothing private leaves the host.** Anchors and hosted proving carry hashes and public
  inputs only, never workload data, model inputs or keys.
- **No money moves by itself.** Buying tokens, paying fees and using Ocash on a live network
  are the owner's actions.
- **Vendor risk.** These are young products from one vendor, and its token has fallen sharply
  over the past year. Each integration sits behind an interface that can be switched off.

## Open questions, answered when the phase starts

1. Does Expander's proving time and memory fit the build hosts (AVX2, no AVX-512)? Its FAQ says
   AVX2 is the default, while the repository README lists AVX-512 machines. Phase 7 found that a
   proof of 128 ledger records takes seconds and about 4 GB; the pinned commit is in
   `src/yakuza/toolchain/EXPANDER_COMMIT`, and later ones did not link without a GPU when tried
   (24 December 2026). CI builds and runs it on GitHub-hosted runners.
2. Is there an on-chain verifier for Expander proofs on EXPchain that Yakuza can call?
3. What do Proof Cloud and zkPyTorch need for access, and under what terms?

## Sources

- https://polyhedra.network/
- https://docs.polyhedra.network/expchain
- https://docs.polyhedra.network/expchain/rpc
- https://docs.polyhedra.network/expchain/zkbridge
- https://docs.polyhedra.network/expander/faq/avx512
- https://github.com/PolyhedraZK/Expander
- https://github.com/PolyhedraZK/ocash-sdk
- https://www.polyhedra.network/zkML
