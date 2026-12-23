# Yakuza security core

Code written in [Rattle](https://github.com/anthropics/rattle) and checked against its contracts.
Rattle is a research preview that its authors say is not for production use; see the threat model.

| Crate | What it does |
|---|---|
| `verdict/` | Decides whether the guest agent may run a request, and reads the policy. Deny by default. |
| `verdictd/` | Serves that decision on a local socket. |

The guest agent calls it when built with `YAKUZA_VERDICT=yes` (cargo feature `yakuza-verdict`); the
default build is unchanged upstream Kata. A gated agent asks before every `AgentService` request and
runs it only on an allowing answer, so without a running `verdictd` at `/run/yakuza/verdictd.sock` it
denies everything. The guest image does not start the server yet. CI runs the agent's tests with
the gate compiled in (`.github/workflows/yakuza-agent-gate.yaml`).

## Run the server

```sh
verdictd <policy-file> <socket>
```

The policy file lists the allowed methods, one decimal number to a line: a method's number is its
position, from 0, among the `rpc` lines of `service AgentService` in
`src/libs/protocols/protos/agent.proto`. Lines may also be empty or start with `#`. The server does
not start on a file it can't read whole.

A client connects, sends three bytes (the version, 1, then the method's number, most significant
byte first), shuts down its writing half and reads one byte. It may run the request only if that
byte is 1 and the connection then ends. Everything else, a missing server included, is a denial.

Put the socket in a directory that only the server and its client can enter. The server answers one
connection at a time, and a peer can hold it for a few seconds at most. If anything already exists
at the socket path, live or stale, the server refuses to start rather than probe or replace it;
remove a stale socket file by hand before restarting.

## What is proved

`verdict/specs/Lib.antt` and the contracts in `verdict/src/lib.rt` are the claim: `decide` returns
`Allow` only for a well-formed version 1 frame that names one of the agent's methods and that the
policy lists, never panics, and terminates. An empty policy denies everything. `policy` reads the
file exactly as the specification says, and `answer` replies 1 only to `Allow`.

`verdictd/` is not proved: it is the I/O around those functions, written in Rattle's Rust dialect,
and only its tests say what it does.

This is a library proof. It becomes a claim about an executable only when a binary that uses it gets
a verdict, and it does not cover how a caller reads the frame or acts on the answer.

## Build

```sh
toolchain/fetch-rattle.sh          # the pinned Rattle source, into .rattle
bazel build //verdict:verdict //verdictd:verdictd  # builds and checks every proof
bazel test //verdict:verdict_test //verdictd:verdictd_test
toolchain/check-methods.sh         # the method count still matches agent.proto
```

CI runs the same build, proofs and tests on the self-hosted pool, whose image holds the compiler.
A pull request from a fork never runs there, so `Yakuza CI` refuses a fork that changes `src/yakuza` or
`agent.proto`; a maintainer brings such a change in on a branch of this repository.

With a compiler already on the host, `toolchain/use-rattle.sh /path/to/rattle` writes `local/` and
`user.bazelrc`; pass the latter with `--bazelrc="$PWD/user.bazelrc"`.

The compiler and what it builds need an x86-64-v3 processor (AVX2). On a host without it, put a
`user.bazelrc` here that points `--@rattle//bazel:rattle` at a wrapper running a compiler of the same
commit under `qemu-x86_64 -cpu max`, pass it explicitly with `--bazelrc="$PWD/user.bazelrc"` on
direct `bazel` invocations (`toolchain/test-under-qemu.sh` passes it itself when present), and run
the tests with `toolchain/test-under-qemu.sh verdict verdict_test` (and the same for `verdictd`).
`.bazelrc` deliberately does not auto-import it and it is deliberately not gitignored: an
auto-loaded, invisible rc file planted by an extracted archive would otherwise redirect the
compiler on the next `bazel` run, exactly as a planted `.rattle` could.
