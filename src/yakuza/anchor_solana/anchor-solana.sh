#!/usr/bin/env bash
# Writes a ledger's anchors to Solana, and reads back the ones the anchoring key wrote. With
# --statements it does the same for the grants and revocations that admit deploys.
#
#   anchor-solana.sh write <rpc-url> <key-file> <ledger-id> <count> <head>
#   anchor-solana.sh read  <anchoring-address> <anchors-file> <rpc-url> <rpc-url>...
#   anchor-solana.sh --statements write <rpc-url> <key-file> grant|revoke <authority> <deploy>
#   anchor-solana.sh --statements read  <owner-address> <statements-file> <rpc-url> <rpc-url>...
#
# An anchor is the memo of a transaction that the anchoring key signed. ANCHOR_VERIFY names the
# anchor_verify binary. A statement is the memo of a transaction that the owner's key signed,
# ADMISSION_VERIFY names the admission_verify binary, and `read` writes the file that
# `admission_verify check --solana` takes. Below, "anchor" stands for either. `write` also needs the solana command line, which SOLANA names if it is not
# `solana`. `read` also needs curl, jq and openssl 3, and writes the file that
# `anchor_verify check --solana` takes. It exits 0 if done and 2 if it could not: `read` then
# leaves the file as it was.
#
# The chain is Solana devnet. SOLANA_ANCHOR_CHAIN names another by the first 32 characters of its
# genesis hash, for a local chain. Mainnet is always refused.
#
# The anchoring key stays on the host, where no workload can reach it, and signs nothing else. The
# owner's key is another one and never goes to a host that runs sandboxes: write statements from
# the owner's own machine, and give hosts only the address, which is all that reading takes. A key
# that has signed an anchor is on such a host, so `read` refuses its statements.
#
# What reading trusts. No node can make up an anchor: each is taken from a transaction whose
# signature by the anchoring key is verified here. A node can hide one, or call a transaction
# that failed a good one. So two nodes or more are asked and must report the same anchors, which
# holds as long as one of them is honest and still has the whole history. Choose nodes run by
# different parties, none by whoever holds the ledger.
set -uo pipefail
umask 077

# The first 32 characters of each genesis hash, as CAIP-2 names Solana's chains.
devnet=EtWTRABZaYq6iMfeYKouRu166VU2xqa1
mainnet=5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp
fail() {
  echo "anchor-solana: $*" >&2
  exit 2
}

# What is read and written, the tool that knows its lines, and what marks its memos.
a_line="an anchor" noun=anchor verifier="${ANCHOR_VERIFY:-}" verifier_name=ANCHOR_VERIFY
marks='yakuza-anchor-v1 '
if [[ "${1:-}" == --statements ]]; then
  shift
  a_line="a statement" noun=statement verifier="${ADMISSION_VERIFY:-}" verifier_name=ADMISSION_VERIFY
  marks='yakuza-(anchor|grant|revoke)-v1 '
fi

need_verifier() {
  [[ -n "${verifier}" && -x "${verifier}" ]] ||
    fail "set ${verifier_name} to the ${verifier_name,,} binary"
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
  reply="$(curl -sS --fail --proto '=https,http' --proto-redir '=https' --max-time 30 --max-filesize 20000000 --retry 5 \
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

# The bytes of one transaction, in base64, if it took effect.
# shellcheck disable=SC2016 # the $ names are jq's
effective='
  .result
  | if . == null or .meta == null then error("no such transaction") else . end
  | select(.meta.err == null)
  | if (.transaction | type) == "array" and .transaction[1] == "base64"
    then .transaction[0] else error("not the transaction as sent") end
'

write_anchor() {
  local keyfile="$1" solana="${SOLANA:-solana}" line mode address
  need_verifier
  [[ -f "${keyfile}" && ! -L "${keyfile}" && -O "${keyfile}" ]] ||
    fail "the key file must be a regular file of your own"
  mode="$(stat -c %a -- "${keyfile}")" || fail "could not look at the key file"
  (((8#${mode} & 8#077) == 0)) || fail "others can reach the key file: chmod 600 it"
  line="$("${verifier}" line "$2" "$3" "$4")" || fail "that is not ${a_line}"
  chain

  # A configuration file that is not there, so that nothing of the user's own settings is used.
  local cli=("${solana}" --config "${work}/config.yml")
  address="$("${cli[@]}" address --keypair "${keyfile}")" || fail "could not read the key"
  base58 "${address}" 32 44 || fail "the key's address is not one"
  if ! "${cli[@]}" transfer "${address}" 0 --url "${url}" --keypair "${keyfile}" \
    --fee-payer "${keyfile}" --commitment finalized --allow-unfunded-recipient \
    --with-memo "${line}" >"${work}/sent" 2>&1; then
    tail -n 5 "${work}/sent" >&2
    fail "could not confirm that the ${noun} was written: read it back before writing it again"
  fi
  echo "written by ${address}: ${line}"
}

# anchors <key> <signature> <marked>: the anchor lines of one transaction, last first, once the
# key's signature of it has verified. None if the key did not sign it or it failed. <marked> says
# that the node's list showed the tag in its memo: then, if the key signed it, a line must come.
anchors() {
  local key="$1" signature="$2" marked="$3" transaction encoded status=0
  transaction="$(rpc getTransaction "$(jq -cn --arg signature "${signature}" \
    '[$signature, {encoding: "base64", commitment: "finalized",
      maxSupportedTransactionVersion: 0}]')")" || fail "could not fetch ${signature}"
  encoded="$(jq -r "${effective}" <<<"${transaction}")" || fail "could not take in ${signature}"
  [[ -n "${encoded}" ]] || return 0
  base64 -d <<<"${encoded}" >"${work}/transaction" || fail "${signature} is not base64"

  "${verifier}" transaction "${key}" "${signature}" "${work}/transaction" \
    "${work}/message" "${work}/signature" "${work}/public" >"${work}/memos" || status=$?
  case "${status}" in
    0) ;;
    1) return 0 ;;
    *) fail "could not read ${signature}" ;;
  esac
  openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "${work}/public" \
    -in "${work}/message" -sigfile "${work}/signature" >/dev/null 2>&1 ||
    fail "the key did not sign ${signature}, whatever the node says"
  [[ "${marked}" == false || -s "${work}/memos" ]] ||
    fail "${a_line} memo that cannot be read in ${signature}"
  # admission_verify prints the key's anchors too, so that they are seen here.
  if [[ "${noun}" == statement ]] && grep -q '^yakuza-anchor-v1 ' "${work}/memos"; then
    fail "the key has signed an anchor, so it is no owner's key: ${signature}"
  fi
  cat -- "${work}/memos"
}

# history <key> <file>: writes the anchor lines that the node reports, newest first.
history() {
  local key="$1" lines="$2" before=null page signatures signature marked pages=0 next
  chain
  : >"${lines}"
  while :; do
    ((pages += 1))
    ((pages <= 1000)) || fail "the address has too long a history"
    page="$(rpc getSignaturesForAddress "$(jq -cn --arg address "${key}" --argjson before "${before}" \
      '[$address, {limit: 1000, commitment: "finalized"}
        + (if $before == null then {} else {before: $before} end)]')")" ||
      fail "could not list the address's transactions"
    signatures="$(jq -r --arg marks "${marks}" 'if (.result | type) != "array" then error("not a list")
      else .result[] | select(.err == null)
        | "\(.signature) \((.memo // "") | test($marks))" end' <<<"${page}")" ||
      fail "the list of transactions is not one"
    [[ "$(jq '.result | length' <<<"${page}")" != 0 ]] || break
    while read -r signature marked; do
      [[ -n "${signature}" ]] || continue
      base58 "${signature}" 64 90 || fail "a signature in the list is not one"
      anchors "${key}" "${signature}" "${marked}" >>"${lines}"
    done <<<"${signatures}"
    next="$(jq -ce '.result[-1].signature | strings' <<<"${page}")" || fail "the list has no end"
    [[ "${next}" != "${before}" ]] || fail "the node lists the same transactions again"
    before="${next}"
  done
}

# The machine and port a URL reaches, so that one node is not asked twice and counted as two.
node_of() {
  local rest="${1#*://}"
  rest="${rest%%[/?#]*}"
  rest="${rest##*@}"
  if [[ "$1" == https://* ]]; then rest="${rest%:443}"; else rest="${rest%:80}"; fi
  rest="${rest,,}"
  printf '%s\n' "${rest%.}"
}

read_anchors() {
  local key="$1" out="$2" node number=0 seen=" "
  shift 2
  need_verifier
  base58 "${key}" 32 44 || fail "the key's address is not one"
  for node in "$@"; do
    endpoint "${node}"
    [[ "${seen}" != *" $(node_of "${node}") "* ]] || fail "${node} is a node already named"
    seen+="$(node_of "${node}") "
  done

  # What is written is dated when the read began, so its age says how old what it holds may be.
  : >"${work}/began" || fail "could not mark when the read began"
  for node in "$@"; do
    ((number += 1))
    url="${node}"
    history "${key}" "${work}/node-${number}"
    LC_ALL=C sort -u "${work}/node-${number}" >"${work}/set-${number}" || fail "could not compare"
    cmp -s "${work}/set-1" "${work}/set-${number}" ||
      fail "the nodes do not report the same ${noun}s: one of them hides some or adds some"
  done

  # Written whole or not at all.
  partial="$(mktemp -- "${out}.XXXXXX")" || fail "could not write ${out}"
  tac -- "${work}/node-1" >"${partial}" || fail "could not write ${out}"
  touch -m -r "${work}/began" -- "${partial}" || fail "could not date ${out}"
  mv -f -- "${partial}" "${out}" || fail "could not write ${out}"
  echo "read $(wc -l <"${out}") ${noun} lines written by ${key}, as ${number} nodes report them"
}

work="$(mktemp -d)" || fail "could not make a directory to work in"
partial=
trap 'rm -rf -- "${work}"; [[ -z "${partial}" ]] || rm -f -- "${partial}"' EXIT

case "${1:-}" in
  write)
    [[ $# -eq 6 ]] || fail "write takes a URL, a key file, and a ledger id, count and head, or grant|revoke, authority and deploy"
    endpoint "$2"
    write_anchor "${@:3}"
    ;;
  read)
    [[ $# -ge 5 ]] || fail "read takes the key's address, a file for the ${noun}s and two nodes or more"
    read_anchors "${@:2}"
    ;;
  *) fail "usage: anchor-solana.sh [--statements] write|read ..." ;;
esac
