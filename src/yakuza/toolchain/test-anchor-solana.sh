#!/usr/bin/env bash
# Checks anchor-solana.sh: first against a node that answers as the test says, so that every
# refusal can be provoked, then, if Solana's tools are given, against a real chain on this machine.
#
# Usage: test-anchor-solana.sh <anchor_verify> [<directory of Solana's tools>]
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 <anchor_verify> [<solana-bin-directory>]" >&2
  exit 2
fi
ANCHOR_VERIFY="$(realpath "$1")"
export ANCHOR_VERIFY
tools="${2:+$(realpath "$2")}"
anchor="$(realpath "$(dirname "$0")/../anchor_solana/anchor-solana.sh")"
work="$(mktemp -d)"
server=
validator=
cleanup() {
  [[ -z "${server}" ]] || kill "${server}" 2>/dev/null || true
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

# A node that answers from answers.json.
cat >node.py <<'PY'
import http.server, json, sys

class Node(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        asked = json.loads(self.rfile.read(int(self.headers["content-length"])))
        answers = json.load(open("answers.json"))
        method, params = asked["method"], asked["params"]
        if method == "getGenesisHash":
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
python3 -I node.py >port &
server=$!
for _ in $(seq 50); do [[ -s port ]] && break; sleep 0.1; done
node="http://127.0.0.1:$(cat port)"

key=AnchorKey1111111111111111111111111111111111
# history <case>: the answers for one case.
history() {
  python3 -I - "$1" "${key}" "${id}" <<'PY'
import json, sys
case, key, ledger = sys.argv[1:4]
memo = "MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr"
newer = "Memo4c2pN8afCj432Lb7RMVKi9PbQnnW7ewFFaV3oAH"
def line(count):
    return f"yakuza-anchor-v1 {ledger} {count} {'cd' * 32}"
def signature(n):
    return str(n) * 88
def transaction(n, text, signer=key, err=None, program=memo):
    return {
        "meta": {"err": err},
        "transaction": {
            "signatures": [signature(n)],
            "message": {
                "accountKeys": [
                    {"pubkey": signer, "signer": True},
                    {"pubkey": key, "signer": signer == key},
                ],
                # A node names the memo program's versions that it knows.
                "instructions": [
                    {"programId": program, "parsed": text, **({"program": "spl-memo"} if program in (memo, newer) else {})}
                ],
            },
        },
    }
transactions = {
    signature(1): transaction(1, line(1)),
    signature(2): transaction(2, line(9), signer="Stranger111111111111111111111111111111111111"),
    signature(3): transaction(3, "a note of the key's own"),
    signature(4): transaction(4, line(9), err={"InstructionError": [0, "Custom"]}),
    signature(5): transaction(5, line(9), program="11111111111111111111111111111111"),
    signature(6): transaction(6, line(3), program=newer),
}
def listed(*numbers):
    def entry(n):
        sent = transactions.get(signature(n), {})
        text = sent.get("transaction", {}).get("message", {}).get("instructions", [{}])[0].get("parsed")
        is_memo = text is not None and n != 5
        return {
            "signature": signature(n),
            "err": sent.get("meta", {}).get("err"),
            "memo": f"[{len(text)}] {text}" if is_memo else None,
        }
    return [entry(n) for n in numbers]
# Newest first, in two pages.
answers = {
    "genesis": "EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrBTG",
    "pages": {"": listed(6, 5, 4), signature(4): listed(3, 2, 1)},
    "transactions": transactions,
}
if case == "another-chain":
    answers["genesis"] = "4uhcVJyU9pJkvQyS88uRDiswHXSCkY3zQawwpjk2NsNY"
elif case == "mainnet":
    answers["genesis"] = "5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKGhQxvQRH4Nw"
elif case == "missing":
    del transactions[signature(1)]
elif case == "swapped":
    transactions[signature(1)] = transactions[signature(6)]
elif case == "unreadable":
    # A memo program that the node lists but does not parse.
    del transactions[signature(1)]["transaction"]["message"]["instructions"][0]["program"]
elif case == "two-lines":
    transactions[signature(6)] = transaction(6, line(3) + "\n" + line(4))
elif case == "looping":
    answers["pages"][signature(1)] = listed(3, 2, 1)
    answers["pages"][signature(4)] = listed(3, 2, 1)
json.dump(answers, open("answers.json", "w"))
PY
}

history good
printf '%s\n' "$(line 1 "$(printf 'cd%.0s' {1..32})")" "$(line 3 "$(printf 'cd%.0s' {1..32})")" >expected
expect 0 "the key's anchors are read" "${anchor}" read "${node}" "${key}" anchors
same "and only those it wrote and that took effect, oldest first" expected anchors

for case in another-chain mainnet missing swapped unreadable two-lines looping; do
  history "${case}"
  echo "as it was" >kept
  expect 2 "${case}: nothing is read" "${anchor}" read "${node}" "${key}" kept
  same "${case}: the file is left as it was" <(echo "as it was") kept
done
history mainnet
expect 2 "mainnet is refused even when named" \
  env SOLANA_ANCHOR_CHAIN=5eykt4UsFv8P8NJdTREpY1vzqKqZKvdp "${anchor}" read "${node}" "${key}" kept
history another-chain
expect 0 "a named local chain is read" \
  env SOLANA_ANCHOR_CHAIN=4uhcVJyU9pJkvQyS88uRDiswHXSCkY3z "${anchor}" read "${node}" "${key}" anchors
expect 2 "plain HTTP to another machine is refused" "${anchor}" read http://192.0.2.1:8899 "${key}" kept
expect 2 "a URL that only starts like this machine" "${anchor}" read http://127.0.0.1.example:1 "${key}" kept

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

for name in anchoring stranger; do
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

expect 0 "the anchors are read back" "${anchor}" read "${url}" "${address}" anchors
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
