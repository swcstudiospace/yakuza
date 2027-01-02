# `policyd` protocol

`policyd` is the Yakuza guest agent's policy helper. It holds the Rego engine
(`kata-agent-policy`) and the deploy-admission check (`yakuza-deploy`), and answers over an
inherited stream. It is ordinary Rust, like the ICP canister.

```sh
policyd <policy-file> [--owner <owner-file>] [--fd <n>]
```

- `<policy-file>` is the Rego policy to load at startup. A missing or invalid file aborts startup:
  the helper writes nothing and exits non-zero.
- `--owner` names the owner file. The default is `/etc/yakuza/admission/owner`; the file is read
  once at startup. Its format is one line, `<authority hex64> <public key hex64>`, with a trailing
  newline allowed. If it is missing or not a good owner, the helper still serves policy
  evaluation, but every `admit` is refused.
- Without `--fd`, requests are read from standard input and responses written to standard output.
- With `--fd <n>`, the helper duplicates the inherited bidirectional socket-pair descriptor `n`
  once for reading and once for writing. Every other argument is as above.

The agent starts the helper with the endpoint already open (no path any other process could bind
or replace). One request is read and answered before the next is read. The agent must treat a
missing, truncated or malformed answer as a denial and drop the channel, exactly as it does for
`verdictd`.

## Framing

Each frame is four bytes of big-endian unsigned length `N`, followed by `N` bytes of UTF-8 JSON.
`1 <= N <= 4194304` (4 MiB). The payload must be exactly one JSON object: its first byte is `{`
and its last byte is `}`, with no padding or extra bytes.

A clean end of stream at a frame boundary ends the session with success (`policyd` exits 0). Any
other transport or frame fault — a truncated header or body, a zero-length or oversize frame,
invalid UTF-8 or JSON, extra bytes inside a frame — is refused. When the helper can still write,
it sends one error response (with request id `0` if no id could be read) and then exits non-zero.

## Request envelope

```json
{"version":1,"id":1,"kind":"evaluate","request":{"method":"RemoveContainerRequest","input":{}}}
```

- `version` must be `1`.
- `id` is an unsigned 64-bit integer assigned by the client. Request ids start at `1`, are
  strictly increasing, and are never reused. Id `0`, a duplicate or a lower id is refused, and the
  session ends with an error.
- `kind` is `"evaluate"`, `"commit"` or `"admit"`. Every other kind, including `"set_policy"`, is
  refused by name without touching policy, admission or pending state; the session continues.
- `request` is the kind's argument object. Unknown top-level or argument fields are refused.
- A wrong `version` or unknown top-level field receives one error response and ends the session
  with an error. A malformed argument object for a known kind receives one error response and ends
  the session with an error.

## Response envelope

```json
{"version":1,"id":1,"ok":true,"result":{"allowed":true,"prints":""}}
{"version":1,"id":1,"ok":false,"error":"unknown request kind: set_policy"}
```

The response carries the request's `id` and version `1`. `ok: true` carries `result`; `ok: false`
carries `error`. There is no response with both or neither.

## `evaluate`

```json
{"version":1,"id":1,"kind":"evaluate",
 "request":{"method":"RemoveContainerRequest","input":{}}}
```

`method` is the policy endpoint name, the same request-type name the Rust agent passes to
`kata-agent-policy` (e.g. `CreateContainerRequest`, `AddSwapRequest`). It must be 1 to 128 ASCII
letters, digits or `_`. `input` is the JSON serialization of the request, passed to the policy as
its input. The shipped policy is `src/yakuza/policy/agent-policy.rego`.

`SetPolicyRequest` is refused by name; `SetPolicy` does not exist in `policyd`, and there is no
way to replace the policy that startup loaded.

Success response:

```json
{"version":1,"id":1,"ok":true,"result":{"allowed":true,"prints":""}}
```

`allowed` is the policy decision and `prints` its `print()` text. A policy evaluation that fails
(for example, an endpoint the policy does not define) is refused with `ok: false`.

Four methods are stateful: `CreateContainerRequest`, `CreateSandboxRequest`,
`ExecProcessRequest`, `RemoveContainerRequest`. If one is allowed, its unapplied policy state
change is held as the pending decision for this request id. Any later `evaluate` supersedes it
(the uncommitted change is discarded). `admit` does not touch it. This mirrors the Rust agent's
policy-state lock: the agent must not begin another `evaluate` between a stateful `evaluate` and
its `commit`. A non-stateful policy that requests a state change aborts the helper through
`kata-agent-policy`, which fails closed.

## `commit`

```json
{"version":1,"id":2,"kind":"commit",
 "request":{"evaluate_id":1,"method":"RemoveContainerRequest"}}
```

Sent only after the agent reports that the stateful request succeeded. `evaluate_id` must be the
id of the pending `evaluate`, and `method` must match that evaluation's method. Unknown ids and
changed ids or methods are refused with `ok: false`; the pending decision is kept so that a
matching commit can still apply it. A valid commit applies the held state change and clears the
pending decision. A commit with no pending decision (including after a denied stateful
`evaluate`) is refused. Success response has `"result":{}`.

## `admit`

```json
{"version":1,"id":3,"kind":"admit",
 "request":{"sandbox_id":"sb1","container_id":"c1",
            "annotations":{"io.katacontainers.yakuza.deploy":"...","io.katacontainers.yakuza.guest-grant":"..."}}}
```

Checks CreateContainer deploy admission. The helper verifies the owner's ed25519 signature over
`yakuza_deploy::guest_grant(authority, deploy.id())` from the `yakuza.deploy.grant` annotation,
then `Deploy::covers(sandbox_id, container_id, annotations)`, then that the container belongs to
the deploy of the first container admitted for this helper (one sandbox runs one deploy). Any
error refuses: a missing field, a missing annotation, a bad or missing owner, a wrong signature,
an image not named by the deploy, or a second deploy. Success response has `"result":{}`.

`admit` never changes the policy or the pending policy decision, and unknown kinds or `set_policy`
never change admission state.
