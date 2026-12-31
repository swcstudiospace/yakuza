#!/usr/bin/env bash
# Phase 12 (unit 12-04): the snapshot tool's structural leg.
#
# Replays the phase's success criterion end to end against the built
# binaries (phase-12-plan.md section 5): a tree is captured, mutated
# (one file modified, one deleted, one added), and rolled back; the
# rolled-back tree must be byte-identical to the captured one by
# digest list, and the rollback's ledger segment must afterwards
# replay through ledger_verify to a checkpoint one record longer
# whose last record carries method 0x1201 and verdict 1. Every
# script-level refusal of plan section 4 is exercised with the tree
# (and, where the plan says so, the segment) proven untouched.
#
# Usage: test-snapshot.sh <snapshot_tool> <ledger_verify>
set -uo pipefail

tool=${1:?usage: test-snapshot.sh <snapshot_tool> <ledger_verify>}
verify_bin=${2:?usage: test-snapshot.sh <snapshot_tool> <ledger_verify>}
[[ -x "${tool}" ]] || { echo "FAIL: ${tool} is not executable" >&2; exit 1; }
[[ -x "${verify_bin}" ]] || { echo "FAIL: ${verify_bin} is not executable" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0

note() { echo "snapshot-leg: $1"; }
fail() { echo "FAIL: $1" >&2; failures=$((failures + 1)); }

expect_ok() { # <label> <cmd...>
    local label=$1; shift
    if "$@" >"${work}/last.out" 2>"${work}/last.err"; then
        note "ok (accepted, as required): ${label}"
    else
        fail "${label}: expected success, got exit $? -- $(cat "${work}/last.err")"
    fi
}

expect_refused() { # <label> <cmd...>
    local label=$1; shift
    if "$@" >"${work}/last.out" 2>"${work}/last.err"; then
        fail "${label}: expected refusal, command succeeded"
    else
        note "ok (refused): ${label}"
    fi
}

digest_list() { # <tree> -- directory paths and file digests, sorted
    (cd "$1" && { find . -type d -printf '%p\n' | LC_ALL=C sort; \
        find . -type f -exec sha256sum {} + | LC_ALL=C sort -k 2; })
}

# A two-record ledger segment in the Phase 7 format (43-byte records:
# number, previous head, method, verdict; head = SHA-256 of record).
# Prints "<count> <head>".
make_segment() { # <file> <count> <head-hex>
    python3 - "$1" <<'PYEOF'
import hashlib, struct, sys
out = open(sys.argv[1], "wb")
head = bytes(32)
for number, method in ((0, 7), (1, 9)):
    record = struct.pack(">Q", number) + head + struct.pack(">H", method) + bytes([1])
    assert len(record) == 43
    head = hashlib.sha256(record).digest()
    out.write(record)
out.close()
print(f"2 {head.hex()}")
PYEOF
}

# Appends one honest record; prints the new "<count> <head>".
extend_segment() { # <file> <count> <head-hex>
    python3 - "$1" "$2" "$3" <<'PYEOF'
import hashlib, struct, sys
path, count, head_hex = sys.argv[1], int(sys.argv[2]), sys.argv[3]
record = struct.pack(">Q", count) + bytes.fromhex(head_hex) + struct.pack(">H", 9) + bytes([1])
with open(path, "ab") as f:
    f.write(record)
print(f"{count + 1} {hashlib.sha256(record).hexdigest()}")
PYEOF
}

# The head after the tool appends its rollback record (method 0x1201,
# verdict 1) at position <count> over <head-hex>.
rollback_head() { # <count> <head-hex>
    python3 - "$1" "$2" <<'PYEOF'
import hashlib, struct, sys
count, head_hex = int(sys.argv[1]), sys.argv[2]
record = struct.pack(">Q", count) + bytes.fromhex(head_hex) + struct.pack(">H", 0x1201) + bytes([1])
print(hashlib.sha256(record).hexdigest())
PYEOF
}

# Asserts the segment's last record carries method 0x1201, verdict 1.
check_tail() { # <file>
    python3 - "$1" <<'PYEOF'
import struct, sys
data = open(sys.argv[1], "rb").read()
assert len(data) % 43 == 0 and len(data) >= 43, "segment length"
method, verdict = struct.unpack(">H", data[-3:-1])[0], data[-1]
assert method == 0x1201, f"tail method {method:#x}"
assert verdict == 1, f"tail verdict {verdict}"
PYEOF
}

build_tree() { # <tree> -- files only: the snapshot model is a file
    # list (plan section 2); directories are implied by file paths.
    mkdir -p "$1/sub/deep"
    printf 'alpha\n' > "$1/top.txt"
    printf 'beta\n' > "$1/sub/mid.txt"
    printf 'gamma\n' > "$1/sub/deep/low.txt"
    head -c 4096 /dev/urandom > "$1/blob.bin"
}

# ------------------------------------------------------------------
segment="${work}/segment"
read -r count head <<< "$(make_segment "${segment}")"
tree="${work}/tree"; store="${work}/store"
build_tree "${tree}"

expect_ok "capture" "${tool}" capture "${tree}" "${store}" "${count}" "${head}"
expect_ok "verify of the fresh capture" "${tool}" verify "${store}" "${segment}" "${count}" "${head}"
captured_list=$(digest_list "${tree}")

# Mutate the three ways plan section 4 names: modify, delete, add.
printf 'tampered\n' > "${tree}/sub/mid.txt"
rm "${tree}/top.txt"
printf 'intruder\n' > "${tree}/intruder.txt"
[[ "$(digest_list "${tree}")" != "${captured_list}" ]] || fail "mutation did not change the tree"

new_head=$(rollback_head "${count}" "${head}")
expect_ok "rollback over the mutated tree" \
    "${tool}" rollback "${tree}" "${store}" "${count}" "${head}" "${segment}"
[[ "$(digest_list "${tree}")" = "${captured_list}" ]] \
    || fail "rolled-back tree is not byte-identical to the captured tree"
expect_ok "ledger_verify to the post-rollback checkpoint" \
    "${verify_bin}" "${segment}" $((count + 1)) "${new_head}"
check_tail "${segment}" || fail "post-rollback tail is not method 0x1201 / verdict 1"

# A second rollback over the restored tree records a second record.
head2=$(rollback_head $((count + 1)) "${new_head}")
expect_ok "second rollback records again" \
    "${tool}" rollback "${tree}" "${store}" "${count}" "${head}" "${segment}"
expect_ok "ledger_verify to the second post-rollback checkpoint" \
    "${verify_bin}" "${segment}" $((count + 2)) "${head2}"
check_tail "${segment}" || fail "second tail is not method 0x1201 / verdict 1"
count=$((count + 2)); head=${head2}

# ------------------------------------------------------------------
# Section 4 refusals. The tree digest must not move across any of them.
before=$(digest_list "${tree}")
expect_refused "verify against a stale count" "${tool}" verify "${store}" "${segment}" $((count - 1)) "${head}"
expect_refused "verify against a wrong head" \
    "${tool}" verify "${store}" "${segment}" "${count}" "0000000000000000000000000000000000000000000000000000000000000000"
expect_refused "rollback against a wrong head leaves the tree untouched" \
    "${tool}" rollback "${tree}" "${store}" "${count}" \
    "0000000000000000000000000000000000000000000000000000000000000000" "${segment}"
[[ "$(digest_list "${tree}")" = "${before}" ]] || fail "a refused rollback changed the tree"

# An honestly extended ledger leaves the caller's checkpoint stale.
segment2="${work}/segment2"; cp "${segment}" "${segment2}"
read -r count2 head2x <<< "$(extend_segment "${segment2}" "${count}" "${head}")"
expect_refused "verify once the ledger has honestly moved on" \
    "${tool}" verify "${store}" "${segment2}" "${count}" "${head}"
# Plan section 4 item 3: a checkpoint from a longer, honestly
# extended ledger differs from the bound one -- refusal, not a hold.
expect_refused "verify against the extended checkpoint" \
    "${tool}" verify "${store}" "${segment2}" "${count2}" "${head2x}"

# A segment that does not replay to the checkpoint: rollback must
# refuse before touching anything -- tree and segment both unchanged.
segment3="${work}/segment3"; read -r _ _ <<< "$(make_segment "${segment3}")"
segment3_before=$(sha256sum "${segment3}" | cut -d' ' -f1)
expect_refused "rollback with a segment that does not reach the checkpoint" \
    "${tool}" rollback "${tree}" "${store}" "${count}" "${head}" "${segment3}"
[[ "$(digest_list "${tree}")" = "${before}" ]] || fail "the bad-segment rollback changed the tree"
[[ "$(sha256sum "${segment3}" | cut -d' ' -f1)" = "${segment3_before}" ]] \
    || fail "the bad-segment rollback changed the segment"

# ------------------------------------------------------------------
# Store tampering, on fresh captures so cases stay independent.
tamper_case() { # <name> -- builds $work/t-<name>/{tree,store,segment}
    local name=$1 dir="${work}/t-$1"
    mkdir -p "${dir}"
    build_tree "${dir}/tree"
    read -r tcount thead <<< "$(make_segment "${dir}/segment")"
    "${tool}" capture "${dir}/tree" "${dir}/store" "${tcount}" "${thead}" >/dev/null 2>&1 \
        || fail "tamper case ${name}: capture itself failed"
    echo "${dir} ${tcount} ${thead}"
}

# A flipped byte in a mirrored file.
read -r dir tc th <<< "$(tamper_case mirror)"
printf 'X' | dd of="${dir}/store/files/sub/mid.txt" bs=1 seek=0 conv=notrunc 2>/dev/null
expect_refused "verify refuses a flipped mirror byte" "${tool}" verify "${dir}/store" "${dir}/segment" "${tc}" "${th}"
tbefore=$(digest_list "${dir}/tree")
expect_refused "rollback refuses a flipped mirror byte" \
    "${tool}" rollback "${dir}/tree" "${dir}/store" "${tc}" "${th}" "${dir}/segment"
[[ "$(digest_list "${dir}/tree")" = "${tbefore}" ]] || fail "mirror-tamper rollback changed the tree"

# A flipped byte in the manifest.
read -r dir tc th <<< "$(tamper_case manifest)"
python3 - "${dir}/store/manifest" <<'PYEOF'
import sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
assert data, "manifest is empty"
data[len(data) // 2] ^= 0x01
open(path, "wb").write(bytes(data))
PYEOF
expect_refused "verify refuses a flipped manifest byte" "${tool}" verify "${dir}/store" "${dir}/segment" "${tc}" "${th}"

# A truncated manifest, and one with trailing garbage.
read -r dir tc th <<< "$(tamper_case truncated)"
python3 - "${dir}/store/manifest" <<'PYEOF'
import sys
path = sys.argv[1]
data = open(path, "rb").read()
open(path, "wb").write(data[: len(data) // 2])
PYEOF
expect_refused "verify refuses a truncated manifest" "${tool}" verify "${dir}/store" "${dir}/segment" "${tc}" "${th}"
read -r dir tc th <<< "$(tamper_case trailing)"
printf 'garbage\n' >> "${dir}/store/manifest"
expect_refused "verify refuses trailing manifest bytes" "${tool}" verify "${dir}/store" "${dir}/segment" "${tc}" "${th}"

# A symlink planted in the tree: capture refuses it outright.
sdir="${work}/t-symlink"; mkdir -p "${sdir}"; build_tree "${sdir}/tree"
ln -s /etc/hostname "${sdir}/tree/link"
read -r scount shead <<< "$(make_segment "${sdir}/segment")"
expect_refused "capture refuses a symlink in the tree" \
    "${tool}" capture "${sdir}/tree" "${sdir}/store" "${scount}" "${shead}"

# A mirror entry replaced by a symlink to outside the store.
read -r dir tc th <<< "$(tamper_case mirrorsymlink)"
rm "${dir}/store/files/top.txt"
ln -s /etc/hostname "${dir}/store/files/top.txt"
expect_refused "verify refuses a symlinked mirror entry" "${tool}" verify "${dir}/store" "${dir}/segment" "${tc}" "${th}"

# ------------------------------------------------------------------
# The empty tree: a zero-entry manifest must never hold, so capture
# itself refuses (the shipped tool's F-167), no store is created, and
# a rollback aimed at that store refuses and removes nothing.
edir="${work}/t-empty"; mkdir -p "${edir}/tree"
read -r ecount ehead <<< "$(make_segment "${edir}/segment")"
expect_refused "capture refuses an empty tree" "${tool}" capture "${edir}/tree" "${edir}/store" "${ecount}" "${ehead}"
[[ ! -e "${edir}/store" ]] || fail "the refused empty capture created a store"
printf 'later\n' > "${edir}/tree/later.txt"
ebefore=$(digest_list "${edir}/tree")
expect_refused "rollback to a never-captured store refuses" \
    "${tool}" rollback "${edir}/tree" "${edir}/store" "${ecount}" "${ehead}" "${edir}/segment"
[[ "$(digest_list "${edir}/tree")" = "${ebefore}" ]] \
    || fail "the empty-tree rollback removed or changed a file"

if [[ "${failures}" -gt 0 ]]; then
    echo "snapshot-leg: ${failures} case(s) failed" >&2
    exit 1
fi
note "all cases passed"
