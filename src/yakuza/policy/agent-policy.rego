# SPDX-License-Identifier: Apache-2.0
#
# The rules a gated Yakuza guest ships with, for what each request asks. Anything not allowed here
# is refused.
#
# These are not per-pod rules: any image and command run. What they hold to is that a container gets
# no more of the guest than an ordinary unprivileged one, and that the host gets no shell in it.

package agent_policy

import future.keywords.every
import future.keywords.if
import future.keywords.in

# Refused outright.
default AddSwapPathRequest := false

default AddSwapRequest := false

default ExecProcessRequest := false

default GetDiagnosticDataRequest := false

default GetIPTablesRequest := false

default MemAgentCompactConfig := false

default MemAgentMemcgConfig := false

default MemHotplugByProbeRequest := false

default SetIPTablesRequest := false

default SetPolicyRequest := false

default WriteStreamRequest := false

# Refused unless a rule below allows them.
default CopyFileRequest := false

default CreateContainerRequest := false

default CreateSandboxRequest := false

default UpdateContainerRequest := false

default UpdateEphemeralMountsRequest := false

# Allowed whatever they ask: a pod's lifecycle, its logs, network and figures.
default AddARPNeighborsRequest := true

default CloseStdinRequest := true

default DestroySandboxRequest := true

default GetMetricsRequest := true

default GetOOMEventRequest := true

default GuestDetailsRequest := true

default ListInterfacesRequest := true

default ListRoutesRequest := true

default OnlineCPUMemRequest := true

default PauseContainerRequest := true

default ReadStreamRequest := true

default RemoveContainerRequest := true

default RemoveStaleVirtiofsShareMountsRequest := true

default ReseedRandomDevRequest := true

default ResizeVolumeRequest := true

default ResumeContainerRequest := true

default SetGuestDateTimeRequest := true

default SignalProcessRequest := true

default StartContainerRequest := true

default StatsContainerRequest := true

default TtyWinResizeRequest := true

default UpdateInterfaceRequest := true

default UpdateRoutesRequest := true

default VolumeStatsRequest := true

default WaitProcessRequest := true

# Where the agent keeps what belongs to containers, and the parts of it they may bind from.
guest_dir := "/run/kata-containers/"

share_dir := "/run/kata-containers/shared/containers/"

bind_dirs := {"/run/kata-containers/shared/", "/run/kata-containers/sandbox/"}

# What the runtime gives an unprivileged container.
default_capabilities := {
	"CAP_AUDIT_WRITE",
	"CAP_CHOWN",
	"CAP_DAC_OVERRIDE",
	"CAP_FOWNER",
	"CAP_FSETID",
	"CAP_KILL",
	"CAP_MKNOD",
	"CAP_NET_BIND_SERVICE",
	"CAP_NET_RAW",
	"CAP_SETFCAP",
	"CAP_SETGID",
	"CAP_SETPCAP",
	"CAP_SETUID",
	"CAP_SYS_CHROOT",
}

read_only_paths := {"/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys", "/proc/sysrq-trigger"}

masked_paths := {"/proc/kcore", "/proc/keys"}

# The kernel's own file systems, and the one place each may be mounted.
kernel_mounts := {"proc": "/proc", "sysfs": "/sys", "cgroup": "/sys/fs/cgroup", "cgroup2": "/sys/fs/cgroup"}

namespaced_sysctls := {"net.", "kernel.shm", "kernel.msg", "kernel.sem", "fs.mqueue."}

climbs(path) if ".." in split(path, "/")

below(path, dir) if {
	startswith(path, dir)
	not climbs(path)
}

bind_source(source) if {
	some dir in bind_dirs
	below(source, dir)
}

is_bind(kind, _) if kind == "bind"

is_bind(_, options) if "bind" in options

is_bind(_, options) if "rbind" in options

# The guest's own root disk, as virtio-blk and nvdimm name it.
root_disk(source) if startswith(source, "/dev/vda")

root_disk(source) if startswith(source, "/dev/pmem0")

names_directory(option) if contains(option, "dir=")

storage_source(storage) if not is_bind(storage.fstype, storage.options)

storage_source(storage) if bind_source(storage.source)

# An overlay names guest directories as its layers. An image the guest pulls for itself is the one
# case the runtime calls an overlay without naming any.
overlay_ok(storage) if storage.fstype != "overlay"

overlay_ok(storage) if storage.driver == "image_guest_pull"

storage_ok(storage) if {
	below(storage.mount_point, guest_dir)
	not root_disk(storage.source)
	overlay_ok(storage)
	every option in storage.options {
		not names_directory(option)
	}
	storage_source(storage)
}

CreateSandboxRequest if {
	count(input.kernel_modules) == 0
	input.guest_hook_path == ""
	every storage in input.storages {
		storage_ok(storage)
	}
}

UpdateEphemeralMountsRequest if {
	every storage in input.storages {
		storage_ok(storage)
	}
}

CreateContainerRequest if {
	count(input.devices) == 0
	count(input.shared_mounts) == 0
	every storage in input.storages {
		storage_ok(storage)
	}
	oci := input.OCI
	no_hooks(oci.Hooks)
	below(oci.Root.Path, guest_dir)
	every mount in oci.Mounts {
		mount_ok(mount)
	}
	every name, _ in oci.Annotations {
		not startswith(name, "cdi.k8s.io/")
	}
	unprivileged(oci)
}

no_hooks(hooks) if is_null(hooks)

no_hooks(hooks) if {
	is_object(hooks)
	every _, list in hooks {
		count(list) == 0
	}
}

shares_back(options) if "shared" in options

shares_back(options) if "rshared" in options

mount_ok(mount) if {
	is_bind(mount.type_, mount.options)
	bind_source(mount.source)
	not shares_back(mount.options)
}

mount_ok(mount) if {
	not is_bind(mount.type_, mount.options)
	mount.type_ in {"tmpfs", "devpts", "mqueue"}
	not shares_back(mount.options)
}

mount_ok(mount) if {
	not is_bind(mount.type_, mount.options)
	mount.destination == kernel_mounts[mount.type_]
	kernel_mount_options(mount)
}

kernel_mount_options(mount) if mount.type_ == "proc"

kernel_mount_options(mount) if "ro" in mount.options

unprivileged(oci) if {
	is_object(oci.Process.Capabilities)
	every _, set in oci.Process.Capabilities {
		every capability in set {
			capability in default_capabilities
		}
	}
	some namespace in oci.Linux.Namespaces
	namespace.Type == "mount"
	namespace.Path == ""
	count(oci.Linux.Devices) == 0
	no_wide_devices(oci.Linux.Resources)
	every path in read_only_paths {
		path in oci.Linux.ReadonlyPaths
	}
	every path in masked_paths {
		path in oci.Linux.MaskedPaths
	}
	every name, _ in oci.Linux.Sysctl {
		namespaced(name)
	}
}

namespaced(name) if {
	some prefix in namespaced_sysctls
	startswith(name, prefix)
}

# A device rule that lets a container open what it should not. Making a node ("m") opens nothing.
wide(rule) if {
	rule.Allow
	rule.Access != "m"
	rule.Type != "c"
}

wide(rule) if {
	rule.Allow
	rule.Access != "m"
	rule.Major <= 0
}

# Character major 1 holds the guest's memory and ports beside the harmless null, zero and random.
wide(rule) if {
	rule.Allow
	rule.Access != "m"
	rule.Major == 1
	not rule.Minor in {3, 5, 7, 8, 9}
}

no_wide_devices(resources) if is_null(resources)

no_wide_devices(resources) if {
	is_object(resources)
	every rule in resources.Devices {
		not wide(rule)
	}
}

UpdateContainerRequest if no_wide_devices(input.resources)

# Files the host copies into the directory it shares with containers.
CopyFileRequest if {
	below(input.path, share_dir)
	copied(input.file_type)
}

copied(file_type) if file_type in {"Regular", "Directory"}

# A link must sit inside a directory there, not at the top that containers mount from, and point
# down from where it is.
copied(file_type) if {
	file_type == "Symlink"
	contains(trim_prefix(input.path, share_dir), "/")
	not startswith(input.symlink_target, "/")
	not climbs(input.symlink_target)
}
