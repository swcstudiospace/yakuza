// SPDX-License-Identifier: Apache-2.0

//! Tests of the rules a gated guest image ships, `src/yakuza/policy`, on requests built as the
//! runtime sends them. Carried over from `src/agent/src/verdict_gate/rules_tests.rs` against
//! `policyd`'s evaluator.

#[rustfmt::skip]
mod tests {
use kata_agent_policy::policy::PolicyCopyFileRequest;
use policyd::Evaluator;
use protobuf::MessageField;
use protocols::{agent, oci};

const RULES: &str = include_str!("../../policy/agent-policy.rego");
const LISTED: &str = include_str!("../../policy/methods");

/// The `AgentService` methods in the order of `agent.proto`.
const METHODS: [&str; 42] = [
    "CreateContainer",
    "StartContainer",
    "RemoveContainer",
    "ExecProcess",
    "SignalProcess",
    "WaitProcess",
    "UpdateContainer",
    "UpdateEphemeralMounts",
    "StatsContainer",
    "PauseContainer",
    "ResumeContainer",
    "RemoveStaleVirtiofsShareMounts",
    "GetDiagnosticData",
    "WriteStdin",
    "ReadStdout",
    "ReadStderr",
    "CloseStdin",
    "TtyWinResize",
    "UpdateInterface",
    "UpdateRoutes",
    "ListInterfaces",
    "ListRoutes",
    "AddARPNeighbors",
    "GetIPTables",
    "SetIPTables",
    "GetMetrics",
    "MemAgentMemcgSet",
    "MemAgentCompactSet",
    "CreateSandbox",
    "DestroySandbox",
    "OnlineCPUMem",
    "ReseedRandomDev",
    "GetGuestDetails",
    "MemHotplugByProbe",
    "SetGuestDateTime",
    "CopyFile",
    "GetOOMEvent",
    "AddSwap",
    "AddSwapPath",
    "GetVolumeStats",
    "ResizeVolume",
    "SetPolicy",
];

fn allows(request: &str, input: &impl serde::Serialize) -> bool {
    let mut evaluator = Evaluator::new(RULES).unwrap();
    let input = serde_json::to_value(input).unwrap();
    match evaluator.evaluate(request, &input) {
        Ok(evaluation) => evaluation.allowed(),
        Err(_) if request == "SetPolicyRequest" => false,
        Err(error) => panic!("{request}: {error:#}"),
    }
}

fn strings(items: &[&str]) -> Vec<String> {
    items.iter().map(ToString::to_string).collect()
}

#[test]
fn the_method_list_holds_every_method_but_the_refused_ones() {
    let refused = [
        "ExecProcess",
        "GetDiagnosticData",
        "WriteStdin",
        "GetIPTables",
        "SetIPTables",
        "MemAgentMemcgSet",
        "MemAgentCompactSet",
        "MemHotplugByProbe",
        "AddSwap",
        "AddSwapPath",
        "SetPolicy",
    ];
    let listed: Vec<&str> = LISTED
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(|line| METHODS[line.parse::<usize>().unwrap()])
        .collect();
    let expected: Vec<&str> = METHODS
        .iter()
        .copied()
        .filter(|method| !refused.contains(method))
        .collect();

    assert_eq!(listed, expected);
}

#[test]
fn refuses_what_the_method_list_leaves_out() {
    for request in [
        "AddSwapPathRequest",
        "AddSwapRequest",
        "ExecProcessRequest",
        "GetDiagnosticDataRequest",
        "GetIPTablesRequest",
        "MemAgentCompactConfig",
        "MemAgentMemcgConfig",
        "MemHotplugByProbeRequest",
        "SetIPTablesRequest",
        "SetPolicyRequest",
        "WriteStreamRequest",
    ] {
        assert!(
            !allows(request, &serde_json::json!({})),
            "{request}"
        );
    }
}

#[test]
fn allows_the_requests_that_carry_nothing_to_judge() {
    for request in [
        "AddARPNeighborsRequest",
        "CloseStdinRequest",
        "DestroySandboxRequest",
        "GetMetricsRequest",
        "GetOOMEventRequest",
        "GuestDetailsRequest",
        "ListInterfacesRequest",
        "ListRoutesRequest",
        "OnlineCPUMemRequest",
        "PauseContainerRequest",
        "ReadStreamRequest",
        "RemoveContainerRequest",
        "RemoveStaleVirtiofsShareMountsRequest",
        "ReseedRandomDevRequest",
        "ResizeVolumeRequest",
        "ResumeContainerRequest",
        "SetGuestDateTimeRequest",
        "SignalProcessRequest",
        "StartContainerRequest",
        "StatsContainerRequest",
        "TtyWinResizeRequest",
        "UpdateInterfaceRequest",
        "UpdateRoutesRequest",
        "VolumeStatsRequest",
        "WaitProcessRequest",
    ] {
        assert!(allows(request, &serde_json::json!({})), "{request}");
    }
}

fn mount(destination: &str, kind: &str, source: &str, options: &[&str]) -> oci::Mount {
    let mut mount = oci::Mount::new();
    mount.destination = destination.into();
    mount.type_ = kind.into();
    mount.source = source.into();
    mount.options = strings(options);
    mount
}

fn storage(driver: &str, fstype: &str, source: &str, mount_point: &str) -> agent::Storage {
    let mut storage = agent::Storage::new();
    storage.driver = driver.into();
    storage.fstype = fstype.into();
    storage.source = source.into();
    storage.mount_point = mount_point.into();
    storage
}

fn device_rule(
    allow: bool,
    kind: &str,
    major: i64,
    minor: i64,
    access: &str,
) -> oci::LinuxDeviceCgroup {
    let mut rule = oci::LinuxDeviceCgroup::new();
    rule.Allow = allow;
    rule.Type = kind.into();
    rule.Major = major;
    rule.Minor = minor;
    rule.Access = access.into();
    rule
}

/// An unprivileged container as containerd and the runtime describe one.
fn container() -> agent::CreateContainerRequest {
    let capabilities = strings(&["CAP_CHOWN", "CAP_KILL", "CAP_NET_BIND_SERVICE"]);
    let mut process = oci::Process::new();
    process.Args = strings(&["/bin/server"]);
    process.Capabilities = MessageField::some(oci::LinuxCapabilities {
        Bounding: capabilities.clone(),
        Effective: capabilities.clone(),
        Permitted: capabilities,
        ..Default::default()
    });

    let mut linux = oci::Linux::new();
    for kind in ["pid", "ipc", "uts", "mount"] {
        let mut namespace = oci::LinuxNamespace::new();
        namespace.Type = kind.into();
        linux.Namespaces.push(namespace);
    }
    linux.Resources = MessageField::some(oci::LinuxResources {
        Devices: vec![
            device_rule(false, "a", 0, 0, "rwm"),
            device_rule(true, "c", 0, 0, "m"),
            device_rule(true, "c", 1, 3, "rwm"),
            device_rule(true, "c", 136, -1, "rwm"),
        ],
        ..Default::default()
    });
    linux.ReadonlyPaths = strings(&[
        "/proc/bus",
        "/proc/fs",
        "/proc/irq",
        "/proc/sys",
        "/proc/sysrq-trigger",
    ]);
    linux.MaskedPaths = strings(&["/proc/kcore", "/proc/keys", "/sys/firmware"]);
    linux
        .Sysctl
        .insert("net.ipv4.ip_unprivileged_port_start".into(), "0".into());

    let mut spec = oci::Spec::new();
    spec.Root = MessageField::some(oci::Root {
        Path: "/run/kata-containers/shared/containers/c1/rootfs".into(),
        ..Default::default()
    });
    spec.Mounts = vec![
        mount("/proc", "proc", "proc", &["nosuid"]),
        mount("/dev", "tmpfs", "tmpfs", &["nosuid"]),
        mount("/sys", "sysfs", "sysfs", &["nosuid", "ro"]),
        mount("/sys/fs/cgroup", "cgroup", "cgroup", &["ro"]),
        mount(
            "/dev/shm",
            "bind",
            "/run/kata-containers/sandbox/shm",
            &["rbind"],
        ),
        mount(
            "/etc/hosts",
            "bind",
            "/run/kata-containers/shared/containers/c1-hosts",
            &["rbind", "rprivate"],
        ),
        mount(
            "/cache",
            "bind",
            "/run/kata-containers/sandbox/ephemeral/cache",
            &["rbind"],
        ),
        mount(
            "/scratch",
            "bind",
            "/run/kata-containers/shared/containers/sb1/rootfs/local/scratch",
            &["rbind"],
        ),
    ];
    spec.Process = MessageField::some(process);
    spec.Linux = MessageField::some(linux);

    let mut request = agent::CreateContainerRequest::new();
    request.container_id = "c1".into();
    request.storages = vec![
        storage(
            "ephemeral",
            "tmpfs",
            "tmpfs",
            "/run/kata-containers/sandbox/ephemeral/cache",
        ),
        storage(
            "local",
            "local",
            "local",
            "/run/kata-containers/shared/containers/sb1/rootfs/local/scratch",
        ),
    ];
    request.OCI = MessageField::some(spec);
    request
}

#[test]
fn allows_an_unprivileged_container() {
    assert!(allows("CreateContainerRequest", &container()));
}

#[test]
fn allows_an_image_the_guest_pulls_itself() {
    let mut request = container();
    request.storages = vec![storage(
        "image_guest_pull",
        "overlay",
        "docker.io/library/busybox:latest",
        "/run/kata-containers/c1/rootfs",
    )];
    request.OCI.mut_or_insert_default().Root = MessageField::some(oci::Root {
        Path: "/run/kata-containers/c1/rootfs".into(),
        ..Default::default()
    });

    assert!(allows("CreateContainerRequest", &request));
}

/// A volume the guest watches for changes, as the runtime asks for a secret or a config map.
fn watched(request: &mut agent::CreateContainerRequest, owner: &str) {
    let name = format!("{owner}-0a1b-config");
    let shared = format!("/run/kata-containers/shared/containers/{name}");
    let copy = format!("/run/kata-containers/shared/containers/watchable/{name}");
    let mut volume = storage("watchable-bind", "bind", &shared, &copy);
    volume.options = strings(&["rbind", "ro", "rprivate"]);
    request.storages.push(volume);
    let spec = request.OCI.mut_or_insert_default();
    spec.Mounts
        .push(mount("/config", "bind", &copy, &["rbind", "ro"]));
}

#[test]
fn allows_a_watched_volume_and_what_the_whole_pod_shares() {
    let mut request = container();
    watched(&mut request, "c1");
    let cache = "/run/kata-containers/shared/containers/sandbox-0a1b-cache";
    let spec = request.OCI.mut_or_insert_default();
    spec.Mounts
        .push(mount("/pod-cache", "bind", cache, &["rbind"]));

    assert!(allows("CreateContainerRequest", &request));
}

#[test]
fn refuses_a_container_that_reaches_further_into_the_guest() {
    type Change = fn(&mut agent::CreateContainerRequest);
    fn spec(request: &mut agent::CreateContainerRequest) -> &mut oci::Spec {
        request.OCI.mut_or_insert_default()
    }
    fn linux(request: &mut agent::CreateContainerRequest) -> &mut oci::Linux {
        spec(request).Linux.mut_or_insert_default()
    }
    fn devices(request: &mut agent::CreateContainerRequest) -> &mut Vec<oci::LinuxDeviceCgroup> {
        &mut linux(request).Resources.mut_or_insert_default().Devices
    }

    let changes: &[(&str, Change)] = &[
        ("an added capability", |r| {
            let process = spec(r).Process.mut_or_insert_default();
            let capabilities = process.Capabilities.mut_or_insert_default();
            capabilities.Effective.push("CAP_SYS_ADMIN".into());
        }),
        ("no capability set, which drops none", |r| {
            spec(r).Process.mut_or_insert_default().Capabilities = MessageField::none();
        }),
        ("a hook, which runs as the guest's root", |r| {
            let mut hooks = oci::Hooks::new();
            hooks.Prestart.push(Default::default());
            spec(r).Hooks = MessageField::some(hooks);
        }),
        ("a guest directory mounted in", |r| {
            spec(r)
                .Mounts
                .push(mount("/host", "bind", "/usr", &["rbind"]));
        }),
        ("a way out of the allowed directory", |r| {
            let source = "/run/kata-containers/shared/../../../etc";
            spec(r)
                .Mounts
                .push(mount("/host", "bind", source, &["rbind"]));
        }),
        ("a bind mount that names another type", |r| {
            spec(r)
                .Mounts
                .push(mount("/host", "tmpfs", "/usr", &["bind"]));
        }),
        ("a mount that shares back", |r| {
            let source = "/run/kata-containers/sandbox/shm";
            spec(r)
                .Mounts
                .push(mount("/s", "bind", source, &["rbind", "rshared"]));
        }),
        ("a second proc, without the protected paths", |r| {
            spec(r).Mounts.push(mount("/p", "proc", "proc", &[]));
        }),
        ("a writable sysfs", |r| {
            spec(r).Mounts.push(mount("/sys", "sysfs", "sysfs", &[]));
        }),
        ("a device file system of the guest", |r| {
            spec(r)
                .Mounts
                .push(mount("/d", "devtmpfs", "devtmpfs", &[]));
        }),
        ("writable kernel settings", |r| {
            linux(r).ReadonlyPaths.retain(|path| path != "/proc/sys");
        }),
        ("unmasked kernel memory", |r| {
            linux(r).MaskedPaths.retain(|path| path != "/proc/kcore");
        }),
        ("the guest's mount namespace", |r| {
            linux(r).Namespaces.retain(|n| n.Type != "mount");
        }),
        ("a device", |r| {
            linux(r).Devices.push(Default::default());
        }),
        ("every device", |r| {
            devices(r).push(device_rule(true, "a", 0, 0, "rwm"));
        }),
        ("every character device", |r| {
            devices(r).push(device_rule(true, "c", -1, -1, "rw"));
        }),
        ("guest memory", |r| {
            devices(r).push(device_rule(true, "c", 1, 1, "rw"));
        }),
        ("a block device", |r| {
            devices(r).push(device_rule(true, "b", 254, 0, "r"));
        }),
        ("a setting that isn't the container's own", |r| {
            let sysctl = &mut linux(r).Sysctl;
            sysctl.insert("kernel.core_pattern".into(), "|/tmp/x".into());
        }),
        ("a device named in an annotation", |r| {
            let annotations = &mut spec(r).Annotations;
            annotations.insert("cdi.k8s.io/gpu".into(), "vendor.com/gpu=0".into());
        }),
        ("a root that is a guest directory", |r| {
            spec(r).Root.mut_or_insert_default().Path = "/".into();
        }),
        ("a link a workload planted in shared memory", |r| {
            let source = "/run/kata-containers/sandbox/shm/link";
            spec(r).Mounts.push(mount("/h", "bind", source, &["rbind"]));
        }),
        ("a link a workload planted in a volume", |r| {
            let source = "/run/kata-containers/shared/containers/c1-vol/link";
            spec(r).Mounts.push(mount("/h", "bind", source, &["rbind"]));
        }),
        ("a shared proc", |r| {
            spec(r).Mounts[0].options.push("rshared".into());
        }),
        ("a namespace joined by path", |r| {
            let mut namespace = oci::LinuxNamespace::new();
            namespace.Type = "network".into();
            namespace.Path = "/proc/1/ns/net".into();
            linux(r).Namespaces.push(namespace);
        }),
        ("a volume standing in for a root", |r| {
            r.container_id = "c1-vol".into();
            let root = "/run/kata-containers/shared/containers/c1-vol/rootfs";
            spec(r).Root.mut_or_insert_default().Path = root.into();
        }),
        ("another container's root", |r| {
            let root = "/run/kata-containers/shared/containers/c2/rootfs";
            spec(r).Root.mut_or_insert_default().Path = root.into();
        }),
        ("a block device as storage", |r| {
            let point = "/run/kata-containers/sandbox/storage/d";
            r.storages.push(storage("blk", "ext4", "02/03", point));
        }),
        ("memory storage that mounts a disk", |r| {
            let point = "/run/kata-containers/sandbox/ephemeral/d";
            r.storages
                .push(storage("ephemeral", "ext4", "/dev/vda1", point));
        }),
        ("memory storage that binds a directory", |r| {
            let point = "/run/kata-containers/sandbox/ephemeral/d";
            let mut bound = storage("ephemeral", "tmpfs", "/usr", point);
            bound.options = strings(&["bind"]);
            r.storages.push(bound);
        }),
        ("a mount point through shared memory", |r| {
            let point = "/run/kata-containers/sandbox/shm/link";
            r.storages
                .push(storage("ephemeral", "tmpfs", "tmpfs", point));
        }),
        ("the guest's own ipc namespace", |r| {
            linux(r).Namespaces.retain(|n| n.Type != "ipc");
        }),
        ("the guest's own uts namespace", |r| {
            linux(r).Namespaces.retain(|n| n.Type != "uts");
        }),
        ("a root that shares its mounts with the guest", |r| {
            linux(r).RootfsPropagation = "rshared".into();
        }),
        ("a bind mount that remounts", |r| {
            spec(r).Mounts[4].options.push("remount".into());
        }),
        ("a bind mount that lifts a restriction", |r| {
            spec(r).Mounts[4].options.push("suid".into());
        }),
        ("an image over another container's root", |r| {
            r.storages.push(storage(
                "image_guest_pull",
                "overlay",
                "docker.io/library/busybox:latest",
                "/run/kata-containers/c2/rootfs",
            ));
        }),
        ("storage over another container's root", |r| {
            let point = "/run/kata-containers/c2/rootfs";
            r.storages
                .push(storage("ephemeral", "tmpfs", "tmpfs", point));
        }),
        ("every device", |r| {
            devices(r).push(device_rule(true, "a", -1, -1, "rwm"));
        }),
        ("every character device", |r| {
            devices(r).push(device_rule(true, "c", -1, -1, "rwm"));
        }),
        ("a character device of the guest's", |r| {
            devices(r).push(device_rule(true, "c", 10, 232, "rwm"));
        }),
        ("a remounted memory file system", |r| {
            spec(r).Mounts[1].options.push("remount".into());
        }),
        ("another container's directory", |r| {
            let source = "/run/kata-containers/shared/containers/c2";
            spec(r)
                .Mounts
                .push(mount("/c2", "bind", source, &["rbind"]));
        }),
        ("a user namespace", |r| {
            let mut namespace = oci::LinuxNamespace::new();
            namespace.Type = "user".into();
            linux(r).Namespaces.push(namespace);
        }),
        ("storage over another container's directory", |r| {
            let point = "/run/kata-containers/shared/containers/c2";
            r.storages
                .push(storage("ephemeral", "tmpfs", "tmpfs", point));
        }),
        ("another container's file", |r| {
            let source = "/run/kata-containers/shared/containers/c2-0a1b-token";
            spec(r).Mounts.push(mount("/t", "bind", source, &["rbind"]));
        }),
        ("another container's watched volume", |r| watched(r, "c2")),
        ("a watched volume moved instead of copied", |r| {
            watched(r, "c1");
            r.storages.last_mut().unwrap().options.push("move".into());
        }),
        ("an agent device", |r| r.devices.push(Default::default())),
        ("a mount shared between containers", |r| {
            r.shared_mounts.push(Default::default());
        }),
        ("storage outside the containers' directory", |r| {
            r.storages
                .push(storage("local", "local", "local", "/usr/bin"));
        }),
        ("a guest directory as storage", |r| {
            let point = "/run/kata-containers/d";
            r.storages.push(storage("local", "bind", "/etc", point));
        }),
        ("an overlay over guest directories", |r| {
            let point = "/run/kata-containers/d";
            let mut overlay = storage("overlayfs", "overlay", "overlay", point);
            overlay.options = strings(&["upperdir=/usr", "workdir=/tmp/w"]);
            r.storages.push(overlay);
        }),
    ];

    for (name, change) in changes {
        let mut request = container();
        change(&mut request);

        assert!(!allows("CreateContainerRequest", &request), "{name}");
    }
}

#[test]
fn refuses_a_sandbox_that_loads_modules_or_runs_hooks() {
    let mut resized = agent::UpdateEphemeralMountsRequest::new();
    let mut memory = storage(
        "ephemeral",
        "tmpfs",
        "shm",
        "/run/kata-containers/sandbox/shm",
    );
    memory.options = strings(&["remount", "size=1024"]);
    resized.storages = vec![memory];
    assert!(allows("UpdateEphemeralMountsRequest", &resized));

    let mut sandbox = agent::CreateSandboxRequest::new();
    let shared = "/run/kata-containers/shared/containers/";
    sandbox.storages = vec![storage("virtio-fs", "virtiofs", "kataShared", shared)];
    assert!(allows("CreateSandboxRequest", &sandbox));

    let mut with_module = sandbox.clone();
    with_module.kernel_modules.push(Default::default());
    assert!(!allows("CreateSandboxRequest", &with_module));

    let mut with_hooks = sandbox.clone();
    with_hooks.guest_hook_path = "/run/kata-containers/shared/containers/hooks".into();
    assert!(!allows("CreateSandboxRequest", &with_hooks));

    sandbox.storages = vec![storage("local", "local", "local", "/etc")];
    assert!(!allows("CreateSandboxRequest", &sandbox));
}

#[test]
fn a_container_update_cannot_open_devices() {
    let mut update = agent::UpdateContainerRequest::new();
    update.resources = MessageField::some(Default::default());
    assert!(allows("UpdateContainerRequest", &update));

    update.resources.mut_or_insert_default().Devices = vec![device_rule(true, "a", 0, 0, "rwm")];
    assert!(!allows("UpdateContainerRequest", &update));
}

#[test]
fn copies_files_only_into_the_shared_directory() {
    const SHARE: &str = "/run/kata-containers/shared/containers/";
    let file = |path: String, mode: u32, target: &str| {
        let mut request = agent::CopyFileRequest::new();
        request.path = path;
        request.file_mode = mode;
        request.data = target.into();
        PolicyCopyFileRequest::try_from(&request).unwrap()
    };
    let (regular, directory, link) = (libc::S_IFREG, libc::S_IFDIR, libc::S_IFLNK);

    for (path, mode, target) in [
        (format!("{SHARE}c1-resolv.conf"), regular, ""),
        (format!("{SHARE}c1-config"), directory, ""),
        (format!("{SHARE}c1-config/..data"), link, "..2026"),
    ] {
        let input = file(path.clone(), mode, target);
        assert!(allows("CopyFileRequest", &input), "{path}");
    }

    for (path, mode, target) in [
        ("/usr/bin/yakuza-verdictd".into(), regular, ""),
        (format!("{SHARE}../../../etc/passwd"), regular, ""),
        (format!("{SHARE}c1-config"), link, "data"),
        (format!("{SHARE}c1-config/a"), link, "/etc"),
        (format!("{SHARE}c1-config/a"), link, "../../x"),
        (format!("{SHARE}c1-config/a"), link, ""),
        (SHARE.to_string(), directory, ""),
        (format!("{SHARE}c1-config/dev"), libc::S_IFCHR, ""),
    ] {
        let input = file(path.clone(), mode, target);
        assert!(!allows("CopyFileRequest", &input), "{path} {target}");
    }
}
}
