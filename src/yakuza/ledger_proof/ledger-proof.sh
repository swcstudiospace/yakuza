#!/usr/bin/env bash
# Proves with Expander that a ledger segment leads from one checkpoint to another, and checks such
# a proof. Expander is a separate program (AGPL-3.0); nothing of it is part of Yakuza.
#
#   ledger-proof.sh prove  <segment> <from-count> <from-head> <count> <head> <proof>
#   ledger-proof.sh verify <proof> <from-count> <from-head> <count> <head>
#
# LEDGER_PROOF names the ledger_proof binary and EXPANDER_EXEC the expander-exec binary built by
# toolchain/build-expander.sh. It exits 0 if the proof was made or accepted, 1 if the segment does
# not hold or the proof is refused, and 2 if it could not tell.
#
# What a verification trusts: these two programs, this script, and the checkpoints it is given.
# Neither the segment nor the proof.
set -uo pipefail
umask 077

# The longest proof file read, as in ledger_proof.
max_proof=$((64 * 1024 * 1024))

fail() {
  echo "ledger-proof: $*" >&2
  exit 2
}

refuse() {
  echo "refused: $*"
  exit 1
}

[[ -n "${LEDGER_PROOF:-}" && -x "${LEDGER_PROOF}" ]] || fail "set LEDGER_PROOF to the ledger_proof binary"
[[ -n "${EXPANDER_EXEC:-}" && -x "${EXPANDER_EXEC}" ]] || fail "set EXPANDER_EXEC to the expander-exec binary"

# ours <file>: 0 if the file is this user's and nobody else's to write, 1 if there is none, 2
# otherwise.
ours() {
  [[ -e "$1" || -L "$1" ]] || return 1
  [[ -f "$1" && ! -L "$1" && -O "$1" ]] || return 2
  chmod go-w -- "$1" || return 2
}

# expander <step> <flag for the proof> <proof>
expander() {
  "${EXPANDER_EXEC}" -p Orion -f SHA256 "$1" -c "${work}/circuit" -w "${work}/witness" "$2" "$3" \
    >/dev/null 2>"${work}/expander.log" </dev/null
}

said() {
  tail -n 5 "${work}/expander.log" >&2
}


work="$(mktemp -d)" || fail "could not make a directory to work in"
trap 'rm -rf -- "${work}"' EXIT

case "${1:-}" in
  prove)
    [[ $# -eq 7 ]] || fail "prove takes a segment, two checkpoints and a file for the proof"
    "${LEDGER_PROOF}" inputs "${@:2:5}" "${work}/circuit" "${work}/witness"
    case $? in
      0) ;;
      1) refuse "the segment does not hold" ;;
      *) exit 2 ;;
    esac
    expander prove -o "${work}/proof" || { said; fail "Expander could not prove the segment"; }
    "${LEDGER_PROOF}" claim "${work}/proof" || fail "Expander's proof says a constraint fails"
    cp -- "${work}/proof" "$7" || fail "could not write $7"
    echo "proved: $((10#${5} - 10#${3})) records"
    ;;
  verify)
    [[ $# -eq 6 ]] || fail "verify takes a proof and two checkpoints"
    log_inputs="$("${LEDGER_PROOF}" public "${@:3:4}" "${work}/circuit" "${work}/witness")" || exit 2
    [[ "${log_inputs}" =~ ^[0-9]{1,2}$ ]] || fail "unexpected output from ${LEDGER_PROOF}"
    [[ -f "$2" ]] || fail "$2 is not a file"
    # A copy nobody else can change between the check of its claim and Expander's.
    head -c $((max_proof + 1)) -- "$2" >"${work}/proof" || fail "could not read $2"
    "${LEDGER_PROOF}" claim "${work}/proof"
    case $? in
      0) ;;
      1) refuse "the proof does not claim that every constraint holds" ;;
      *) exit 2 ;;
    esac
    # Expander reads the setup of its commitment scheme from this file if it is there, and writes
    # it there if not. Whoever writes it chooses what the proof is checked against, so only a run
    # that found the file already this user's alone counts.
    setup="/tmp/kzg_srs_${log_inputs}.bin"
    for _ in first second; do
      ours "${setup}"
      before=$?
      [[ ${before} -ne 2 ]] || fail "${setup} is not this user's alone, so nothing can be checked against it"
      expander verify -i "${work}/proof"
      status=$?
      ours "${setup}" || { said; fail "${setup} is not there or not this user's alone"; }
      [[ ${before} -eq 0 ]] || continue
      if [[ ${status} -eq 0 ]]; then
        echo "holds: $((10#${5} - 10#${3})) records lead from one checkpoint to the other"
        exit 0
      fi
      said
      refuse "Expander does not accept the proof"
    done
    fail "${setup} did not stay in place"
    ;;
  *)
    fail "usage: ledger-proof.sh prove|verify (see the comment at its top)"
    ;;
esac
