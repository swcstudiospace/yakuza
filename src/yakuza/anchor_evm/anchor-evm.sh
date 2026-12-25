#!/usr/bin/env bash
# Writes a ledger's anchors to the anchor contract on EXPchain testnet, has zkBridge copy them to a
# second testnet, and reads both back. With --statements it does the same for the grants and
# revocations that admit deploys.
#
#   anchor-evm.sh write <rpc-url> <keystore> <password-file> <contract> <code-sha256> <ledger-id> <count> <head>
#   anchor-evm.sh relay <rpc-url> <keystore> <password-file> <contract> <code-sha256> <copy-chain> <witness> <ledger-id> <count> <head>
#   anchor-evm.sh read      <contract> <code-sha256> <writer> <anchors-file> <rpc-url> <rpc-url>...
#   anchor-evm.sh read-copy <copy-chain> <witness> <code-sha256> <contract> <anchors-file> <rpc-url> <rpc-url>...
#   anchor-evm.sh hash <artifact>
#
# With --statements first, `write` and `relay` take `grant|revoke <authority> <deploy>` where they
# take a ledger id, a count and a head, and `read` and `read-copy` write the files that
# `admission_verify check --expchain` and `--bridge` take. ADMISSION_VERIFY names admission_verify.
# Statements need contracts of their own, deployed to hold statements and with the owner's account
# as writer: a contract takes one kind of line only. The owner's key never goes to a host that runs
# sandboxes: write from the owner's own machine, and give hosts only what reading takes. Below,
# "anchor" stands for either.
#
# <contract> is the YakuzaAnchor on EXPchain and <witness> the YakuzaWitness that holds its copy.
# <copy-chain> is sepolia or bsc-testnet. <keystore> is an encrypted key file that `cast wallet`
# makes. `hash` prints the <code-sha256> of a contract from what `forge build` wrote for it in out/.
#
# `write`, `relay` and `read` take these chains only, so no mainnet is ever used. `write` and
# `relay` spend testnet gas, and `relay` pays zkBridge's fee up to ZKBRIDGE_MAX_FEE_WEI (0.01 of the
# chain's token unless set).
#
# All but `hash` need Foundry's cast, which CAST_BIN names if it is not `cast`, and jq. `write` and
# `relay` also need anchor_verify, which ANCHOR_VERIFY names. `read` and `read-copy` write the files
# that `anchor_verify check --expchain` and `--bridge` take. It exits 0 if done and 2 if it could
# not: a read then leaves the file as it was.
#
# What reading trusts. A node's answer carries no proof here, so two nodes or more are asked and
# must report the same anchors, which holds as long as one of them is honest. Choose nodes run by
# different parties, none by whoever holds the ledger, and take their addresses from nobody who
# holds it: this script cannot tell that two addresses lead to one server. Each node must show the code with the hash
# given, and the settings given: code that has no way to change a setting or take a line out.
# These are witnesses. The required anchors are on Solana and ICP.
set -uo pipefail
umask 077

# zkBridge's contract, at the same address on each testnet, as Polyhedra's documentation gives it.
# ZKBRIDGE_ADDRESS names another, for a local chain.
bridge_address="${ZKBRIDGE_ADDRESS:-0xa8a4547Be2eCe6Dde2Dd91b4A5adFe4A043b21C7}"
max_fee="${ZKBRIDGE_MAX_FEE_WEI:-10000000000000000}"
# A block that the chain will not take back. EVM_ANCHOR_BLOCK names `safe` or `latest` for a node
# that does not know the tag.
block_tag="${EVM_ANCHOR_BLOCK:-finalized}"
cast="${CAST_BIN:-cast}"
anchor_line='^yakuza-anchor-v1 [0-9a-f]{64} (0|[1-9][0-9]*) [0-9a-f]{64}$'
statement_line='^yakuza-(grant|revoke)-v1 [0-9a-f]{64} [0-9a-f]{64}$'
# Nothing from the caller's environment may choose a key, a node or a setting of cast's.
unset "${!ETH_@}" "${!FOUNDRY_@}" "${!CAST_@}"
# cast is run from another directory, so a path to it cannot stay relative.
[[ "${cast}" != */* ]] || cast="$(realpath -- "${cast}")" || exit 2

# Each chain's own id, and zkBridge's id for it.
expchain_id=18880
expchain_zk=131

fail() {
  echo "anchor-evm: $*" >&2
  exit 2
}

# What is read and written, and the tool that knows its lines.
wanted="${anchor_line}" holds_statements=false noun=anchor a_line="an anchor"
verifier="${ANCHOR_VERIFY:-}" verifier_name=ANCHOR_VERIFY
if [[ "${1:-}" == --statements ]]; then
  shift
  wanted="${statement_line}" holds_statements=true noun=statement a_line="a statement"
  verifier="${ADMISSION_VERIFY:-}" verifier_name=ADMISSION_VERIFY
fi

# copy_chain <name>: sets the ids of the chain that holds the copy.
copy_chain() {
  case "$1" in
    sepolia) copy_id=11155111 copy_zk=119 ;;
    bsc-testnet) copy_id=97 copy_zk=103 ;;
    *) fail "the copy is on sepolia or bsc-testnet" ;;
  esac
}

# Refuses a URL that could be read or changed on the way: plain HTTP is for this machine only. The
# host has to be written the one way that cast reads it: no user name, no backslash, no percent
# signs and no other spellings of an address, so that two different looking URLs are not one server
# by the way they are written.
endpoint() {
  local label='[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?' last='[a-zA-Z]([a-zA-Z0-9-]*[a-zA-Z0-9])?'
  local byte='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  local host="((${label}\.)*${last}\.?|(${byte}\.){3}${byte}|\[::1\])"
  local rest='(:[1-9][0-9]{0,4})?(/[^[:space:]\\#]*)?$'
  [[ "$1" =~ ^https://${host}${rest} ]] ||
    [[ "$1" =~ ^http://(127\.0\.0\.1|localhost)${rest} ]] ||
    fail "the RPC URL must be https, or http on this machine, with a plain host name"
}

address() {
  [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]] || fail "$2 is not an address"
}

code_hash() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || fail "the code hash is 64 lowercase hexadecimal digits"
}

# run <cast arguments>...: cast, away from any configuration file of the caller's.
run() {
  (cd -- "${work}" && "${cast}" "$@" --rpc-url "${url}" --rpc-timeout 30)
}

# The node must answer for this chain.
chain() {
  local got
  got="$(run chain-id)" || fail "could not ask the node which chain it serves"
  [[ "${got}" == "$1" ]] || fail "the node serves chain ${got}, not $1"
}

# The SHA-256 of code given in hexadecimal.
sha256_of() {
  local digits="${1#0x}"
  [[ -n "${digits}" && "${digits}" =~ ^[0-9a-fA-F]+$ ]] || return 1
  printf '%s' "${digits^^}" | basenc --base16 -d | sha256sum | cut -d ' ' -f 1
}

# call <contract> <signature> <arguments>...: what the contract answers at ${block}, as JSON.
call() {
  run call "$@" --block "${block}" --json
}

# What cast prints is checked whatever it exits with: an empty or unexpected answer is a failure.
# one <contract> <signature> <arguments>...: an answer of one value.
one() {
  local reply
  reply="$(call "$@")" || return 1
  jq -ser 'if length == 1 and (.[0] | type) == "array" and (.[0] | length) == 1
    then .[0][0] | tostring else error("not one value") end' <<<"${reply}"
}

# Refuses a contract that does not run the code with this hash at ${block}.
sealed() {
  local contract="$1" want="$2" code got
  code="$(run code "${contract}" --block "${block}")" || fail "could not read the contract's code"
  got="$(sha256_of "${code}")" || fail "there is no contract at ${contract}"
  [[ "${got}" == "${want}" ]] || fail "the contract at ${contract} does not run the code with that hash"
}

# setting <contract> <signature> <expected>: the contract must have it at ${block}.
setting() {
  local got
  got="$(one "$1" "$2")" || fail "could not read the contract's $2"
  [[ "${got,,}" == "${3,,}" ]] || fail "the contract's $2 is ${got}, not $3"
}

own_file() {
  local mode
  [[ -f "$1" && ! -L "$1" && -O "$1" ]] || fail "$2 must be a regular file of your own"
  mode="$(stat -c %a -- "$1")" || fail "could not look at $2"
  (((8#${mode} & 8#077) == 0)) || fail "others can reach $2: chmod 600 it"
}

anchor_line_of() {
  local line
  [[ -n "${verifier}" && -x "${verifier}" ]] ||
    fail "set ${verifier_name} to the ${verifier_name,,} binary"
  line="$("${verifier}" line "$1" "$2" "$3")" || fail "that is not ${a_line}"
  printf '%s\n' "${line}"
}

# send <keystore> <password-file> <arguments of cast send>...: sends and waits until it is in a
# block and succeeded.
send() {
  local keystore="$1" password="$2" receipt
  shift 2
  receipt="$(run send "$@" --keystore "${keystore}" --password-file "${password}" --json)" || return 1
  jq -se 'length == 1 and .[0].status == "0x1"' <<<"${receipt}" >/dev/null
}

holds() {
  [[ "$(one "$1" 'holds(string)(bool)' "$2")" == true ]]
}

# prepare_send <rpc-url> <keystore> <password-file> <contract> <code-sha256>
prepare_send() {
  url="$1"
  endpoint "${url}"
  own_file "$2" "the keystore"
  own_file "$3" "the password file"
  address "$4" "the anchor contract"
  code_hash "$5"
  chain "${expchain_id}"
  block=latest
  sealed "$4" "$5"
}

write_anchor() {
  local keystore password contract="$4" line
  keystore="$(realpath -- "$2")" || fail "there is no keystore"
  password="$(realpath -- "$3")" || fail "there is no password file"
  line="$(anchor_line_of "$6" "$7" "$8")" || exit 2
  prepare_send "$1" "${keystore}" "${password}" "${contract}" "$5"
  send "${keystore}" "${password}" "${contract}" 'anchor(string)' "${line}" ||
    fail "could not confirm that the ${noun} was written: check that the key is the contract's writer and read the list; writing it again adds nothing"
  holds "${contract}" "${line}" || fail "the contract does not hold the ${noun} that was sent"
  echo "written to ${contract}: ${line}"
}

relay_anchor() {
  local keystore password contract="$4" witness="$7" line fee
  keystore="$(realpath -- "$2")" || fail "there is no keystore"
  password="$(realpath -- "$3")" || fail "there is no password file"
  copy_chain "$6"
  address "${witness}" "the witness contract"
  address "${bridge_address}" "zkBridge's address"
  [[ "${max_fee}" =~ ^(0|[1-9][0-9]{0,17})$ ]] || fail "ZKBRIDGE_MAX_FEE_WEI is a number of wei below 10^18"
  line="$(anchor_line_of "$8" "$9" "${10}")" || exit 2
  prepare_send "$1" "${keystore}" "${password}" "${contract}" "$5"
  setting "${contract}" 'bridge()(address)' "${bridge_address}"
  holds "${contract}" "${line}" || fail "that ${noun} has not been written, so there is nothing to copy"
  fee="$(one "${bridge_address}" 'estimateFee(uint16)(uint256)' "${copy_zk}")" ||
    fail "could not ask zkBridge its fee"
  [[ "${fee}" =~ ^(0|[1-9][0-9]*)$ ]] || fail "zkBridge's fee is not a number: ${fee}"
  ((${#fee} <= 18 && fee <= max_fee)) ||
    fail "zkBridge asks ${fee} wei, more than the ${max_fee} allowed (ZKBRIDGE_MAX_FEE_WEI)"
  send "${keystore}" "${password}" "${contract}" 'relay(string,uint16,address)' \
    "${line}" "${copy_zk}" "${witness}" --value "${fee}" ||
    fail "could not confirm that the copy was sent: sending it again adds nothing to the copy"
  echo "sent to zkBridge for ${witness} on $6, for a fee of ${fee} wei: ${line}"
}

# What tells one node from another, to catch the same node named twice: the host of a URL that
# `endpoint` took, whatever its port or path, or the port of a node on this machine, under any of its
# names. It catches a mistake, not a lie: two names can still lead to one server, so the caller has
# to choose nodes of different parties.
node_of() {
  local host="${1#*://}" port=443
  [[ "$1" == https://* ]] || port=80
  host="${host%%[/?]*}"
  if [[ "${host}" =~ ^(.*):([0-9]+)$ ]]; then
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
  fi
  host="${host,,}"
  host="${host%.}"
  if [[ "${host}" =~ ^(localhost|127\..*|0\.0\.0\.0|\[::1\])$ ]]; then
    printf 'this machine, port %d\n' "${port}"
  else
    printf '%s\n' "${host}"
  fi
}

# lines <contract> <file>: every line that the node reports at ${block}.
lines() {
  local contract="$1" file="$2" count start=0 pages=0 reply found held
  count="$(one "${contract}" 'count()(uint256)')" || fail "could not count the ${noun}s"
  [[ "${count}" =~ ^(0|[1-9][0-9]{0,8})$ ]] || fail "the number of lines is not believable: ${count}"
  : >"${file}"
  while ((start < count)); do
    ((pages += 1))
    ((pages <= 1000)) || fail "the contract's list is too long"
    reply="$(call "${contract}" 'page(uint256)(string[])' "${start}")" || fail "could not read the ${noun}s"
    found="$(jq -ser --arg line "${wanted}" '
      if length == 1 and (.[0] | type) == "array" and (.[0] | length) == 1
         and (.[0][0] | type) == "array" and (.[0][0] | length) > 0
         and all(.[0][0][]; type == "string" and (contains("\n") | not) and test($line))
      then .[0][0][] else error("not the lines asked for") end' <<<"${reply}")" ||
      fail "the answer is not a list of ${noun} lines"
    printf '%s\n' "${found}" >>"${file}" || fail "could not take the answer in"
    held="$(wc -l <<<"${found}")" || fail "could not take the answer in"
    ((start += held))
  done
  ((start == count)) || fail "the list and its count do not match"
}

# read_nodes <chain-id> <contract> <code-sha256> <anchors-file> <signature> <expected>
# (pairs of settings, ended by --) <rpc-url>...
read_nodes() {
  local id="$1" contract="$2" hash="$3" out="$4" node number=0 seen="" settings=() index
  shift 4
  while [[ "$1" != -- ]]; do
    settings+=("$1" "$2")
    shift 2
  done
  shift
  (($# >= 2)) || fail "ask two nodes or more"
  [[ ! -d "${out}" ]] || fail "${out} is a directory, not a file for the anchors"
  for node in "$@"; do
    endpoint "${node}"
    [[ "${seen}" != *"|$(node_of "${node}")|"* ]] || fail "${node} is a node already named"
    seen+="|$(node_of "${node}")|"
  done
  case "${block_tag}" in
    finalized | safe | latest) ;;
    *) fail "EVM_ANCHOR_BLOCK is finalized, safe or latest" ;;
  esac

  # What is written is dated when the read began, so its age says how old what it holds may be.
  : >"${work}/began" || fail "could not mark when the read began"
  for url in "$@"; do
    ((number += 1))
    chain "${id}"
    # One block of this node, so that the code, the settings and the lines go together.
    block="$(run block "${block_tag}" --field number)" || fail "could not ask for the ${block_tag} block"
    [[ "${block}" =~ ^(0|[1-9][0-9]*)$ ]] || fail "the node's ${block_tag} block has no number"
    sealed "${contract}" "${hash}"
    for ((index = 0; index < ${#settings[@]}; index += 2)); do
      setting "${contract}" "${settings[index]}" "${settings[index + 1]}"
    done
    lines "${contract}" "${work}/node-${number}"
    LC_ALL=C sort -u "${work}/node-${number}" >"${work}/set-${number}" || fail "could not compare"
    cmp -s "${work}/set-1" "${work}/set-${number}" ||
      fail "the nodes do not report the same ${noun}s: one of them is behind, hides some or adds some"
  done

  # Written whole or not at all.
  partial="$(mktemp -- "${out}.XXXXXX")" || fail "could not write ${out}"
  cat -- "${work}/node-1" >"${partial}" || fail "could not write ${out}"
  touch -m -r "${work}/began" -- "${partial}" || fail "could not date ${out}"
  mv -fT -- "${partial}" "${out}" || fail "could not write ${out}"
  echo "read $(wc -l <"${out}") ${noun} lines from ${contract}, as ${number} nodes report them"
}

artifact_hash() {
  local code
  code="$(jq -er '.deployedBytecode.object | strings' -- "$1")" || fail "$1 is not a forge artifact"
  sha256_of "${code}" || fail "$1 has no deployed code"
}

work="$(mktemp -d)" || fail "could not make a directory to work in"
partial=
trap 'rm -rf -- "${work}"; [[ -z "${partial}" ]] || rm -f -- "${partial}"' EXIT

case "${1:-}" in
  write)
    [[ $# -eq 9 ]] || fail "write takes a URL, a keystore, its password file, a contract, its code hash, a ledger id, count and head (or grant|revoke, authority and deploy)"
    write_anchor "${@:2}"
    ;;
  relay)
    [[ $# -eq 11 ]] || fail "relay takes a URL, a keystore, its password file, a contract, its code hash, the copy's chain, a witness, a ledger id, a count and a head"
    relay_anchor "${@:2}"
    ;;
  read)
    [[ $# -ge 7 ]] || fail "read takes a contract, its code hash, its writer, a file for the anchors and two nodes or more"
    address "$2" "the anchor contract"
    code_hash "$3"
    address "$4" "the writer"
    read_nodes "${expchain_id}" "$2" "$3" "$5" \
      'writer()(address)' "$4" \
      'statements()(bool)' "${holds_statements}" -- "${@:6}"
    ;;
  read-copy)
    [[ $# -ge 8 ]] || fail "read-copy takes the copy's chain, a witness, its code hash, the anchor contract, a file for the anchors and two nodes or more"
    copy_chain "$2"
    address "$3" "the witness contract"
    code_hash "$4"
    address "$5" "the anchor contract"
    address "${bridge_address}" "zkBridge's address"
    read_nodes "${copy_id}" "$3" "$4" "$6" \
      'bridge()(address)' "${bridge_address}" \
      'sourceChainId()(uint16)' "${expchain_zk}" \
      'sourceAnchor()(address)' "$5" \
      'statements()(bool)' "${holds_statements}" -- "${@:7}"
    ;;
  hash)
    [[ $# -eq 2 ]] || fail "hash takes a forge artifact"
    artifact_hash "$2"
    ;;
  *) fail "usage: anchor-evm.sh [--statements] write|relay|read|read-copy|hash ..." ;;
esac
