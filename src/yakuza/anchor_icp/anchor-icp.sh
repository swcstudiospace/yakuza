#!/usr/bin/env bash
# Writes a ledger's anchors to an anchor canister on the Internet Computer, and reads them back.
#
#   anchor-icp.sh write <url> <root-key> <canister> <module-sha256> <identity> <ledger-id> <count> <head>
#   anchor-icp.sh read  <url> <root-key> <canister> <module-sha256> <anchors-file>
#
# <url> is a gateway to the network. <root-key> is that network's: `mainnet`, or its 266
# hexadecimal digits, or `fetch`, which takes the gateway's word for the key and is only for a
# network on this machine. <identity> is the icp-cli identity that the canister was installed with.
# <module-sha256> is the SHA-256 of the canister's wasm, as you built or were given it.
#
# Both need the icp command line, which ICP_BIN names if it is not `icp`, and jq. `write` also
# needs anchor_verify, which ANCHOR_VERIFY names. `read` writes the file that
# `anchor_verify check --icp` takes. It exits 0 if done and 2 if it could not: `read` then leaves
# the file as it was. Neither goes on unless the canister runs that code and has no controller.
#
# What reading trusts. Every answer is signed by the subnet that runs the canister and checked
# against the root key, so the gateway cannot make an anchor up, change one or leave one out. The
# canister must run the code named and have no controller, or whoever controls it could reinstall
# it and start the list again; both are read here under the same signature. That leaves the subnet
# and the network's governance to trust, and the root key and module hash that you give.
set -uo pipefail
umask 077

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)" || exit 2
did="${here}/canister/yakuza_anchor.did"
icp="${ICP_BIN:-icp}"
anchor_line='yakuza-anchor-v1 [0-9a-f]{64} (0|[1-9][0-9]*) [0-9a-f]{64}'
# The network is always named here, so neither of these may name another.
unset ICP_ENVIRONMENT ICP_NETWORK

fail() {
  echo "anchor-icp: $*" >&2
  exit 2
}

# network <url> <root-key>: refuses a URL that could be read on the way, and a root key that is
# taken from anywhere but the caller unless the network is this machine's own.
network() {
  local local_url='^http://(127\.0\.0\.1|localhost)(:[0-9]+)?/?$'
  url="$1" key="$2"
  [[ "${url}" =~ ^https://[^[:space:]]+$ || "${url}" =~ ${local_url} ]] ||
    fail "the URL must be https, or http on this machine"
  case "${key}" in
    mainnet) ;;
    fetch)
      [[ "${url}" =~ ${local_url} ]] ||
        fail "a fetched root key is only for a network on this machine: give the network's own"
      ;;
    *)
      [[ "${key}" =~ ^[0-9a-f]{266}$ ]] || fail "the root key is mainnet, fetch or 266 hexadecimal digits"
      ;;
  esac
}

canister_id() {
  [[ "$1" =~ ^([a-z2-7]{5}-){1,10}[a-z2-7]{1,5}$ ]] || fail "that is not a canister id"
  canister="$1"
}

# call <identity> <method> <argument>: prints the answer in Candid text. An update call, since the
# interface names both methods as such, so the answer comes signed by the subnet.
call() {
  local reply
  reply="$(cd -- "${work}" && "${icp}" canister call "${canister}" "$2" "$3" --candid "${did}" \
    --network "${url}" --root-key "${key}" --identity "$1" --json)" || return 1
  jq -er '.response_candid | strings' <<<"${reply}"
}

# Refuses a canister that could be rewritten, or that runs other code.
sealed() {
  local module="$1" status
  [[ "${module}" =~ ^[0-9a-f]{64}$ ]] || fail "the module hash is 64 lowercase hexadecimal digits"
  status="$(cd -- "${work}" && "${icp}" canister status "${canister}" --public --json \
    --network "${url}" --root-key "${key}" --identity anonymous)" ||
    fail "could not read the canister's controllers and code"
  jq -e '.controllers | type == "array" and length == 0' <<<"${status}" >/dev/null ||
    fail "the canister has a controller, who could reinstall it and start the list again"
  jq -e --arg module "0x${module}" '.module_hash == $module' <<<"${status}" >/dev/null ||
    fail "the canister does not run the code with that hash"
}

write_anchor() {
  local module="$1" identity="$2" line answer
  [[ -n "${ANCHOR_VERIFY:-}" && -x "${ANCHOR_VERIFY}" ]] || fail "set ANCHOR_VERIFY to the anchor_verify binary"
  [[ "${identity}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && "${identity}" != anonymous ]] ||
    fail "name the icp identity that writes anchors"
  line="$("${ANCHOR_VERIFY}" line "$3" "$4" "$5")" || fail "that is not an anchor"
  # An anchor in a list that can be emptied is no anchor.
  sealed "${module}"
  answer="$(call "${identity}" anchor "(\"${line}\")")" ||
    fail "could not confirm that the anchor was written: writing it again adds nothing"
  [[ "${answer}" =~ ^\([0-9_]+\ :\ nat64\)$ ]] || fail "the canister's answer is not a place: ${answer}"
  echo "written to ${canister}: ${line}"
}

read_anchors() {
  local module="$1" out="$2" start=0 pages=0 answer found rest count status
  sealed "${module}"

  : >"${work}/lines"
  while :; do
    ((pages += 1))
    ((pages <= 1000)) || fail "the canister's list has no end"
    answer="$(call anonymous anchors "(${start} : nat64)")" || fail "could not read the anchors"
    # Nothing but anchor lines in a vector: anything else is not the canister's interface.
    rest="$(sed -E "s/\"${anchor_line}\";?//g; s/vec|[(){},[:space:]]//g" <<<"${answer}")" ||
      fail "could not take the answer in"
    [[ -z "${rest//$'\n'/}" ]] || fail "the answer is not a list of anchor lines"
    status=0
    found="$(grep -oE "\"${anchor_line}\"" <<<"${answer}")" || status=$?
    # 1 is a page with no lines, the end of the list. Anything above it is a failure.
    ((status != 1)) || break
    ((status == 0)) || fail "could not take the answer in"
    tr -d '"' <<<"${found}" >>"${work}/lines" || fail "could not take the answer in"
    count="$(wc -l <<<"${found}")" || fail "could not take the answer in"
    ((start += count))
  done

  # Written whole or not at all.
  partial="$(mktemp -- "${out}.XXXXXX")" || fail "could not write ${out}"
  cat -- "${work}/lines" >"${partial}" || fail "could not write ${out}"
  mv -f -- "${partial}" "${out}" || fail "could not write ${out}"
  echo "read ${start} anchor lines from ${canister}"
}

work="$(mktemp -d)" || fail "could not make a directory to work in"
partial=
trap 'rm -rf -- "${work}"; [[ -z "${partial}" ]] || rm -f -- "${partial}"' EXIT

case "${1:-}" in
  write)
    [[ $# -eq 9 ]] || fail "write takes a URL, a root key, a canister, its module hash, an identity, a ledger id, a count and a head"
    network "$2" "$3"
    canister_id "$4"
    write_anchor "${@:5}"
    ;;
  read)
    [[ $# -eq 6 ]] || fail "read takes a URL, a root key, a canister, its module hash and a file for the anchors"
    network "$2" "$3"
    canister_id "$4"
    read_anchors "$5" "$6"
    ;;
  *) fail "usage: anchor-icp.sh write|read <url> <root-key> <canister> ..." ;;
esac
