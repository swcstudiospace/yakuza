// SPDX-License-Identifier: Apache-2.0

//! The Yakuza admission gate. A gated shim starts a sandbox only while the owner's statements on
//! the chains admit what it would run, runs in it only the images that admission names, and stops
//! it once the statements no longer admit it.
//!
//! What would run is named by the pod annotation [`DEPLOY_ANNOTATION`]:
//!
//! ```text
//! yakuza-deploy-v1
//! docker.io/library/nginx@sha256:<64 hexadecimal digits>
//! ```
//!
//! The deploy that the owner grants or revokes is the SHA-256 of these lines, each ended by one
//! newline. The rule is decided by `admission_verify`, over files that a separate reader fetches
//! from the chains. A file older than [`MAX_AGE`] counts for nothing, so a reader that stops
//! closes the gate. The files are trusted as they are, so none of them, nor the directory that
//! holds it, may be writable by its group or by others.

use std::{
    collections::{BTreeSet, HashMap},
    future::Future,
    io::ErrorKind,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Output, Stdio},
    sync::Arc,
    time::Duration,
};

use anyhow::{anyhow, ensure, Context, Result};
use kata_types::annotations::cri_containerd;
use sha2::{Digest, Sha256};
use tokio::{process::Command, time};

/// The pod annotation that holds a deploy's manifest. containerd hands it to the shim where the
/// runtime's `pod_annotations` include `io.katacontainers.*`.
const DEPLOY_ANNOTATION: &str = "io.katacontainers.yakuza.deploy";
/// Set by containerd's CRI plugin on each container, after the pod's own annotations.
const IMAGE_ANNOTATION: &str = "io.kubernetes.cri.image-name";
const HEADER: &str = "yakuza-deploy-v1";
const LONGEST_MANIFEST: usize = 16 * 1024;

/// How old a file of statements may be, from when its read began.
const MAX_AGE: Duration = Duration::from_secs(300);
/// How often a running sandbox is checked.
pub(crate) const CHECK_EVERY: Duration = Duration::from_secs(10);
/// How long the checker may take to answer.
const CHECK_TIMEOUT: Duration = Duration::from_secs(10);

/// Where the gate finds what it decides with. All of it belongs to the host's owner: it is fixed
/// when the shim is built, so nothing a pod or its runtime configuration says can change it.
pub(crate) struct Host {
    /// `admission_verify`.
    verifier: PathBuf,
    /// The authority whose statements count, as 64 hexadecimal digits.
    authority: PathBuf,
    /// The witnesses that have to answer, `expchain` or `bridge`, one to a line. It need not exist.
    witnesses: PathBuf,
    /// The directory of the files `solana`, `icp` and, if witnessed, `expchain` and `bridge`.
    statements: PathBuf,
}

impl Default for Host {
    fn default() -> Self {
        Host {
            verifier: "/usr/libexec/yakuza/admission_verify".into(),
            authority: "/etc/yakuza/admission/authority".into(),
            witnesses: "/etc/yakuza/admission/witnesses".into(),
            statements: "/var/lib/yakuza/admission".into(),
        }
    }
}

impl Host {
    /// Succeeds only if the checker says that fresh files admit the deploy.
    async fn admit(&self, deploy: &str) -> Result<()> {
        kept(&self.verifier).await?;
        if let Some(directory) = self.authority.parent() {
            kept(directory).await?;
        }
        kept(&self.authority).await?;
        let witnesses = self.named_witnesses().await?;
        kept(&self.statements).await?;
        let authority = tokio::fs::read_to_string(&self.authority)
            .await
            .with_context(|| format!("read {}", self.authority.display()))?;
        let authority = authority.strip_suffix('\n').unwrap_or(&authority);
        ensure!(
            is_id(authority),
            "{} does not hold 64 lowercase hexadecimal digits",
            self.authority.display()
        );

        let mut command = Command::new(&self.verifier);
        command.args(["check", authority, deploy]);
        for chain in ["solana", "icp", "expchain", "bridge"] {
            let file = self.statements.join(chain);
            // A witness is asked if the host names it or if it has a file. One that the host names
            // and that has no file refuses, so that removing the file does not remove the witness.
            let asked = matches!(chain, "solana" | "icp")
                || witnesses.contains(chain)
                || tokio::fs::try_exists(&file)
                    .await
                    .with_context(|| format!("look for {}", file.display()))?;
            if asked {
                kept(&file).await?;
                command.arg(format!("--{chain}")).arg(file);
            }
        }
        command.args(["--max-age", &MAX_AGE.as_secs().to_string()]);
        command.env_clear().stdin(Stdio::null()).kill_on_drop(true);

        let output = time::timeout(CHECK_TIMEOUT, command.output())
            .await
            .map_err(|_| anyhow!("the admission check did not answer in {CHECK_TIMEOUT:?}"))?
            .with_context(|| format!("run {}", self.verifier.display()))?;
        ensure!(
            output.status.success(),
            "deploy {deploy} is not admitted: {}",
            said(&output)
        );
        Ok(())
    }

    async fn named_witnesses(&self) -> Result<BTreeSet<String>> {
        let text = match tokio::fs::read_to_string(&self.witnesses).await {
            Ok(text) => text,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(BTreeSet::new()),
            Err(e) => {
                return Err(e).with_context(|| format!("read {}", self.witnesses.display()));
            }
        };
        kept(&self.witnesses).await?;
        text.lines()
            .filter(|line| !line.is_empty())
            .map(|line| {
                ensure!(
                    matches!(line, "expchain" | "bridge"),
                    "{} names {line:?}, which is not expchain or bridge",
                    self.witnesses.display()
                );
                Ok(line.to_string())
            })
            .collect()
    }
}

/// Refuses a path that is missing, or that its group or others can write: whoever can write it
/// has a say in what is admitted.
async fn kept(path: &Path) -> Result<()> {
    let metadata = tokio::fs::metadata(path)
        .await
        .with_context(|| format!("look at {}", path.display()))?;
    ensure!(
        metadata.permissions().mode() & 0o022 == 0,
        "{} can be written by its group or by others: chmod go-w it",
        path.display()
    );
    Ok(())
}

/// What the checker printed, on one line.
fn said(output: &Output) -> String {
    let text = [&output.stdout[..], &output.stderr[..]].concat();
    String::from_utf8_lossy(&text)
        .split('\n')
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join("; ")
}

/// Whether a text is 32 bytes as 64 lowercase hexadecimal digits.
fn is_id(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Whether a line is `<name>@sha256:<digest>`: an image that can be only one thing.
fn is_pinned(line: &str) -> bool {
    line.split_once("@sha256:").is_some_and(|(name, digest)| {
        !name.is_empty() && name.bytes().all(|b| b.is_ascii_graphic()) && is_id(digest)
    })
}

/// What a deploy's manifest names.
#[derive(Debug)]
struct Deploy {
    id: String,
    images: BTreeSet<String>,
}

impl Deploy {
    fn from_manifest(manifest: &str) -> Result<Deploy> {
        ensure!(
            manifest.len() <= LONGEST_MANIFEST,
            "the deploy manifest is over {LONGEST_MANIFEST} bytes"
        );
        let body = manifest.strip_suffix('\n').unwrap_or(manifest);
        let mut lines = body.split('\n');
        ensure!(
            lines.next() == Some(HEADER),
            "the deploy manifest does not start with {HEADER}"
        );
        let mut images = BTreeSet::new();
        for line in lines {
            ensure!(
                is_pinned(line),
                "the deploy manifest has a line that is not an image pinned by its sha256 digest"
            );
            images.insert(line.to_string());
        }
        ensure!(!images.is_empty(), "the deploy manifest names no image");
        Ok(Deploy {
            id: hex::encode(Sha256::digest(format!("{body}\n"))),
            images,
        })
    }
}

/// The gate of one sandbox.
pub(crate) struct Gate {
    host: Host,
    deploy: Deploy,
}

impl Gate {
    /// Admits the sandbox of a pod with these annotations, or says why not.
    pub(crate) async fn open(host: Host, annotations: &HashMap<String, String>) -> Result<Gate> {
        let manifest = annotations
            .get(DEPLOY_ANNOTATION)
            .with_context(|| format!("the pod has no {DEPLOY_ANNOTATION} annotation"))?;
        let gate = Gate {
            host,
            deploy: Deploy::from_manifest(manifest)?,
        };
        gate.check().await?;
        Ok(gate)
    }

    /// Succeeds only while the deploy is still admitted.
    pub(crate) async fn check(&self) -> Result<()> {
        self.host.admit(&self.deploy.id).await
    }

    /// Admits one container of the sandbox. The sandbox's own container runs the image that
    /// containerd is configured with; every other one has to run an image the deploy names.
    pub(crate) async fn admit_container(
        &self,
        sandbox_id: &str,
        container_id: &str,
        annotations: &HashMap<String, String>,
    ) -> Result<()> {
        let is_sandbox = container_id == sandbox_id
            && annotations
                .get(cri_containerd::CONTAINER_TYPE_LABEL_KEY)
                .is_some_and(|kind| kind == cri_containerd::SANDBOX);
        if !is_sandbox {
            let image = annotations.get(IMAGE_ANNOTATION).with_context(|| {
                format!("the container has no {IMAGE_ANNOTATION} annotation to say what it runs")
            })?;
            ensure!(
                self.deploy.images.contains(image),
                "image {image:?} is not in the deploy manifest"
            );
        }
        self.check().await
    }
}

/// Calls `stop` each time the deploy is found not admitted, for as long as the shim runs. A
/// revocation is final, but a stop that did not take has to be tried again.
pub(crate) async fn watch<Stop, Stopped>(gate: Arc<Gate>, every: Duration, stop: Stop)
where
    Stop: Fn() -> Stopped,
    Stopped: Future<Output = Result<()>>,
{
    let mut told = false;
    loop {
        time::sleep(every).await;
        let Err(refusal) = gate.check().await else {
            continue;
        };
        if !told {
            error!(sl!(), "yakuza: stopping the sandbox: {:#}", refusal);
            told = true;
        }
        if let Err(e) = stop().await {
            error!(sl!(), "yakuza: could not stop the sandbox: {:#}", e);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{
        fs,
        sync::atomic::{AtomicUsize, Ordering},
    };

    use super::*;

    const OWNER: &str = "1111111111111111111111111111111111111111111111111111111111111111";
    const NGINX: &str = "docker.io/library/nginx@sha256:2222222222222222222222222222222222222222222222222222222222222222";
    const OTHER: &str = "docker.io/library/redis@sha256:3333333333333333333333333333333333333333333333333333333333333333";

    fn manifest() -> String {
        format!("{HEADER}\n{NGINX}\n")
    }

    fn pod(manifest: &str) -> HashMap<String, String> {
        HashMap::from([(DEPLOY_ANNOTATION.to_string(), manifest.to_string())])
    }

    fn container(kind: &str, image: Option<&str>) -> HashMap<String, String> {
        let mut annotations = HashMap::from([(
            cri_containerd::CONTAINER_TYPE_LABEL_KEY.to_string(),
            kind.to_string(),
        )]);
        if let Some(image) = image {
            annotations.insert(IMAGE_ANNOTATION.to_string(), image.to_string());
        }
        annotations
    }

    /// Writes a file that only its owner can write, whatever the umask is.
    fn put(path: impl AsRef<Path>, contents: &str) {
        fs::write(&path, contents).unwrap();
        mode(path, 0o600);
    }

    fn mode(path: impl AsRef<Path>, mode: u32) {
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
    }

    /// A host whose checker is a script: it records its arguments in `asked` and exits with the
    /// status written in `status`.
    fn stand_in(directory: &Path) -> Host {
        let verifier = directory.join("verifier");
        put(
            &verifier,
            &format!(
                "#!/bin/sh\necho \"$*\" >'{0}/asked'\necho stand-in\nread -r status <'{0}/status'\nexit \"$status\"\n",
                directory.display()
            ),
        );
        mode(&verifier, 0o700);
        mode(directory, 0o700);
        put(directory.join("authority"), &format!("{OWNER}\n"));
        put(directory.join("solana"), "");
        put(directory.join("icp"), "");
        answer(directory, 0);
        Host {
            verifier,
            authority: directory.join("authority"),
            witnesses: directory.join("witnesses"),
            statements: directory.to_path_buf(),
        }
    }

    fn answer(directory: &Path, status: u8) {
        fs::write(directory.join("status"), format!("{status}\n")).unwrap();
    }

    fn asked(directory: &Path) -> String {
        fs::read_to_string(directory.join("asked")).unwrap()
    }

    #[test]
    fn a_manifest_names_one_deploy_however_its_end_is_written() {
        let deploy = Deploy::from_manifest(&manifest()).unwrap();
        // printf 'yakuza-deploy-v1\n<nginx>\n' | sha256sum
        assert_eq!(deploy.id, hex::encode(Sha256::digest(manifest())));
        assert!(is_id(&deploy.id));
        let bare = Deploy::from_manifest(manifest().trim_end()).unwrap();
        assert_eq!(bare.id, deploy.id);
        let more = Deploy::from_manifest(&format!("{HEADER}\n{NGINX}\n{OTHER}\n")).unwrap();
        assert_ne!(more.id, deploy.id);
    }

    #[test]
    fn a_manifest_that_could_mean_two_things_is_refused() {
        let digest = "2".repeat(64);
        for bad in [
            String::new(),
            format!("{HEADER}\n"),
            format!("yakuza-deploy-v2\n{NGINX}\n"),
            format!("{HEADER}\nnginx:latest\n"),
            format!("{HEADER}\nnginx@sha256:{}\n", "2".repeat(63)),
            format!("{HEADER}\nnginx@sha256:{}\n", "A".repeat(64)),
            format!("{HEADER}\n@sha256:{digest}\n"),
            format!("{HEADER}\n {NGINX}\n"),
            format!("{HEADER}\n{NGINX}\r\n"),
            format!("{HEADER}\n\n{NGINX}\n"),
            format!("{HEADER}\n{NGINX}\n\n"),
            format!("{HEADER}\n{}\n", "x".repeat(LONGEST_MANIFEST)),
        ] {
            assert!(Deploy::from_manifest(&bad).is_err(), "{:?}", bad);
        }
    }

    #[tokio::test]
    async fn a_sandbox_opens_only_on_the_checkers_yes() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        assert!(Gate::open(stand_in(directory), &HashMap::new())
            .await
            .is_err());
        for status in [1, 2] {
            let host = stand_in(directory);
            answer(directory, status);
            let refusal = Gate::open(host, &pod(&manifest())).await.err().unwrap();
            assert!(format!("{refusal:#}").contains("stand-in"));
        }
        let gate = Gate::open(stand_in(directory), &pod(&manifest()))
            .await
            .unwrap();
        let chains = format!("--solana {0}/solana --icp {0}/icp", directory.display());
        assert_eq!(
            asked(directory),
            format!("check {OWNER} {} {chains} --max-age 300\n", gate.deploy.id)
        );

        // A witness is asked once it has a file.
        put(directory.join("bridge"), "");
        gate.check().await.unwrap();
        assert!(asked(directory).contains(&format!("--bridge {}/bridge", directory.display())));
        assert!(!asked(directory).contains("--expchain"));
    }

    #[tokio::test]
    async fn without_an_authority_or_a_checker_nothing_opens() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        for authority in [
            "",
            "11",
            &OWNER.replace('1', "g"),
            &format!("{OWNER} --help"),
        ] {
            let host = stand_in(directory);
            put(&host.authority, authority);
            assert!(Gate::open(host, &pod(&manifest())).await.is_err());
        }
        let mut host = stand_in(directory);
        host.verifier = directory.join("missing");
        assert!(Gate::open(host, &pod(&manifest())).await.is_err());
    }

    #[tokio::test]
    async fn a_witness_that_the_host_names_cannot_go_missing() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        let host = stand_in(directory);
        put(directory.join("witnesses"), "expchain\n");
        assert!(Gate::open(host, &pod(&manifest())).await.is_err());
        put(directory.join("expchain"), "");
        let gate = Gate::open(stand_in(directory), &pod(&manifest()))
            .await
            .unwrap();
        assert!(asked(directory).contains("--expchain"));
        fs::remove_file(directory.join("expchain")).unwrap();
        assert!(gate.check().await.is_err());
        put(directory.join("expchain"), "");
        put(directory.join("witnesses"), "expchain\nmoon\n");
        assert!(gate.check().await.is_err());
    }

    #[tokio::test]
    async fn what_others_can_write_is_not_trusted() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        let gate = Gate::open(stand_in(directory), &pod(&manifest()))
            .await
            .unwrap();
        put(directory.join("witnesses"), "bridge\n");
        put(directory.join("bridge"), "");
        for (name, safe) in [
            ("verifier", 0o700),
            ("authority", 0o600),
            ("witnesses", 0o600),
            ("solana", 0o600),
            ("icp", 0o600),
            ("bridge", 0o600),
            (".", 0o700),
        ] {
            let path = directory.join(name);
            gate.check().await.unwrap();
            for others in [0o020, 0o002] {
                mode(&path, safe | others);
                let refusal = gate.check().await.err().unwrap();
                assert!(
                    format!("{refusal:#}").contains("can be written"),
                    "{}",
                    name
                );
            }
            mode(&path, safe);
        }
    }

    #[tokio::test]
    async fn a_container_runs_only_an_image_the_deploy_names() {
        let scratch = tempfile::tempdir().unwrap();
        let gate = Gate::open(stand_in(scratch.path()), &pod(&manifest()))
            .await
            .unwrap();
        let admit = |id, annotations| {
            let gate = &gate;
            async move { gate.admit_container("sandbox", id, &annotations).await }
        };
        assert!(admit("sandbox", container("sandbox", None)).await.is_ok());
        assert!(admit("one", container("container", Some(NGINX)))
            .await
            .is_ok());
        for refused in [
            ("one", container("container", Some(OTHER))),
            ("one", container("container", Some("nginx:latest"))),
            ("one", container("container", None)),
            // Only the sandbox's own container may go without one.
            ("one", container("sandbox", None)),
            ("sandbox", container("container", None)),
            ("sandbox", HashMap::new()),
        ] {
            assert!(admit(refused.0, refused.1).await.is_err());
        }
        answer(scratch.path(), 1);
        assert!(admit("one", container("container", Some(NGINX)))
            .await
            .is_err());
    }

    #[tokio::test]
    async fn a_sandbox_is_stopped_once_it_is_no_longer_admitted() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        let gate = Arc::new(
            Gate::open(stand_in(directory), &pod(&manifest()))
                .await
                .unwrap(),
        );
        let stops = Arc::new(AtomicUsize::new(0));
        let counted = stops.clone();
        let watching = tokio::spawn(watch(gate, Duration::from_millis(5), move || {
            counted.fetch_add(1, Ordering::SeqCst);
            async { Ok(()) }
        }));
        time::sleep(Duration::from_millis(100)).await;
        assert_eq!(stops.load(Ordering::SeqCst), 0);
        answer(directory, 1);
        time::timeout(Duration::from_secs(10), async {
            while stops.load(Ordering::SeqCst) < 2 {
                time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("the sandbox was not stopped");
        watching.abort();
    }

    /// The same gate against the real checker, so that what it asks is what the checker takes.
    #[tokio::test]
    #[ignore = "needs admission_verify: set YAKUZA_ADMISSION_VERIFY to its path"]
    async fn the_real_checker_admits_revokes_and_ages() {
        let scratch = tempfile::tempdir().unwrap();
        let directory = scratch.path();
        let host = || Host {
            verifier: std::env::var_os("YAKUZA_ADMISSION_VERIFY")
                .expect("YAKUZA_ADMISSION_VERIFY is not set")
                .into(),
            authority: directory.join("authority"),
            witnesses: directory.join("witnesses"),
            statements: directory.to_path_buf(),
        };
        mode(directory, 0o700);
        let id = Deploy::from_manifest(&manifest()).unwrap().id;
        let grant = format!("yakuza-grant-v1 {OWNER} {id}\n");
        put(directory.join("authority"), OWNER);
        put(directory.join("solana"), &grant);
        put(directory.join("icp"), "");
        assert!(Gate::open(host(), &pod(&manifest())).await.is_err());
        put(directory.join("icp"), &grant);
        let gate = Gate::open(host(), &pod(&manifest())).await.unwrap();

        let old = std::time::SystemTime::now() - MAX_AGE - Duration::from_secs(1);
        let icp = fs::File::options()
            .write(true)
            .open(directory.join("icp"))
            .unwrap();
        icp.set_modified(old).unwrap();
        assert!(gate.check().await.is_err());
        put(directory.join("icp"), &grant);
        gate.check().await.unwrap();

        put(
            directory.join("expchain"),
            &format!("yakuza-revoke-v1 {OWNER} {id}\n"),
        );
        assert!(gate.check().await.is_err());
    }
}
