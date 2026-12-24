// SPDX-License-Identifier: Apache-2.0
//
//! Asks the Yakuza verdict server before any `AgentService` request runs.
//!
//! Two checks stand in front of a request. `verdictd` (see `src/yakuza/README.md`) decides which
//! kinds of request may run; this module carries that question and its answer. What a request asks
//! for is checked by the agent's policy engine, which the cargo feature `yakuza-verdict` turns on
//! (`agent-policy`), and which is only as strict as the policy it is given.
//!
//! The agent starts the server itself and talks to it over a socket pair, so there is no path that
//! another process could bind, replace or race. It fails closed: a request runs only on the reply
//! byte 1, and after a broken or late exchange the channel is dropped and every later request is
//! denied. The server's path, its policy and the gate itself are fixed at build time, so the host,
//! which the gate does not trust, cannot change them.
//!
//! Not covered: a process running as root inside the guest can still tamper with the agent or the
//! server in memory, or replace the server before the agent starts it.

use std::collections::HashMap;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use slog::{error, warn};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::sync::Mutex;
use ttrpc::r#async::{MethodHandler, Service, TtrpcContext};
use ttrpc::{Code, Request, Response};

/// The verdict server inside the guest.
pub const SERVER: &str = "/usr/bin/yakuza-verdictd";

/// The server's policy inside the guest.
pub const POLICY: &str = "/etc/yakuza/policy";

/// Where the server records its answers. Under `/run`, which is memory in the guest and outside
/// the directories that the host and containers can name.
pub const LEDGER: &str = "/run/yakuza/ledger";

/// The longest one exchange with the server may take. A question also gives up, without asking,
/// if it waits this long for its turn.
const EXCHANGE_TIMEOUT: Duration = Duration::from_secs(5);

/// The frame version that `verdictd` reads.
const VERSION: u8 = 1;

/// The `AgentService` methods in the order of `agent.proto`. A method's number is its position
/// here, which is also how a policy file names it. A method that moves changes what a policy
/// allows, so add new methods at the end; a test holds this list to `agent.proto`.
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

/// The one method that no policy file can allow. It replaces the rules that the second check reads,
/// so a host that could call it could switch that check off.
const NEVER_ALLOWED: &str = "SetPolicy";

/// The channel to the verdict server.
#[derive(Debug)]
struct Channel {
    stream: UnixStream,
    /// The sequence byte of the next question.
    next: u8,
}

/// Asks the verdict server, one question at a time.
#[derive(Debug)]
struct Verdicts {
    /// `None` once there is no server, or once the channel can no longer be trusted.
    channel: Mutex<Option<Channel>>,
    timeout: Duration,
}

impl Verdicts {
    fn new(channel: Option<UnixStream>, timeout: Duration) -> Self {
        Verdicts {
            channel: Mutex::new(channel.map(|stream| Channel { stream, next: 0 })),
            timeout,
        }
    }

    /// Whether the server allows the method with this number. Every failure is a denial.
    async fn allows(self: Arc<Self>, method: u16) -> bool {
        // A task of its own, so that a caller that gives up cannot leave a question half asked.
        // It ends within two timeouts, whether or not anyone still waits for it.
        tokio::spawn(async move { self.ask(method).await })
            .await
            .unwrap_or(false)
    }

    async fn ask(&self, method: u16) -> bool {
        let Ok(mut channel) = tokio::time::timeout(self.timeout, self.channel.lock()).await else {
            warn!(slog_scope::logger(), "gave up waiting to ask the verdict server";
                "method" => method);
            return false;
        };
        // Taken out, and put back only after a sound exchange: a late or stray reply must never
        // be read as the answer to a later question.
        let Some(mut open) = channel.take() else {
            return false;
        };
        let asked = exchange(&mut open.stream, open.next, method);
        let failure = match tokio::time::timeout(self.timeout, asked).await {
            Ok(Ok(reply @ (0 | 1))) => {
                open.next = open.next.wrapping_add(1);
                *channel = Some(open);
                return reply == 1;
            }
            Ok(Ok(reply)) => format!("unknown reply {reply}"),
            Ok(Err(error)) => error.to_string(),
            Err(_) => "no answer in time".to_string(),
        };
        error!(slog_scope::logger(), "lost the verdict server; every request is now denied";
            "method" => method, "error" => failure);
        false
    }
}

/// Sends one question and reads its reply, which must carry the question's sequence byte. A byte
/// left over from an earlier reply therefore cannot answer this question.
async fn exchange(stream: &mut UnixStream, sequence: u8, method: u16) -> io::Result<u8> {
    nothing_waiting(stream)?;
    let [high, low] = method.to_be_bytes();
    stream.write_all(&[sequence, VERSION, high, low]).await?;
    let mut reply = [0; 2];
    stream.read_exact(&mut reply).await?;
    nothing_waiting(stream)?;
    if reply[0] != sequence {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "the verdict server answered another question",
        ));
    }
    Ok(reply[1])
}

/// Fails if the server has closed the channel, or has sent anything that was not asked for.
fn nothing_waiting(stream: &UnixStream) -> io::Result<()> {
    match stream.try_read(&mut [0]) {
        Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(()),
        Err(error) => Err(error),
        Ok(0) => Err(io::ErrorKind::UnexpectedEof.into()),
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "the verdict server sent more than its reply",
        )),
    }
}

/// Starts the verdict server with one end of a socket pair as its input and output, and returns
/// the other end.
fn start_server(server: &Path, policy: &Path, ledger: &Path) -> io::Result<UnixStream> {
    let (ours, theirs) = std::os::unix::net::UnixStream::pair()?;
    let replies = theirs.try_clone()?;
    // The agent's SIGCHLD handler reaps every child, this one included.
    #[allow(clippy::zombie_processes)]
    let mut command = Command::new(server);
    command
        .arg(policy)
        .arg(ledger)
        .env_clear()
        .current_dir("/")
        .stdin(Stdio::from(OwnedFd::from(theirs)))
        .stdout(Stdio::from(OwnedFd::from(replies)));
    // Standard error stays the agent's, so that the server's reason for ending reaches its log.
    // Nothing else is passed on.
    // SAFETY: the closure makes one system call, which is safe between fork and exec.
    unsafe {
        command.pre_exec(close_other_files_on_exec);
    }
    command.spawn()?;
    ours.set_nonblocking(true)?;
    UnixStream::from_std(ours)
}

/// Marks every file descriptor above standard error to be closed when the server is run.
fn close_other_files_on_exec() -> io::Result<()> {
    // A kernel without close_range (before 5.11 for this flag) refuses this. The server is then
    // not started, so every request is denied.
    // SAFETY: close_range takes three integers and touches no memory of ours.
    let refused = unsafe {
        libc::syscall(
            libc::SYS_close_range,
            3 as libc::c_uint,
            libc::c_uint::MAX,
            libc::CLOSE_RANGE_CLOEXEC,
        )
    } != 0;
    if refused {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// A method handler that runs its inner handler only when the verdict server allows it.
struct Gated {
    name: String,
    /// The method's number, or `None` for one that is denied without asking.
    number: Option<u16>,
    verdicts: Arc<Verdicts>,
    inner: Box<dyn MethodHandler + Send + Sync>,
}

#[async_trait]
impl MethodHandler for Gated {
    async fn handler(&self, ctx: TtrpcContext, req: Request) -> ttrpc::Result<Response> {
        match self.number {
            Some(number) if Arc::clone(&self.verdicts).allows(number).await => {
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

/// Puts the gate in front of the methods of the services given, which are the agent's own.
/// The health service is built apart from them and is left alone: it reads nothing from the host
/// but the question itself.
///
/// Services are not picked by name, so a renamed one cannot go unchecked: a method that
/// `agent.proto` does not list is denied, and so is `SetPolicy`, without asking. The gate covers
/// unary methods only. `AgentService` has no streaming ones (a test holds this), and one that
/// appeared would be removed, not served without a verdict.
///
/// Starts the verdict server, so call it from a Tokio runtime, and before serving any request.
pub fn gate(services: HashMap<String, Service>) -> HashMap<String, Service> {
    let channel = start_server(Path::new(SERVER), Path::new(POLICY), Path::new(LEDGER))
        .map_err(|error| {
            error!(slog_scope::logger(), "could not start the verdict server; every request is denied";
                "error" => error.to_string());
        })
        .ok();
    gate_with(services, Arc::new(Verdicts::new(channel, EXCHANGE_TIMEOUT)))
}

fn gate_with(
    mut services: HashMap<String, Service>,
    verdicts: Arc<Verdicts>,
) -> HashMap<String, Service> {
    let mut numbers: HashMap<&str, u16> = METHODS.iter().copied().zip(0u16..).collect();
    numbers.remove(NEVER_ALLOWED);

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
    use tokio::sync::mpsc;
    use ttrpc::MessageHeader;

    const AGENT_SERVICE: &str = "grpc.AgentService";

    /// A server that gives one reply to each question in turn, then stays silent with the channel
    /// open. Also hands back each question as it was read.
    fn server(replies: &'static [&'static [u8]]) -> (Arc<Verdicts>, Questions) {
        let (client, mut server) = UnixStream::pair().unwrap();
        let (asked, questions) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            let mut replies = replies.iter();
            let mut question = [0; 4];
            while server.read_exact(&mut question).await.is_ok() {
                let _ = asked.send(question);
                if let Some(reply) = replies.next() {
                    let reply = [&question[..1], reply].concat();
                    server.write_all(&reply).await.unwrap();
                }
            }
        });
        (verdicts(Some(client)), questions)
    }

    type Questions = mpsc::UnboundedReceiver<[u8; 4]>;

    fn verdicts(channel: Option<UnixStream>) -> Arc<Verdicts> {
        Arc::new(Verdicts::new(channel, Duration::from_millis(500)))
    }

    #[test]
    fn methods_are_numbered_in_the_order_of_the_protocol() {
        let names: Vec<_> = include_str!("../../libs/protocols/protos/agent.proto")
            .lines()
            .map(str::trim)
            .skip_while(|line| !line.starts_with("service AgentService"))
            .take_while(|line| !line.starts_with('}'))
            .filter_map(|line| line.strip_prefix("rpc "))
            .filter_map(|rest| rest.split('(').next())
            .map(str::trim)
            .collect();

        assert_eq!(names, METHODS);
    }

    #[tokio::test]
    async fn allows_on_one_and_denies_on_zero_over_one_channel() {
        let (verdicts, mut questions) = server(&[&[1], &[0], &[1]]);

        assert!(Arc::clone(&verdicts).allows(0x0102).await);
        assert!(!Arc::clone(&verdicts).allows(3).await);
        assert!(Arc::clone(&verdicts).allows(4).await);
        for expected in [[0, VERSION, 1, 2], [1, VERSION, 0, 3], [2, VERSION, 0, 4]] {
            assert_eq!(questions.recv().await.unwrap(), expected);
        }
    }

    #[tokio::test]
    async fn any_other_reply_closes_the_channel_for_good() {
        let broken: [&'static [&'static [u8]]; 3] =
            [&[&[2], &[1]], &[&[1, 0], &[1]], &[&[0, 1], &[1]]];
        for replies in broken {
            let (verdicts, _questions) = server(replies);

            assert!(!Arc::clone(&verdicts).allows(0).await, "{:?}", replies);
            assert!(!Arc::clone(&verdicts).allows(0).await, "{:?}", replies);
        }
    }

    #[tokio::test]
    async fn a_late_reply_cannot_answer_a_later_question() {
        let (client, mut server) = UnixStream::pair().unwrap();
        let verdicts = verdicts(Some(client));

        assert!(!Arc::clone(&verdicts).allows(0).await);
        // The reply to the first question arrives now. Nothing may take it for the next one.
        let _ = server.write_all(&[0, 1]).await;
        assert!(!Arc::clone(&verdicts).allows(1).await);
    }

    #[tokio::test]
    async fn a_caller_that_gives_up_leaves_the_channel_sound() {
        let (client, mut server) = UnixStream::pair().unwrap();
        let verdicts = verdicts(Some(client));
        let caller = tokio::spawn(Arc::clone(&verdicts).allows(0));
        let mut question = [0; 4];
        server.read_exact(&mut question).await.unwrap();
        caller.abort();
        assert!(caller.await.unwrap_err().is_cancelled());
        server.write_all(&[0, 0]).await.unwrap();

        let next = tokio::spawn(Arc::clone(&verdicts).allows(1));
        server.read_exact(&mut question).await.unwrap();
        server.write_all(&[1, 1]).await.unwrap();

        assert!(next.await.unwrap());
    }

    #[tokio::test]
    async fn a_reply_to_another_question_is_refused() {
        let (client, mut server) = UnixStream::pair().unwrap();
        let verdicts = verdicts(Some(client));
        let asked = tokio::spawn(Arc::clone(&verdicts).allows(0));
        let mut question = [0; 4];
        server.read_exact(&mut question).await.unwrap();
        server.write_all(&[question[0] + 1, 1]).await.unwrap();

        assert!(!asked.await.unwrap());
        assert!(!Arc::clone(&verdicts).allows(0).await);
    }

    #[tokio::test]
    async fn gives_up_waiting_for_a_turn_without_losing_the_channel() {
        let (verdicts, mut questions) = server(&[&[1]]);
        let turn = verdicts.channel.lock().await;

        assert!(!Arc::clone(&verdicts).allows(0).await);
        drop(turn);

        assert!(Arc::clone(&verdicts).allows(1).await);
        assert_eq!(questions.recv().await.unwrap(), [0, VERSION, 0, 1]);
    }

    #[tokio::test]
    async fn denies_when_the_server_has_gone_or_never_started() {
        let (client, server) = UnixStream::pair().unwrap();
        drop(server);

        assert!(!verdicts(Some(client)).allows(0).await);
        assert!(!verdicts(None).allows(0).await);
    }

    #[tokio::test]
    async fn talks_to_the_server_it_starts() {
        let dir = tempfile::tempdir().unwrap();
        // A shell stands in for verdictd: it takes the policy path as its script, which answers
        // only if the ledger's path came after it.
        let script = dir.path().join("server.sh");
        std::fs::write(
            &script,
            "[ \"$1\" = /nowhere/ledger ] || exit 1\n\
             /usr/bin/head -c 4 >/dev/null; printf '\\000\\001'\n\
             /usr/bin/head -c 4 >/dev/null; printf '\\001\\000'\n",
        )
        .unwrap();
        let ledger = Path::new("/nowhere/ledger");
        let channel = start_server(Path::new("/bin/sh"), &script, ledger).unwrap();
        let verdicts = Arc::new(Verdicts::new(Some(channel), Duration::from_secs(5)));

        assert!(Arc::clone(&verdicts).allows(0).await);
        assert!(!Arc::clone(&verdicts).allows(1).await);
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

    async fn call(name: &str, reply: &'static [&'static [u8]]) -> (usize, Response) {
        call_on(AGENT_SERVICE, name, reply).await
    }

    async fn call_on(
        service: &str,
        name: &str,
        reply: &'static [&'static [u8]],
    ) -> (usize, Response) {
        let (verdicts, _questions) = server(reply);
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

        let gated = gate_with(services, verdicts);
        let response = gated[service].methods[name]
            .handler(context(), Request::new())
            .await
            .unwrap();

        (calls.load(Ordering::SeqCst), response)
    }

    #[tokio::test]
    async fn runs_the_handler_of_an_allowed_method() {
        let (calls, _) = call("CreateContainer", &[&[1]]).await;

        assert_eq!(calls, 1);
    }

    #[tokio::test]
    async fn answers_permission_denied_without_running_a_denied_method() {
        let (calls, response) = call("CreateContainer", &[&[0]]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    #[tokio::test]
    async fn never_allows_the_method_that_would_replace_the_policy() {
        let (calls, response) = call(NEVER_ALLOWED, &[&[1]]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    #[tokio::test]
    async fn denies_a_method_the_protocol_does_not_list() {
        let (calls, response) = call("RunAnything", &[&[1]]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    #[tokio::test]
    async fn gates_a_service_whatever_its_name() {
        let (calls, response) = call_on("grpc.Renamed", "CreateContainer", &[&[0]]).await;

        assert_eq!(calls, 0);
        assert_eq!(response.status().code(), Code::PERMISSION_DENIED);
    }

    /// The agent's service as generated from `agent.proto`, with no method implemented.
    struct Unimplemented;

    #[async_trait]
    impl agent_ttrpc_async::AgentService for Unimplemented {}

    // The other tests build services by hand. This one holds the gate to the generated code, so
    // that a change in how it names methods cannot go unnoticed.
    #[tokio::test]
    async fn asks_about_every_method_of_the_real_service_by_its_number() {
        const DENY: &[u8] = &[0];
        static DENY_ALL: [&[u8]; METHODS.len()] = [DENY; METHODS.len()];
        let (verdicts, mut questions) = server(&DENY_ALL);
        let services = agent_ttrpc_async::create_agent_service(Arc::new(Unimplemented));

        let gated = gate_with(services, verdicts);
        let service = &gated[AGENT_SERVICE];

        assert_eq!(service.methods.len(), METHODS.len());
        assert!(service.streams.is_empty());
        let mut sequence = 0u8;
        for (number, name) in (0u16..).zip(METHODS) {
            let response = service.methods[name]
                .handler(context(), Request::new())
                .await
                .unwrap();

            assert_eq!(response.status().code(), Code::PERMISSION_DENIED, "{name}");
            if name == NEVER_ALLOWED {
                continue;
            }
            let [high, low] = number.to_be_bytes();
            assert_eq!(
                questions.recv().await.unwrap(),
                [sequence, VERSION, high, low],
                "{name}"
            );
            sequence += 1;
        }
        assert!(questions.try_recv().is_err());
    }
}

#[cfg(test)]
mod rules_tests;
