#!/usr/bin/env bash
# Proves ledger segments with a real Expander and checks that what should be refused is.
#
# Usage: test-ledger-proof.sh <ledger_proof> <expander-exec>
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <ledger_proof> <expander-exec>" >&2
  exit 2
fi
LEDGER_PROOF="$(realpath "$1")"
EXPANDER_EXEC="$(realpath "$2")"
export LEDGER_PROOF EXPANDER_EXEC
prover="$(realpath "$(dirname "$0")/../ledger_proof/ledger-proof.sh")"
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
cd "${work}"

zeros=0000000000000000000000000000000000000000000000000000000000000000

# segment <records> <file>: writes a segment from the start of a ledger and prints its head.
segment() {
  python3 -I - "$1" "$2" <<'PY'
import hashlib, sys
head, out = bytes(32), b""
for number in range(int(sys.argv[1])):
    record = number.to_bytes(8, "big") + head + (number % 41).to_bytes(2, "big") + bytes([number % 2])
    out += record
    head = hashlib.sha256(record).digest()
open(sys.argv[2], "wb").write(out)
print(head.hex())
PY
}

# flip <file> <offset>: changes one byte.
flip() {
  python3 -I -c 'import sys; p, i = sys.argv[1], int(sys.argv[2]); b = bytearray(open(p, "rb").read()); b[i] ^= 1; open(p, "wb").write(b)' "$1" "$2"
}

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

records=5
head="$(segment "${records}" good)"
span=(0 "${zeros}" "${records}" "${head}")

expect 0 "a segment is proved" "${prover}" prove good "${span[@]}" proof
expect 0 "its proof is accepted" "${prover}" verify proof "${span[@]}"

other="${head:0:63}$([[ "${head:63}" == 0 ]] && echo 1 || echo 0)"
expect 1 "not for another head" "${prover}" verify proof 0 "${zeros}" "${records}" "${other}"
expect 1 "not for another start" "${prover}" verify proof 0 "${other}" "${records}" "${head}"
expect 1 "not for another count" "${prover}" verify proof 1 "${zeros}" $((records + 1)) "${head}"

cp proof damaged
flip damaged $(($(stat -c %s damaged) / 2))
expect 1 "a damaged proof is refused" "${prover}" verify damaged "${span[@]}"

# A record's number, its link, its method and its verdict, in the first, a middle and the last.
for at in 7 $((43 * 2 + 20)) $((43 * 2 + 41)) $((43 * 4 + 42)); do
  cp good changed
  flip changed "${at}"
  expect 1 "byte ${at} changed: the prover says so" "${prover}" prove changed "${span[@]}" no-proof
  # A prover that goes ahead anyway gets a proof that says a constraint fails.
  expect 1 "byte ${at} changed: its inputs, written all the same" \
    "${LEDGER_PROOF}" inputs changed "${span[@]}" circuit witness
  expect 0 "byte ${at} changed: a proof of them" \
    "${EXPANDER_EXEC}" -p Orion -f SHA256 prove -c circuit -w witness -o forged
  # Expander itself accepts it: its claimed output is what gives it away.
  expect 0 "byte ${at} changed: Expander alone accepts that proof" \
    "${EXPANDER_EXEC}" -p Orion -f SHA256 verify -c circuit -w witness -i forged
  expect 1 "byte ${at} changed: that proof is refused" "${prover}" verify forged "${span[@]}"
  # And claiming that none fails does not get it past Expander.
  python3 -I -c 'b = bytearray(open("forged", "rb").read()); b[-16:] = bytes(16); open("forged", "wb").write(b)'
  expect 1 "byte ${at} changed: nor with its claim rewritten" "${prover}" verify forged "${span[@]}"
done
