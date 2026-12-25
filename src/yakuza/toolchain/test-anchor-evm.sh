#!/usr/bin/env bash
# Checks the witness contracts and anchor-evm.sh, with anchors and with statements, on chains on
# this machine: anvil stands in for
# EXPchain testnet and for Sepolia, with their chain ids, and StandInBridge for zkBridge. What the
# stand-in cannot show is whether the real zkBridge delivers.
#
# Usage: test-anchor-evm.sh <anchor_verify> <admission_verify>
#
# Needs Foundry (forge, cast and anvil), jq and python3. FORGE_SOLC names a solc to build with,
# where forge cannot download one.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <anchor_verify> <admission_verify>" >&2
  exit 2
fi
ANCHOR_VERIFY="$(realpath "$1")"
export ANCHOR_VERIFY
ADMISSION_VERIFY="$(realpath "$2")"
export ADMISSION_VERIFY
here="$(realpath "$(dirname "$0")/../anchor_evm")"
anchor="${here}/anchor-evm.sh"
for tool in forge cast anvil; do
  command -v "${tool}" >/dev/null || { echo "${tool} is not installed" >&2; exit 2; }
done
work="$(mktemp -d)"
chains=()
cleanup() {
  [[ ${#chains[@]} -eq 0 ]] || kill "${chains[@]}" 2>/dev/null || true
  rm -rf -- "${work}"
}
trap cleanup EXIT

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

out="${work}/out"
solc=()
[[ -z "${FORGE_SOLC:-}" ]] || solc=(--use "${FORGE_SOLC}")
(cd "${here}" && forge build "${solc[@]}" --out "${out}" --cache-path "${work}/cache" test src >/dev/null)
cd "${work}"

# chain <name> <chain id> [<anvil arguments>...]: starts a chain and sets url_<name>.
chain() {
  local name="$1" id="$2" port=
  shift 2
  anvil --chain-id "${id}" --port 0 --slots-in-an-epoch 1 "$@" >"${name}.log" 2>&1 &
  chains+=($!)
  for _ in $(seq 100); do
    port="$(sed -n 's/^Listening on 127\.0\.0\.1:\([0-9]*\)$/\1/p' "${name}.log")"
    [[ -z "${port}" ]] || break
    sleep 0.1
  done
  [[ -n "${port}" ]] || { echo "FAIL: the chain ${name} did not start" >&2; cat "${name}.log" >&2; exit 1; }
  printf -v "url_${name}" 'http://127.0.0.1:%s' "${port}"
}
url_exp='' url_exp_too='' url_copy='' url_copy_too='' url_behind='' url_wrong=''
chain exp 18880
chain copy 11155111
chain behind 18880
chain wrong 1

# The keys of anvil's published test accounts, which hold value on these chains and nowhere else.
keystore() {
  local key
  key="$(sed -n "s/^($2) \(0x[0-9a-f]\{64\}\)$/\1/p" exp.log)"
  cast wallet import "$1" --private-key "${key}" --keystore-dir "${work}" --unsafe-password test >/dev/null
  chmod 600 "$1"
}
echo test >password
chmod 600 password
keystore writer 0
keystore stranger 1
writer="$(cast wallet address --keystore writer --password-file password)"

# deploy <rpc-url> <contract> [<constructor arguments>...]: prints the address.
deploy() {
  local url="$1" name="$2"
  shift 2
  local arguments=()
  [[ $# -eq 0 ]] || arguments=(--constructor-args "$@")
  (cd "${here}" && forge create "${solc[@]}" --out "${out}" --cache-path "${work}/cache" \
    "$([[ "${name}" == StandInBridge ]] && echo test || echo src)/${name}.sol:${name}" \
    --rpc-url "${url}" --keystore "${work}/writer" --password-file "${work}/password" \
    --broadcast --json "${arguments[@]}") | jq -er '.deployedTo'
}
# The first contract of the same account on each chain, so at one address, as zkBridge's is.
bridge="$(deploy "${url_exp}" StandInBridge)"
[[ "$(deploy "${url_copy}" StandInBridge)" == "${bridge}" ]]
[[ "$(deploy "${url_behind}" StandInBridge)" == "${bridge}" ]]
export ZKBRIDGE_ADDRESS="${bridge}"
contract="$(deploy "${url_exp}" YakuzaAnchor "${writer}" "${bridge}" false)"
[[ "$(deploy "${url_behind}" YakuzaAnchor "${writer}" "${bridge}" false)" == "${contract}" ]]
witness="$(deploy "${url_copy}" YakuzaWitness "${bridge}" 131 "${contract}" false)"
code="$("${anchor}" hash "${out}/YakuzaAnchor.sol/YakuzaAnchor.json")"
copy_code="$("${anchor}" hash "${out}/YakuzaWitness.sol/YakuzaWitness.json")"
zeros="$(printf '0%.0s' {1..64})"

segment 5 ledger
segment 5 rewritten 1
# mine: enough blocks that what was sent is final.
mine() { cast rpc anvil_mine 0x8 --rpc-url "$1" >/dev/null; }
mine "${url_exp}"
mine "${url_copy}"
mine "${url_behind}"

write() {
  "${anchor}" write "${url_exp}" "$1" password "${contract}" "${code}" "${id}" "$2" "$3"
}
relay() {
  "${anchor}" relay "${url_exp}" "$1" password "${contract}" "${code}" sepolia "${witness}" \
    "${id}" "$2" "$3"
}
# second <name> <chain id>: a second node of a chain as it now is, forked from the first.
second() {
  local first="url_$1"
  chain "$1_too" "$2" --fork-url "${!first}"
}
read_into() {
  second exp 18880
  "${anchor}" read "${contract}" "${code}" "${writer}" "$1" "${url_exp}" "${url_exp_too}"
}
copy_into() {
  second copy 11155111
  "${anchor}" read-copy sepolia "${witness}" "${copy_code}" "${contract}" "$1" \
    "${url_copy}" "${url_copy_too}"
}

expect 0 "an anchor is written" write writer 3 "$(head_at ledger 3)"
EVM_ANCHOR_BLOCK=finalized expect 0 "one not yet final is not read" read_into early
same "one not yet final is not read" /dev/null early
EVM_ANCHOR_BLOCK=latest expect 0 "but is in the latest block" read_into early
same "but is in the latest block" <(line 3 "$(head_at ledger 3)") early
expect 0 "and a later one" write writer 5 "$(head_at ledger 5)"
expect 0 "writing one again is accepted" write writer 3 "$(head_at ledger 3)"
expect 2 "another account writes nothing" write stranger 5 "$(head_at rewritten 5)"
expect 1 "what is not an anchor is refused by the contract itself" \
  cast send "${contract}" 'anchor(string)' "yakuza-anchor-v1 ${id} 05 $(head_at ledger 5)" \
  --rpc-url "${url_exp}" --keystore writer --password-file password
said "what is not an anchor is refused by the contract itself" "$(cast sig 'NotALine()')"
expect 2 "a count with a leading zero is not written" write writer 05 "$(head_at ledger 5)"
expect 2 "nothing is written to a contract with other code" \
  "${anchor}" write "${url_exp}" writer password "${contract}" "${zeros}" "${id}" 5 "$(head_at rewritten 5)"
said "nothing is written to a contract with other code" "does not run the code"
expect 2 "nothing is written on another chain" \
  "${anchor}" write "${url_wrong}" writer password "${contract}" "${code}" "${id}" 5 "$(head_at ledger 5)"
said "nothing is written on another chain" "serves chain 1, not 18880"
chmod 644 writer
expect 2 "a key file that others can read is not used" write writer 5 "$(head_at ledger 5)"
said "a key file that others can read is not used" "others can reach the keystore"
chmod 600 writer
# A cast that says nothing and exits 0 when it sends, as some launchers of it do on failure.
# shellcheck disable=SC2016 # the $ names are the stand-in script's
printf '#!/bin/sh\n[ "$1" = send ] || exec %q "$@"\n' "$(command -v cast)" >silent-cast
chmod +x silent-cast
CAST_BIN="${work}/silent-cast" expect 2 "a send without a receipt is not taken as done" \
  write writer 4 "$(head_at ledger 4)"
said "a send without a receipt is not taken as done" "could not confirm"

mine "${url_exp}"
expect 0 "the anchors are read" read_into anchors
cat out.log
printf '%s\n' "$(line 3 "$(head_at ledger 3)")" "$(line 5 "$(head_at ledger 5)")" >expected
same "exactly what the writer wrote, once each and in order" expected anchors

expect 2 "nothing is copied that was not written" relay writer 4 "$(head_at ledger 4)"
said "nothing is copied that was not written" "has not been written"
expect 2 "another account copies nothing" relay stranger 5 "$(head_at ledger 5)"
ZKBRIDGE_MAX_FEE_WEI=999999999999999 expect 2 "a fee above the limit is not paid" \
  relay writer 5 "$(head_at ledger 5)"
said "a fee above the limit is not paid" "more than the 999999999999999 allowed"
start="$(cast block-number --rpc-url "${url_exp}")"
expect 0 "an anchor is sent to the bridge" relay writer 5 "$(head_at ledger 5)"
sent="$(cast logs --from-block "$((start + 1))" --address "${bridge}" \
  'Sent(uint16,address,address,bytes)' --rpc-url "${url_exp}" --json)"
[[ "$(jq 'length' <<<"${sent}")" == 1 ]]
decoded="$(cast decode-abi 'sent()(uint16,address,address,bytes)' \
  "$(jq -r '.[0].data' <<<"${sent}")" --json)"
[[ "$(jq -r '.[0]' <<<"${decoded}")" == 119 ]]
destination="$(jq -r '.[1]' <<<"${decoded}")"
source="$(jq -r '.[2]' <<<"${decoded}")"
payload="$(jq -r '.[3]' <<<"${decoded}")"
[[ "${destination,,}" == "${witness,,}" && "${source,,}" == "${contract,,}" ]]
echo "ok: sent to the witness, from the anchor contract"

# deliver <zkBridge chain id> <source> <payload>: what zkBridge's relayer does on the other chain.
deliver() {
  cast send "${bridge}" 'deliver(address,uint16,address,bytes)' "${witness}" "$1" "$2" "$3" \
    --rpc-url "${url_copy}" --keystore writer --password-file password
}
# refused <what> <error>: the last call was turned down by the contract, for this reason.
refused() {
  said "$1" "$(cast sig "$2")"
}
expect 1 "only the bridge delivers to the witness" \
  cast send "${witness}" 'zkReceive(uint16,address,uint64,bytes)' 131 "${contract}" 1 "${payload}" \
  --rpc-url "${url_copy}" --keystore writer --password-file password
refused "only the bridge delivers to the witness" 'NotTheBridge()'
expect 1 "a line from another chain is refused" deliver 119 "${contract}" "${payload}"
refused "a line from another chain is refused" 'NotTheAnchor()'
expect 1 "a line from another sender is refused" deliver 131 "${writer}" "${payload}"
refused "a line from another sender is refused" 'NotTheAnchor()'
expect 1 "a line longer than any anchor is refused" deliver 131 "${contract}" "0x$(printf '61%.0s' {1..168})"
refused "a line longer than any anchor is refused" 'NotALine()'
good="$(line 5 "$(head_at ledger 5)")"
for bad in "${good}0" "${good% *} ${good##* }X" "${good/v1/v2}" "${good^^}" "${good} " \
  "$(line '' "$(head_at ledger 5)")" "$(line 100000000000000000000 "$(head_at ledger 5)")"; do
  expect 1 "nor one that is not an anchor: ${bad:0:24}.. of ${#bad}" \
    deliver 131 "${contract}" "$(cast from-utf8 "${bad}")"
  refused "nor one that is not an anchor" 'NotALine()'
done
expect 0 "the bridge delivers the line" deliver 131 "${contract}" "${payload}"
expect 0 "a second delivery is accepted" deliver 131 "${contract}" "${payload}"
mine "${url_copy}"
expect 0 "the copy is read" copy_into bridged
same "it arrived unchanged, once" <(line 5 "$(head_at ledger 5)") bridged

# Until the required chains are read here, copies stand in for them.
cp anchors solana
cp anchors icp
expect 0 "the ledger fits with both witnesses" "${ANCHOR_VERIFY}" check "${id}" ledger \
  --solana solana --icp icp --expchain anchors --bridge bridged
expect 1 "a conflict on a witness refuses" "${ANCHOR_VERIFY}" check "${id}" rewritten \
  --solana solana --icp icp --bridge bridged

echo "as it was" >kept
expect 2 "one node is not enough" "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url_exp}"
expect 2 "nor one node twice" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url_exp}" "${url_exp}/"
said "nor one node twice" "already named"
expect 2 "nor this machine under its other name" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url_exp}" "${url_exp/127.0.0.1/localhost}"
said "nor this machine under its other name" "already named"
expect 2 "nor one host on two ports" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept https://node.example/rpc https://NODE.example.:8443/
said "nor one host on two ports" "already named"
expect 2 "nor an https node of this machine with and without its port" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept https://localhost/ https://127.0.0.1:443/
said "nor an https node of this machine with and without its port" "already named"
for url in 'https://node.example\@other.example/' 'https://user@node.example/' \
  'https://%6eode.example/' 'https://127.1/' 'https://0x7f000001/' 'https://node.example:0443/'; do
  expect 2 "a host that is not written plainly is refused: ${url}" \
    "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url}" "${url_exp}"
  said "a host that is not written plainly is refused" "with a plain host name"
done
mkdir folder
expect 2 "a directory is not taken for the anchors" read_into folder
said "a directory is not taken for the anchors" "is a directory"
cp "$(command -v cast)" ./my-cast
CAST_BIN=./my-cast expect 0 "a cast named by a relative path is found" read_into relative
expect 2 "nodes that disagree are refused" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url_exp}" "${url_behind}"
said "nodes that disagree are refused" "do not report the same anchors"
expect 2 "a node on another chain is refused" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept "${url_exp}" "${url_wrong}"
expect 2 "other code is refused" \
  "${anchor}" read "${contract}" "${zeros}" "${writer}" kept "${url_exp}" "${url_exp_too}"
said "other code is refused" "does not run the code"
expect 2 "another writer is refused" \
  "${anchor}" read "${contract}" "${code}" "${bridge}" kept "${url_exp}" "${url_exp_too}"
said "another writer is refused" "writer()(address) is"
expect 2 "a witness of another contract is refused" \
  "${anchor}" read-copy sepolia "${witness}" "${copy_code}" "${bridge}" kept \
  "${url_copy}" "${url_copy_too}"
said "a witness of another contract is refused" "sourceAnchor()(address) is"
expect 2 "the copy is not read on a mainnet" \
  "${anchor}" read-copy mainnet "${witness}" "${copy_code}" "${contract}" kept \
  "${url_copy}" "${url_copy_too}"
expect 2 "an address with no contract is refused" \
  "${anchor}" read "${writer}" "${code}" "${writer}" kept "${url_exp}" "${url_exp_too}"
said "an address with no contract is refused" "there is no contract"
expect 2 "plain HTTP to another machine is refused" \
  "${anchor}" read "${contract}" "${code}" "${writer}" kept http://192.0.2.1:8545 "${url_exp}"
expect 2 "what is not an address is refused" \
  "${anchor}" read --help "${code}" "${writer}" kept "${url_exp}" "${url_exp_too}"
same "no refused read touched the file" <(echo "as it was") kept

# Grants and revocations, in contracts of their own that only the owner writes.
keystore owner 2
owner="$(cast wallet address --keystore owner --password-file password)"
statements="$(deploy "${url_exp}" YakuzaAnchor "${owner}" "${bridge}" true)"
statements_witness="$(deploy "${url_copy}" YakuzaWitness "${bridge}" 131 "${statements}" true)"
authority="$(printf '1a%.0s' {1..32})"
digest="$(printf '2b%.0s' {1..32})"
grant="yakuza-grant-v1 ${authority} ${digest}"
revocation="yakuza-revoke-v1 ${authority} ${digest}"

# state <keystore> <grant|revoke>
state() {
  "${anchor}" --statements write "${url_exp}" "$1" password "${statements}" "${code}" \
    "$2" "${authority}" "${digest}"
}
statements_into() {
  second exp 18880
  "${anchor}" --statements read "${statements}" "${code}" "${owner}" "$1" "${url_exp}" "${url_exp_too}"
}
admits() {
  "${ADMISSION_VERIFY}" check "${authority}" "${digest}" "$@"
}

expect 0 "the owner grants a deploy" state owner grant
expect 2 "the anchoring account states nothing" state writer revoke
said "the anchoring account states nothing" "could not confirm that the statement was written"
mine "${url_exp}"
expect 0 "the statements are read" statements_into granted
same "exactly the grant" <(echo "${grant}") granted
# Until the required chains are read here, copies stand in for them.
cp granted other
expect 0 "the deploy is admitted" admits --solana granted --icp other

expect 0 "the owner revokes it" state owner revoke
mine "${url_exp}"
expect 0 "the statements are read again" statements_into revoked
same "the grant and its revocation" <(printf '%s\n' "${grant}" "${revocation}") revoked
expect 1 "a deploy revoked on EXPchain alone is refused" \
  admits --solana granted --icp other --expchain revoked

expect 0 "the revocation is sent to the bridge" \
  "${anchor}" --statements relay "${url_exp}" owner password "${statements}" "${code}" sepolia \
  "${statements_witness}" revoke "${authority}" "${digest}"
expect 0 "the bridge delivers it" \
  cast send "${bridge}" 'deliver(address,uint16,address,bytes)' "${statements_witness}" 131 \
  "${statements}" "$(cast from-utf8 "${revocation}")" \
  --rpc-url "${url_copy}" --keystore writer --password-file password
mine "${url_copy}"
second copy 11155111
expect 0 "the copy of the statements is read" \
  "${anchor}" --statements read-copy sepolia "${statements_witness}" "${copy_code}" "${statements}" \
  copied "${url_copy}" "${url_copy_too}"
same "the revocation alone arrived, unchanged" <(echo "${revocation}") copied
expect 1 "a deploy revoked on the copy alone is refused" \
  admits --solana granted --icp other --bridge copied

expect 0 "granting it again is accepted" state owner grant
mine "${url_exp}"
expect 0 "the statements are read once more" statements_into again
same "and nothing was added" revoked again
expect 1 "so a revoked deploy stays refused" admits --solana granted --icp other --expchain again

# A contract takes one kind of line, so the anchoring account cannot put a grant where a host reads.
# send_line <keystore> <contract> <line>
send_line() {
  cast send "$2" 'anchor(string)' "$3" --rpc-url "${url_exp}" --keystore "$1" --password-file password
}
expect 1 "the anchor contract takes no statement" send_line writer "${contract}" "${grant}"
said "the anchor contract takes no statement" "$(cast sig 'NotALine()')"
expect 1 "a statements contract takes no anchor" \
  send_line owner "${statements}" "$(line 3 "$(head_at ledger 3)")"
said "a statements contract takes no anchor" "$(cast sig 'NotALine()')"
second exp 18880
expect 2 "an anchor contract is not read for statements" \
  "${anchor}" --statements read "${contract}" "${code}" "${writer}" kept "${url_exp}" "${url_exp_too}"
said "an anchor contract is not read for statements" "statements()(bool) is"
second exp 18880
expect 2 "nor a statements contract for anchors" \
  "${anchor}" read "${statements}" "${code}" "${owner}" kept "${url_exp}" "${url_exp_too}"
said "nor a statements contract for anchors" "statements()(bool) is"

for bad in "yakuza-grant-v2 ${authority} ${digest}" "${grant}0" \
  "yakuza-revoke-v1 ${authority}-${digest}" "yakuza-grant-v1 ${authority} ${digest^^}" \
  "yakuza-revoke-v1 ${authority}  ${digest:1}" "yakuza-grant-v1 ${authority}" \
  "yakuza-revoke-v1 ${digest}${authority}0" "yakuza-grant-v1 ${id} 3 ${digest}" \
  "yakuza-anchor-v1 ${authority} ${digest}"; do
  expect 1 "the contract refuses what is not a statement: ${bad:0:24}.. of ${#bad}" \
    send_line owner "${statements}" "${bad}"
  said "the contract refuses what is not a statement" "$(cast sig 'NotALine()')"
done
