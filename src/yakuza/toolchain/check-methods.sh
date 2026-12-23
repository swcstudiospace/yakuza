#!/usr/bin/env bash
# The verdict core numbers the agent's methods by their order in agent.proto. This fails when
# either the count there no longer matches, or the ordered names do: policy numbers are pure
# positions, so a rename, reorder or insert-plus-delete keeping the count at 42 would otherwise
# silently allow different methods than the policy intends.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
proto=../libs/protocols/protos/agent.proto
# The service block, by brace depth rather than the first `}` in column 0, so a nested
# block inside a method cannot truncate the count; the opening brace may be on its own line.
service_block() {
	awk '
		/^[[:space:]]*service[[:space:]]+AgentService([[:space:]]|\{)/ && !found { found=1; pending=1 }
		pending {
			print
			o=gsub(/\{/, "{"); c=gsub(/\}/, "}")
			depth += o - c
			if (depth > 0) seen=1
			if (seen && depth == 0) exit
		}' "${proto}"
}
in_proto="$(service_block | grep -cE '^[[:space:]]*rpc[[:space:]]')"
in_code="$(sed -nE 's/^pub const METHOD_COUNT: u16 = ([0-9]+);$/\1/p' verdict/src/lib.rt)"
# Anchored to the exact spec lines (the version-1 request bound and the digit bound), so a
# comment or nested expression mentioning ltb elsewhere cannot be captured instead.
in_spec_request="$(sed -nE 's/^[[:space:]]*cond \(eqb version 1 && ltb \(high \* 256 \+ low\) ([0-9]+)\).*/\1/p' verdict/specs/Lib.antt)"
in_spec_digit="$(sed -nE 's/^[[:space:]]*cond \(ltb \(number \* 10 \+ \(byte - 48\)\) ([0-9]+)\).*/\1/p' verdict/specs/Lib.antt)"
in_spec_bounds="$({
	sed -nE 's/^[[:space:]]*cond \(eqb version 1 && ltb \(high \* 256 \+ low\) ([0-9]+)\).*/\1/p' verdict/specs/Lib.antt
	sed -nE 's/^[[:space:]]*cond \(ltb \(number \* 10 \+ \(byte - 48\)\) ([0-9]+)\).*/\1/p' verdict/specs/Lib.antt
})"
# The frame is exactly three bytes: version, high, low, and nothing else.
in_spec_frame="$(sed -nE 's/^request[[:space:]]*\(version[[:space:]]*∷[[:space:]]*high[[:space:]]*∷[[:space:]]*low[[:space:]]*∷[[:space:]]*\[\]\)[[:space:]]*=.*/yes/p' verdict/specs/Lib.antt)"
spec_ok=true
if [[ -z "${in_spec_request}" ]] || [[ -z "${in_spec_digit}" ]] || [[ -z "${in_spec_bounds}" ]] || [[ "${in_spec_frame}" != yes ]]; then
	spec_ok=false
else
	bounds_seen=0
	while IFS= read -r bound; do
		bounds_seen=$((bounds_seen + 1))
		[[ "${bound}" = "${in_proto}" ]] || spec_ok=false
	done <<<"${in_spec_bounds}"
	# Exactly the two expected bound sites, no more and no fewer.
	[[ "${bounds_seen}" -eq 2 ]] || spec_ok=false
fi
# The pinned method list, in agent.proto order: position i here is the policy number for it.
expected_methods="$(cat <<'EOF'
CreateContainer
StartContainer
RemoveContainer
ExecProcess
SignalProcess
WaitProcess
UpdateContainer
UpdateEphemeralMounts
StatsContainer
PauseContainer
ResumeContainer
RemoveStaleVirtiofsShareMounts
GetDiagnosticData
WriteStdin
ReadStdout
ReadStderr
CloseStdin
TtyWinResize
UpdateInterface
UpdateRoutes
ListInterfaces
ListRoutes
AddARPNeighbors
GetIPTables
SetIPTables
GetMetrics
MemAgentMemcgSet
MemAgentCompactSet
CreateSandbox
DestroySandbox
OnlineCPUMem
ReseedRandomDev
GetGuestDetails
MemHotplugByProbe
SetGuestDateTime
CopyFile
GetOOMEvent
AddSwap
AddSwapPath
GetVolumeStats
ResizeVolume
SetPolicy
EOF
)"
actual_methods="$(service_block | sed -nE 's/^[[:space:]]*rpc[[:space:]]+([A-Za-z_][A-Za-z0-9_]*).*/\1/p')"
if [[ "${actual_methods}" != "${expected_methods}" ]]; then
	echo "agent.proto method order no longer matches the pinned list (policy numbers are positions):" >&2
	diff <(printf '%s\n' "${expected_methods}") <(printf '%s\n' "${actual_methods}") >&2 || true
	exit 1
fi
if [[ "${in_proto}" != "${in_code}" ]] || [[ "${in_spec_request}" != "${in_proto}" ]] || [[ "${in_spec_digit}" != "${in_proto}" ]] || [[ "${spec_ok}" != true ]]; then
	echo "agent.proto has ${in_proto} methods; verdict/src says ${in_code:-none}, verdict/specs request says ${in_spec_request:-none}, digit says ${in_spec_digit:-none}, bounds say ${in_spec_bounds:-none}" >&2
	exit 1
fi
echo "${in_proto} methods, as in agent.proto"
