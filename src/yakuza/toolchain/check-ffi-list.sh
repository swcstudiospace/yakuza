#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# The FFI list leg (Phase 16 plan §5.2): FFI-LIST.txt and the extern
# declarations in ffi_shim/src/lib.rt must name exactly the same set
# of foreign calls, and the .axioms output of the ffi_probe verdict
# must assume nothing outside that set (the probe rests on a subset:
# the scaffolding smoke; the rest are ffi_selftest's cases).
# Any drift — a call listed but not declared, declared but not listed,
# or assumed by the verdict but in neither — fails.
#
# Usage: check-ffi-list.sh <path-to-ffi_probe.verdict.axioms>
# Run from src/yakuza (the rattle job's working directory).
set -euo pipefail

axioms_file="${1:?usage: check-ffi-list.sh <ffi_probe.verdict.axioms>}"
list_file="ffi_shim/FFI-LIST.txt"
decl_file="ffi_shim/src/lib.rt"

[[ -f "${axioms_file}" ]] || { echo "check-ffi-list: no axioms file at ${axioms_file}" >&2; exit 1; }
[[ -f "${list_file}" ]] || { echo "check-ffi-list: no ${list_file}" >&2; exit 1; }

listed="$(grep -v '^#' "${list_file}" | awk 'NF { print $1 }' | sort -u)"
declared="$(grep -o 'fn yakuza_ffi_[a-z_]*' "${decl_file}" | sed 's/^fn //' | sort -u)"
assumed="$(grep -o 'ffi_shim::yakuza_ffi_[a-z_]*' "${axioms_file}" | sed 's/^ffi_shim:://' | sort -u)"

fail=0
if [[ "${listed}" != "${declared}" ]]; then
  echo "check-ffi-list: FFI-LIST and the declarations differ:" >&2
  diff <(echo "${listed}") <(echo "${declared}") >&2 || true
  fail=1
fi
# The axioms are the subset the proved probe actually rests on: the
# probe is the scaffolding smoke (its own header), and the remaining
# listed calls are exercised by ffi_selftest (FFI-LIST test column).
# The invariant that must hold mechanically is that the verdict assumes
# nothing unlisted: an assumed call that is in neither the list nor the
# declarations fails (this script's header, third case).
unlisted="$(comm -13 <(echo "${listed}") <(echo "${assumed}"))"
if [[ -n "${unlisted}" ]]; then
  echo "check-ffi-list: the verdict assumes foreign calls that are not listed:" >&2
  echo "${unlisted}" >&2
  fail=1
fi
[[ -n "${assumed}" ]] || { echo "check-ffi-list: the verdict assumes no foreign calls at all" >&2; fail=1; }
[[ "${fail}" -eq 0 ]] || exit 1
count="$(echo "${listed}" | wc -l)"
echo "check-ffi-list: ${count} foreign calls, identical in the list and the declarations; the verdict's axioms are a listed subset"
