# Phase 12 plan: Snapshot and rollback

Status: plan only (W11 plan-first, 2026-12-31). No snapshot code and no
rollback code are written by this plan; it is the phase's first unit. It is
written against the tree as it stands on main at `8a74d3277`, the pinned
Rattle release (`src/yakuza/toolchain/RATTLE_COMMIT` =
`3237c1496bb7566637d2bacf51c67d8c984d4e56`), the landed Phase 7 ledger
(`src/yakuza/ledger`, plans 07-01 to 07-03, PRs #11, #12, #13, #27; the CI
`ledger-proof` job green), and the phase-plan precedent of
`.planning/phase-16-plan.md` and `.planning/phase-17-plan.md`. Where this
plan names a fact about the tree, the artefact it came from is named with
it.

Phase 12 in ROADMAP.md: **Goal** — a sandbox returns to a recorded state.
**Depends on** — Phase 7. **Requirements** — W3-05 ("A sandbox rolls back
to a snapshot bound to a ledger checkpoint"). **Success criterion** —
"Rollback restores files to the checkpoint and the ledger records the
rollback." This plan takes that criterion literally and splits it into the
two halves §5 evidences separately: files restored, and a ledger record
written by the rollback itself.

## 1. What exists, and what this phase adds

Phase 7's ledger (`ledger/src/lib.rt`) is a proved, total core: a record
is 43 bytes (number, previous digest, method, verdict); a `Checkpoint` is
a record count and the digest of the last record; `write`, `advance`,
`replay` and `holds` chain records so that changing, removing, adding or
reordering one breaks a link or moves the end. The ledger's own header
states the limit this phase must respect: "a chain alone says nothing
against a chain that was written again from the start" — a checkpoint is
only a binding if it comes from somewhere the holder of the data cannot
change. `ledger_verify` already embodies that rule: the checkpoint is
supplied as command-line arguments, from outside the segment file.

Nothing in `src/yakuza` snapshots or restores a file tree today (W1
census, REVIEW.md: Phase 12 UNTOUCHED, no snapshot/rollback code). This
phase adds exactly three artefacts, in the established proved-core shape
(phase-16-plan §1.3, phase-17-plan §1.5):

1. **`//snapshot`** — a proved Rattle library (`#![total]`): the snapshot
   manifest format, its chaining, its binding to a ledger checkpoint,
   and the restore decision. This is where correctness lives.
2. **`//snapshot_tool`** — a Rattle binary in the Rust dialect: the file
   system around the core (walk a tree, mirror it in a store, write files back,
   append the rollback record to a ledger segment). Not proved:
   `proved = False` on its `rattle_test` in its `BUILD.bazel` (whose
   crate under test is the binary — the established pattern,
   cf. `ledger_verify`'s `proved = False`, F-147/F-158); the binary
   imports unproved `std` and mutates the file system, and nothing
   evidences the prover accepting that surface, so no memory-safety
   claim is made for the shell — the proved cores are `//ledger` and
   `//snapshot`, and its tests pin behaviour, as with `ledger_verify`.
3. **A CI leg** — `toolchain/test-snapshot.sh` replaying capture,
   mutation, rollback and the refusal corpus against the built tool, in
   the style of `toolchain/test-shim.sh` (Phase 17 unit 17-02's fixture
   leg). Structural evidence on GitHub-hosted runners (RTL-01 as amended
   by D-B: Texas has no AVX2; proofs and builds run there).

Out of scope, named so it is not silently dropped: snapshotting a live
guest's memory or device state (that is the VMM's surface, Phases 19–20,
and no criterion here asks for it); anchoring the snapshot's checkpoint
on a public chain (Phase 9's sends are the owner's yes, W12); deleting
old snapshots (retention is an operator policy, not a correctness rule).

## 2. The snapshot format (unit 12-02, the proved core)

### 2.1 State, entries, manifest

The state this phase snapshots is a directory tree of regular files —
the sandbox's recorded files, which is what the ROADMAP criterion names
("restores files"). A snapshot is taken over a finite list of entries
sorted by path digest, byte-wise ascending — **not** by path text:
digest order is unrelated to text order, and the core's
`sorted_unique`/`find`/`decide_*` compare path digests, so the shell
must sort items by path digest before chaining a manifest or deciding
a rollback (§3.1). An **entry** is 72 bytes:

| Bytes | Content |
| --- | --- |
| 0..32 | SHA-256 digest of the file's relative path (UTF-8, `/`-separated, no leading `./`) |
| 32..64 | SHA-256 digest of the file's contents |
| 64..72 | The file's length in bytes, most significant first |

Entries are chained exactly as ledger records are: entry *i* is bound to
the digest of entry *i−1*'s full encoding, starting from a chain seed
derived from the ledger checkpoint the snapshot is bound to (§2.2). The
**manifest** is the entries back to back, preceded by a 48-byte header:

| Bytes | Content |
| --- | --- |
| 0..8 | Entry count |
| 8..40 | The bound ledger checkpoint's head (digest of its last record) |
| 40..48 | The bound ledger checkpoint's count, most significant first |

The manifest's **root** is the pair (entry count, digest of the last
entry) — the same shape as a ledger `Checkpoint`, deliberately: a
snapshot is verified the way a segment is, by replaying from a known
start and comparing where it ends.

Path digests, not paths, live in the proved core: the core never parses
path text, so no path encoding question (separators, `..`, non-UTF-8
names) can reach proved code. The shell (§3) owns path rules and refuses
what it cannot name canonically. Two different paths with the same
digest would collide in the manifest; the shell checks the full sorted
path list for duplicates before capture, and SHA-256 collision is the
same assumption the ledger already rests on.

The core carries its own `sha256` module. The ledger's module is
private to its crate (`mod sha256;` in `ledger/src/lib.rt`) and digests
only a 43-byte record, so it cannot be reused as it stands; the core's
module generalises its compression rounds (same constants, same ring
schedule) to a byte string of any length, and is pinned by
cross-implementation digest vectors (FIPS 180-4 examples and Python
hashlib outputs, as `ledger_verify`'s tests pin the ledger's), so a
divergence fails a test, not a snapshot. (Amendment recorded at unit
12-02, where the generalisation was found necessary.)

### 2.2 Binding to a ledger checkpoint (W3-05)

A snapshot is **bound** to the ledger checkpoint current when it is
taken: the header carries that checkpoint, and the entry chain's seed is
the digest of the header. Verification therefore needs the checkpoint
from outside the snapshot — the caller supplies (count, head) exactly as
`ledger_verify` takes them — and the core's `holds` refuses unless:

- the header's checkpoint equals the supplied checkpoint, byte for byte;
- every entry follows the one before it under the chain; and
- the manifest ends exactly at its own root (no partial entry, no
  trailing bytes).

A snapshot re-chained from scratch against a different checkpoint, or
with one file's contents replaced, does not hold against the original
checkpoint. That is the tamper-evidence the criterion's "bound to a
ledger checkpoint" (W3-05) asks for, and it inherits the ledger's stated
limit honestly: whoever can also rewrite the externally-held checkpoint
can rebind a snapshot; the defence is that the checkpoint lives outside
the snapshot store, the same defence Phase 7 already relies on.

### 2.3 The restore decision (proved)

Restoring is decided in the core, not the shell. Given the verified
manifest entries and the current tree's entries (same 72-byte form,
produced by the shell from the live tree), `decide` returns, for each
path digest, exactly one of:

- **Restore** — the path is in the manifest and the current entry differs
  (content digest or length) or is missing: write the snapshot's bytes.
- **Remove** — the path is in the current tree but not in the manifest:
  delete it. Rollback returns the tree to the recorded state; a file
  created after the snapshot is not part of that state.
- **Keep** — the entries are identical: touch nothing.

`decide` is total: duplicate path digests in either list, or either
list not sorted by path digest as §2.1 requires (path-text order is
not digest order), are refusals (`None`), never a partial plan. An
empty manifest is likewise a refusal everywhere: `replay`/`holds`
refuse a zero-entry manifest (never only the decide functions, so no
caller gating on `holds` alone can authorise one), and both decide
functions refuse an empty item list — it must never decide `Remove`
for every current file (a failed walk producing an empty list would
otherwise authorise mass deletion). The core also enforces its own
bounds before scanning or hashing (`MAX_ITEMS` entries for item
lists/manifests; the §3.1 per-file byte bound in `digest`), so the
per-index linear scans cannot be forced into unbounded work. The
shell applies a decision only whole (§3.3).

### 2.4 Core interface (names are the plan's; signatures follow the ledger's style)

- `pub const ENTRY: usize = 72`, `pub const HEADER: usize = 48`
- `pub struct Root { count: u64, head: [u8; 32] }` — where a manifest ends.
- `pub fn begin(at: &ledger::Checkpoint) -> [u8; HEADER]` — the header for
  a snapshot bound to `at`.
- `pub fn append(at: &Root, header: &[u8; HEADER], path_digest: [u8; 32],
  content_digest: [u8; 32], len: u64) -> Option<[u8; ENTRY]>` and
  `pub fn advance(...)` — chained entry construction, mirroring
  `ledger::write` / `ledger::advance`.
- `pub fn replay(header, manifest) -> Option<Root>` and
  `pub fn holds(at: &ledger::Checkpoint, header, manifest, to: &Root) -> bool`
  — mirroring `ledger::replay` / `ledger::holds`.
- `pub fn digest(bytes: &[u8]) -> [u8; 32]` — the core's SHA-256, for the
  shell's path and content digests.
- `pub fn decide(manifest: &[u8], current: &[u8]) -> Option<Plan>` — §2.3;
  the plan is a per-entry action list in manifest order, then removals.

Proofs follow the ledger's precedent: `proofs/Lib.antt` with the `auto`
ruleset; totality is the contract. What a digest comes to is not proved
here — it is pinned by test vectors in unit 12-03's tests, as the ledger
does in `ledger_verify`.

## 3. The tool (unit 12-03, Rust dialect shell)

`snapshot_tool` has three subcommands. Every path it writes is under a
caller-named root; it refuses symlinks anywhere in a tree it walks or
writes (a link is not a regular file — the `chainfile`/`ledger_verify`
posture: open once, check the opened file, `O_NOFOLLOW` where the
established code uses it), refuses non-regular files, and refuses any
relative path that is empty, absolute, or contains a `..` or empty
component.

### 3.1 `capture <tree> <store> <count> <head>`

Walks `<tree>` recursively, collects regular files, sorts their relative
paths byte-wise for a deterministic walk, digests each path and contents,
then sorts the resulting 72-byte items by path digest byte-wise (§2.1) —
that digest order, not the path-text order, is the manifest and `decide`
order, and both capture and load/rollback rebuild items in it so the
byte-for-byte mirror comparison (§3.1 below) holds. It refuses if two
paths digest-collide in the sorted
list or any single file exceeds the size bound (the aggregate bound below,
   2^24 bytes in production, with the per-walk bound at half of it and
   the entry-count bound (`MAX_ENTRIES`) derived from that per-walk
   bound, not the aggregate — F-159/F-166/F-119 (the aggregate is a
   sizing reference for single whole reads such as a segment, not a
   claim that every simultaneously-held copy sums within it); a recorded
state is read whole, as `ledger_verify` reads its segment; the bound is
named here so the refusal is a rule, not a surprise). Both bounds are
also enforced in the proved core (§2.3: per-file bound in `digest`,
entry-count bound `MAX_ITEMS`), refused before scanning or hashing,
not only in this shell. Writes into
`<store>`: a `files/` mirror of the tree and `manifest` (header +
entries) built through the core. The mirror is how a rollback knows the
paths — the manifest holds only path digests — and it is not trusted:
loading a store rebuilds the item list from the mirror and requires it
to equal the manifest's item list byte for byte, with every mirrored
file digesting to its recorded content digest and length, before
anything is believed. (Store layout amended at unit 12-02: a
digest-keyed blob store cannot name the paths a rollback must write.)
The checkpoint
arguments are the ledger checkpoint the snapshot binds to, supplied by
the caller from the ledger's holder — the tool never invents one.

### 3.2 `verify <store> <count> <head>`

Re-reads the manifest, checks `holds` against the supplied checkpoint,
then rebuilds the item list from the `files/` mirror and requires it
to equal the manifest's, file digests and lengths included. Exit 0 holds, 1 refused, 2 could-not-check — the
`ledger_verify` exit discipline.

### 3.3 `rollback <tree> <store> <count> <head> <segment-file>`

In order, and each step refuses the whole rollback on failure:

1. **Verify** the snapshot exactly as §3.2. Nothing in `<tree>` has been
   touched yet.
2. **Preflight the segment** (added at unit 12-03, amending the order
   below as first written): the segment is locked against concurrent
   appends and replayed from `ledger::start()` before anything is
   touched; a segment that does not replay refuses the whole rollback
   here, with the tree untouched — strictly safer than discovering it
   after the files are restored. A segment that exists but is not
   writable (e.g. mode `0400`) likewise refuses here (exit 1, tree
   untouched), even though `verify`/`verify_holds` can read it: preflight
   opens read-write precisely so writability is known before restoring,
   not discovered as a "restored, not recorded" outcome afterwards
   (F-160). A segment changed after preflight is
   detected at append time and not appended over.
3. **Decide**: digest the current tree, run the core's `decide`. A
   refusal here still leaves `<tree>` untouched.
4. **Apply**: for each Restore, write the mirrored file's bytes to a temporary
   file in the same directory and rename over the target (a crash
   mid-apply never leaves a half-written file at a recorded path); for
   each Remove, unlink. Directories are created as needed for restores
   and left in place when emptied by removals (directory removal is not
   part of the recorded state — files are). An apply that fails part-way
   is undone from the pre-rollback state before the failure is reported.
5. **Record**: append the rollback to the ledger segment. The record is
   built with `ledger::write` at the segment's replayed end (from the
   preflight), with
   method `ROLLBACK_METHOD = 0x1201` and verdict `1` (performed), and
   appended to `<segment-file>`. If the append itself fails, the rollback reports
   failure — the files are already restored at that point, so the report
   says so plainly ("restored, not recorded") and exits 1; silently
   claiming the criterion's second half would be the defect this phase
   exists to prevent. Re-running the rollback then restores nothing
   (every entry Keeps) and appends its record.

Missing-segment asymmetry (F-141): `verify` treats a missing segment
as could-not-check (exit 2) even for a snapshot bound to `ledger::start()`,
whereas `rollback` treats a missing segment as the empty chain and
succeeds only at start. Verify's exit 2 here means only that no segment
could be read to check against, not that the snapshot is invalid.

The segment is the sandbox's own ledger file (the verdict ledger of
Phase 5/7, whose method space this extends by one code). Method codes
already in use are the verdict methods; `0x1201` is chosen in a range no
shipped policy file names, and unit 12-03's first step is to grep the
tree's policy and method tables and record the check in its PR — if the
code is taken, the next free code in the same range is used and the plan
is amended in the same PR.

## 4. Failure modes the phase must exercise

Not just the happy path. Each is a named test in unit 12-03's test module
or a leg of unit 12-04's script:

1. A mirrored file's byte changed after capture → verify and rollback refuse;
   tree untouched.
2. A manifest entry byte changed → `holds` fails → refusal.
3. The supplied checkpoint differs from the bound one (count or head) →
   refusal, including a checkpoint from a longer, honestly-extended
   ledger.
4. A manifest truncated mid-entry, or with trailing bytes → refusal.
5. A file deleted from the tree after capture → rollback restores it
   byte-for-byte.
6. A file created after capture → rollback removes it.
7. A file modified after capture → rollback restores the recorded bytes.
8. A symlink planted in the tree or the store → refusal, never followed.
9. A segment that does not replay (a record byte changed) → rollback
   refuses at preflight (§3.3 step 2, as amended at 12-03), before
   touching the tree, and exits 1; it does not append. A segment
   changed after preflight is likewise not appended over.
10. Capture over an empty tree → refused before creating any store
    (F-167), and no snapshot the core will hold:
    `replay`/`holds` refuse a zero-entry manifest and
    `decide_current`/`decide_recorded` return `None` on an empty manifest
    list, so no file is removed and the tree is untouched. An
    empty-snapshot rollback that deletes the whole tree is never
    authorised by the core, by any caller path.
11. Duplicate path digests / a list not sorted by path digest (including
    one sorted only by path text, whose digest order differs) / an empty
    manifest against a non-empty current list at the core boundary →
    `decide` refuses (`None`); a digest-sorted pair decides
    Keep/Restore/Remove as §2.3 (core-level test in the tool's test
    module, where the ledger puts its core tests too — in
    `ledger_verify`).

## 5. Build sequence and gates

Each unit is its own PR under the repo's gate law (all-green CI, review
leg run, findings dispositioned, score recorded as achieved; recorded-
basis admin merge with the basis comment first, as established).

| Unit | Content | Evidence |
| --- | --- | --- |
| 12-01 | This plan; ROADMAP Phase 12 Plans line; STATE write-back | Plan PR merged |
| 12-02 | `//snapshot` proved core (§2), `proofs/Lib.antt` | `bazel build //...` proves it in the CI `rattle` job |
| 12-03 | `//snapshot_tool` (§3) with its test module: §4 items 1–11 at unit level, digest vectors pinning §2.1's copied SHA-256 | `bazel test //...` in the CI `rattle` job |
| 12-04 | `toolchain/test-snapshot.sh` CI leg (`snapshot-structural`, wired into the `Yakuza CI` gate's needs), exercising §4 end-to-end against the built tool; ROADMAP tick + STATE write-back | Gate green with the new leg in its needs list |

The phase's success criterion is evidenced when, in CI: a tree is
captured, mutated (modified, deleted and added files), rolled back, and
the resulting tree is byte-identical to the captured tree (compared by
digest list, not by eye); the segment afterwards replays through
`ledger_verify` to a checkpoint one record longer, whose last record
carries method `0x1201`; and every §4 refusal fires. Only then does
12-04 tick the ROADMAP checkbox — the repo's rule is that a phase is
marked complete only when its own success criteria are evidenced.

## 6. Decisions taken by this plan (defaults the record supports)

- **Files, not guest memory** — the criterion says "restores files";
  memory/device snapshotting belongs to the VMM phases. (§1)
- **Path digests in the core, path text in the shell** — keeps proved
  code free of path parsing. (§2.1)
- **SHA-256 generalised from the ledger's, pinned by vectors** — the
  ledger's module is private and record-sized; changing Phase 7's
  surface for reuse is a larger move than a pinned generalisation.
  (§2.1, as amended at 12-02)
- **Rollback removes post-snapshot files** — "returns to a recorded
  state" (ROADMAP goal) admits no other reading; a keep-extras rollback
  would leave the tree in a state that was never recorded. (§2.3)
- **Verify-all, preflight the segment, then apply; record last, and
  say so if recording fails** — a partial restore decided by the shell,
  or a silent missing ledger record, are both worse than a loud
  partial outcome; and a segment that cannot take the record is known
  before the tree is touched, not after. (§3.3, as amended at 12-03)
- **Method code `0x1201` for the rollback record**, subject to the
  collision check named in §3.3.
