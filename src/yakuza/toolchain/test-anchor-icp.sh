#!/usr/bin/env bash
# Checks the anchor canister and anchor-icp.sh, with anchors and with statements, against a network on this machine: PocketIC, which
# icp-cli runs. It has its own identities and settings, and touches none of the user's.
#
# Usage: test-anchor-icp.sh <anchor_verify> <admission_verify> <canister wasm>
#
# Needs icp (ICP_BIN names it otherwise), jq and python3. ICP_LAUNCHER_VERSION pins the network
# launcher that icp-cli downloads and runs.
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <anchor_verify> <admission_verify> <canister-wasm>" >&2
  exit 2
fi
ANCHOR_VERIFY="$(realpath "$1")"
export ANCHOR_VERIFY
ADMISSION_VERIFY="$(realpath "$2")"
export ADMISSION_VERIFY
wasm="$(realpath "$3")"
anchor="$(realpath "$(dirname "$0")/../anchor_icp/anchor-icp.sh")"
icp="$(command -v "${ICP_BIN:-icp}")" || { echo "icp is not installed" >&2; exit 2; }
export ICP_BIN="${icp}"
work="$(mktemp -d)"
export ICP_HOME="${work}/home" DO_NOT_TRACK=1
cleanup() {
  [[ ! -d "${work}/project" ]] ||
    (cd "${work}/project" && "${icp}" network stop local >/dev/null 2>&1) || true
  rm -rf -- "${work}"
}
trap cleanup EXIT
mkdir -p "${work}/project" "${ICP_HOME}"
cd "${work}"

# expect <status> <what> <command...>
expect() {
  local want="$1" what="$2" got=0
  shift 2
  "$@" >out.log 2>&1 || got=$?
  if [[ "${got}" != "${want}" ]]; then
    echo "FAIL: ${what}: exit ${got}, not ${want}" >&2
    cat out.log >&2
    exit 1
  fi
  echo "ok: ${what}"
}

# said <what> <text>: the last command failed for this reason and no other.
said() {
  if ! grep -qF -- "$2" out.log; then
    echo "FAIL: $1: it did not say '$2'" >&2
    cat out.log >&2
    exit 1
  fi
}

# same <what> <expected> <got>
same() {
  if ! diff -u "$2" "$3" >&2; then
    echo "FAIL: $1" >&2
    exit 1
  fi
  echo "ok: $1"
}

id="$(printf 'ab%.0s' {1..32})"

# segment <records> <file> [<changed record>]: writes a segment from the start of a ledger, with its
# head after each number of records in <file>.heads. A changed record is chained like the others.
segment() {
  python3 -I - "$@" <<'PY'
import hashlib, sys
count, path = int(sys.argv[1]), sys.argv[2]
changed = int(sys.argv[3]) if len(sys.argv) > 3 else -1
head, out, heads = bytes(32), b"", [bytes(32).hex()]
for number in range(count):
    verdict = (number % 2) ^ (number == changed)
    record = number.to_bytes(8, "big") + head + (number % 41).to_bytes(2, "big") + bytes([verdict])
    out += record
    head = hashlib.sha256(record).digest()
    heads.append(head.hex())
open(path, "wb").write(out)
open(path + ".heads", "w").write("".join(h + "\n" for h in heads))
PY
}
head_at() {
  sed -n "$(($2 + 1))p" "$1.heads"
}
line() {
  echo "yakuza-anchor-v1 ${id} $1 $2"
}

"${icp}" settings telemetry false >/dev/null
"${icp}" settings update-check false >/dev/null 2>&1 || true
for name in anchoring stranger owner; do
  # The seed phrase it prints is of a key that lives only as long as this test.
  "${icp}" identity new "${name}" --storage plaintext >/dev/null 2>&1
done
writer="$("${icp}" identity principal --identity anchoring)"

{
  printf 'networks:\n  - name: local\n    mode: managed\n'
  [[ -z "${ICP_LAUNCHER_VERSION:-}" ]] || printf '    version: "%s"\n' "${ICP_LAUNCHER_VERSION}"
  printf '    gateway:\n      bind: 127.0.0.1\n      port: 0\n'
} >project/icp.yaml
cd project
"${icp}" network start --background local >"${work}/network.log" 2>&1 ||
  { echo "FAIL: the local network did not start" >&2; cat "${work}/network.log" >&2; exit 1; }
status="$("${icp}" network status local --json)"
url="$(jq -er '.api_url | strings | rtrimstr("/")' <<<"${status}")"
root="$(jq -er '.root_key | strings' <<<"${status}")"
cd "${work}"

on() { "${icp}" "$@" --network "${url}" --root-key "${root}" --identity anchoring; }
canister="$(on canister create --detached --quiet)"
on canister install "${canister}" --wasm "${wasm}" --args "(principal \"${writer}\", false)" >/dev/null
module="$(sha256sum "${wasm}" | cut -d' ' -f1)"

write() { "${anchor}" write "${url}" "${root}" "${canister}" "${module}" "$@"; }
read_into() { "${anchor}" read "${url}" "${root}" "${canister}" "${module}" "$1"; }

segment 5 ledger
segment 5 rewritten 1

expect 2 "a canister with a controller is not read" read_into anchors
said "a canister with a controller is not read" "has a controller"
expect 2 "nor written to" write anchoring "${id}" 3 "$(head_at ledger 3)"
said "nor written to" "has a controller"
expect 1 "the canister is not upgraded" \
  on canister install "${canister}" --wasm "${wasm}" --mode upgrade --args "(principal \"${writer}\", false)"
said "the canister is not upgraded" "an anchor canister is not upgraded"

on canister settings update "${canister}" --remove-controller "${writer}" --force >/dev/null

expect 0 "an anchor is written" write anchoring "${id}" 3 "$(head_at ledger 3)"
expect 0 "and a later one" write anchoring "${id}" 5 "$(head_at ledger 5)"
expect 0 "writing one again is accepted" write anchoring "${id}" 3 "$(head_at ledger 3)"
expect 2 "another identity writes nothing" write stranger "${id}" 5 "$(head_at rewritten 5)"
expect 2 "the anonymous identity is not used to write" write anonymous "${id}" 5 "$(head_at rewritten 5)"
expect 2 "a count with a leading zero is not written" write anchoring "${id}" 05 "$(head_at ledger 5)"
expect 2 "nothing is written to a canister with other code" \
  "${anchor}" write "${url}" "${root}" "${canister}" "$(printf '0%.0s' {1..64})" \
  anchoring "${id}" 5 "$(head_at rewritten 5)"
said "nothing is written to a canister with other code" "does not run the code"
expect 1 "what is not an anchor is refused by the canister itself" \
  on canister call "${canister}" anchor '("not an anchor")'
said "what is not an anchor is refused by the canister itself" "that is not a line this list takes"

expect 0 "with no controller the anchors are read" read_into anchors
cat out.log
printf '%s\n' "$(line 3 "$(head_at ledger 3)")" "$(line 5 "$(head_at ledger 5)")" >expected
same "exactly what the anchoring identity wrote, once each and in order" expected anchors
expect 1 "no one can reinstall it" \
  on canister install "${canister}" --wasm "${wasm}" --mode reinstall --args "(principal \"${writer}\", false)"

# Until both chains are read in one place, a copy stands in for the other.
cp anchors other
expect 0 "the ledger fits what was read" "${ANCHOR_VERIFY}" check "${id}" ledger --solana other --icp anchors
expect 1 "a rewritten ledger does not" "${ANCHOR_VERIFY}" check "${id}" rewritten --solana other --icp anchors

echo "as it was" >kept
expect 0 "the root key can be fetched from a network on this machine" \
  "${anchor}" read "${url}" fetch "${canister}" "${module}" fetched
same "and reads the same" expected fetched
expect 2 "another root key is refused" \
  "${anchor}" read "${url}" "${root:0:260}000000" "${canister}" "${module}" kept
expect 2 "other code is refused" \
  "${anchor}" read "${url}" "${root}" "${canister}" "$(printf '0%.0s' {1..64})" kept
said "other code is refused" "does not run the code"
# A well formed id that nothing was created at.
absent="$(python3 -I -c 'import base64, zlib
raw = (10**7).to_bytes(8, "big") + b"\x01\x01"
text = base64.b32encode(zlib.crc32(raw).to_bytes(4, "big") + raw).decode().lower().rstrip("=")
print("-".join(text[i:i + 5] for i in range(0, len(text), 5)))')"
expect 2 "a canister that is not there is refused" \
  "${anchor}" read "${url}" "${root}" "${absent}" "${module}" kept
said "a canister that is not there is refused" "could not read the canister's controllers and code"
expect 2 "a fetched root key is refused for another machine" \
  "${anchor}" read https://icp-api.io fetch "${canister}" "${module}" kept
said "a fetched root key is refused for another machine" "only for a network on this machine"
expect 2 "plain HTTP to another machine is refused" \
  "${anchor}" read http://192.0.2.1:4943 "${root}" "${canister}" "${module}" kept
expect 2 "a URL that only starts like this machine" \
  "${anchor}" read http://127.0.0.1.example:1 fetch "${canister}" "${module}" kept
expect 2 "what is not a canister id is refused" \
  "${anchor}" read "${url}" "${root}" "--help" "${module}" kept
same "no refused read touched the file" <(echo "as it was") kept

# Grants and revocations, in a canister of their own that only the owner writes.
owner="$("${icp}" identity principal --identity owner)"
statements="$(on canister create --detached --quiet)"
on canister install "${statements}" --wasm "${wasm}" --args "(principal \"${owner}\", true)" >/dev/null
on canister settings update "${statements}" --remove-controller "${writer}" --force >/dev/null
authority="$(printf '1a%.0s' {1..32})"
digest="$(printf '2b%.0s' {1..32})"
grant="yakuza-grant-v1 ${authority} ${digest}"
revocation="yakuza-revoke-v1 ${authority} ${digest}"

# state <identity> <grant|revoke>
state() {
  "${anchor}" --statements write "${url}" "${root}" "${statements}" "${module}" "$1" \
    "$2" "${authority}" "${digest}"
}
statements_into() {
  "${anchor}" --statements read "${url}" "${root}" "${statements}" "${module}" "$1"
}
admits() {
  "${ADMISSION_VERIFY}" check "${authority}" "${digest}" "$@"
}

expect 0 "the owner grants a deploy" state owner grant
expect 2 "the anchoring identity states nothing" state anchoring revoke
said "the anchoring identity states nothing" "could not confirm that the statement was written"
expect 0 "the statements are read" statements_into granted
same "exactly the grant" <(echo "${grant}") granted
# Until both chains are read in one place, a copy stands in for the other.
cp granted elsewhere
expect 0 "the deploy is admitted" admits --solana elsewhere --icp granted
expect 0 "the owner revokes it" state owner revoke
expect 0 "the statements are read again" statements_into revoked
same "the grant and its revocation" <(printf '%s\n' "${grant}" "${revocation}") revoked
expect 1 "a deploy revoked on ICP alone is refused" admits --solana elsewhere --icp revoked

expect 0 "granting it again is accepted" state owner grant
expect 0 "the statements are read once more" statements_into again
same "and nothing was added" revoked again
expect 1 "so a revoked deploy stays refused" admits --solana elsewhere --icp again

# A canister takes one kind of line, so the anchoring identity cannot put a grant where a host reads.
expect 2 "the anchor canister takes no statement" \
  "${anchor}" --statements write "${url}" "${root}" "${canister}" "${module}" anchoring \
  grant "${authority}" "${digest}"
expect 2 "a statements canister takes no anchor" \
  "${anchor}" write "${url}" "${root}" "${statements}" "${module}" owner "${id}" 3 "$(head_at ledger 3)"
expect 2 "an anchor canister is not read for statements" \
  "${anchor}" --statements read "${url}" "${root}" "${canister}" "${module}" kept
said "an anchor canister is not read for statements" "not a list of statement lines"
expect 2 "nor a statements canister for anchors" \
  "${anchor}" read "${url}" "${root}" "${statements}" "${module}" kept
said "nor a statements canister for anchors" "not a list of anchor lines"
expect 1 "what is not a statement is refused by the canister itself" \
  "${icp}" canister call "${statements}" anchor "(\"yakuza-grant-v1 ${authority}\")" \
  --network "${url}" --root-key "${root}" --identity owner
said "what is not a statement is refused by the canister itself" \
  "that is not a line this list takes"
