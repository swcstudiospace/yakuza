// Copyright (c) 2026 Yakuza authors
//
// SPDX-License-Identifier: Apache-2.0

//! The Yakuza policy helper, `policyd`.
//!
//! Holds the Rego engine and the deploy-admission check that the Rattle guest agent asks over an
//! inherited stream. The protocol is stated in `PROTOCOL.md`. Any error in a frame, in the policy
//! evaluation, in a commit or in admission refuses the request; the caller must treat a missing or
//! malformed answer as a denial too.

use std::collections::HashMap;
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;
use std::sync::OnceLock;

use anyhow::{anyhow, bail, ensure, Context, Result};
use ed25519_dalek::{Signature, VerifyingKey};
use kata_agent_policy::policy::{AgentPolicy, PolicyDecision};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use yakuza_deploy::{guest_grant, is_id, Deploy, GUEST_GRANT_ANNOTATION};

/// The frame version this helper reads and writes.
pub const PROTOCOL_VERSION: u32 = 1;

/// The longest frame payload accepted or sent, in bytes.
pub const MAX_FRAME: usize = 4 * 1024 * 1024;

/// The longest Rego policy file accepted at startup, in bytes.
pub const MAX_POLICY_BYTES: usize = 16 * 1024 * 1024;

/// Where the guest image names its deploy owner and public key.
pub const OWNER_FILE: &str = "/etc/yakuza/admission/owner";

/// The requests that may change the policy state. Their state change is applied only by `commit`.
pub const STATEFUL_METHODS: [&str; 4] = [
    "CreateContainerRequest",
    "CreateSandboxRequest",
    "ExecProcessRequest",
    "RemoveContainerRequest",
];

const MAX_METHOD_LEN: usize = 128;
const NEVER_AVAILABLE_METHOD: &str = "SetPolicyRequest";

/// The policy evaluator. Loading a policy that is missing or invalid fails, so the helper does not
/// start without one.
pub struct Evaluator {
    runtime: tokio::runtime::Runtime,
    policy: AgentPolicy,
}

/// The result of one policy evaluation whose state change, if any, has not been applied.
pub struct Evaluation {
    allowed: bool,
    prints: String,
    decision: Option<PolicyDecision>,
}

impl Evaluation {
    /// Whether the policy allows the request.
    pub fn allowed(&self) -> bool {
        self.allowed
    }

    /// The policy's print text.
    pub fn prints(&self) -> &str {
        &self.prints
    }

    /// Whether this evaluation carries a state decision that a `commit` must apply.
    pub fn has_decision(&self) -> bool {
        self.decision.is_some()
    }
}

impl Evaluator {
    /// Starts an evaluator with this Rego policy. An invalid policy is refused.
    pub fn new(policy: &str) -> Result<Self> {
        let mut builder = tokio::runtime::Builder::new_current_thread();
        let runtime = builder.enable_time();
        let runtime = runtime.build();
        let runtime = runtime.context("could not start the policy runtime")?;
        let mut agent_policy = AgentPolicy::new();
        let loaded = runtime.block_on(agent_policy.set_policy(policy));
        loaded.map_err(|error| error.context("could not load the Rego policy"))?;
        Ok(Evaluator {
            runtime,
            policy: agent_policy,
        })
    }

    /// Reads and starts an evaluator from a Rego policy file. A missing or invalid file is refused.
    pub fn load(path: &Path) -> Result<Self> {
        let display = path.display();
        let file = File::open(path);
        let open_context = format!("could not open {display}");
        let file = file.with_context(move || open_context)?;
        let mut text = String::new();
        let mut limited = file.take((MAX_POLICY_BYTES + 1) as u64);
        let read = limited.read_to_string(&mut text);
        let read_context = format!("could not read {display}");
        read.with_context(move || read_context)?;
        ensure!(
            text.len() <= MAX_POLICY_BYTES,
            "{display} is over {MAX_POLICY_BYTES} bytes"
        );
        let evaluator = Self::new(&text);
        let invalid_context = format!("invalid policy {display}");
        evaluator.map_err(move |error| error.context(invalid_context))
    }

    /// Evaluates a request without applying any state change. The method name must be a plain
    /// endpoint name (ASCII letters, digits and `_`). `SetPolicyRequest` is always refused.
    pub fn evaluate(&mut self, method: &str, input: &Value) -> Result<Evaluation> {
        ensure!(valid_method_name(method), "invalid method name: {method:?}");
        if method == NEVER_AVAILABLE_METHOD {
            bail!("{NEVER_AVAILABLE_METHOD} is refused: SetPolicy does not exist in policyd");
        }
        let encoded = serde_json::to_string(input);
        let input_json = encoded.context("could not encode request")?;
        let Evaluator { runtime, policy } = self;
        if STATEFUL_METHODS.contains(&method) {
            let request = policy.evaluate_request(method, &input_json);
            let evaluated = runtime.block_on(request);
            let decision = evaluated
                .map_err(|error| error.context(format!("policy evaluation failed for {method}")))?;
            let allowed = decision.allowed();
            let prints = decision.prints().to_string();
            let decision = allowed.then_some(decision);
            Ok(Evaluation {
                allowed,
                prints,
                decision,
            })
        } else {
            let request = policy.allow_request(method, &input_json);
            let evaluated = runtime.block_on(request);
            let (allowed, prints) = evaluated
                .map_err(|error| error.context(format!("policy evaluation failed for {method}")))?;
            Ok(Evaluation {
                allowed,
                prints,
                decision: None,
            })
        }
    }

    /// Applies the state change carried by a successful, stateful evaluation.
    pub fn commit(&mut self, evaluation: Evaluation) -> Result<()> {
        if let Some(decision) = evaluation.decision {
            let Evaluator { runtime, policy } = self;
            let committed = runtime.block_on(decision.commit(policy));
            committed.map_err(|error| error.context("commit failed"))?;
        }
        Ok(())
    }
}

/// Deploy admission, checked against the owner named by the owner file read once at startup.
///
/// The owner file holds `<authority hex64> <public key hex64>` on one line. Without a good file
/// every admission is refused. The first container admitted fixes the deploy that the sandbox
/// runs; every later container must belong to the same deploy.
pub struct Admission {
    gate: std::result::Result<Gate, String>,
}

struct Gate {
    authority: String,
    key: VerifyingKey,
    /// The deploy of the first container admitted. Every later one must belong to it too.
    deploy: OnceLock<String>,
}

impl Admission {
    /// Reads the owner file once. Failure is kept so that every admission is refused.
    pub fn load(path: &Path) -> Self {
        Self {
            gate: Gate::read(path).map_err(|why| format!("{why:#}")),
        }
    }

    /// Reads the owner file once, returning its problem to the caller.
    pub fn from_owner_file(path: &Path) -> Result<Self> {
        Gate::read(path).map(|gate| Self { gate: Ok(gate) })
    }

    /// Parses an owner file's text.
    pub fn parse_owner(text: &str) -> Result<Self> {
        Gate::parse(text).map(|gate| Self { gate: Ok(gate) })
    }

    /// An admission that refuses every container with this reason.
    pub fn refusing(reason: impl Into<String>) -> Self {
        Self {
            gate: Err(reason.into()),
        }
    }

    /// Succeeds only if the owner signed the deploy that this container is part of.
    pub fn admit(
        &self,
        sandbox_id: &str,
        container_id: &str,
        annotations: &HashMap<String, String>,
    ) -> Result<()> {
        match &self.gate {
            Ok(gate) => gate.admit(sandbox_id, container_id, annotations),
            Err(why) => bail!("deploy admission has no owner: {why}"),
        }
    }
}

impl Gate {
    fn read(owner: &Path) -> Result<Gate> {
        let name = owner.display();
        let read = std::fs::read_to_string(owner);
        let read_context = format!("could not read {name}");
        let text = read.with_context(move || read_context)?;
        let context = format!("{name} is not an owner");
        Gate::parse(&text).map_err(move |why| why.context(context))
    }

    fn parse(text: &str) -> Result<Gate> {
        let line = text.strip_suffix('\n').unwrap_or(text);
        let split = line.split_once(' ');
        let Some((authority, key)) = split else {
            bail!("it is not an authority and a public key on one line");
        };
        ensure!(
            is_id(authority) && is_id(key),
            "it is not two values of 64 lowercase hexadecimal digits"
        );
        let mut bytes = [0; 32];
        hex::decode_to_slice(key, &mut bytes)?;
        let key = VerifyingKey::from_bytes(&bytes);
        let key = key.context("the public key is not one")?;
        ensure!(!key.is_weak(), "the public key is weak");
        Ok(Gate {
            authority: authority.to_string(),
            key,
            deploy: OnceLock::new(),
        })
    }

    fn admit(
        &self,
        sandbox_id: &str,
        container_id: &str,
        annotations: &HashMap<String, String>,
    ) -> Result<()> {
        let deploy = Deploy::from_annotations(annotations)?;
        let Some(grant) = annotations.get(GUEST_GRANT_ANNOTATION) else {
            bail!("the pod has no {GUEST_GRANT_ANNOTATION} annotation");
        };
        let mut signature = [0; 64];
        let decoded = hex::decode_to_slice(grant, &mut signature);
        let signature_context = format!("{GUEST_GRANT_ANNOTATION} is not a signature");
        decoded.with_context(move || signature_context)?;
        let deploy_id = deploy.id();
        let message = guest_grant(&self.authority, deploy_id);
        let signature = Signature::from_bytes(&signature);
        let verified = self.key.verify_strict(message.as_bytes(), &signature);
        if verified.is_err() {
            bail!("the owner did not sign deploy {deploy_id}");
        }
        deploy.covers(sandbox_id, container_id, annotations)?;
        ensure!(
            self.deploy.get_or_init(|| deploy_id.to_string()) == deploy_id,
            "this sandbox runs another deploy than {deploy_id}"
        );
        Ok(())
    }
}

fn valid_method_name(method: &str) -> bool {
    if method.is_empty() || method.len() > MAX_METHOD_LEN {
        return false;
    }
    for byte in method.bytes() {
        if !(byte.is_ascii_alphanumeric() || byte == b'_') {
            return false;
        }
    }
    true
}

/// Writes one length-prefixed frame: a four-byte big-endian length, then the payload.
pub fn write_frame<W: Write>(writer: &mut W, payload: &[u8]) -> io::Result<()> {
    let size = payload.len();
    if size == 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "empty frame"));
    }
    if size > MAX_FRAME {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("frame of {size} bytes exceeds {MAX_FRAME}"),
        ));
    }
    let length = size as u32;
    writer.write_all(&length.to_be_bytes())?;
    writer.write_all(payload)?;
    writer.flush()
}

/// Reads one length-prefixed frame. `Ok(None)` is a clean end of stream at a frame boundary; a
/// truncated or oversize frame is an error.
pub fn read_frame<R: Read>(reader: &mut R) -> io::Result<Option<Vec<u8>>> {
    let mut header = [0u8; 4];
    let mut filled = 0;
    while filled < header.len() {
        match reader.read(&mut header[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated frame header",
                ));
            }
            Ok(count) => filled += count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    let length = u32::from_be_bytes(header) as usize;
    if length == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "zero-length frame",
        ));
    }
    if length > MAX_FRAME {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("frame of {length} bytes exceeds {MAX_FRAME}"),
        ));
    }
    let mut payload = vec![0; length];
    let read = reader.read_exact(&mut payload);
    read.map_err(|error| {
        if error.kind() == io::ErrorKind::UnexpectedEof {
            io::Error::new(io::ErrorKind::UnexpectedEof, "truncated frame body")
        } else {
            error
        }
    })?;
    Ok(Some(payload))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RequestFrame {
    version: u32,
    id: u64,
    kind: String,
    #[serde(default)]
    request: Option<Value>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EvaluateArgs {
    method: String,
    input: Value,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CommitArgs {
    evaluate_id: u64,
    method: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AdmitArgs {
    sandbox_id: String,
    container_id: String,
    annotations: HashMap<String, String>,
}

#[derive(Serialize)]
struct ResponseFrame {
    version: u32,
    id: u64,
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

impl ResponseFrame {
    fn ok(id: u64, result: Value) -> Self {
        ResponseFrame {
            version: PROTOCOL_VERSION,
            id,
            ok: true,
            result: Some(result),
            error: None,
        }
    }

    fn error(id: u64, error: impl Into<String>) -> Self {
        ResponseFrame {
            version: PROTOCOL_VERSION,
            id,
            ok: false,
            result: None,
            error: Some(error.into()),
        }
    }
}

enum DispatchError {
    /// A well-formed request refused by the policy, admission or commit rules.
    Refused(String),
    /// A malformed frame body or request: the stream cannot be trusted afterwards.
    Protocol(String),
}

type Handled<T> = std::result::Result<T, DispatchError>;

struct Pending {
    id: u64,
    method: String,
    evaluation: Evaluation,
}

struct Session {
    evaluator: Evaluator,
    admission: Admission,
    last_id: u64,
    pending: Option<Pending>,
}

impl Session {
    fn evaluate(&mut self, id: u64, request: Option<Value>) -> Handled<Value> {
        let EvaluateArgs { method, input } =
            parse_args(request).map_err(DispatchError::Protocol)?;
        if !valid_method_name(&method) {
            return Err(DispatchError::Refused(format!(
                "invalid method name: {method:?}"
            )));
        }
        if method == NEVER_AVAILABLE_METHOD {
            let message = "SetPolicyRequest is refused: SetPolicy does not exist in policyd";
            return Err(DispatchError::Refused(message.to_string()));
        }
        // A new evaluation is a new transaction: any earlier decision that was not committed is
        // discarded.
        self.pending = None;
        match self.evaluator.evaluate(&method, &input) {
            Ok(evaluation) => {
                let allowed = evaluation.allowed();
                let prints = evaluation.prints().to_string();
                let result = json!({"allowed": allowed, "prints": prints});
                if evaluation.has_decision() {
                    self.pending = Some(Pending {
                        id,
                        method,
                        evaluation,
                    });
                }
                Ok(result)
            }
            Err(error) => Err(DispatchError::Refused(format!(
                "policy evaluation failed: {error:#}"
            ))),
        }
    }

    fn commit(&mut self, request: Option<Value>) -> Handled<Value> {
        let CommitArgs {
            evaluate_id,
            method,
        } = parse_args(request).map_err(DispatchError::Protocol)?;
        match self.pending.take() {
            None => Err(DispatchError::Refused(format!(
                "no pending policy decision for request id {evaluate_id}"
            ))),
            Some(pending) if pending.id != evaluate_id => {
                let pending_id = pending.id;
                self.pending = Some(pending);
                Err(DispatchError::Refused(format!(
                    "pending policy decision is for request id {pending_id}, not {evaluate_id}"
                )))
            }
            Some(pending) if pending.method != method => {
                let pending_method = pending.method.as_str();
                let message =
                    format!("pending policy decision is for method {pending_method}, not {method}");
                self.pending = Some(pending);
                Err(DispatchError::Refused(message))
            }
            Some(pending) => {
                let committed = self.evaluator.commit(pending.evaluation);
                match committed {
                    Ok(()) => Ok(json!({})),
                    Err(error) => {
                        let message = format!("could not commit policy state: {error:#}");
                        Err(DispatchError::Refused(message))
                    }
                }
            }
        }
    }

    fn admit(&mut self, request: Option<Value>) -> Handled<Value> {
        let AdmitArgs {
            sandbox_id,
            container_id,
            annotations,
        } = parse_args(request).map_err(DispatchError::Protocol)?;
        let admitted = self
            .admission
            .admit(&sandbox_id, &container_id, &annotations);
        match admitted {
            Ok(()) => Ok(json!({})),
            Err(error) => {
                let message = format!("deploy admission refused: {error:#}");
                Err(DispatchError::Refused(message))
            }
        }
    }
}

fn parse_args<T: DeserializeOwned>(request: Option<Value>) -> std::result::Result<T, String> {
    let request = request.ok_or("request is missing")?;
    let parsed = serde_json::from_value(request);
    parsed.map_err(|error| format!("bad request: {error}"))
}

fn parse_request_frame(payload: &[u8]) -> std::result::Result<RequestFrame, (u64, String)> {
    if payload.first().copied() != Some(b'{') || payload.last().copied() != Some(b'}') {
        let reason = "malformed frame: payload is not one JSON object without padding";
        return Err((0, reason.to_string()));
    }
    match serde_json::from_slice::<RequestFrame>(payload) {
        Ok(frame) => Ok(frame),
        Err(error) => {
            let parsed = serde_json::from_slice::<Value>(payload);
            let id = match parsed {
                Ok(value) => value.get("id").and_then(Value::as_u64).unwrap_or(0),
                Err(_) => 0,
            };
            Err((id, format!("malformed request frame: {error}")))
        }
    }
}

fn send_response<W: Write>(writer: &mut W, response: &ResponseFrame) -> io::Result<()> {
    let payload = serde_json::to_vec(response).map_err(io::Error::other)?;
    write_frame(writer, &payload)
}

/// Serves requests until a clean end of stream or a protocol violation. One request is read and
/// answered before the next is read. A malformed frame, wrong version or out-of-order request id
/// is answered with an error frame when possible and ends the session with an error, so the helper
/// fails closed; unknown request kinds and refused requests are answered with an error frame and
/// the session continues.
pub fn serve<R: Read, W: Write>(
    mut reader: R,
    mut writer: W,
    evaluator: Evaluator,
    admission: Admission,
) -> Result<()> {
    let mut session = Session {
        evaluator,
        admission,
        last_id: 0,
        pending: None,
    };
    loop {
        let payload = match read_frame(&mut reader) {
            Ok(Some(payload)) => payload,
            Ok(None) => return Ok(()),
            Err(error) => {
                let message = format!("frame read failed: {error}");
                let _ = send_response(&mut writer, &ResponseFrame::error(0, message.clone()));
                return Err(anyhow!(message));
            }
        };
        let frame = match parse_request_frame(&payload) {
            Ok(frame) => frame,
            Err((id, message)) => {
                let _ = send_response(&mut writer, &ResponseFrame::error(id, message.clone()));
                return Err(anyhow!(message));
            }
        };
        if frame.version != PROTOCOL_VERSION {
            let version = frame.version;
            let message =
                format!("unsupported protocol version {version}, expected {PROTOCOL_VERSION}");
            let _ = send_response(
                &mut writer,
                &ResponseFrame::error(frame.id, message.clone()),
            );
            return Err(anyhow!(message));
        }
        if frame.id == 0 || frame.id <= session.last_id {
            let message = if frame.id == 0 {
                "invalid request id 0: request ids start at 1".to_string()
            } else {
                let last_id = session.last_id;
                let id = frame.id;
                format!("request id {id} is not greater than {last_id}")
            };
            let _ = send_response(
                &mut writer,
                &ResponseFrame::error(frame.id, message.clone()),
            );
            return Err(anyhow!(message));
        }
        session.last_id = frame.id;

        let outcome = match frame.kind.as_str() {
            "evaluate" => session.evaluate(frame.id, frame.request),
            "commit" => session.commit(frame.request),
            "admit" => session.admit(frame.request),
            other => Err(DispatchError::Refused(format!(
                "unknown request kind: {other}"
            ))),
        };
        match outcome {
            Ok(result) => {
                send_response(&mut writer, &ResponseFrame::ok(frame.id, result))
                    .context("could not send the response")?;
            }
            Err(DispatchError::Refused(message)) => {
                send_response(&mut writer, &ResponseFrame::error(frame.id, message))
                    .context("could not send the response")?;
            }
            Err(DispatchError::Protocol(message)) => {
                let _ = send_response(
                    &mut writer,
                    &ResponseFrame::error(frame.id, message.clone()),
                );
                return Err(anyhow!(message));
            }
        }
    }
}
