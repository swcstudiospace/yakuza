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

# Where the agent keeps what belongs to containers.
guest_dir := "/run/kata-containers/"

share_dir := "/run/kata-containers/shared/containers/"

shared_memory := "/run/kata-containers/sandbox/shm"

# Directories whose entries the runtime alone creates. A container can write inside an entry, so
# nothing deeper is taken for a source or a mount point: a link planted there leads anywhere in the
# guest.
entry_dirs := {
	"/run/kata-containers/shared/containers/",
	"/run/kata-containers/shared/containers/watchable/",
	"/run/kata-containers/sandbox/ephemeral/",
	"/run/kata-containers/sandbox/storage/",
}

# A volume local to the guest, inside the pause container's root.
local_volume := `^/run/kata-containers/shared/containers/[A-Za-z0-9_.]+/rootfs/local/[^/]+$`

# Container ids carry no "-", which every name the runtime shares a volume under does. A volume can
# therefore never stand where a container's root is looked for.
plain_id := `^[A-Za-z0-9_][A-Za-z0-9_.]*$`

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
	path != dir
	not climbs(path)
}

entry(path) if {
	some dir in entry_dirs
	startswith(path, dir)
	name := trim_prefix(path, dir)
	not contains(name, "/")
	not name in {"", ".", ".."}
}

# A directory of the share named like a container id holds that container's root, which no other
# container may bind.
container_dir(path) if {
	startswith(path, share_dir)
	not contains(trim_prefix(path, share_dir), "-")
}

share_entry(path) if {
	startswith(path, share_dir)
	entry(path)
}

# The runtime names what it shares after the container it shares it for, or "sandbox" for what every
# container of the pod gets, so no container is given another's files. Paths elsewhere pass.
of_container(path, _) if not share_entry(path)

of_container(path, id) if {
	share_entry(path)
	parts := split(path, "/")
	some owner in {id, "sandbox"}
	startswith(parts[count(parts) - 1], concat("", [owner, "-"]))
}

local_dir(path) if {
	regex.match(local_volume, path)
	not climbs(path)
}

bind_source(source) if {
	entry(source)
	not container_dir(source)
}

bind_source(source) if source == shared_memory

bind_source(source) if local_dir(source)

is_bind(kind, _) if kind == "bind"

is_bind(_, options) if "bind" in options

is_bind(_, options) if "rbind" in options

# Where a storage may be mounted.
mount_place(path) if path in {share_dir, "/run/kata-containers/shared/", shared_memory}

mount_place(path) if {
	entry(path)
	not container_dir(path)
}

mount_place(path) if local_dir(path)

no_rebinding(options) if {
	not "bind" in options
	not "rbind" in options
	not "move" in options
}

plain_options(options) if {
	no_rebinding(options)
	not "remount" in options
}

# The storages the runtime sends for a file system it shares and for memory. Block devices are not
# among them: the guest names its own disk in too many ways to tell it from another.
storage_kind(storage) if {
	storage.driver == "virtio-fs"
	storage.fstype == "virtiofs"
	plain_options(storage.options)
}

storage_kind(storage) if {
	storage.driver == "9p"
	storage.fstype == "9p"
	plain_options(storage.options)
}

# Remounting is how the runtime resizes a volume in memory.
storage_kind(storage) if {
	storage.driver == "ephemeral"
	storage.fstype in {"tmpfs", "hugetlbfs"}
	no_rebinding(storage.options)
}

storage_kind(storage) if {
	storage.driver == "local"
	storage.fstype == "local"
	plain_options(storage.options)
}

storage_kind(storage) if {
	storage.driver == "watchable-bind"
	storage.fstype == "bind"
	bind_source(storage.source)
	every option in storage.options {
		option in bind_options
	}
}

names_directory(option) if contains(option, "dir=")

no_directories(options) if {
	every option in options {
		not names_directory(option)
	}
}

storage_ok(storage) if {
	mount_place(storage.mount_point)
	no_directories(storage.options)
	storage_kind(storage)
}

container_storage_ok(storage, _) if storage_ok(storage)

# An image the guest pulls for itself is called an overlay, names no directories, and becomes the
# root of the container that asks for it and of no other.
container_storage_ok(storage, id) if {
	storage.driver == "image_guest_pull"
	storage.fstype == "overlay"
	plain_options(storage.options)
	no_directories(storage.options)
	regex.match(plain_id, id)
	storage.mount_point == concat("", [guest_dir, id, "/rootfs"])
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
		container_storage_ok(storage, input.container_id)
		of_container(storage.source, input.container_id)
		of_container(storage.mount_point, input.container_id)
	}
	oci := input.OCI
	no_hooks(oci.Hooks)
	container_root(input.container_id, oci.Root.Path)
	every mount in oci.Mounts {
		mount_ok(mount)
		of_container(mount.source, input.container_id)
	}
	every name, _ in oci.Annotations {
		not startswith(name, "cdi.k8s.io/")
	}
	unprivileged(oci)
}

container_root(id, path) if {
	regex.match(plain_id, id)
	path == concat("", [share_dir, id, "/rootfs"])
}

container_root(id, path) if {
	regex.match(plain_id, id)
	path == concat("", [guest_dir, id, "/rootfs"])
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

# A bind mount may say how it is bound, not move or remount what is there.
bind_options := {
	"bind",
	"rbind",
	"ro",
	"rw",
	"private",
	"rprivate",
	"slave",
	"rslave",
	"nosuid",
	"nodev",
	"noexec",
	"relatime",
	"noatime",
	"nodiratime",
	"strictatime",
}

mount_ok(mount) if {
	is_bind(mount.type_, mount.options)
	bind_source(mount.source)
	every option in mount.options {
		option in bind_options
	}
}

mount_ok(mount) if {
	not is_bind(mount.type_, mount.options)
	mount.type_ in {"tmpfs", "devpts", "mqueue"}
	not "remount" in mount.options
	not shares_back(mount.options)
}

mount_ok(mount) if {
	not is_bind(mount.type_, mount.options)
	mount.destination == kernel_mounts[mount.type_]
	kernel_mount_options(mount)
	not "remount" in mount.options
	not shares_back(mount.options)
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
	own_namespaces(oci.Linux.Namespaces)
	oci.Linux.RootfsPropagation in private_propagation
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

# A root that shares its mounts would hand every mount made in it back to the guest.
private_propagation := {"", "private", "rprivate", "slave", "rslave"}

# Its own mount namespace and the pod's ipc and uts ones, and none that the host names by path. The
# agent sets the ipc and uts paths itself, and gives every container a pid namespace; without an ipc
# or uts entry a container would stay in the guest's own.
own_namespaces(namespaces) if {
	has_namespace(namespaces, "mount")
	has_namespace(namespaces, "ipc")
	has_namespace(namespaces, "uts")
	every namespace in namespaces {
		namespace.Type in {"ipc", "mount", "pid", "uts"}
		namespace.Path == ""
	}
}

has_namespace(namespaces, kind) if {
	some namespace in namespaces
	namespace.Type == kind
}

namespaced(name) if {
	some prefix in namespaced_sysctls
	startswith(name, prefix)
}

# The character devices every container may open: null, zero, full, random, urandom, the terminal,
# the console, ptmx and the pseudo terminals.
openable_devices := {[1, 3], [1, 5], [1, 7], [1, 8], [1, 9], [5, 0], [5, 1], [5, 2]}

pseudo_terminals := 136

harmless(rule) if not rule.Allow

# Making a node opens nothing.
harmless(rule) if rule.Access == "m"

harmless(rule) if {
	rule.Type == "c"
	[rule.Major, rule.Minor] in openable_devices
}

harmless(rule) if {
	rule.Type == "c"
	rule.Major == pseudo_terminals
}

no_wide_devices(resources) if is_null(resources)

no_wide_devices(resources) if {
	is_object(resources)
	every rule in resources.Devices {
		harmless(rule)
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
	input.symlink_target != ""
	not startswith(input.symlink_target, "/")
	not climbs(input.symlink_target)
}
