// SPDX-License-Identifier: Apache-2.0
//
//! Asks the Yakuza verdict server before any `AgentService` request runs.
//!
//! The decision is made by `verdictd` (see `src/yakuza/README.md`); this module only carries the
//! question and the answer. It fails closed: a request runs only when a server running as the
//! agent's own user replies with the single byte 1 and then ends the connection, within
//! [`EXCHANGE_TIMEOUT`].
//!
//! The socket path and the gate itself are fixed at build time (cargo feature `yakuza-verdict`).
//! Neither can be changed by the host, which the gate does not trust.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use slog::{error, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use ttrpc::r#async::{MethodHandler, Service, TtrpcContext};
use ttrpc::{Code, Request, Response};

/// Where `verdictd` listens inside the guest. Its directory must be private to root.
pub const SOCKET: &str = "/run/yakuza/verdictd.sock";

/// The longest one question may take. The server answers one connection at a time, so this covers
/// waiting for its turn as well as the exchange itself.
const EXCHANGE_TIMEOUT: Duration = Duration::from_secs(5);

/// The frame version that `verdictd` reads.
const VERSION: u8 = 1;

/// The protocol definition that fixes each method's number.
const AGENT_PROTO: &str = include_str!("../../libs/protocols/protos/agent.proto");

/// The `AgentService` method names in the order of `agent.proto`. A method's number is its
/// position here, which is also how a policy file names it.
fn method_names(proto: &str) -> impl Iterator<Item = &str> {
    proto
        .lines()
        .map(str::trim)
        .skip_while(|line| !line.starts_with("service AgentService"))
        .take_while(|line| !line.starts_with('}'))
        .filter_map(|line| line.strip_prefix("rpc "))
        .filter_map(|rest| rest.split('(').next())
        .map(str::trim)
}

/// A client of the verdict server.
#[derive(Debug)]
struct Verdicts {
    socket: PathBuf,
    timeout: Duration,
    /// The user the server must run as. Whatever else listens on the path is not asked.
    server_uid: u32,
}

impl Verdicts {
    /// Whether the server allows the method with this number. Every failure is a denial.
    async fn allows(&self, method: u16) -> bool {
        match tokio::time::timeout(self.timeout, self.exchange(method)).await {
            Ok(Ok(allowed)) => allowed,
            Ok(Err(error)) => {
                warn!(slog_scope::logger(), "could not ask the verdict server";
                    "method" => method, "error" => error.to_string());
                false
            }
            Err(_) => {
                warn!(slog_scope::logger(), "verdict server did not answer in time";
                    "method" => method);
                false
            }
        }
    }

    async fn exchange(&self, method: u16) -> std::io::Result<bool> {
        let mut stream = UnixStream::connect(&self.socket).await?;
        if stream.peer_cred()?.uid() != self.server_uid {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "the verdict server runs as another user",
            ));
        }
        let [high, low] = method.to_be_bytes();
        stream.write_all(&[VERSION, high, low]).await?;
        stream.shutdown().await?;
        // Two bytes of room, so that a longer answer is seen as longer and denied.
        let mut answer = Vec::with_capacity(2);
        stream.take(2).read_to_end(&mut answer).await?;
        Ok(answer == [1])
    }
}

/// A method handler that runs its inner handler only when the verdict server allows it.
struct Gated {
    name: String,
    /// The method's number, or `None` when `agent.proto` does not list it, which is a denial.
    number: Option<u16>,
    verdicts: Arc<Verdicts>,
    inner: Box<dyn MethodHandler + Send + Sync>,
}

#[async_trait]
impl MethodHandler for Gated {
    async fn handler(&self, ctx: TtrpcContext, req: Request) -> ttrpc::Result<Response> {
        match self.number {
            Some(number) if self.verdicts.allows(number).await => {
                self.inner.handler(ctx, req).await
            }
            _ => {
                error!(slog_scope::logger(), "request denied by the Yakuza verdict";
                    "method" => self.name.as_str());
                let mut response = Response::new();
                response.set_status(ttrpc::get_status(
                    Code::PERMISSION_DENIED,
                    format!("{} is denied by the Yakuza verdict", self.name),
                ));
                Ok(response)
            }
        }
    }
}

/// Puts the gate in front of every method of the services given, which are the agent's own.
/// The health service is built apart from them and is left alone: it reads nothing from the host
/// but the question itself.
///
/// Services are not picked by name, so a renamed one cannot go unchecked: a method that
/// `agent.proto` does not list is denied. Streaming methods have no gate, so any that a service
/// gains are removed rather than served unchecked.
pub fn gate(services: HashMap<String, Service>) -> HashMap<String, Service> {
    gate_with(
        services,
        Verdicts {
            socket: PathBuf::from(SOCKET),
            timeout: EXCHANGE_TIMEOUT,
            server_uid: nix::unistd::geteuid().as_raw(),
        },
    )
}

fn gate_with(
    mut services: HashMap<String, Service>,
    verdicts: Verdicts,
) -> HashMap<String, Service> {
    let verdicts = Arc::new(verdicts);
    let numbers: HashMap<&str, u16> = method_names(AGENT_PROTO).zip(0u16..).collect();

    for service in services.values_mut() {
        service.streams.clear();
        service.methods = std::mem::take(&mut service.methods)
            .into_iter()
            .map(|(name, inner)| {
                let gated: Box<dyn MethodHandler + Send + Sync> = Box::new(Gated {
                    number: numbers.get(name.as_str()).copied(),
                    name: name.clone(),
                    verdicts: Arc::clone(&verdicts),
                    inner,
                });
                (name, gated)
            })
            .collect();
    }

    services
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocols::agent_ttrpc_async;
    use std::path::Path;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::net::UnixListener;
    use tokio::sync::{mpsc, oneshot};
    use ttrpc::MessageHeader;

    const AGENT_SERVICE: &str = "grpc.AgentService";

    /// Answers one connection with `reply` and hands back the bytes the client sent.
    fn serve_once(socket: &Path, reply: &'static [u8]) -> oneshot::Receiver<Vec<u8>> {
        let listener = UnixListener::bind(socket).unwrap();
        let (sent, received) = oneshot::channel();
        tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut frame = Vec::new();
            stream.read_to_end(&mut frame).await.unwrap();
            // A client that refuses the server has already gone.
            let _ = stream.write_all(reply).await;
            let _ = sent.send(frame);
        });
        received
    }

    fn verdicts(socket: &Path) -> Verdicts {
        Verdicts {
            socket: socket.to_owned(),
            timeout: Duration::from_millis(500),
            server_uid: nix::unistd::geteuid().as_raw(),
        }
    }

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

    #[test]
    fn methods_are_numbered_in_the_order_of_the_protocol() {
        let names: Vec<_> = method_names(AGENT_PROTO).collect();

        // A policy names a method by its number, so a method that moves changes what a policy
        // allows. The whole order is pinned: add new methods at the end.
        assert_eq!(names, METHODS);
    }

    #[tokio::test]
    async fn allows_only_a_reply_of_exactly_one() {
        let replies: [(&'static [u8], bool); 5] = [
            (&[1], true),
            (&[0], false),
            (&[2], false),
            (&[1, 0], false),
            (&[], false),
        ];
        for (reply, expected) in replies {
            let dir = tempfile::tempdir().unwrap();
            let socket = dir.path().join("verdictd.sock");
            let received = serve_once(&socket, reply);

            assert_eq!(
                verdicts(&socket).allows(0x0102).await,
                expected,
                "{reply:?}"
            );
            assert_eq!(received.await.unwrap(), [VERSION, 0x01, 0x02]);
        }
    }

    #[tokio::test]
    async fn denies_a_server_that_runs_as_another_user() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("verdictd.sock");
        let received = serve_once(&socket, &[1]);
        let mut verdicts = verdicts(&socket);
        verdicts.server_uid = verdicts.server_uid.wrapping_add(1);

        assert!(!verdicts.allows(0).await);
        assert!(received.await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn denies_when_no_server_listens() {
        let dir = tempfile::tempdir().unwrap();

        assert!(!verdicts(&dir.path().join("missing.sock")).allows(0).await);
    }

    #[tokio::test]
    async fn denies_when_the_server_does_not_answer() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("verdictd.sock");
        // Bound but never accepted: the connection opens and nothing comes back.
        let _listener = UnixListener::bind(&socket).unwrap();

        assert!(!verdicts(&socket).allows(0).await);
    }

    struct Counted(Arc<AtomicUsize>);

    #[async_trait]
    impl MethodHandler for Counted {
        async fn handler(&self, _: TtrpcContext, _: Request) -> ttrpc::Result<Response> {
            self.0.fetch_add(1, Ordering::SeqCst);
            Ok(Response::new())
        }
    }

    fn context() -> TtrpcContext {
        TtrpcContext {
            mh: MessageHeader::default(),
            metadata: HashMap::new(),
            timeout_nano: 0,
        }
    }

    async fn call(name: &str, reply: &'static [u8]) -> (usize, Response) {
        call_on(AGENT_SERVICE, name, reply).await
    }

    async fn call_on(service: &str, name: &str, reply: &'static [u8]) -> (usize, Response) {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("verdictd.sock");
        let _received = serve_once(&socket, reply);
        let calls = Arc::new(AtomicUsize::new(0));
        let mut methods: HashMap<String, Box<dyn MethodHandler + Send + Sync>> = HashMap::new();
        methods.insert(name.to_string(), Box::new(Counted(Arc::clone(&calls))));
        let services = HashMap::from([(
            service.to_string(),
            Service {
                methods,
                streams: HashMap::new(),
            },
        )]);

        let gated = gate_with(services, verdicts(&socket));
        let response = gated[service].methods[name]
            .handler(context(), Request::new())
            .await
            .unwrap();

        (calls.load(Ordering::SeqCst), response)
    }

    #[tokio::test]
    async fn runs_the_handler_of_an_allowed_method() {
        let (calls, _) = call("CreateContainer", &[1]).await;

        assert_eq!(calls, 1);
    }

    #[tokio::test]
    async fn answers_permission_denied_without_running_a_denied_method() {
        let (calls, response) = call("CreateContainer", &[0]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    #[tokio::test]
    async fn denies_a_method_the_protocol_does_not_list() {
        let (calls, response) = call("RunAnything", &[1]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    #[tokio::test]
    async fn gates_a_service_whatever_its_name() {
        let (calls, response) = call_on("grpc.Renamed", "CreateContainer", &[0]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    /// The agent's service as generated from `agent.proto`, with no method implemented.
    struct Unimplemented;

    #[async_trait]
    impl agent_ttrpc_async::AgentService for Unimplemented {}

    /// Denies every question and records each one, for as long as the test runs.
    fn deny_all(socket: &Path) -> mpsc::UnboundedReceiver<Vec<u8>> {
        let listener = UnixListener::bind(socket).unwrap();
        let (sent, received) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let mut frame = Vec::new();
                stream.read_to_end(&mut frame).await.unwrap();
                let _ = stream.write_all(&[0]).await;
                let _ = sent.send(frame);
            }
        });
        received
    }

    // The other tests build services by hand. This one holds the gate to the generated code, so
    // that a change in how it names methods cannot go unnoticed.
    #[tokio::test]
    async fn asks_about_every_method_of_the_real_service_by_its_number() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("verdictd.sock");
        let mut questions = deny_all(&socket);
        let services = agent_ttrpc_async::create_agent_service(Arc::new(Unimplemented));

        let gated = gate_with(services, verdicts(&socket));
        let service = &gated[AGENT_SERVICE];

        assert_eq!(service.methods.len(), METHODS.len());
        assert!(service.streams.is_empty());
        for (number, name) in (0u16..).zip(METHODS) {
            let response = service.methods[name]
                .handler(context(), Request::new())
                .await
                .unwrap();

            assert_eq!(response.status().code(), Code::PERMISSION_DENIED, "{name}");
            let [high, low] = number.to_be_bytes();
            assert_eq!(
                questions.recv().await.unwrap(),
                [VERSION, high, low],
                "{name}"
            );
        }
    }
}
