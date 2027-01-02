// SPDX-License-Identifier: Apache-2.0

//! Deploy admission tests for `policyd`. Mirrors the guest agent's admission tests and checks the
//! `admit` protocol round trip.

#[rustfmt::skip]
#[allow(clippy::bool_assert_comparison)]
mod tests {
use std::collections::HashMap;
use std::path::Path;

use ed25519_dalek::{Signer, SigningKey};
use policyd::{read_frame, serve, write_frame, Admission, Evaluator, PROTOCOL_VERSION};
use serde_json::json;
use yakuza_deploy::{
    guest_grant, Deploy, DEPLOY_ANNOTATION, GUEST_GRANT_ANNOTATION, IMAGE_ANNOTATION,
};

const RULES: &str = include_str!("../../policy/agent-policy.rego");
const CONTAINER_TYPE_LABEL_KEY: &str = "io.kubernetes.cri.container-type";
const NGINX: &str = "docker.io/library/nginx@sha256:2222222222222222222222222222222222222222222222222222222222222222";
const REDIS: &str = "docker.io/library/redis@sha256:3333333333333333333333333333333333333333333333333333333333333333";

fn owner() -> SigningKey {
    SigningKey::from_bytes(&[1; 32])
}

fn authority() -> String {
    "a".repeat(64)
}

fn owner_text() -> String {
    let key = hex::encode(owner().verifying_key().as_bytes());
    let authority = authority();
    format!("{authority} {key}\n")
}

fn admission() -> Admission {
    Admission::parse_owner(&owner_text()).unwrap()
}

fn manifest(image: &str) -> String {
    format!("yakuza-deploy-v1\n{image}\n")
}

fn sign(key: &SigningKey, authority: &str, image: &str) -> String {
    let deploy = Deploy::from_manifest(&manifest(image)).unwrap();
    let message = guest_grant(authority, deploy.id());
    hex::encode(key.sign(message.as_bytes()).to_bytes())
}

fn container(kind: &str, image: &str, grant: &str) -> HashMap<String, String> {
    HashMap::from([
        (CONTAINER_TYPE_LABEL_KEY.to_string(), kind.to_string()),
        (IMAGE_ANNOTATION.to_string(), image.to_string()),
        (DEPLOY_ANNOTATION.to_string(), manifest(image)),
        (GUEST_GRANT_ANNOTATION.to_string(), grant.to_string()),
    ])
}

fn signed(kind: &str, image: &str) -> HashMap<String, String> {
    container(kind, image, &sign(&owner(), &authority(), image))
}

#[test]
fn a_signed_deploy_runs() {
    let admission = admission();
    admission.admit("sandbox", "sandbox", &signed("sandbox", NGINX))
        .unwrap();
    admission.admit("sandbox", "one", &signed("container", NGINX))
        .unwrap();
}

#[test]
fn only_the_owners_signature_of_this_deploy_admits_it() {
    let other = SigningKey::from_bytes(&[2; 32]);
    for grant in [
        String::new(),
        "0".repeat(128),
        "not a signature".to_string(),
        sign(&other, &authority(), NGINX),
        sign(&owner(), &"b".repeat(64), NGINX),
        sign(&owner(), &authority(), REDIS),
    ] {
        let pod = container("sandbox", NGINX, &grant);
        assert!(
            admission().admit("sandbox", "sandbox", &pod).is_err(),
            "{grant}"
        );
    }
}

#[test]
fn a_pod_without_a_grant_or_a_manifest_is_refused() {
    for gone in [GUEST_GRANT_ANNOTATION, DEPLOY_ANNOTATION] {
        let mut pod = signed("sandbox", NGINX);
        pod.remove(gone);
        assert!(
            admission().admit("sandbox", "sandbox", &pod).is_err(),
            "{gone}"
        );
    }
}

#[test]
fn tampered_annotations_are_refused() {
    let mut pod = signed("container", NGINX);
    pod.insert(IMAGE_ANNOTATION.to_string(), REDIS.to_string());
    assert!(admission().admit("sandbox", "one", &pod).is_err());

    let mut pod = signed("container", NGINX);
    pod.insert(
        DEPLOY_ANNOTATION.to_string(),
        format!("yakuza-deploy-v1\n{NGINX}\n{REDIS}\n"),
    );
    assert!(admission().admit("sandbox", "one", &pod).is_err());

    let mut pod = signed("container", NGINX);
    let grant = pod.get(GUEST_GRANT_ANNOTATION).unwrap().clone();
    let mut tampered = grant.into_bytes();
    tampered[0] = if tampered[0] == b'0' { b'1' } else { b'0' };
    pod.insert(
        GUEST_GRANT_ANNOTATION.to_string(),
        String::from_utf8(tampered).unwrap(),
    );
    assert!(admission().admit("sandbox", "one", &pod).is_err());
}

#[test]
fn one_sandbox_runs_one_deploy() {
    let admission = admission();
    admission.admit("sandbox", "sandbox", &signed("sandbox", NGINX))
        .unwrap();
    assert!(admission
        .admit("sandbox", "one", &signed("container", REDIS))
        .is_err());
}

#[test]
fn a_refused_container_does_not_choose_the_deploy() {
    let admission = admission();
    let mut pod = signed("container", REDIS);
    pod.insert(IMAGE_ANNOTATION.to_string(), NGINX.to_string());
    assert!(admission.admit("sandbox", "one", &pod).is_err());
    admission.admit("sandbox", "sandbox", &signed("sandbox", NGINX))
        .unwrap();
}

#[test]
fn an_owner_file_that_could_mean_two_things_is_refused() {
    let key = hex::encode(owner().verifying_key().as_bytes());
    let authority = authority();
    let upper = key.to_uppercase();
    let short = "a".repeat(63);
    let zeros = "0".repeat(62);
    for bad in [
        String::new(),
        authority.clone(),
        format!("{authority} {key} {key}\n"),
        format!("{authority}  {key}\n"),
        format!("{authority} {key}\n{authority} {key}\n"),
        format!("{authority} {key}\n\n"),
        format!("{authority} {upper}\n"),
        format!("{short} {key}\n"),
        format!("{authority} 01{zeros}\n"),
    ] {
        assert!(Admission::parse_owner(&bad).is_err(), "{bad:?}");
    }
    assert!(Admission::from_owner_file(Path::new("/nonexistent/owner")).is_err());
}

#[test]
fn an_admission_without_an_owner_refuses_everything() {
    let missing = Admission::load(Path::new("/nonexistent/owner"));
    assert!(missing
        .admit("sandbox", "sandbox", &signed("sandbox", NGINX))
        .is_err());
    assert!(Admission::from_owner_file(Path::new("/nonexistent/owner")).is_err());
    assert!(Admission::refusing("test")
        .admit("sandbox", "sandbox", &signed("sandbox", NGINX))
        .is_err());
}

// What `guest-grant.sh` writes, with openssl, is what the helper accepts.
#[test]
fn a_grant_signed_with_openssl_is_accepted() {
    let pod = container("sandbox", NGINX, OPENSSL_GRANT);
    let authority = authority();
    Admission::parse_owner(&format!("{authority} {OPENSSL_KEY}\n"))
        .unwrap()
        .admit("sandbox", "sandbox", &pod)
        .unwrap();
}

fn admit_request(
    id: u64,
    sandbox_id: &str,
    container_id: &str,
    annotations: &HashMap<String, String>,
) -> Vec<u8> {
    let payload = serde_json::to_vec(&json!({
        "version": PROTOCOL_VERSION,
        "id": id,
        "kind": "admit",
        "request": {
            "sandbox_id": sandbox_id,
            "container_id": container_id,
            "annotations": annotations,
        },
    }))
    .unwrap();
    let mut frame = Vec::new();
    write_frame(&mut frame, &payload).unwrap();
    frame
}

#[test]
fn admit_round_trips_over_the_protocol() {
    let mut stream = Vec::new();
    stream.extend(admit_request(
        1,
        "sandbox",
        "sandbox",
        &signed("sandbox", NGINX),
    ));
    stream.extend(admit_request(
        2,
        "sandbox",
        "one",
        &signed("container", NGINX),
    ));

    let mut tampered = signed("container", NGINX);
    tampered.insert(IMAGE_ANNOTATION.to_string(), REDIS.to_string());
    stream.extend(admit_request(3, "sandbox", "two", &tampered));

    stream.extend(admit_request(
        4,
        "sandbox",
        "three",
        &signed("container", REDIS),
    ));

    let mut output = Vec::new();
    serve(
        stream.as_slice(),
        &mut output,
        Evaluator::new(RULES).unwrap(),
        Admission::parse_owner(&owner_text()).unwrap(),
    )
    .unwrap();

    let mut slice = output.as_slice();
    let mut replies = Vec::new();
    while let Some(payload) = read_frame(&mut slice).unwrap() {
        replies.push(serde_json::from_slice::<serde_json::Value>(&payload).unwrap());
    }
    assert_eq!(replies.len(), 4);
    assert_eq!(replies[0]["ok"], true);
    assert_eq!(replies[0]["result"], json!({}));
    assert_eq!(replies[1]["ok"], true);
    assert_eq!(replies[2]["ok"], false);
    assert_eq!(replies[3]["ok"], false);
}

const OPENSSL_KEY: &str = "8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c";
const OPENSSL_GRANT: &str = "95a07b07cb42354f56515fbd0b6de4df346cde79064287197bdfd2fa9ba20b34674b8e4274c7a93407685a29e85a28941d0b5604efc9c443fdbf060a1f681d08";
}
