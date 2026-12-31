#!/usr/bin/env bash
# The Phase 17 structural end-to-end (phase-17-plan §5 unit 17-05,
# §6): the Rattle shim and seam helper built from this tree,
# registered in a THROWAWAY containerd and Docker configuration in
# the D-C registration shape (DC-SWITCH.md steps 5-6, paths inside
# the throwaway tree), and the structural runs made against that
# registration:
#   - both registration files parse, and the registered shim path is
#     exactly the built binary installed there;
#   - the registered binary answers its -version action;
#   - the baseline suite's --dry-run runs green;
#   - the seam lifecycle runs against the registered helper
#     (toolchain/test-seam.sh);
#   - the Phase 16 harness's structural run records the pass fixture
#     against this registration's record.
# Recorded as structural, never as parity (phase-16-plan §3.4): no
# guest is started, no daemon is restarted, nothing outside the
# throwaway tree is written.
set -euo pipefail
shimd="$(realpath -- "${1:?usage: toolchain/test-e2e-structural.sh /path/to/containerd-shim-kata-v2 /path/to/seamd /path/to/seamcheck}")"
seamd="$(realpath -- "${2:?usage: toolchain/test-e2e-structural.sh /path/to/containerd-shim-kata-v2 /path/to/seamd /path/to/seamcheck}")"
seamcheck="$(realpath -- "${3:?usage: toolchain/test-e2e-structural.sh /path/to/containerd-shim-kata-v2 /path/to/seamd /path/to/seamcheck}")"
[[ -x "${shimd}" ]] || { echo "${shimd} is not an executable" >&2; exit 1; }
[[ -x "${seamd}" ]] || { echo "${seamd} is not an executable" >&2; exit 1; }
[[ -x "${seamcheck}" ]] || { echo "${seamcheck} is not an executable" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
repo_root="$PWD"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
tree="${work}/opt/kata-rattle"
mkdir -p "${tree}/bin" "${tree}/etc" "${work}/etc/containerd/conf.d" "${work}/etc/docker"

# The registration shape (DC-SWITCH.md): the containerd handler and
# the Docker runtime both named kata, both at the shim path, with a
# ConfigPath naming the runtime configuration.
install -m0755 "${shimd}" "${tree}/bin/containerd-shim-kata-v2"
install -m0755 "${seamd}" "${tree}/bin/kata-seam-helper"
cat > "${tree}/etc/configuration-qemu.toml" <<EOF
# Throwaway site configuration for the structural end-to-end: the
# shape of the D-C site config, with every path inside the
# throwaway tree. Content beyond the paths is not exercised by a
# structural run.
[hypervisor.qemu]
path = "${tree}/bin/qemu-system-x86_64"
kernel = "${tree}/share/kata-containers/vmlinux.container"
image = "${tree}/share/kata-containers/kata-containers.img"
[agent.kata]
[netmon]
path = "${tree}/bin/kata-netmon"
[runtime]
name = "containerd-shim-kata-v2"
EOF
# The D-C drop-in shape (DC-SWITCH.md step 5), paths repointed into
# the throwaway tree.
cat > "${work}/etc/containerd/conf.d/kata.toml" <<EOF
version = 3
[plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata]
  runtime_type = "io.containerd.kata.v2"
  runtime_path = "${tree}/bin/containerd-shim-kata-v2"
  [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.kata.options]
    ConfigPath = "${tree}/etc/configuration-qemu.toml"
EOF
# The D-C daemon.json shape (DC-SWITCH.md step 6).
cat > "${work}/etc/docker/daemon.json" <<EOF
{
  "runtimes": {
    "kata": {
      "runtimeType": "${tree}/bin/containerd-shim-kata-v2",
      "options": {
        "ConfigPath": "${tree}/etc/configuration-qemu.toml"
      }
    }
  }
}
EOF

echo "== the registration files parse and name the built binary"
python3 - "${work}" "${tree}" <<'PYEOF'
import json, sys, tomllib
work, tree = sys.argv[1], sys.argv[2]
with open(f"{work}/etc/docker/daemon.json", "rb") as f:
    daemon = json.load(f)
kata_docker = daemon["runtimes"]["kata"]
assert kata_docker["runtimeType"] == f"{tree}/bin/containerd-shim-kata-v2", kata_docker
assert kata_docker["options"]["ConfigPath"] == f"{tree}/etc/configuration-qemu.toml", kata_docker
with open(f"{work}/etc/containerd/conf.d/kata.toml", "rb") as f:
    dropin = tomllib.load(f)
kata = dropin["plugins"]["io.containerd.cri.v1.runtime"]["containerd"]["runtimes"]["kata"]
assert kata["runtime_type"] == "io.containerd.kata.v2", kata
assert kata["runtime_path"] == f"{tree}/bin/containerd-shim-kata-v2", kata
assert kata["options"]["ConfigPath"] == f"{tree}/etc/configuration-qemu.toml", kata
with open(f"{tree}/etc/configuration-qemu.toml", "rb") as f:
    tomllib.load(f)
print("registration files parse; kata ->", kata["runtime_path"])
PYEOF'
import json, sys, tomllib
work, tree = sys.argv[1], sys.argv[2]
with open(f"{work}/etc/docker/daemon.json", "rb") as f:
    daemon = json.load(f)
assert daemon["runtimes"]["kata"]["path"] == f"{tree}/bin/containerd-shim-kata-v2", daemon
with open(f"{work}/etc/containerd/config.toml", "rb") as f:
    config = tomllib.load(f)
kata = config["plugins"]["io.containerd.runtimes.v2"]["runtimes"]["kata"]
assert kata["runtime_type"] == "io.containerd.kata.v2", kata
assert kata["options"]["ConfigPath"] == f"{tree}/etc/configuration-qemu.toml", kata
with open(f"{work}/etc/containerd/conf.d/kata.toml", "rb") as f:
    tomllib.load(f)
with open(f"{tree}/etc/configuration-qemu.toml", "rb") as f:
    tomllib.load(f)
print("registration files parse; kata ->", daemon["runtimes"]["kata"]["path"])
PYEOF
[[ -x "${tree}/bin/containerd-shim-kata-v2" ]] || { echo "the registered shim path is not the installed binary" >&2; exit 1; }

echo "== the registered binary answers its -version action"
"${tree}/bin/containerd-shim-kata-v2" -version

echo "== the baseline suite's dry-run against the registration"
bash tests/baseline/baseline_suite.sh --dry-run

echo "== the seam lifecycle against the registered helper"
src/yakuza/toolchain/test-seam.sh "${tree}/bin/kata-seam-helper" "${seamcheck}"

echo "== the harness's structural run"
bash tests/parity/parity_harness.sh --structural \
  --fixture tests/parity/fixtures/fixture-pass.tap \
  --out "${work}/structural-record.md"
grep -q "structural" "${work}/structural-record.md" || { echo "the structural record does not say structural" >&2; exit 1; }
echo "e2e structural: PASS (structural evidence only — not parity)"
