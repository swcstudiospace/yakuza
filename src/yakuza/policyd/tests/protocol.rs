// SPDX-License-Identifier: Apache-2.0

//! Protocol tests for `policyd`: round trips, state commits, sequence checks, a deterministic
//! malformed-frame corpus and in-process fault shapes. Every refusal must be an answer or an
//! error, never a panic.

#[rustfmt::skip]
#[allow(clippy::bool_assert_comparison)]
mod tests {
use policyd::{read_frame, serve, write_frame, Admission, Evaluator, MAX_FRAME, PROTOCOL_VERSION};
use serde_json::{json, Value};

const RULES: &str = include_str!("../../policy/agent-policy.rego");

const STATE_RULES: &str = r#"
package agent_policy

AllowRequestsFailingPolicy := false

CreateSandboxRequest := {
    "allowed": true,
    "ops": [{"op": "add", "path": "/pstate/created", "value": true}],
}

StateReadRequest := object.get(data.pstate, "created", false)
"#;

fn admission() -> Admission {
    Admission::refusing("protocol tests have no owner")
}

fn frame_payload(payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let length = u32::try_from(payload.len()).unwrap();
    out.extend_from_slice(&length.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn frame_json(value: &Value) -> Vec<u8> {
    frame_payload(&serde_json::to_vec(value).unwrap())
}

fn request(id: u64, kind: &str, request: Value) -> Vec<u8> {
    frame_json(&json!({
        "version": PROTOCOL_VERSION,
        "id": id,
        "kind": kind,
        "request": request,
    }))
}

fn responses(output: &[u8]) -> Vec<Value> {
    let mut slice = output;
    let mut values = Vec::new();
    while let Some(payload) = read_frame(&mut slice).expect("response frame") {
        values.push(serde_json::from_slice(&payload).expect("response JSON"));
    }
    values
}

fn run(stream: &[u8]) -> (Result<(), String>, Vec<Value>) {
    run_with(RULES, stream)
}

fn run_with(rules: &str, stream: &[u8]) -> (Result<(), String>, Vec<Value>) {
    let mut output = Vec::new();
    let result = serve(
        stream,
        &mut output,
        Evaluator::new(rules).unwrap(),
        admission(),
    )
    .map_err(|error| format!("{error:#}"));
    (result, responses(&output))
}

fn ask(id: u64, kind: &str, req: Value) -> Vec<u8> {
    request(id, kind, req)
}

fn create_sandbox(id: u64) -> Vec<u8> {
    ask(
        id,
        "evaluate",
        json!({"method": "CreateSandboxRequest", "input": {}}),
    )
}

fn state_read(id: u64) -> Vec<u8> {
    ask(
        id,
        "evaluate",
        json!({"method": "StateReadRequest", "input": {}}),
    )
}

#[test]
fn evaluate_returns_the_decision_and_prints() {
    let mut stream = Vec::new();
    stream.extend(ask(
        1,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "evaluate",
        json!({"method": "AddSwapRequest", "input": {}}),
    ));
    let (result, replies) = run(&stream);
    result.unwrap();
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0]["version"], PROTOCOL_VERSION);
    assert_eq!(replies[0]["id"], 1);
    assert_eq!(replies[0]["ok"], true);
    assert_eq!(replies[0]["result"]["allowed"], true);
    assert!(replies[0]["result"]["prints"].is_string());
    assert_eq!(replies[1]["id"], 2);
    assert_eq!(replies[1]["ok"], true);
    assert_eq!(replies[1]["result"]["allowed"], false);
    assert!(replies[1]["result"]["prints"].is_string());
}

#[test]
fn evaluate_refuses_set_policy_by_name_and_keeps_the_policy() {
    let mut stream = Vec::new();
    stream.extend(ask(
        1,
        "evaluate",
        json!({"method": "SetPolicyRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "evaluate",
        json!({"method": "AddSwapRequest", "input": {}}),
    ));
    let (result, replies) = run(&stream);
    result.unwrap();
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0]["ok"], false);
    let error = replies[0]["error"].as_str().unwrap();
    assert!(error.contains("SetPolicyRequest"), "{error}");
    assert_eq!(replies[1]["ok"], true);
    assert_eq!(replies[1]["result"]["allowed"], false);
}

#[test]
fn unknown_kinds_are_refused_by_name_without_touching_state() {
    let mut stream = Vec::new();
    stream.extend(ask(
        1,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "set_policy",
        json!({"policy": "package agent_policy\nAddSwapRequest := true\n"}),
    ));
    stream.extend(ask(3, "frobnicate", json!({})));
    stream.extend(ask(
        4,
        "evaluate",
        json!({"method": "SetPolicyRequest", "input": {}}),
    ));
    stream.extend(ask(
        5,
        "commit",
        json!({"evaluate_id": 1, "method": "RemoveContainerRequest"}),
    ));
    let (result, replies) = run(&stream);
    result.unwrap();
    assert_eq!(replies.len(), 5);
    assert!(replies[1]["error"]
        .as_str()
        .unwrap()
        .contains("set_policy"));
    assert!(replies[2]["error"]
        .as_str()
        .unwrap()
        .contains("frobnicate"));
    assert_eq!(replies[3]["ok"], false);
    assert!(replies[3]["error"]
        .as_str()
        .unwrap()
        .contains("SetPolicyRequest"));
    assert_eq!(replies[4]["ok"], true);
}

#[test]
fn commit_requires_the_exact_pending_request_id_and_method() {
    let mut stream = Vec::new();
    stream.extend(ask(
        1,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "commit",
        json!({"evaluate_id": 99, "method": "RemoveContainerRequest"}),
    ));
    stream.extend(ask(
        3,
        "commit",
        json!({"evaluate_id": 1, "method": "CreateSandboxRequest"}),
    ));
    stream.extend(ask(
        4,
        "commit",
        json!({"evaluate_id": 1, "method": "RemoveContainerRequest"}),
    ));
    stream.extend(ask(
        5,
        "commit",
        json!({"evaluate_id": 1, "method": "RemoveContainerRequest"}),
    ));
    let (result, replies) = run(&stream);
    result.unwrap();
    assert_eq!(replies.len(), 5);
    assert_eq!(replies[1]["ok"], false);
    assert_eq!(replies[2]["ok"], false);
    assert_eq!(replies[3]["ok"], true);
    assert_eq!(replies[3]["result"], json!({}));
    assert_eq!(replies[4]["ok"], false);
}

#[test]
fn denied_and_superseded_evaluations_cannot_be_committed() {
    let mut stream = Vec::new();
    stream.extend(ask(
        1,
        "evaluate",
        json!({"method": "ExecProcessRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "commit",
        json!({"evaluate_id": 1, "method": "ExecProcessRequest"}),
    ));
    stream.extend(ask(
        3,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        4,
        "evaluate",
        json!({"method": "StartContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        5,
        "commit",
        json!({"evaluate_id": 3, "method": "RemoveContainerRequest"}),
    ));
    let (result, replies) = run(&stream);
    result.unwrap();
    assert_eq!(replies.len(), 5);
    assert_eq!(replies[0]["ok"], true);
    assert_eq!(replies[0]["result"]["allowed"], false);
    assert_eq!(replies[1]["ok"], false);
    assert_eq!(replies[2]["ok"], true);
    assert_eq!(replies[2]["result"]["allowed"], true);
    assert_eq!(replies[3]["ok"], true);
    assert_eq!(replies[4]["ok"], false);
}

#[test]
fn commits_apply_state_only_after_success() {
    // Evaluating alone does not apply the patch.
    let mut stream = Vec::new();
    stream.extend(create_sandbox(1));
    stream.extend(state_read(2));
    let (result, replies) = run_with(STATE_RULES, &stream);
    result.unwrap();
    assert_eq!(replies[0]["result"]["allowed"], true);
    assert_eq!(replies[1]["result"]["allowed"], false);

    // A commit applies it.
    let mut stream = Vec::new();
    stream.extend(create_sandbox(1));
    stream.extend(ask(
        2,
        "commit",
        json!({"evaluate_id": 1, "method": "CreateSandboxRequest"}),
    ));
    stream.extend(state_read(3));
    let (result, replies) = run_with(STATE_RULES, &stream);
    result.unwrap();
    assert_eq!(replies[1]["ok"], true);
    assert_eq!(replies[2]["result"]["allowed"], true);

    // A refused commit leaves the state unchanged.
    let mut stream = Vec::new();
    stream.extend(create_sandbox(1));
    stream.extend(ask(
        2,
        "commit",
        json!({"evaluate_id": 9, "method": "CreateSandboxRequest"}),
    ));
    stream.extend(state_read(3));
    let (result, replies) = run_with(STATE_RULES, &stream);
    result.unwrap();
    assert_eq!(replies[1]["ok"], false);
    assert_eq!(replies[2]["result"]["allowed"], false);
}

#[test]
fn request_ids_must_increase() {
    let mut stream = Vec::new();
    stream.extend(ask(
        0,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    let (result, replies) = run(&stream);
    assert!(result.is_err());
    assert_eq!(replies[0]["ok"], false);
    assert_eq!(replies[0]["id"], 0);

    let mut stream = Vec::new();
    stream.extend(ask(
        2,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        2,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        3,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    let (result, replies) = run(&stream);
    assert!(result.is_err());
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0]["ok"], true);
    assert_eq!(replies[1]["ok"], false);
    assert!(replies[1]["error"]
        .as_str()
        .unwrap()
        .contains("not greater"));

    let mut stream = Vec::new();
    stream.extend(ask(
        5,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    stream.extend(ask(
        4,
        "evaluate",
        json!({"method": "RemoveContainerRequest", "input": {}}),
    ));
    let (result, replies) = run(&stream);
    assert!(result.is_err());
    assert_eq!(replies[1]["ok"], false);
}

#[test]
fn wrong_versions_are_refused_and_end_the_session() {
    for version in [0u64, 2, 7] {
        let mut stream = Vec::new();
        stream.extend(frame_json(&json!({
            "version": version,
            "id": 1,
            "kind": "evaluate",
            "request": {"method": "RemoveContainerRequest", "input": {}},
        })));
        stream.extend(ask(
            2,
            "evaluate",
            json!({"method": "RemoveContainerRequest", "input": {}}),
        ));
        let (result, replies) = run(&stream);
        assert!(result.is_err());
        assert_eq!(replies.len(), 1);
        assert_eq!(replies[0]["ok"], false);
        assert!(replies[0]["error"]
            .as_str()
            .unwrap()
            .contains("version"));
    }
}

fn assert_bad_payload(payload: &[u8]) {
    let stream = frame_payload(payload);
    let (result, replies) = run(&stream);
    let shown = String::from_utf8_lossy(payload);
    assert!(result.is_err(), "payload {shown:?} was accepted");
    for reply in &replies {
        assert_eq!(reply["version"], PROTOCOL_VERSION);
        assert_eq!(reply["ok"], false);
        assert!(reply["error"].is_string());
        assert!(reply["id"].is_u64());
    }
}

#[test]
fn malformed_and_oversize_frames_are_refused_without_panicking() {
    let brackets_open = "[".repeat(300);
    let brackets_close = "]".repeat(300);
    let deep = [
        "{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":",
        brackets_open.as_str(),
        brackets_close.as_str(),
        "}}",
    ]
    .concat();

    let corpus = [
        b"".to_vec(),
        b"null".to_vec(),
        b"[]".to_vec(),
        b"\"text\"".to_vec(),
        b"42".to_vec(),
        b"true".to_vec(),
        b"{".to_vec(),
        b"{}".to_vec(),
        b"{\"version\":1,\"id\":1}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\"}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":null}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":[]}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{}}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":1,\"input\":{}}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\"}}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{},\"extra\":1}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"commit\",\"request\":{}}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"commit\",\"request\":{\"evaluate_id\":\"1\",\"method\":\"X\"}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"admit\",\"request\":{\"sandbox_id\":\"s\",\"container_id\":\"c\",\"annotations\":[]}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"admit\",\"request\":{\"sandbox_id\":\"s\",\"container_id\":\"c\",\"annotations\":{},\"extra\":1}}"
            .to_vec(),
        b"{\"version\":\"1\",\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}"
            .to_vec(),
        b"{\"version\":1,\"id\":-1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1.5,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}},\"extra\":1}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"id\":2,\"kind\":\"evaluate\"}".to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}} trailing"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}} "
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}\n"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}{\"version\":1,\"id\":2,\"kind\":\"evaluate\",\"request\":{\"method\":\"X\",\"input\":{}}}"
            .to_vec(),
        b"{\"version\":1,\"id\":1,\"kind\":\"\xff\"}".to_vec(),
        deep.into_bytes(),
    ];
    for payload in corpus {
        assert_bad_payload(&payload);
    }

    // Transport-level faults: truncated headers and bodies, zero and oversize lengths.
    let mut oversize = Vec::new();
    oversize.extend_from_slice(&(u32::try_from(MAX_FRAME).unwrap() + 1).to_be_bytes());
    let mut largest = Vec::new();
    largest.extend_from_slice(&u32::MAX.to_be_bytes());
    let mut truncated_body = Vec::new();
    truncated_body.extend_from_slice(&10u32.to_be_bytes());
    truncated_body.extend_from_slice(b"{\"ver");
    for stream in [
        b"\x00\x00".to_vec(),
        b"\x00\x00\x00\x00".to_vec(),
        oversize,
        largest,
        truncated_body,
    ] {
        let (result, replies) = run(&stream);
        assert!(result.is_err());
        for reply in &replies {
            assert_eq!(reply["ok"], false);
            assert!(reply["error"].is_string());
        }
    }

    // A clean end of stream is not a fault.
    let (result, replies) = run(b"");
    result.unwrap();
    assert!(replies.is_empty());
}

#[test]
fn a_deterministic_mutation_corpus_never_panics() {
    let base = serde_json::to_vec(&json!({
        "version": PROTOCOL_VERSION,
        "id": 1,
        "kind": "evaluate",
        "request": {"method": "RemoveContainerRequest", "input": {}},
    }))
    .unwrap();
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut next = || {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        state
    };
    for index in 0..48usize {
        let mut payload = base.clone();
        match index % 4 {
            0 => {
                let position = (next() as usize) % payload.len();
                payload[position] = payload[position].wrapping_add(1);
            }
            1 => {
                let cut = (next() as usize) % payload.len();
                payload.truncate(cut);
            }
            2 => {
                let position = (next() as usize) % (payload.len() + 1);
                payload.insert(position, (next() & 0xff) as u8);
            }
            _ => {
                let position = (next() as usize) % payload.len();
                payload.remove(position);
            }
        }
        let stream = frame_payload(&payload);
        let (_, replies) = run(&stream);
        for reply in replies {
            assert_eq!(reply["version"], PROTOCOL_VERSION);
            assert!(reply["id"].is_u64());
            assert!(reply["ok"].is_boolean());
        }
    }
}

#[test]
fn a_framed_payload_round_trips() {
    let payload: &[u8] = b"{\"version\":1}";
    let mut buffer = Vec::new();
    write_frame(&mut buffer, payload).unwrap();
    let mut slice = buffer.as_slice();
    let read = read_frame(&mut slice).unwrap().unwrap();
    assert_eq!(read.as_slice(), payload);
    assert!(read_frame(&mut slice).unwrap().is_none());
    let mut output = Vec::new();
    assert!(write_frame(&mut output, b"").is_err());
    let oversized = vec![0; MAX_FRAME + 1];
    assert!(write_frame(&mut output, &oversized).is_err());
}
}
