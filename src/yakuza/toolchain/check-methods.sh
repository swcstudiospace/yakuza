#!/usr/bin/env bash
# The verdict core numbers the agent's methods by their order in agent.proto. This fails when the
# count there no longer matches, so a new upstream method is noticed before it is silently denied.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
proto=../libs/protocols/protos/agent.proto
in_proto="$(sed -n '/^service AgentService {/,/^}/p' "$proto" | grep -cE '^[[:space:]]*rpc ')"
in_code="$(sed -nE 's/^pub const METHOD_COUNT: u16 = ([0-9]+);$/\1/p' verdict/src/lib.rt)"
in_spec_request="$(sed -nE 's/.*ltb \(high \* 256 \+ low\) ([0-9]+).*/\1/p' verdict/specs/Lib.antt)"
in_spec_digit="$(sed -nE 's/.*ltb \(number \* 10 \+ \(byte - 48\)\) ([0-9]+).*/\1/p' verdict/specs/Lib.antt)"
in_spec_bounds="$(sed -nE 's/.*ltb .*\) ([0-9]+)\).*/\1/p' verdict/specs/Lib.antt)"
spec_ok=true
if [ -z "$in_spec_request" ] || [ -z "$in_spec_digit" ] || [ -z "$in_spec_bounds" ]; then
	spec_ok=false
else
	while IFS= read -r bound; do
		[ "$bound" = "$in_proto" ] || spec_ok=false
	done <<<"$in_spec_bounds"
fi
if [ "$in_proto" != "$in_code" ] || [ "$in_spec_request" != "$in_proto" ] || [ "$in_spec_digit" != "$in_proto" ] || [ "$spec_ok" != true ]; then
	echo "agent.proto has $in_proto methods; verdict/src says ${in_code:-none}, verdict/specs request says ${in_spec_request:-none}, digit says ${in_spec_digit:-none}, bounds say ${in_spec_bounds:-none}" >&2
	exit 1
fi
echo "$in_proto methods, as in agent.proto"
