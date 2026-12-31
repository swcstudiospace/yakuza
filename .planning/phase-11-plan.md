# Phase 11 plan: Threshold secret release

Status: plan only (W10 plan-first, 2026-12-31). No threshold code is
written by this plan; it is the phase's first unit. It is written against
the tree as it stands on main at `8a74d3277`, the pinned Rattle release
(`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), and Phase 10 as landed
(plans 10-01 to 10-04: the proved grant/revoke rule in `//admission`,
PRs #23, #24, #25, #29).

Phase 11 in ROADMAP.md: **Goal** — no single verifier can release a
workload's secrets. **Requirements** — W3-04 ("Secrets are released only
when t of n independent verifiers agree"). **Success criterion** —
"t minus 1 verifiers cannot release or reconstruct a secret."
**Depends on** — Phase 10. The threat model (`.planning/threat-model.md`)
carries the matching claim, against adversary A5 (a compromised verifier
or signing key): "Fewer than t verifiers cannot release a secret —
Threshold release tests (11, 15)." Phase 15 is deferred under decision
D2, so this phase's tests carry the claim alone until D2 changes.

## 1. What exists today, and what this phase adds

Phase 10 decides whether a deploy may run: `admission::admitted` over
what each chain says, with a revocation final over every grant. Nothing
in the tree releases a secret: `grep -ri threshold src/yakuza` over
`.rs`/`.rt`/`.md` is empty (W1 census, confirmed again for this plan).

This phase adds three things, in the repo's established shapes:

- **`//threshold`** — a proved Rattle library crate in the shape of
  `//admission`: `src/lib.rt` (total, contracts), `specs/Lib.antt` (the
  rule stated), `proofs/` (the code shown to compute the rule). It holds
  the release decision (§3) and the secret-sharing arithmetic (§4).
- **`//threshold_verify`** — a Rust-dialect binary in the shape of
  `//admission_verify`: the I/O around the rule (statement files, share
  files), with `#[test]` tests run by a `rattle_test` in the standing
  `rattle` CI job's `bazel test //...`. The binary is the offline tool a
  release is actually performed with; the proved crate is the rule it
  cannot widen.
- **CI legs** — no new workflow. The standing `rattle` job builds and
  proves `//...` and tests `//...`, so both crates are covered the day
  they land (§6 names what "green" must show).

## 2. The scheme, and the choices the record leaves open

The record fixes the shape and leaves three choices open. Each is taken
the way the record points, and recorded here so a later phase can see
what was decided and why.

### 2.1 Sharing: Shamir over GF(256), one polynomial per secret byte

A secret is a byte string. It is split into n shares by Shamir's scheme
over GF(2^8) — the field of the AES polynomial x^8 + x^4 + x^3 + x + 1
(0x11b) — with one degree-(t−1) polynomial per secret byte: share i is
the index byte x = i (1 ≤ i ≤ n ≤ 255) followed by the polynomial's
value at x for each secret byte. Any t shares reconstruct the secret by
Lagrange interpolation at x = 0; any t−1 shares are consistent with
every value of the secret (§4.3 states the evidence for that, which is
the criterion's "cannot reconstruct" half).

Why this field: the arithmetic is total and branch-light on bytes (no
bignum, no modular reduction of wide words), it is the field the rest of
the estate's tooling already meets in AES, and a byte-wise scheme puts
no limit on the secret's length beyond the caller's buffer. A prime
field over u128 words was the other candidate; it bounds a share to one
word per coefficient word and needs the wide-arithmetic proof surface
for no property the criterion asks for.

### 2.2 Who holds what: verifiers hold shares, off the hosts

W3-06 ("No signing key is stored inside a workload's reach") and the
threat model's A5 fix the custody: each of the n verifiers holds exactly
one share, on the verifier's own side, never on a host that runs
workloads. The release tool (§5, unit 11-04) reads share files the
verifiers supply; a share file is data, not authority — §3's rule
decides, and §4.2's consistency check refuses a share that does not lie
on the one polynomial the others define. No share, key or secret is
generated from real material anywhere in this phase: tests use fixtures
generated inside the test itself, and the split entry point takes its
polynomial coefficients as an input (§4.1), so entropy is the caller's
to supply from outside the proved core — the same shape by which
`//admission` takes statements as an input rather than reading a chain.

### 2.3 Revocation: Phase 10's rule, applied twice

Two revocations bear on a release, and both are final, mirroring
Phase 10's "a revocation is final: no grant, earlier or later, undoes
it, so the order in which statements are read does not matter":

1. **The deploy's revocation.** A release is for a deploy (the workload
   whose secrets they are). If Phase 10 does not admit the deploy —
   either required chain silent or revoked, or a witness revoked — no
   release, however many verifiers approve. The release rule therefore
   takes the four chains' `admission::Says` values and requires
   `admission::admitted` of them, composed inside the proved crate, not
   re-stated.
2. **A verifier's revocation of the release.** A verifier may revoke a
   release it had approved, or one it had not. A revocation by any
   enrolled verifier vetoes the release outright — the witness shape
   from Phase 10 ("a witness can only take away") applied to the
   verifier set. The alternative — a revocation cancelling only that
   verifier's own approval — was considered and not taken: it would let
   a release proceed over a verifier's stated refusal, which is the
   A5-shaped failure this phase exists to prevent (a verifier that
   learns its share or key is compromised must be able to stop the
   release alone).

## 3. The release rule (proved)

`specs/Lib.antt` states the rule; `src/lib.rt` computes it under
contracts that it equals the spec, in the `//admission` pattern
(fold-shaped scans, a loop invariant per scan in `proofs/`).

Inputs: a list of release statements, the enrolled verifier list, the
release's identity, the threshold t, and the deploy's four
`admission::Says` values.

- A **statement** names a verifier and a release (each an `Id`: 32 bytes
  as two u128s, the `//admission` shape) and a kind, `Approve` or
  `Revoke`. Which statements are a verifier's is the caller's to say —
  only those the verifier's own key signed may be given, and all of
  them, because one left out can hide a revocation. (The same caller
  obligation `//admission` states for chain statements; the file format
  in unit 11-04 carries it.)
- `has-approval statements verifier release`: the fold — some statement
  of this verifier about this release approves it. (The `granted` fold
  of `//admission`, re-instantiated.)
- `has-revoke statements verifier release`: the same fold for `Revoke`.
- `distinct verifiers`: no verifier id appears twice in the enrolled
  list. A list with a duplicate is refused, not counted twice — the
  count below is over the list, so distinctness is what makes the count
  a count of verifiers.
- `count statements verifiers release`: the sum over the enrolled list
  of 1 where `has-approval` holds for that verifier, else 0. The outer
  loop walks the verifier list; the inner scan is `has-approval`. A
  verifier not enrolled contributes nothing, however many statements it
  has; an enrolled verifier contributes at most 1, however many
  statements it has.
- `vetoed statements verifiers release`: some enrolled verifier
  `has-revoke` of this release.
- **`release statements verifiers release t solana icp expchain
  bridge`** is true exactly when all of: `admission::admitted solana icp
  expchain bridge`; `distinct verifiers`; 1 ≤ t ≤ the length of
  `verifiers`; not `vetoed`; and `count` ≥ t.

Everything else is a refusal: t = 0, t above n, a duplicated verifier
list, a silent or revoked deploy, one enrolled revocation, t−1
approvals. The rule is total on any input, as SEC-03 requires of the
policy decision it extends.

## 4. The sharing arithmetic (implemented, tested)

`src/shares.rt` in the same crate, in the `//ledger` SHA-256 precedent:
implemented in Rattle, total, never panicking — and carrying no
contracts. That it computes Shamir's scheme is not proved; the tests
compare it against the scheme's defining properties (§4.3), as the
ledger's tests compare its digest against another implementation's.

### 4.1 Split

`split secret coefficients t n` — the caller supplies the secret, the
coefficients (exactly (t−1) values per secret byte, read as the
polynomial's coefficients above the constant term, which is the secret
byte itself) and n. It yields the n shares, or refuses: t = 0, t > n,
n = 0, n > 255, or a coefficients slice of any other length. Entropy is
the coefficients; the function is deterministic in them, so a test can
recompute any share by hand.

### 4.2 Combine and share verification

`combine shares t` — refuses when given fewer than t shares, a share
with index 0, two shares with the same index, or shares of differing
lengths. Otherwise it interpolates at x = 0 over the first t shares
given and yields the secret. When more than t shares are given, every
further share is checked against the polynomial the first t define
(its value at that share's index must equal the share's bytes); a share
that does not lie on the polynomial refuses the whole combine. That
consistency check is what "a share verifies" means in this phase: a
share is not self-authenticating (nothing in a byte string could make
it so), but a forged or corrupted share is refused whenever one honest
share beyond the threshold is presented, and a combine of exactly t
shares that includes a forged one yields a secret the caller can hold
against the release record — detection at the threshold itself belongs
to the attestation phases (13/15, deferred), and this plan does not
claim it.

### 4.3 The evidence the criterion needs

The criterion has two halves, and they are evidenced differently:

- **"t−1 cannot release"** is §3's rule, proved: `count` over t−1
  distinct approving verifiers is t−1, and `release` requires
  `count` ≥ t.
- **"t−1 cannot reconstruct"** is a property of the scheme, evidenced
  constructively by test: for a fixed set of t−1 shares of a fixture
  secret and for each of several alternate fixture secrets, the test
  computes the one further share that would complete the t−1 to the
  alternate secret, and shows `combine` of the completed set yields the
  alternate. t−1 shares therefore determine nothing about the secret:
  every candidate secret has a completion. A test that merely showed
  t−1 shares failing to reconstruct would show nothing (a broken
  combine fails too); the constructive form is the evidence.

## 5. Build sequence

- **11-01 This plan.** The phase plan, the ROADMAP write-back (Plans: 5,
  the unit list) and the STATE.md position. No code.
- **11-02 The release rule.** `//threshold`: the types, `specs/Lib.antt`
  stating §3, `src/lib.rt` under contracts, `proofs/` discharging them,
  depending on `//admission` for `Says` and `admitted`. Landed when the
  `rattle` CI job proves it on the PR's head.
- **11-03 The sharing arithmetic.** `src/shares.rt` (§4.1, §4.2) in the
  same crate, no contracts, plus the crate's own `#[test]` coverage of
  the field arithmetic against published GF(256) products (the AES
  field's worked examples, e.g. {57}·{83} = {c1} from FIPS 197).
- **11-04 The release tool and the criterion tests.** `//threshold_verify`
  (Rust dialect): `split` (coefficients read from a caller-supplied
  file — the entropy boundary of §2.2, stated in its usage text),
  `combine`, and `release`, which reads approval/revocation statement
  files (`yakuza-approve-v1` / `yakuza-revoke-v1` lines in the
  `//admission_verify` line shape, one statement a line, any other line
  an error), the enrolled verifier list, the deploy's four statement
  files exactly as `admission_verify check` takes them, and t share
  files; it reconstructs the secret only when `threshold::release`
  holds, and exits 0 only then (1 refused, 2 could-not-check — the
  `admission_verify` exit shape, so only 0 releases). Its `#[test]`
  suite is the phase's criterion evidence, all fixtures generated
  in-test:
  1. release succeeds at exactly t approvals with t shares, and the
     reconstructed secret is the split secret;
  2. release is refused at t−1 approvals, and at t approvals with t−1
     shares;
  3. §4.3's constructive test: t−1 shares completed to alternate
     secrets;
  4. a share with a flipped byte, presented with one honest share
     beyond t, refuses the combine (§4.2); duplicate-index and
     zero-index shares refuse it too;
  5. one enrolled verifier's revocation refuses the release at t
     approvals (§2.3.2), in either statement order;
  6. a deploy Phase 10 does not admit — a required chain silent, and
     separately a required chain revoked — refuses the release at t
     approvals with t shares (§2.3.1);
  7. split/combine round-trips over fixture secrets of several lengths
     and every (t, n) in a small grid, every t-subset of the n shares
     reconstructing the same secret.
- **11-05 Evidence write-back.** ROADMAP: Phase 11's criterion ticked
  only on 11-04's CI record; STATE.md position; the threat model's
  claim row for A5 named as evidenced by 11-04's tests (the claim's
  "(11, 15)" test reference stands — 15's share remains deferred with
  D2). Any unit that landed short of its evidence is recorded as landed
  short, not ticked.

## 6. CI legs: what "all-green" means for this phase

The standing legs, unchanged: the `rattle` job (build `//...` checks
every proof, RTL-02; test `//...` runs both crates' tests), the Yakuza
CI gate and the sibling legs (agent-gate, runtime-gate, OSV, CodeQL,
cargo-deny). This phase adds no workflow and no FFI, so RTL-03 is not
engaged and `check-methods.sh` is untouched. A unit's PR merges under
the repo's standing gate law: all-green CI, the review leg run, its
findings dispositioned, the score recorded as achieved.

## 7. What this phase does not do

- No chain writes and no public-network sends: statements and shares
  move as files, offline, as in 10-01/10-02's local half. Reading the
  verifiers' statements from the chains is the same caller obligation
  `admission_verify` already states, not new machinery.
- No release to a running guest: delivering the reconstructed secret
  into a sandbox is host/guest work that rides Phase 18's agent and
  Phase 15's attestation, both later. This phase ends at the release
  decision and the offline reconstruction that evidences it.
- No confidentiality claim against the host (A2): without TEE hardware
  (D2) a host that holds t shares' worth of cooperation is out of
  scope; the claim here is only A5's — fewer than t verifiers, however
  compromised, cannot release or reconstruct.
