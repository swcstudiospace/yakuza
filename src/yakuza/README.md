# Yakuza security core

Code written in [Rattle](https://github.com/anthropics/rattle) and checked against its contracts.
Rattle is a research preview that its authors say is not for production use; see the threat model.

| Crate | What it does |
|---|---|
| `verdict/` | Decides whether the guest agent may run a request. Deny by default. |

Nothing calls it yet: the runtime and agent are unchanged upstream Kata.

## What is proved

`verdict/specs/Lib.antt` and the contracts in `verdict/src/lib.rt` are the claim: `decide` returns
`Allow` only for a well-formed version 1 frame that names one of the agent's methods and that the
policy lists, never panics, and terminates. An empty policy denies everything.

This is a library proof. It becomes a claim about an executable only when a binary that uses it gets
a verdict, and it does not cover how a caller reads the frame or acts on the answer.

## Build

```sh
toolchain/fetch-rattle.sh          # the pinned Rattle source, into .rattle
bazel build //verdict:verdict      # builds and checks every proof
bazel test //verdict:verdict_test  # runs the tests
toolchain/check-methods.sh         # the method count still matches agent.proto
```

The compiler and what it builds need an x86-64-v3 processor (AVX2). On a host without it, put a
`user.bazelrc` here that points `--@rattle//bazel:rattle` at a wrapper running a compiler of the same
commit under `qemu-x86_64 -cpu max`, and run the tests with
`toolchain/test-under-qemu.sh verdict verdict_test`.
