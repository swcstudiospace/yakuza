#!/usr/bin/env bash
# Checks anchor-solana.sh, with anchors and with statements: first against a node that answers as the test says, so that every
# refusal can be provoked, then, if Solana's tools are given, against a real chain on this machine.
#
# Usage: test-anchor-solana.sh <anchor_verify> <admission_verify> [<directory of Solana's tools>]
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "usage: $0 <anchor_verify> <admission_verify> [<solana-bin-directory>]" >&2
  exit 2
fi
ANCHOR_VERIFY="$(realpath "$1")"
export ANCHOR_VERIFY
ADMISSION_VERIFY="$(realpath "$2")"
export ADMISSION_VERIFY
tools="${3:+$(realpath "$3")}"
anchor="$(realpath "$(dirname "$0")/../anchor_solana/anchor-solana.sh")"
work="$(mktemp -d)"
servers=()
validator=
cleanup() {
  [[ ${#servers[@]} -eq 0 ]] || kill "${servers[@]}" 2>/dev/null || true
  [[ -z "${validator}" ]] || { kill "${validator}" 2>/dev/null && wait "${validator}" 2>/dev/null; } || true
  rm -rf -- "${work}"
}
trap cleanup EXIT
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

# same <what> <expected> <got>
same() {
  if ! diff -u "$2" "$3" >&2; then
    echo "FAIL: $1" >&2
    exit 1
  fi
  echo "ok: $1"
}

id="$(printf 'ab%.0s' {1..32})"
authority="$(printf '1a%.0s' {1..32})"
digest="$(printf '2b%.0s' {1..32})"
grant="yakuza-grant-v1 ${authority} ${digest}"
revocation="yakuza-revoke-v1 ${authority} ${digest}"
admits() {
  "${ADMISSION_VERIFY}" check "${authority}" "${digest}" "$@"
}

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

# A node that answers from the file it is given.
cat >node.py <<'PY'
import http.server, json, sys, time

class Node(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        asked = json.loads(self.rfile.read(int(self.headers["content-length"])))
        answers = json.load(open(sys.argv[1]))
        method, params = asked["method"], asked["params"]
        if method == "getGenesisHash":
            time.sleep(answers.get("delay", 0))
            answer = {"result": answers["genesis"]}
        elif method == "getSignaturesForAddress":
            before = params[1].get("before", "")
            answer = {"result": answers["pages"].get(before, [])}
        elif params[0] in answers["transactions"]:
            answer = {"result": answers["transactions"][params[0]]}
        else:
            answer = {"error": {"code": -32000, "message": "unknown"}}
        body = json.dumps({"jsonrpc": "2.0", "id": 1, **answer}).encode()
        self.send_response(200)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *arguments):
        pass

node = http.server.HTTPServer(("127.0.0.1", 0), Node)
print(node.server_port, flush=True)
node.serve_forever()
PY
# Two nodes, as two providers would be.
nodes=()
for number in 1 2; do
  python3 -I node.py "answers-${number}.json" >"port-${number}" &
  servers+=($!)
  for _ in $(seq 50); do [[ -s "port-${number}" ]] && break; sleep 0.1; done
  nodes+=("http://127.0.0.1:$(cat "port-${number}")")
done
node="${nodes[0]}"

# Real keys and real signatures, made with openssl.
for name in anchoring stranger; do
  openssl genpkey -algorithm ed25519 -out "${name}.pem" 2>/dev/null
done

# history <case>: what each of the two nodes answers in one case. Writes the anchoring address to
# address, and to expected the lines that an honest pair of nodes gives.
history() {
  python3 -I - "$1" "${id}" "${grant}" "${revocation}" <<'PY'
import base64, copy, json, subprocess, sys

case, ledger, grant, revocation = sys.argv[1:5]
ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

def b58(data):
    number, text = int.from_bytes(data, "big"), ""
    while number:
        number, digit = divmod(number, 58)
        text = ALPHABET[digit] + text
    return "1" * (len(data) - len(data.lstrip(b"\0"))) + text

def unb58(text):
    number = 0
    for character in text:
        number = number * 58 + ALPHABET.index(character)
    return number.to_bytes(32, "big")

def openssl(*arguments, data=None):
    return subprocess.run(["openssl", *arguments], input=data, check=True, capture_output=True).stdout

def public(name):
    return openssl("pkey", "-in", f"{name}.pem", "-pubout", "-outform", "DER")[-32:]

def sign(name, message):
    open("message", "wb").write(message)
    return openssl("pkeyutl", "-sign", "-rawin", "-inkey", f"{name}.pem", "-in", "message")

def compact(number):
    out = bytearray()
    while True:
        low, number = number & 0x7F, number >> 7
        out.append(low | (0x80 if number else 0))
        if not number:
            return bytes(out)

MEMO = unb58("MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr")
NEWER = unb58("Memo4c2pN8afCj432Lb7RMVKi9PbQnnW7ewFFaV3oAH")
UNKNOWN = bytes([5]) * 32
anchoring = public("anchoring")

def line(count):
    return f"yakuza-anchor-v1 {ledger} {count} {'cd' * 32}"

def transaction(n, text, signer="anchoring", program=MEMO, versioned=False, err=None, claimed=None):
    """One memo, signed by `signer`, in the signer slot of `claimed` if that is another key."""
    first = public(claimed or signer)
    keys = [first] + ([anchoring] if first != anchoring else []) + [program]
    data = text.encode()
    message = b"".join([
        b"\x80" if versioned else b"", bytes([1, 0, len(keys) - 1]), compact(len(keys)), *keys,
        bytes([n]) * 32, compact(1), bytes([len(keys) - 1]), compact(0), compact(len(data)), data,
        b"\x00" if versioned else b"",
    ])
    signature = sign(signer, message)
    wire = compact(1) + signature + message
    return {
        "signature": b58(signature),
        "memo": f"[{len(data)}] {text}",
        "answer": {"meta": {"err": err}, "transaction": [base64.b64encode(wire).decode(), "base64"]},
    }

# Oldest first.
good = [
    transaction(1, line(1)),
    transaction(2, line(9), signer="stranger"),
    transaction(3, "a note of the key's own"),
    transaction(4, line(9), err={"InstructionError": [0, "Custom"]}),
    transaction(5, line(3), program=NEWER, versioned=True),
]

def node(history, genesis="EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrBTG"):
    listed = [
        {"signature": t["signature"], "memo": t["memo"], "err": t["answer"]["meta"]["err"]}
        for t in reversed(history)
    ]
    # Newest first, in two pages.
    pages = {"": listed[:2]}
    if listed[:2]:
        pages[listed[:2][-1]["signature"]] = listed[2:]
    return {"genesis": genesis, "pages": pages, "transactions": {t["signature"]: t["answer"] for t in history}}

first, second = node(good), node(good)
if case in ("another-chain", "mainnet"):
    genesis = {
        "another-chain": "4uhcVJyU9pJkvQyS88uRDiswHXSCkY3zQawwpjk2NsNY",
        "mainnet": "5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKGhQxvQRH4Nw",
    }[case]
    first, second = node(good, genesis), node(good, genesis)
elif case == "missing":
    del first["transactions"][good[0]["signature"]]
elif case == "swapped":
    first["transactions"][good[0]["signature"]] = good[4]["answer"]
elif case in ("forged", "forged-on-both"):
    # A node names the key as the signer of an anchor that it never signed.
    forged = transaction(6, line(7), signer="stranger", claimed="anchoring")
    first = node(good + [forged])
    if case == "forged-on-both":
        second = node(good + [forged])
elif case == "hidden":
    second = node(good[1:])
elif case == "added":
    second = node(good + [transaction(6, line(7))])
elif case == "unreadable":
    # A memo program that is not known: the node's list shows the memo.
    unread = transaction(6, line(7), program=UNKNOWN)
    first, second = node(good + [unread]), node(good + [unread])
elif case in ("statements", "unreadable-statement", "anchoring-owner"):
    # The key's grant and revocation beside someone else's grant and anchor. In one case the key
    # has also signed an anchor, as only a key on a host does.
    held = [
        transaction(1, grant),
        transaction(2, grant, signer="stranger"),
        transaction(3, line(1), signer="anchoring" if case == "anchoring-owner" else "stranger"),
        transaction(4, revocation, program=UNKNOWN if case == "unreadable-statement" else NEWER),
    ]
    first, second = node(held), node(held)
elif case == "slow":
    first["delay"] = second["delay"] = 2
elif case == "two-lines":
    two = transaction(6, line(7) + "\n" + line(8))
    first, second = node(good + [two]), node(good + [two])
elif case == "looping":
    oldest = first["pages"][""][-1]["signature"]
    first["pages"][first["pages"][oldest][-1]["signature"]] = first["pages"][oldest]

json.dump(first, open("answers-1.json", "w"))
json.dump(second, open("answers-2.json", "w"))
open("address", "w").write(b58(anchoring) + "\n")
expected = [grant, revocation] if case == "statements" else [line(1), line(3)]
open("expected", "w").write("".join(one + "\n" for one in expected))
PY
}

history good
key="$(cat address)"
expect 0 "the key's anchors are read" "${anchor}" read "${key}" anchors "${nodes[@]}"
same "and only those it signed and that took effect, oldest first" expected anchors

for case in another-chain mainnet missing swapped forged forged-on-both hidden added unreadable two-lines looping; do
  history "${case}"
  echo "as it was" >kept
  expect 2 "${case}: nothing is read" "${anchor}" read "${key}" kept "${nodes[@]}"
  same "${case}: the file is left as it was" <(echo "as it was") kept
done
history mainnet
expect 2 "mainnet is refused even when named" \
  env SOLANA_ANCHOR_CHAIN=5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp "${anchor}" read "${key}" kept "${nodes[@]}"
history statements
expect 0 "the key's statements are read" "${anchor}" --statements read "${key}" stated "${nodes[@]}"
same "and only those, oldest first" expected stated
cp stated other
expect 1 "a revoked deploy is refused" admits --solana stated --icp other
history anchoring-owner
expect 2 "a key that anchors is no owner's" "${anchor}" --statements read "${key}" kept "${nodes[@]}"
expect 0 "though its anchors are read" "${anchor}" read "${key}" anchors "${nodes[@]}"
same "without its statements" <(line 1 "$(printf 'cd%.0s' {1..32})") anchors
history unreadable-statement
expect 2 "a revocation that cannot be read is not dropped" \
  "${anchor}" --statements read "${key}" kept "${nodes[@]}"
# A host trusts a file for only so long, counted from when its read began, not from when a slow read
# ended. Both nodes of this case answer 2 seconds late.
history slow
before="$(date +%s)"
expect 0 "a slow read is written" "${anchor}" read "${key}" dated "${nodes[@]}"
dated="$(stat -c %Y dated)"
((dated >= before && $(date +%s) - dated >= 3)) ||
  { echo "FAIL: the file is not dated when its read began" >&2; exit 1; }
echo "ok: the file is dated when its read began"
history another-chain
expect 0 "a named local chain is read" \
  env SOLANA_ANCHOR_CHAIN=4uhcVJyU9pJkvQyS88uRDiswHXSCkY3z "${anchor}" read "${key}" anchors "${nodes[@]}"
history good
expect 2 "one node is not enough" "${anchor}" read "${key}" kept "${node}"
expect 2 "nor the same node twice" "${anchor}" read "${key}" kept "${node}" "${node}/again"
expect 2 "plain HTTP to another machine is refused" \
  "${anchor}" read "${key}" kept "${node}" http://192.0.2.1:8899
expect 2 "a URL that only starts like this machine" \
  "${anchor}" read "${key}" kept "${node}" http://127.0.0.1.example:1

# Writing is refused before the key is used.
printf '#!/bin/sh\ntouch "%s/used"\nexit 1\n' "${work}" >solana-stand-in
chmod +x solana-stand-in
touch keyfile
chmod 644 keyfile
head="$(printf 'cd%.0s' {1..32})"
expect 2 "a key file others can read is refused" \
  env SOLANA="${work}/solana-stand-in" "${anchor}" write "${node}" keyfile "${id}" 1 "${head}"
chmod 600 keyfile
history another-chain
expect 2 "nothing is written to another chain" \
  env SOLANA="${work}/solana-stand-in" "${anchor}" write "${node}" keyfile "${id}" 1 "${head}"
history mainnet
expect 2 "nothing is written to mainnet" \
  env SOLANA="${work}/solana-stand-in" "${anchor}" write "${node}" keyfile "${id}" 1 "${head}"
history good
expect 2 "a count with a leading zero is not written" \
  env SOLANA="${work}/solana-stand-in" "${anchor}" write "${node}" keyfile "${id}" 01 "${head}"
expect 2 "what is not a statement is not written" \
  env SOLANA="${work}/solana-stand-in" "${anchor}" --statements write "${node}" keyfile \
  allow "${authority}" "${digest}"
[[ ! -e used ]] || { echo "FAIL: the key was used" >&2; exit 1; }
echo "ok: the key was never used"

if [[ -z "${tools}" ]]; then
  echo "no Solana tools given: not checked against a real chain"
  exit 0
fi

# A chain on this machine only.
url=http://127.0.0.1:18899
# ask <method> [<parameters>]: the node's whole answer.
ask() {
  curl -sf -m 5 -H 'content-type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":${2:-[]}}" "${url}"
}
"${tools}/solana-test-validator" --ledger "${work}/chain" --bind-address 127.0.0.1 \
  --rpc-port 18899 --faucet-port 19900 --quiet >validator.log 2>&1 &
validator=$!
genesis=
for _ in $(seq 120); do
  if [[ "$(ask getHealth || true)" == *'"ok"'* ]]; then
    genesis="$(ask getGenesisHash | jq -r .result)"
    break
  fi
  kill -0 "${validator}" 2>/dev/null || break
  sleep 1
done
[[ -n "${genesis}" ]] || { echo "FAIL: the local chain did not start" >&2; tail -n 40 validator.log >&2; exit 1; }
export SOLANA_ANCHOR_CHAIN="${genesis:0:32}" SOLANA="${tools}/solana"

for name in anchoring stranger owner; do
  "${tools}/solana-keygen" new --no-bip39-passphrase --silent --outfile "${name}.json" >/dev/null
  chmod 600 "${name}.json"
  "${SOLANA}" --config none.yml airdrop 10 --url "${url}" --keypair "${name}.json" \
    --commitment finalized >/dev/null
done
address="$("${SOLANA}" --config none.yml address --keypair anchoring.json)"

segment 5 ledger
expect 0 "an anchor is written" "${anchor}" write "${url}" anchoring.json "${id}" 3 "$(head_at ledger 3)"
expect 0 "and a later one" "${anchor}" write "${url}" anchoring.json "${id}" 5 "$(head_at ledger 5)"
# Anyone can send the anchoring address a transaction with a memo. It is not the key's.
segment 5 rewritten 1
"${SOLANA}" --config none.yml transfer "${address}" 0.01 --url "${url}" --keypair stranger.json \
  --fee-payer stranger.json --commitment finalized \
  --with-memo "$(line 5 "$(head_at rewritten 5)")" >/dev/null

# One chain under two names stands in for two providers. Every signature is checked for real.
expect 0 "the anchors are read back" \
  "${anchor}" read "${address}" anchors "${url}" http://localhost:18899
cat out.log
printf '%s\n' "$(line 3 "$(head_at ledger 3)")" "$(line 5 "$(head_at ledger 5)")" >expected
if ! cmp -s expected anchors; then
  # What the chain holds, to show why.
  echo "the address is ${address}" >&2
  listed="$(ask getSignaturesForAddress "[\"${address}\",{\"commitment\":\"finalized\"}]")"
  echo "${listed}" >&2
  for signature in $(jq -r '.result[].signature' <<<"${listed}"); do
    ask getTransaction "[\"${signature}\",{\"encoding\":\"jsonParsed\",\"commitment\":\"finalized\",\"maxSupportedTransactionVersion\":0}]" >&2
    echo >&2
  done
fi
same "exactly the two the key wrote" expected anchors

# Until ICP is anchored, a second copy stands in for it.
cp anchors other
expect 0 "the ledger fits what was read" "${ANCHOR_VERIFY}" check "${id}" ledger --solana anchors --icp other
expect 1 "a rewritten ledger does not" "${ANCHOR_VERIFY}" check "${id}" rewritten --solana anchors --icp other

# Grants and revocations, by a key of their own.
owner="$("${SOLANA}" --config none.yml address --keypair owner.json)"
state() {
  "${anchor}" --statements write "${url}" owner.json "$1" "${authority}" "${digest}"
}
statements_into() {
  "${anchor}" --statements read "${owner}" "$1" "${url}" http://localhost:18899
}
expect 0 "the owner grants a deploy" state grant
# Anyone can send the owner's address a transaction with a memo. It is not the owner's.
"${SOLANA}" --config none.yml transfer "${owner}" 0.01 --url "${url}" --keypair stranger.json \
  --fee-payer stranger.json --commitment finalized --with-memo "${revocation}" >/dev/null
expect 0 "the statements are read back" statements_into stated
same "exactly the grant" <(echo "${grant}") stated
cp stated elsewhere
expect 0 "the deploy is admitted" admits --solana stated --icp elsewhere
expect 0 "the owner revokes it" state revoke
expect 0 "the statements are read again" statements_into stated
same "the grant and its revocation" <(printf '%s\n' "${grant}" "${revocation}") stated
expect 1 "a revoked deploy is refused" admits --solana stated --icp elsewhere
expect 0 "the owner grants it again" state grant
expect 0 "the statements are read once more" statements_into stated
same "all three, in order" <(printf '%s\n' "${grant}" "${revocation}" "${grant}") stated
expect 1 "and a revoked deploy stays refused" admits --solana stated --icp elsewhere
expect 2 "the anchoring key is no owner's" \
  "${anchor}" --statements read "${address}" kept "${url}" http://localhost:18899
