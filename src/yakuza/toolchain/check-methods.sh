#!/usr/bin/env bash
# The verdict core numbers the agent's methods by their order in agent.proto. This fails when the
# count there no longer matches, so a new upstream method is noticed before it is silently denied.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
proto=../libs/protocols/protos/agent.proto
in_proto="$(sed -n '/^service AgentService {/,/^}/p' "$proto" | grep -cE '^[[:space:]]*rpc ')"
in_code="$(sed -nE 's/^pub const METHOD_COUNT: u16 = ([0-9]+);$/\1/p' verdict/src/lib.rt)"
in_spec="$(sed -nE 's/.*ltb \(high \* 256 \+ low\) ([0-9]+).*/\1/p' verdict/specs/Lib.antt)"
if [ "$in_proto" != "$in_code" ] || [ "$in_proto" != "$in_spec" ]; then
	echo "agent.proto has $in_proto methods; verdict/src says ${in_code:-none}, verdict/specs says ${in_spec:-none}" >&2
	exit 1
fi
echo "$in_proto methods, as in agent.proto"
