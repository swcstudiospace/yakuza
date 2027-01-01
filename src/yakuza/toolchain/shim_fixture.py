#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The recorded containerd-side conversation of unit 17-02
(phase-17-plan §5, §6): fixture requests played against the built
Rattle shim, their responses and the event envelopes they publish
checked field by field.

The conversation is structural evidence, in the Phase 16 harness's
sense: it proves the shim speaks the protocol and keeps the
lifecycle's named refusals, against the shell's structural pid
counter and its kill-driven exit synthesis. It is not parity
evidence (17-06 owns that, behind the phase's two gates).

Usage: shim_fixture.py /path/to/containerd-shim-kata-v2 /path/to/workdir
"""

import os
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

TASK = b"containerd.task.v2.Task"
SANDBOX = b"containerd.runtime.sandbox.v1.Sandbox"
EVENTS = b"containerd.services.events.ttrpc.v1.Events"

CODE_OK = 0
CODE_UNKNOWN = 2
CODE_NOT_FOUND = 5
CODE_UNIMPLEMENTED = 12

FAILURES = []
CHECKS = [0]


def check(name, ok, detail=""):
    CHECKS[0] += 1
    if ok:
        print(f"ok {CHECKS[0]} - {name}")
    else:
        print(f"not ok {CHECKS[0]} - {name} {detail}")
        FAILURES.append(name)


# --- a minimal protobuf wire codec, generic over field numbers ---

def varint(value):
    out = bytearray()
    while True:
        chunk = value & 0x7F
        value >>= 7
        if value:
            out.append(chunk | 0x80)
        else:
            out.append(chunk)
            return bytes(out)


def field_bytes(number, data):
    return varint((number << 3) | 2) + varint(len(data)) + data


def field_varint(number, value):
    return varint((number << 3) | 0) + varint(value)


def parse_fields(data):
    fields = []
    i = 0
    while i < len(data):
        tag, i = read_varint(data, i)
        number, wire = tag >> 3, tag & 7
        if wire == 0:
            value, i = read_varint(data, i)
            fields.append((number, wire, value))
        elif wire == 2:
            length, i = read_varint(data, i)
            fields.append((number, wire, data[i:i + length]))
            i += length
        elif wire == 1:
            fields.append((number, wire, data[i:i + 8]))
            i += 8
        elif wire == 5:
            fields.append((number, wire, data[i:i + 4]))
            i += 4
        else:
            raise ValueError(f"bad wire type {wire}")
    return fields


def read_varint(data, i):
    value = 0
    shift = 0
    while True:
        byte = data[i]
        i += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, i
        shift += 7


def get_bytes(fields, number, default=b""):
    found = default
    for n, w, v in fields:
        if n == number and w == 2:
            found = v
    return found


def get_varint(fields, number, default=0):
    found = default
    for n, w, v in fields:
        if n == number and w == 0:
            found = v
    return found


# --- a minimal ttrpc client ---

class Ttrpc:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        # A daemon that does not answer fails the leg instead of hanging it.
        self.sock.settimeout(20)
        self.sock.connect(path)
        self.buffer = bytearray()
        self.next_stream = 1

    def _read_frame(self):
        while True:
            if len(self.buffer) >= 10:
                length, stream_id = struct.unpack(">II", self.buffer[0:8])
                kind = self.buffer[8]
                if len(self.buffer) >= 10 + length:
                    payload = bytes(self.buffer[10:10 + length])
                    del self.buffer[:10 + length]
                    return stream_id, kind, payload
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("the shim closed the connection")
            self.buffer.extend(chunk)

    def call(self, service, method, payload):
        stream_id = self.next_stream
        self.next_stream += 2
        request = field_bytes(1, service) + field_bytes(2, method)
        if payload:
            request += field_bytes(3, payload)
        frame = struct.pack(">II", len(request), stream_id) + bytes([1, 0]) + request
        self.sock.sendall(frame)
        return stream_id

    def await_response(self, want_stream=None):
        while True:
            stream_id, kind, payload = self._read_frame()
            if kind != 2:
                continue
            fields = parse_fields(payload)
            status = get_bytes(fields, 1)
            code = CODE_OK
            message = b""
            if status:
                status_fields = parse_fields(status)
                code = get_varint(status_fields, 1)
                message = get_bytes(status_fields, 2)
            body = get_bytes(fields, 2)
            if want_stream is None or stream_id == want_stream:
                return stream_id, code, message, body

    def call_sync(self, service, method, payload):
        stream_id = self.call(service, method, payload)
        _, code, message, body = self.await_response(stream_id)
        return code, message, body

    def close(self):
        self.sock.close()


# --- the events sink: a fake containerd events exchange ---

class EventsSink:
    def __init__(self, path):
        self.path = path
        self.events = []
        self.lock = threading.Lock()
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(path)
        self.listener.listen(16)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn):
        buffer = bytearray()
        try:
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    return
                buffer.extend(chunk)
                while len(buffer) >= 10:
                    length, stream_id = struct.unpack(">II", buffer[0:8])
                    if len(buffer) < 10 + length:
                        break
                    payload = bytes(buffer[10:10 + length])
                    del buffer[:10 + length]
                    fields = parse_fields(payload)
                    envelope = get_bytes(fields, 3)
                    request_fields = parse_fields(envelope) if envelope else []
                    forward = get_bytes(request_fields, 1)
                    env_fields = parse_fields(forward) if forward else []
                    topic = get_bytes(env_fields, 3)
                    any_bytes = get_bytes(env_fields, 4)
                    any_fields = parse_fields(any_bytes) if any_bytes else []
                    type_url = get_bytes(any_fields, 1)
                    value = get_bytes(any_fields, 2)
                    with self.lock:
                        self.events.append((topic, type_url, value))
                    response = field_bytes(1, b"")
                    frame = struct.pack(">II", len(response), stream_id) + bytes([2, 0]) + response
                    conn.sendall(frame)
        except OSError:
            return

    def wait_for(self, topic, timeout=10.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self.lock:
                for event in self.events:
                    if event[0] == topic:
                        return event
            time.sleep(0.05)
        return None

    def topics(self):
        with self.lock:
            return [topic for topic, _, _ in self.events]


# --- the journal sink: a fake systemd journal ---

class JournalSink:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.sock.bind(path)
        self.sock.setblocking(False)

    def messages(self):
        out = []
        while True:
            try:
                out.append(self.sock.recv(65536))
            except BlockingIOError:
                return out


def start_shim(binary, work, name, bundle_name):
    bundle = os.path.join(work, bundle_name)
    os.makedirs(bundle, exist_ok=True)
    env = dict(os.environ)
    env["TTRPC_ADDRESS"] = os.path.join(work, "events.sock")
    env["KATA_PATH"] = os.path.join(work, "kata")
    env["YAKUZA_JOURNAL_SOCKET"] = os.path.join(work, "journal.sock")
    result = subprocess.run(
        [binary, "-namespace", "default", "-id", name, "-bundle", bundle, "start"],
        capture_output=True, env=env, timeout=30,
    )
    address = result.stdout.decode().strip()
    return result, address, bundle


def main():
    binary, work = sys.argv[1], sys.argv[2]
    os.makedirs(work, exist_ok=True)
    sink = EventsSink(os.path.join(work, "events.sock"))
    journal = JournalSink(os.path.join(work, "journal.sock"))

    # --- the first daemon: the recorded conversation ---
    result, address, bundle = start_shim(binary, work, "sandbox-1", "bundle-1")
    check("start exits 0 and prints the socket address",
          result.returncode == 0 and address == f"unix://{bundle}/shim.sock",
          f"rc={result.returncode} address={address!r} stderr={result.stderr!r}")
    client = Ttrpc(os.path.join(bundle, "shim.sock"))

    sid = field_bytes(1, b"sandbox-1")
    code, _, body = client.call_sync(SANDBOX, b"CreateSandbox", sid)
    check("CreateSandbox answers OK", code == CODE_OK and body == b"", f"code={code}")
    code, _, body = client.call_sync(SANDBOX, b"StartSandbox", sid)
    fields = parse_fields(body)
    sandbox_pid = get_varint(fields, 1)
    check("StartSandbox answers its pid and creation time",
          code == CODE_OK and sandbox_pid > 0 and get_bytes(fields, 2) != b"",
          f"code={code} body={body!r}")
    code, _, body = client.call_sync(SANDBOX, b"Platform", sid)
    platform = parse_fields(get_bytes(parse_fields(body), 1))
    check("Platform answers linux/amd64",
          code == CODE_OK and get_bytes(platform, 1) == b"linux" and get_bytes(platform, 2) == b"amd64",
          f"code={code} body={body!r}")
    code, _, _ = client.call_sync(SANDBOX, b"PingSandbox", sid)
    check("PingSandbox answers OK", code == CODE_OK, f"code={code}")
    code, _, body = client.call_sync(SANDBOX, b"SandboxStatus", sid)
    fields = parse_fields(body)
    check("SandboxStatus answers running with the sandbox pid",
          code == CODE_OK and get_bytes(fields, 3) == b"running" and get_varint(fields, 2) == sandbox_pid,
          f"code={code} body={body!r}")
    code, _, _ = client.call_sync(SANDBOX, b"SandboxMetrics", sid)
    check("SandboxMetrics refuses UNIMPLEMENTED (no handler in the tree's table)",
          code == CODE_UNIMPLEMENTED, f"code={code}")
    code, _, _ = client.call_sync(SANDBOX, b"CreateSandbox", sid)
    check("a second CreateSandbox refuses", code == CODE_UNKNOWN, f"code={code}")

    # CreateTaskRequest is flat (shim.proto): terminal 4, stdin 5,
    # stdout 6, stderr 7. The event's TaskIO is the nested message.
    create = (field_bytes(1, b"container-1") + field_bytes(2, bundle.encode())
              + field_varint(4, 1) + field_bytes(5, b"/in")
              + field_bytes(6, b"/out") + field_bytes(7, b"/err"))
    code, _, body = client.call_sync(TASK, b"Create", create)
    container_pid = get_varint(parse_fields(body), 1)
    check("Task Create answers the container pid", code == CODE_OK and container_pid > 0,
          f"code={code} body={body!r}")
    event = sink.wait_for(b"/tasks/create")
    event_io = parse_fields(get_bytes(parse_fields(event[2]), 4)) if event else []
    check("TaskCreate is published with the container pid",
          event is not None and get_varint(parse_fields(event[2]), 6) == container_pid
          and event[1] == b"containerd.events.TaskCreate",
          f"event={event!r}")
    check("the event's nested TaskIO carries the flat request's io",
          get_bytes(event_io, 1) == b"/in" and get_bytes(event_io, 2) == b"/out"
          and get_bytes(event_io, 3) == b"/err" and get_varint(event_io, 4) == 1,
          f"io={event_io!r}")
    code, _, _ = client.call_sync(TASK, b"Create", create)
    check("duplicate Create refuses", code == CODE_UNKNOWN, f"code={code}")

    id_only = field_bytes(1, b"container-1")
    exec_req = field_bytes(1, b"container-1") + field_bytes(2, b"exec-1")
    code, _, _ = client.call_sync(TASK, b"Exec", exec_req)
    check("Exec into a created container refuses (suite step 4)", code == CODE_UNKNOWN, f"code={code}")
    code, _, body = client.call_sync(TASK, b"Start", id_only)
    check("Task Start answers the create pid",
          code == CODE_OK and get_varint(parse_fields(body), 1) == container_pid,
          f"code={code} body={body!r}")
    event = sink.wait_for(b"/tasks/start")
    check("TaskStart is published", event is not None and event[1] == b"containerd.events.TaskStart",
          f"event={event!r}")
    code, _, body = client.call_sync(TASK, b"State", id_only)
    fields = parse_fields(body)
    check("State answers RUNNING with the pid",
          code == CODE_OK and get_varint(fields, 4) == 2 and get_varint(fields, 3) == container_pid,
          f"code={code} body={body!r}")
    code, _, body = client.call_sync(TASK, b"Pids", id_only)
    processes = [v for n, w, v in parse_fields(body) if n == 1]
    check("Pids answers the init process alone (the recorded baseline loss)",
          code == CODE_OK and len(processes) == 1 and get_varint(parse_fields(processes[0]), 1) == container_pid,
          f"code={code} body={body!r}")
    code, _, _ = client.call_sync(TASK, b"Delete", id_only)
    check("Delete of a running container refuses (suite step 8)", code == CODE_UNKNOWN, f"code={code}")

    code, _, _ = client.call_sync(TASK, b"Exec", exec_req)
    check("Exec into a running container answers OK", code == CODE_OK, f"code={code}")
    code, _, body = client.call_sync(TASK, b"Start", exec_req)
    exec_pid = get_varint(parse_fields(body), 1)
    check("exec Start answers its own pid", code == CODE_OK and exec_pid > 0 and exec_pid != container_pid,
          f"code={code} body={body!r}")

    # A parked Wait, answered by the exit the Kill brings.
    wait_stream = client.call(TASK, b"Wait", id_only)
    kill = field_bytes(1, b"container-1") + field_varint(3, 9)
    code, _, _ = client.call_sync(TASK, b"Kill", kill)
    check("Kill answers OK", code == CODE_OK, f"code={code}")
    _, code, _, body = client.await_response(wait_stream)
    check("the parked Wait answers the exit status 137",
          code == CODE_OK and get_varint(parse_fields(body), 1) == 137,
          f"code={code} body={body!r}")
    event = sink.wait_for(b"/tasks/exit")
    check("TaskExit is published with the exit status",
          event is not None and get_varint(parse_fields(event[2]), 4) == 137
          and event[1] == b"containerd.events.TaskExit",
          f"event={event!r}")
    code, _, _ = client.call_sync(TASK, b"Kill", kill)
    check("Kill of a terminated process is NOT_FOUND (§3.3)", code == CODE_NOT_FOUND, f"code={code}")
    code, _, _ = client.call_sync(TASK, b"Exec", exec_req)
    check("Exec into a stopped container refuses (suite step 12)", code == CODE_UNKNOWN, f"code={code}")
    code, _, body = client.call_sync(TASK, b"Delete", id_only)
    fields = parse_fields(body)
    check("Delete answers the pid and the exit status",
          code == CODE_OK and get_varint(fields, 1) == container_pid and get_varint(fields, 2) == 137,
          f"code={code} body={body!r}")
    event = sink.wait_for(b"/tasks/delete")
    check("TaskDelete is published", event is not None and event[1] == b"containerd.events.TaskDelete",
          f"event={event!r}")
    code, _, _ = client.call_sync(TASK, b"State", id_only)
    check("State of a deleted container is NOT_FOUND", code == CODE_NOT_FOUND, f"code={code}")

    # Two connections at once: a Wait parked on one is answered by a
    # Kill on the other.
    second = field_bytes(1, b"container-2") + field_bytes(2, bundle.encode())
    second_id = field_bytes(1, b"container-2")
    client.call_sync(TASK, b"Create", second)
    client.call_sync(TASK, b"Start", second_id)
    wait_stream = client.call(TASK, b"Wait", second_id)
    other = Ttrpc(os.path.join(bundle, "shim.sock"))
    code, _, _ = other.call_sync(TASK, b"State", second_id)
    check("a second connection is served while the first holds a parked Wait", code == CODE_OK,
          f"code={code}")
    code, _, _ = other.call_sync(TASK, b"Kill", second_id + field_varint(3, 9))
    check("Kill on the second connection answers OK", code == CODE_OK, f"code={code}")
    _, code, _, body = client.await_response(wait_stream)
    check("the Wait parked on the first connection answers 137",
          code == CODE_OK and get_varint(parse_fields(body), 1) == 137,
          f"code={code} body={body!r}")
    code, _, _ = client.call_sync(TASK, b"Delete", second_id)
    check("Delete of the second container answers OK", code == CODE_OK, f"code={code}")

    # A connection that leaves with a Wait parked takes only its own
    # wait with it.
    third = field_bytes(1, b"container-3") + field_bytes(2, bundle.encode())
    third_id = field_bytes(1, b"container-3")
    client.call_sync(TASK, b"Create", third)
    client.call_sync(TASK, b"Start", third_id)
    other.call(TASK, b"Wait", third_id)
    other.close()
    time.sleep(0.3)
    code, _, _ = client.call_sync(TASK, b"Kill", third_id + field_varint(3, 9))
    check("Kill answers OK after a connection left a Wait behind", code == CODE_OK, f"code={code}")
    code, _, body = client.call_sync(TASK, b"Delete", third_id)
    check("the daemon still serves after that connection closed", code == CODE_OK, f"code={code}")

    # Connections are bounded: past the limit one is closed at once,
    # and the ones already open keep working.
    held = []
    for _ in range(80):
        extra = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        extra.connect(os.path.join(bundle, "shim.sock"))
        held.append(extra)
    held[-1].settimeout(10)
    check("a connection past the limit is closed", held[-1].recv(1) == b"")
    code, _, _ = client.call_sync(SANDBOX, b"PingSandbox", sid)
    check("an open connection still answers at the limit", code == CODE_OK, f"code={code}")
    for extra in held:
        extra.close()
    time.sleep(0.5)

    # A parked sandbox Wait, answered by StopSandbox.
    wait_stream = client.call(SANDBOX, b"WaitSandbox", sid)
    code, _, _ = client.call_sync(SANDBOX, b"StopSandbox", sid)
    check("StopSandbox answers OK", code == CODE_OK, f"code={code}")
    _, code, _, body = client.await_response(wait_stream)
    check("the parked WaitSandbox answers exit 0",
          code == CODE_OK and get_varint(parse_fields(body), 1) == 0,
          f"code={code} body={body!r}")
    code, _, body = client.call_sync(SANDBOX, b"SandboxStatus", sid)
    check("SandboxStatus answers stopped", code == CODE_OK and get_bytes(parse_fields(body), 3) == b"stopped",
          f"code={code} body={body!r}")
    code, _, _ = client.call_sync(SANDBOX, b"ShutdownSandbox", sid)
    check("ShutdownSandbox answers OK and ends the daemon", code == CODE_OK, f"code={code}")
    client.close()
    time.sleep(0.5)

    messages = journal.messages()
    check("the daemon logs to the journal under the current runtime's identifier",
          any(m.startswith(b"SYSLOG_IDENTIFIER=kata\n") and b"\nSANDBOX_ID=sandbox-1\n" in m
              and b"\nMESSAGE=serving" in m for m in messages),
          f"messages={messages!r}")

    state_path = os.path.join(work, "kata", "sandbox-1", "state.json")
    check("the daemon persisted its state in the kept format",
          os.path.exists(state_path) and b'"sandbox_type":"virt_container"' in open(state_path, "rb").read(),
          f"path={state_path}")

    env = dict(os.environ)
    env["KATA_PATH"] = os.path.join(work, "kata")
    result = subprocess.run(
        [binary, "-namespace", "default", "-id", "sandbox-1", "-bundle", bundle, "delete"],
        capture_output=True, env=env, timeout=30,
    )
    fields = parse_fields(result.stdout)
    check("Delete after death answers 137 on stdout and removes the state",
          result.returncode == 0 and get_varint(fields, 2) == 137 and not os.path.exists(state_path),
          f"rc={result.returncode} stdout={result.stdout!r}")

    # --- the killed-daemon Delete (the panic hook's contract, §8) ---
    result, address, bundle2 = start_shim(binary, work, "sandbox-2", "bundle-2")
    check("second shim starts", result.returncode == 0, f"rc={result.returncode} stderr={result.stderr!r}")
    client = Ttrpc(os.path.join(bundle2, "shim.sock"))
    sid2 = field_bytes(1, b"sandbox-2")
    client.call_sync(SANDBOX, b"CreateSandbox", sid2)
    client.call_sync(SANDBOX, b"StartSandbox", sid2)
    client.close()
    # Find and kill the daemon: the process serving bundle-2.
    time.sleep(0.3)
    out = subprocess.run(["pgrep", "-f", bundle2], capture_output=True, text=True).stdout.split()
    killed = False
    for pid in out:
        try:
            os.kill(int(pid), signal.SIGKILL)
            killed = True
        except ProcessLookupError:
            pass
    check("the daemon is found and killed", killed, f"pgrep={out}")
    time.sleep(0.5)
    result = subprocess.run(
        [binary, "-namespace", "default", "-id", "sandbox-2", "-bundle", bundle2, "delete"],
        capture_output=True, env=env, timeout=30,
    )
    fields = parse_fields(result.stdout)
    state2 = os.path.join(work, "kata", "sandbox-2", "state.json")
    check("Delete cleans up after a killed daemon",
          result.returncode == 0 and get_varint(fields, 2) == 137 and not os.path.exists(state2),
          f"rc={result.returncode} stdout={result.stdout!r}")

    print(f"# {CHECKS[0]} checks, {len(FAILURES)} failures; topics seen: {sink.topics()}")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
