#!/usr/bin/env bash
# Writes a ledger's anchors to Solana, and reads back the ones the anchoring key wrote.
#
#   anchor-solana.sh write <rpc-url> <key-file> <ledger-id> <count> <head>
#   anchor-solana.sh read  <rpc-url> <anchoring-address> <anchors-file>
#
# An anchor is the memo of a transaction that the anchoring key signed. `write` needs ANCHOR_VERIFY,
# the anchor_verify binary, and the solana command line, which SOLANA names if it is not `solana`.
# `read` needs only curl and jq, and writes the file that `anchor_verify check --solana` takes.
# It exits 0 if done and 2 if it could not: `read` then leaves the file as it was.
#
# The chain is Solana devnet. SOLANA_ANCHOR_CHAIN names another by the first 32 characters of its
# genesis hash, for a local chain. Mainnet is always refused.
#
# The key stays on the host, where no workload can reach it, and signs nothing else.
#
# What reading trusts: this script, curl, jq, and the RPC node, to answer for the right chain and to
# return the whole history of the address. A node that has dropped old transactions, as public nodes
# do in time, hides the anchors in them.
set -uo pipefail
umask 077

# The first 32 characters of each genesis hash, as CAIP-2 names Solana's chains.
devnet=EtWTRABZaYq6iMfeYKouRu166VU2xqa1
mainnet=5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp
tag=yakuza-anchor-v1

fail() {
  echo "anchor-solana: $*" >&2
  exit 2
}

base58() {
  [[ "$1" =~ ^[1-9A-HJ-NP-Za-km-z]+$ ]] && ((${#1} >= $2 && ${#1} <= $3))
}

# Refuses a URL that could be read or changed on the way: plain HTTP is for this machine only.
endpoint() {
  url="$1"
  [[ "${url}" =~ ^https://[^[:space:]]+$ ]] ||
    [[ "${url}" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[^[:space:]]*)?$ ]] ||
    fail "the RPC URL must be https, or http on this machine"
}

# rpc <method> <parameters>: prints {"result": ...} or fails.
rpc() {
  local body reply
  body="$(jq -cn --arg method "$1" --argjson params "$2" \
    '{jsonrpc: "2.0", id: 1, method: $method, params: $params}')" || return 1
  reply="$(curl -sS --fail --proto '=https,http' --max-time 30 --max-filesize 20000000 --retry 5 \
    -H 'content-type: application/json' --data-binary "${body}" -- "${url}")" || return 1
  jq -ce 'if type == "object" and has("result") and (has("error") | not)
          then {result} else error("not a result") end' <<<"${reply}"
}

# Refuses to go on unless the node answers for the chain expected.
chain() {
  local want="${SOLANA_ANCHOR_CHAIN:-${devnet}}" got
  got="$(rpc getGenesisHash '[]' | jq -er '.result | strings')" ||
    fail "could not ask the node which chain it serves"
  [[ "${got:0:32}" != "${mainnet}" ]] || fail "this is mainnet, where nothing is anchored"
  [[ "${got:0:32}" == "${want}" ]] ||
    fail "the node serves the chain ${got}, not the one expected (devnet unless SOLANA_ANCHOR_CHAIN says)"
}

# The anchor lines of one transaction, if the anchoring key signed it and it took effect. The node
# says which instructions are memos, so that every version of the memo program counts. $marked says
# that the node's list showed the tag in this transaction's memo: then a line must come of it.
# shellcheck disable=SC2016 # the $ names are jq's
memos='
  .result
  | if . == null or .meta == null then error("no such transaction") else . end
  | if .transaction.signatures[0] != $signature then error("another transaction") else . end
  | select(.meta.err == null)
  | select(any(.transaction.message.accountKeys[]; .pubkey == $key and .signer == true))
  | [.transaction.message.instructions[]
      | select(.program == "spl-memo")
      | .parsed
      | strings
      | select(startswith($tag + " "))]
  | if $marked and length == 0 then error("an anchor memo that cannot be read") else .[] end
  | if contains("\n") then error("an anchor memo of more than one line") else . end
'

write_anchor() {
  local keyfile="$1" solana="${SOLANA:-solana}" line mode address
  [[ -n "${ANCHOR_VERIFY:-}" && -x "${ANCHOR_VERIFY}" ]] || fail "set ANCHOR_VERIFY to the anchor_verify binary"
  [[ -f "${keyfile}" && ! -L "${keyfile}" && -O "${keyfile}" ]] ||
    fail "the key file must be a regular file of your own"
  mode="$(stat -c %a -- "${keyfile}")" || fail "could not look at the key file"
  (((8#${mode} & 8#077) == 0)) || fail "others can reach the key file: chmod 600 it"
  line="$("${ANCHOR_VERIFY}" line "$2" "$3" "$4")" || fail "that is not an anchor"
  chain

  # A configuration file that is not there, so that nothing of the user's own settings is used.
  local cli=("${solana}" --config "${work}/config.yml")
  address="$("${cli[@]}" address --keypair "${keyfile}")" || fail "could not read the key"
  base58 "${address}" 32 44 || fail "the key's address is not one"
  if ! "${cli[@]}" transfer "${address}" 0 --url "${url}" --keypair "${keyfile}" \
    --fee-payer "${keyfile}" --commitment finalized --allow-unfunded-recipient \
    --with-memo "${line}" >"${work}/sent" 2>&1; then
    tail -n 5 "${work}/sent" >&2
    fail "could not confirm that the anchor was written: read it back before writing it again"
  fi
  echo "written by ${address}: ${line}"
}

read_anchors() {
  local key="$1" out="$2" before=null page signatures signature marked transaction pages=0 next
  base58 "${key}" 32 44 || fail "the anchoring address is not one"
  chain
  : >"${work}/newest-first"
  while :; do
    ((pages += 1))
    ((pages <= 1000)) || fail "the address has too long a history"
    page="$(rpc getSignaturesForAddress "$(jq -cn --arg address "${key}" --argjson before "${before}" \
      '[$address, {limit: 1000, commitment: "finalized"}
        + (if $before == null then {} else {before: $before} end)]')")" ||
      fail "could not list the address's transactions"
    signatures="$(jq -r --arg tag "${tag}" 'if (.result | type) != "array" then error("not a list")
      else .result[] | select(.err == null)
        | "\(.signature) \((.memo // "") | contains($tag + " "))" end' <<<"${page}")" ||
      fail "the list of transactions is not one"
    [[ "$(jq '.result | length' <<<"${page}")" != 0 ]] || break
    while read -r signature marked; do
      [[ -n "${signature}" ]] || continue
      base58 "${signature}" 64 90 || fail "a signature in the list is not one"
      transaction="$(rpc getTransaction "$(jq -cn --arg signature "${signature}" \
        '[$signature, {encoding: "jsonParsed", commitment: "finalized",
          maxSupportedTransactionVersion: 0}]')")" || fail "could not fetch ${signature}"
      jq -r --arg key "${key}" --arg signature "${signature}" --arg tag "${tag}" \
        --argjson marked "${marked}" "${memos}" <<<"${transaction}" >>"${work}/newest-first" ||
        fail "could not take the anchors of ${signature}"
    done <<<"${signatures}"
    next="$(jq -ce '.result[-1].signature | strings' <<<"${page}")" || fail "the list has no end"
    [[ "${next}" != "${before}" ]] || fail "the node lists the same transactions again"
    before="${next}"
  done

  # Written whole or not at all.
  partial="$(mktemp -- "${out}.XXXXXX")" || fail "could not write ${out}"
  tac -- "${work}/newest-first" >"${partial}" || fail "could not write ${out}"
  mv -f -- "${partial}" "${out}" || fail "could not write ${out}"
  echo "read $(wc -l <"${out}") anchor lines written by ${key}"
}

work="$(mktemp -d)" || fail "could not make a directory to work in"
partial=
trap 'rm -rf -- "${work}"; [[ -z "${partial}" ]] || rm -f -- "${partial}"' EXIT

case "${1:-}" in
  write)
    [[ $# -eq 6 ]] || fail "write takes a URL, a key file, a ledger id, a count and a head"
    endpoint "$2"
    write_anchor "${@:3}"
    ;;
  read)
    [[ $# -eq 4 ]] || fail "read takes a URL, the anchoring address and a file for the anchors"
    endpoint "$2"
    read_anchors "$3" "$4"
    ;;
  *) fail "usage: anchor-solana.sh write|read <rpc-url> ..." ;;
esac
