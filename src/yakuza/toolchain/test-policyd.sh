#!/usr/bin/env bash
# Copyright (c) 2026 Yakuza authors
#
# SPDX-License-Identifier: Apache-2.0
#
# Phase 18 (unit 18-10): drives the built policyd against the shipped policy and injects faults
# between frames. Structural evidence of the helper's decisions, admission and fail-closed
# refusals, never parity.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
binary="${1:-${root}/src/yakuza/policyd/target/debug/policyd}"
policy="${root}/src/yakuza/policy/agent-policy.rego"

[[ -x "${binary}" ]] || {
	echo "test-policyd: ${binary} is not an executable" >&2
	exit 1
}
[[ -f "${policy}" ]] || {
	echo "test-policyd: ${policy} is missing" >&2
	exit 1
}

exec python3 - "${binary}" "${policy}" <<'PY'
import json
import os
import select
import socket
import struct
import subprocess
import sys
import tempfile

binary, policy = sys.argv[1], sys.argv[2]
work = tempfile.TemporaryDirectory(prefix="policyd-test-")
tmp = work.name
passed = 0

VERSION = 1
MAX_FRAME = 4 * 1024 * 1024
AUTHORITY = "a" * 64
OPENSSL_KEY = "8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c"
OPENSSL_GRANT = "95a07b07cb42354f56515fbd0b6de4df346cde79064287197bdfd2fa9ba20b34674b8e4274c7a93407685a29e85a28941d0b5604efc9c443fdbf060a1f681d08"
NGINX = "docker.io/library/nginx@sha256:" + "2" * 64
REDIS = "docker.io/library/redis@sha256:" + "3" * 64
MANIFEST = f"yakuza-deploy-v1\n{NGINX}\n"


def ok(name):
    global passed
    passed += 1
    print(f"ok: {name}")


def fail(message):
    raise SystemExit(f"not ok: {message}")


def check(condition, message):
    if not condition:
        fail(message)


def encode(payload):
    return struct.pack(">I", len(payload)) + payload


def encode_json(value):
    return encode(json.dumps(value, separators=(",", ":")).encode("utf-8"))


def request(ident, kind, body=None):
    value = {"version": VERSION, "id": ident, "kind": kind}
    if body is not None:
        value["request"] = body
    return encode_json(value)


owner_file = os.path.join(tmp, "owner")
with open(owner_file, "w", encoding="utf-8") as handle:
    handle.write(f"{AUTHORITY} {OPENSSL_KEY}\n")
bad_owner_file = os.path.join(tmp, "bad-owner")
with open(bad_owner_file, "w", encoding="utf-8") as handle:
    handle.write("not an owner\n")
missing_owner = os.path.join(tmp, "missing-owner")


def annotations(kind, image, grant=OPENSSL_GRANT, deploy=MANIFEST):
    return {
        "io.kubernetes.cri.container-type": kind,
        "io.kubernetes.cri.image-name": image,
        "io.katacontainers.yakuza.deploy": deploy,
        "io.katacontainers.yakuza.guest-grant": grant,
    }


class Helper:
    def __init__(self, owner_path=None, fd=None, policy_path=policy):
        command = [binary, policy_path]
        if owner_path is not None:
            command += ["--owner", owner_path]
        if fd is not None:
            command += ["--fd", str(fd)]
        pass_fds = () if fd is None else (fd,)
        self.proc = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            pass_fds=pass_fds,
        )
        self.buffer = b""

    def send(self, data):
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def _read_exact(self, count):
        while len(self.buffer) < count:
            ready, _, _ = select.select([self.proc.stdout], [], [], 5)
            if not ready:
                fail("policyd did not answer within 5 seconds")
            chunk = os.read(self.proc.stdout.fileno(), count - len(self.buffer))
            if not chunk:
                return None
            self.buffer += chunk
        result = self.buffer[:count]
        self.buffer = self.buffer[count:]
        return result

    def recv(self):
        header = self._read_exact(4)
        if header is None:
            return None
        (length,) = struct.unpack(">I", header)
        body = self._read_exact(length)
        if body is None:
            return None
        return json.loads(body.decode("utf-8"))

    def ask(self, data):
        self.send(data)
        return self.recv()

    def close_stdin(self):
        try:
            self.proc.stdin.close()
        except BrokenPipeError:
            pass

    def wait(self, timeout=5):
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            fail("policyd did not exit")

    def kill(self):
        self.proc.kill()
        self.proc.wait()


# ---------------------------------------------------------------------------
# The shipped policy, stateful commits, admission and the named refusals.
helper = Helper(owner_path=owner_file)

reply = helper.ask(request(1, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
check(reply is not None and reply["ok"] is True, "evaluate answers")
check(reply["result"]["allowed"] is True, "RemoveContainerRequest is allowed")
reply = helper.ask(request(2, "commit", {"evaluate_id": 1, "method": "RemoveContainerRequest"}))
check(reply is not None and reply["ok"] is True, "commit applies a successful stateful request")

reply = helper.ask(
    request(
        3,
        "evaluate",
        {
            "method": "CreateSandboxRequest",
            "input": {"kernel_modules": [], "guest_hook_path": "", "storages": []},
        },
    )
)
check(reply["ok"] is True and reply["result"]["allowed"] is True, "CreateSandboxRequest is allowed")
reply = helper.ask(request(4, "commit", {"evaluate_id": 3, "method": "CreateSandboxRequest"}))
check(reply["ok"] is True, "CreateSandboxRequest commits")

reply = helper.ask(request(5, "evaluate", {"method": "AddSwapRequest", "input": {}}))
check(reply["ok"] is True and reply["result"]["allowed"] is False, "AddSwapRequest is refused")

reply = helper.ask(request(6, "evaluate", {"method": "ExecProcessRequest", "input": {}}))
check(reply["ok"] is True and reply["result"]["allowed"] is False, "ExecProcessRequest is refused")
reply = helper.ask(request(7, "commit", {"evaluate_id": 6, "method": "ExecProcessRequest"}))
check(reply["ok"] is False, "commit of a denied request is refused")

reply = helper.ask(request(8, "evaluate", {"method": "SetPolicyRequest", "input": {}}))
check(
    reply["ok"] is False and "SetPolicyRequest" in reply["error"],
    "SetPolicyRequest is refused by name",
)
reply = helper.ask(request(9, "set_policy", {"policy": "package agent_policy\nAddSwapRequest := true\n"}))
check(reply["ok"] is False and "set_policy" in reply["error"], "set_policy is refused by name")
reply = helper.ask(request(10, "frobnicate", {}))
check(reply["ok"] is False and "frobnicate" in reply["error"], "unknown kinds are refused by name")

reply = helper.ask(request(11, "evaluate", {"method": "AddSwapRequest", "input": {}}))
check(
    reply["ok"] is True and reply["result"]["allowed"] is False,
    "policy is unchanged after a set_policy refusal",
)

reply = helper.ask(request(12, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
check(reply["ok"] is True and reply["result"]["allowed"] is True, "helper still serves")
reply = helper.ask(request(13, "commit", {"evaluate_id": 99, "method": "RemoveContainerRequest"}))
check(reply["ok"] is False, "unknown commit id is refused")
reply = helper.ask(request(14, "commit", {"evaluate_id": 12, "method": "RemoveContainerRequest"}))
check(reply["ok"] is True, "the pending decision still commits by its own id")

reply = helper.ask(
    request(
        15,
        "admit",
        {
            "sandbox_id": "sandbox",
            "container_id": "sandbox",
            "annotations": annotations("sandbox", NGINX),
        },
    )
)
check(reply["ok"] is True, "the signed deploy admits the sandbox")
reply = helper.ask(
    request(
        16,
        "admit",
        {
            "sandbox_id": "sandbox",
            "container_id": "one",
            "annotations": annotations("container", NGINX),
        },
    )
)
check(reply["ok"] is True, "the signed deploy admits a container")
reply = helper.ask(
    request(
        17,
        "admit",
        {
            "sandbox_id": "sandbox",
            "container_id": "two",
            "annotations": annotations("container", REDIS),
        },
    )
)
check(reply["ok"] is False, "a tampered image is refused")
reply = helper.ask(
    request(
        18,
        "admit",
        {
            "sandbox_id": "sandbox",
            "container_id": "three",
            "annotations": annotations("container", NGINX, grant="0" * 128),
        },
    )
)
check(reply["ok"] is False, "a tampered grant is refused")

helper.close_stdin()
check(helper.wait() == 0, "clean EOF at a frame boundary exits 0")
ok("shipped policy, commits, admission and named refusals")

# ---------------------------------------------------------------------------
# A bad or missing owner refuses admission but keeps serving policy.
for path, label in [(bad_owner_file, "bad"), (missing_owner, "missing")]:
    helper = Helper(owner_path=path)
    reply = helper.ask(
        request(
            1,
            "admit",
            {
                "sandbox_id": "sandbox",
                "container_id": "sandbox",
                "annotations": annotations("sandbox", NGINX),
            },
        )
    )
    check(reply["ok"] is False and "owner" in reply["error"], f"{label} owner refuses admission")
    reply = helper.ask(request(2, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
    check(
        reply["ok"] is True and reply["result"]["allowed"] is True,
        f"policy still serves with a {label} owner",
    )
    helper.close_stdin()
    check(helper.wait() == 0, f"clean EOF with a {label} owner")
ok("a bad or missing owner fails closed for admission only")

# ---------------------------------------------------------------------------
# Startup without a good policy aborts, writing nothing on stdout.
missing_policy = os.path.join(tmp, "missing.rego")
result = subprocess.run(
    [binary, missing_policy, "--owner", owner_file],
    input=b"",
    capture_output=True,
    timeout=10,
)
check(result.returncode != 0 and result.stdout == b"", "a missing policy aborts startup")

invalid_policy = os.path.join(tmp, "invalid.rego")
with open(invalid_policy, "w", encoding="utf-8") as handle:
    handle.write("this is not a rego policy\n")
result = subprocess.run(
    [binary, invalid_policy, "--owner", owner_file],
    input=b"",
    capture_output=True,
    timeout=10,
)
check(result.returncode != 0 and result.stdout == b"", "an invalid policy aborts startup")
ok("a missing or invalid policy aborts startup")

# ---------------------------------------------------------------------------
# Frame faults: wrong version, malformed frames, extra bytes, oversize, truncation.
helper = Helper(owner_path=owner_file)
helper.send(
    encode_json(
        {
            "version": 2,
            "id": 1,
            "kind": "evaluate",
            "request": {"method": "RemoveContainerRequest", "input": {}},
        }
    )
    + request(2, "evaluate", {"method": "RemoveContainerRequest", "input": {}})
)
reply = helper.recv()
check(reply is not None and reply["ok"] is False and "version" in reply["error"], "wrong version is refused")
check(helper.wait() != 0, "a wrong version ends the helper")
ok("a wrong version is refused and ends the session")

for payload, label in [
    (b"not json", "malformed JSON"),
    (request(1, "evaluate", {"method": "RemoveContainerRequest", "input": {}})[4:] + b" trailing", "extra bytes"),
    (request(1, "evaluate", {"method": "RemoveContainerRequest", "input": {}})[4:] + b" ", "padding"),
    (b'{"version":1,"id":1,"kind":"evaluate","request":{"method":"X","input":{}}}{"version":1,"id":2,"kind":"evaluate","request":{"method":"X","input":{}}}', "two objects"),
]:
    helper = Helper(owner_path=owner_file)
    try:
        helper.send(encode(payload))
    except BrokenPipeError:
        pass
    reply = helper.recv()
    check(reply is not None and reply["ok"] is False, f"{label}: expected an error reply")
    check(helper.wait() != 0, f"{label}: expected a non-zero exit")
ok("malformed frames and extra bytes are refused")

helper = Helper(owner_path=owner_file)
try:
    helper.send(struct.pack(">I", MAX_FRAME + 1))
except BrokenPipeError:
    pass
reply = helper.recv()
check(reply is not None and reply["ok"] is False and "exceeds" in reply["error"], "oversize frame is refused")
check(helper.wait() != 0, "an oversize frame ends the helper")

helper = Helper(owner_path=owner_file)
try:
    helper.send(struct.pack(">I", 0))
except BrokenPipeError:
    pass
reply = helper.recv()
check(reply is not None and reply["ok"] is False, "zero-length frame is refused")
check(helper.wait() != 0, "a zero-length frame ends the helper")
ok("oversize and zero-length frames are refused")

helper = Helper(owner_path=owner_file)
helper.send(struct.pack(">I", 100) + b'{"version"')
helper.close_stdin()
reply = helper.recv()
check(reply is not None and reply["ok"] is False, "a truncated frame body is refused")
check(helper.wait() != 0, "a truncated frame body ends the helper")

helper = Helper(owner_path=owner_file)
helper.send(b"\x00\x00")
helper.close_stdin()
reply = helper.recv()
check(reply is not None and reply["ok"] is False, "a truncated frame header is refused")
check(helper.wait() != 0, "a truncated frame header ends the helper")
ok("truncated frames are refused")

helper = Helper(owner_path=owner_file)
reply = helper.ask(request(2, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
check(reply["ok"] is True, "a first id greater than zero is accepted")
helper.send(request(2, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
reply = helper.recv()
check(
    reply is not None and reply["ok"] is False and "not greater" in reply["error"],
    "a reused request id is refused",
)
check(helper.wait() != 0, "a reused request id ends the helper")
ok("out-of-order request ids are refused")

# ---------------------------------------------------------------------------
# Faults between frames: a dead helper and EOF.
helper = Helper(owner_path=owner_file)
reply = helper.ask(request(1, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
check(reply["ok"] is True, "helper answers before death")
helper.kill()
try:
    helper.send(request(2, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
    reply = helper.recv()
except (BrokenPipeError, ConnectionResetError):
    reply = None
check(reply is None, "a dead helper leaves the next request unanswered (denied)")
ok("a helper killed between frames denies the next request")

# ---------------------------------------------------------------------------
# The inherited socket-pair descriptor.
parent_socket, child_socket = socket.socketpair()
helper = Helper(owner_path=owner_file, fd=child_socket.fileno())
child_socket.close()
parent_socket.settimeout(5)


def socket_recv_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            return None
        data += chunk
    return data


parent_socket.sendall(request(1, "evaluate", {"method": "RemoveContainerRequest", "input": {}}))
header = socket_recv_exact(parent_socket, 4)
check(header is not None, "the inherited descriptor answers")
(length,) = struct.unpack(">I", header)
body = socket_recv_exact(parent_socket, length)
check(body is not None, "the inherited descriptor sends a whole response")
reply = json.loads(body.decode("utf-8"))
check(reply["ok"] is True and reply["result"]["allowed"] is True, "the inherited descriptor evaluates")
parent_socket.close()
check(helper.wait() == 0, "closing the inherited descriptor ends the helper cleanly")
ok("the inherited socket-pair descriptor serves requests")

print(f"policyd fault leg: all {passed} checks passed")
PY
