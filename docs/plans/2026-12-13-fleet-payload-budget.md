# Fleet payload budget: strategy and implementation contract

Design decision for [#42](https://github.com/LegionIO/lex-llm/issues/42) and
[#43](https://github.com/LegionIO/lex-llm/issues/43), prerequisites for
[#40](https://github.com/LegionIO/lex-llm/issues/40).

**Status: design only.** The APIs below are proposed, not implemented. This document
neither fixes #40 nor establishes the performance or runtime acceptance results below.

## Decision

Use **opt-in, byte-aware eviction of the oldest complete conversation turns**.
Protect system instructions, the first user turn, the latest turn, explicitly protected
messages, and every dependency of those messages. A turn containing a tool exchange is
indivisible. Never summarize, delete an attachment from a retained message, shorten text,
remove metadata, or remove individual tool results to make a request fit.

Measure the complete signed and encrypted AMQP body. The default policy ceiling is
**900,000 bytes**, including the token and envelope, not 900,000 bytes of conversation
JSON. The effective ceiling is the smaller of this setting and the transport's current
positive integer `max_payload_bytes`. The existing transport guard remains authoritative.

If protected content alone cannot fit, fail explicitly before publishing. There is no
lossless truncation solution for an oversized system prompt, required image, tool schema,
or latest turn. Do not increase the transport ceiling or silently route around the error.

### Alternatives

| Approach | Decision |
|---|---|
| Last N messages | Reject: message count does not bound bytes and can split exchanges. |
| Hidden summarization | Reject: adds inference, latency, cost, and nondeterministic semantic loss. |
| Token-aware window | Reject as the size oracle: tokens do not measure JSON, JWT, or encryption expansion. |
| Attachment-first deletion | Reject: an attachment can be the request's essential input. |
| Whole-turn byte fitting | Choose: explicit loss policy, actual wire measurement, no extra inference. |

Criticality is not derivable from position or text alone. Protecting the first turn helps
preserve the initial task, but cannot guarantee preservation of arbitrary unmarked
instructions later in the history. Opt-in means the caller accepts removal of unprotected
older turns. Callers requiring stronger preservation must supply protected message IDs or
leave truncation disabled. `cache_control` is a provider caching hint, not a retention mark.

## Current source boundaries

Source inspected on 2026-12-13:

- [`FleetRequest`](../../lib/legion/extensions/llm/transport/messages/fleet_request.rb)
  builds the v3 envelope and encodes, encrypts, validates, and publishes the body.
- [`Dispatcher.build_envelope`](https://github.com/LegionIO/legion-llm/blob/main/lib/legion/llm/fleet/dispatcher.rb)
  constructs invocation arguments and signs them before constructing `FleetRequest`.
- [`TokenIssuer`](https://github.com/LegionIO/legion-llm/blob/main/lib/legion/llm/fleet/token_issuer.rb)
  includes the entire invocation argument map and execution/context claims in its token
  input. `envelope[:params]` is not just `Canonical::Params`; it also contains messages,
  tools, and other callable arguments.
- [`Crypt::JWT.issue`](https://github.com/LegionIO/legion-crypt/blob/main/lib/legion/crypt/jwt.rb)
  encodes those claims. Its sanitizer removes reserved issuance fields, not request data;
  it does not replace `params` with a hash. The token therefore contributes another encoded
  copy of request content to the measured body.
- [`Transport::Message`](https://github.com/LegionIO/legion-transport/blob/main/lib/legion/transport/message.rb)
  validates the final encoded String's `bytesize` against
  `Legion::Settings[:transport][:max_payload_bytes]` and **raises** `PayloadTooLarge`.
- [`Cipher`](https://github.com/LegionIO/legion-crypt/blob/main/lib/legion/crypt/cipher.rb)
  currently returns a GCM/Base64 representation with the IV in transport headers.
  Plaintext length is consequently not the publish length.
- [`DefaultExchangeReply`](../../lib/legion/extensions/llm/fleet/default_exchange_reply.rb)
  applies the same encoded-body constraint to replies.

The old #41 description of a soft warning and `LEGION_MAX_FRAME_SIZE` is not the current
contract. No transport-limit increase or alternative limit source is part of this design.

## Ownership and placement

The policy owner is **`Legion::Extensions::Llm::Fleet::PayloadBudget` in shared `lex-llm`**.
It operates on canonical messages. It must not depend on `legion-llm`, a client dialect,
a provider name, a model catalog, or a tokenizer.

The dispatching caller owns unsigned envelope assembly, authentication, and correlation.
It invokes fitting before registering a response waiter or publishing. Each candidate is
signed independently after selecting its messages. Do not mutate an already signed
request in `FleetRequest#publish`, and do not put this transport-specific policy in
`Chat#complete`, where local provider execution would also be affected.

```mermaid
flowchart LR
  A[Canonical messages and fixed invocation arguments] --> B[Shared history selection]
  B --> C[Caller builds and signs candidate]
  C --> D[FleetRequest prepares exact body and headers]
  D --> E{Body fits?}
  E -->|No, removable turns remain| B
  E -->|Yes| F[Publish retained prepared request]
  E -->|Protected content too large| G[Explicit local failure]
```

The planner is read-only. It retains original message references and constructs selection
arrays and indexes; it does not deep-copy the entire conversation or mutate nested
canonical arrays, hashes, content blocks, metadata, or IDs. The request owner must hold a
stable snapshot for the duration of fitting. The prepared publication owns its encoded
String and matching headers independently of mutable caller objects.

## Atomic history units

1. Index messages once in their original order. Start a conversational turn at a user
   message and include the following assistant/tool sequence up to the next user turn.
   Treat leading non-user conversation messages as a separate prefix unit.
2. Recognize both canonical tool representations:
   - `Message.tool_calls[].id` paired with `Message.tool_call_id`;
   - `ContentBlock(type: :tool_use).id` paired with
     `ContentBlock(type: :tool_result).tool_use_id`.
   Content can be one block or an array. Inspect blocks irrespective of message role.
3. Join every call, all of its results, and its assistant continuation into one unit.
   Calls issued together remain together. Merge overlapping dependency spans, including
   intervening turns: a mixed user message containing a tool result must not sever a chain.
   Repeated tool rounds before a new user turn remain one complete turn.
4. A canonical tool call may already contain its terminal `result` or `error` with status
   `success` or `error`; do not require a duplicate standalone result for that form.
   An unresolved call is not an evictable completed unit. Protect its span through the
   current end of history, including any returned sibling results.
5. Preserve all system messages wherever they occur, the first user turn, the latest turn,
   and units containing caller-protected message IDs. Expand protection transitively over
   tool dependencies. Preserve original order and every field of retained messages.
6. Duplicate/ambiguous call IDs, orphan results, or inconsistent mixed representations must
   not be repaired by guessing or deleting evidence. For an oversized request, refuse
   truncation with a structured invalid-history reason. An already fitting request is
   unchanged and continues through its existing validation path.

A system message alone need not pin unrelated neighboring conversation; retain it as a
required message while evicting an otherwise independent old turn. If a dependency spans
that message, retain the complete dependency unit. Canonical system content passed outside
`messages` is fixed invocation content and is never eligible for removal.

`protected_message_ids` refers to IDs in this exact canonical request. Reject unknown or
ambiguous protected IDs before fitting; never silently ignore a protection request. No
new wire annotation or semantic-criticality classifier is introduced.

## Proposed API and configuration

All names in this section are new APIs, not claims about existing methods.

```ruby
selection = Legion::Extensions::Llm::Fleet::PayloadBudget.fit(
  messages: canonical_messages,
  max_payload_bytes: effective_ceiling,
  protected_message_ids: protected_message_ids,
  prepare_request: method(:prepare_signed_fleet_request)
)

selection.fetch(:prepared_request).publish
```

`fit` accepts kwargs and a trailing `**`. It returns a Hash containing:

- `status`: `:unchanged` or `:truncated`;
- `messages`: the original Array when unchanged, otherwise selected original references;
- `prepared_request`: the exact prepared `FleetRequest` selected by measurement;
- `original_encoded_bytes`, `encoded_bytes`, `limit_bytes`;
- `retained_units`, `evicted_units`, and `evicted_messages`.

`prepare_request.call(messages: candidate_messages)` constructs a fresh complete unsigned
envelope using the same fixed invocation fields, signs that candidate, constructs a
`FleetRequest`, and calls its proposed `prepare!` method. It returns that request. It must
not publish, register a waiter, contact a provider, or mutate the input. Exceptions from
signing or encoding propagate; they are not misclassified as oversize results.

`FleetRequest#prepare!` captures the exact encoded body and its corresponding headers and
publication properties without network I/O. `encoded_bytes` exposes the captured byte
count. Preparation must not invoke the size guard before the planner can measure oversized
candidates. Once prepared, body-affecting publication overrides are rejected. `publish`
still checks the retained body's size against the live transport limit and uses those
exact bytes and corresponding IV, content encoding, identity, and correlation headers.
It must not re-encode or issue a new token. Existing unprepared `publish` behavior remains
compatible; existing callers need not opt into preparation.

Add defaults to the existing shared extension `default_settings` owner:

```ruby
fleet: {
  payload_budget: {
    enabled: false,
    max_payload_bytes: 900_000
  }
}
```

Use the native settings helper for extension reads. Read and validate policy once per
request. Both policy and transport ceilings must be positive Integers. The caller computes
the effective minimum; the transport rechecks its live ceiling at publication. A concurrent
limit decrease can reject an already prepared request, never publish an oversized one.

When disabled, existing dispatch is unchanged. When enabled, fitting is automatic for
fleet requests only. Protected IDs are per-request API input, not a persistent global
setting. Do not add `max_messages`, a tokenizer budget, or a strategy plugin selector for
this single algorithm. Do not forward policy controls into provider invocation arguments.

## Exact fitting without broker I/O

Exact measurement requires serialization and encryption, **not publication**. There is no
reliable metadata-only byte estimate. Use the actual production encoder; do not duplicate
JSON, Base64, JWT, or cipher-size formulas in the planner.

1. Prepare the complete request once. If it fits, return that exact object unchanged.
2. Build the dependency/protection index only for oversized requests. Let `n` be the number
   of removable completed units, ordered oldest first.
3. Prepare the required-only candidate, removing all `n` removable units. If it does not
   fit, raise the oversize error with measured counts. Do not publish any candidate.
4. Keep the known fitting prepared object. Binary-search the number of oldest removable
   units to discard, retaining each newly measured fitting candidate. At most
   `ceil(log2(n + 1))` intermediate probes are needed between the full and required-only
   endpoints. Avoid measuring an endpoint twice.
5. Return the best fitting candidate found, with its exact prepared body. Discard the
   other prepared bodies/tokens. Reuse the original fixed routing, expiry, reply address,
   request identity, tools, schemas, media, and non-message arguments for every candidate.

Under a fixed encoding/signing profile, deleting whole message elements makes the current
uncompressed encoding monotonic in size; binary search then retains the largest admissible
recent suffix of removable units. Safety does **not** depend on assuming that an unmeasured
candidate fits: only an actually measured fitting object can be returned. If issuance
metadata changes size between probes, maximal retention is not guaranteed, but the returned
body still fits. A codec with non-monotonic compression requires revisiting the selection
algorithm rather than silently claiming optimal retention.

Multiple trial signing/encoding operations are intentional. Claiming both exact signed-wire
measurement and one signing operation for all candidates would be false with the current
issuer. There is one publication, not necessarily one signature. Bound probes, preserve
only the best fitting body plus the current probe, and account for signing/encryption in
the performance measurement. Never return `fit_unknown` as a successful dispatch.

## Failure, replies, and observability

An irreducible request raises a shared typed subtype of
`Legion::Transport::PayloadTooLarge`, carrying a reason, final encoded byte count, limit,
and protected/removable counts. Invalid protection/history is a distinct input error.
The dispatch caller surfaces either as a terminal local request failure, without publishing,
registering a waiter, tripping provider-health circuits, or retrying the same oversized
request across fleet workers. Existing outer exception handling must log or propagate it.
No synthetic successful response or silent empty-history fallback is permitted.

Replies need a separate rule, not conversation truncation. Keep the complete answer, tool
results, usage, and required canonical fields. If a reply exceeds the ceiling, publish a
bounded correlated failure envelope through the existing reply path instead of publishing
partial content as success. If even that error envelope fails the transport guard, surface
the publication failure; do not acknowledge delivery as successful. A response-path test
must cover that terminal failure and the waiting dispatcher's cleanup.

Record request ID, selected policy, before/after encoded bytes, limit, removal counts,
probe count, elapsed time, and outcome. Never log prompt content, image data, tokens, keys,
or serialized envelopes. Timing uses `::Process.clock_gettime(::Process::CLOCK_MONOTONIC)`.
No new provider telemetry or global conversation-store mutation is required.

## Implementation and release order

1. **Shared policy and preparation, lex-llm.** Add
   `lib/legion/extensions/llm/fleet/payload_budget.rb`, its pure history-unit indexing,
   typed failures, and their specs. Extend the existing
   `transport/messages/fleet_request.rb` with explicit preparation and exact-byte reuse.
   Add disabled defaults in the existing shared extension settings owner. Preserve the v3
   envelope and existing unprepared-publication contract; this design does not depend on
   #55 or a v4 fleet endpoint.
2. **Caller integration, legion-llm.** Update `fleet/dispatcher.rb` to separate unsigned
   assembly from per-candidate signing, call the shared policy, register the response waiter
   only after successful fitting, and publish the selected object. Keep authentication in
   `fleet/token_issuer.rb`; no shared-to-core dependency. Forward per-request protection
   explicitly. Classify local fitting failures outside provider-health/failover accounting.
3. **Oversized replies, lex-llm.** Update `fleet/provider_responder.rb` and the existing
   `fleet/default_exchange_reply.rb` path to report a bounded correlated error, preserving
   publish confirmation/failure semantics and never disguising output loss as success.
4. **Integrated acceptance.** Exercise the actual dispatcher, token validator, shared
   preparation/publication path, worker execution, and reply handling. Publish the shared
   gem before raising the consuming core dependency. A shared helper alone does not fix #40;
   the consumer integration and reply behavior are required for that claim.

No production broker, credential, daemon, or provider is needed for the design PR.
Implementation verification must use disposable/local fixtures, not modify live settings.

## Acceptance matrix for implementation

| Area | Required observable result |
|---|---|
| Already fitting request | Identical logical request, no history scan, one preparation and one publication. |
| Large full history | Oldest unprotected completed turns removed; selected final body is at or below the effective ceiling. |
| Early context | System instructions, first user turn, protected IDs, and transitive dependencies survive. |
| Tool chains | Message-level, block-level, mixed user/results, parallel calls, multiple rounds, and inline terminal results remain coherent. |
| Incomplete/ambiguous history | Unresolved spans protected; ambiguous/orphan structure cannot be silently repaired by truncation. |
| Required oversized content | Huge system text, tool schemas, latest media/text, or protected turns yield explicit local failure and zero publications. |
| Fidelity | Retained text, Unicode, escapes, media, cache controls, metadata, IDs, and caller-owned objects remain unchanged. |
| Authentication | Real token validation succeeds for selected content; changing that content invalidates the token. |
| Exact wire size | Identity and encrypted paths, multibyte/escaped text, envelope and token overhead, and exact boundary values use actual encoded bytes. |
| Preparation | Published bytes and all encoding/correlation headers match the measured candidate; no second encode/sign step. |
| Policy changes | Disabled behavior remains compatible; a lower live transport limit rejects safely at publication. |
| Local failures | No response waiter leak, provider execution, health penalty, or repeated fleet dispatch for irreducible input. |
| Oversized reply | Correlated failure, not truncated success; error-publication failure remains visible and waiter cleanup is exercised. |
| Concurrency | Concurrent calls cannot share a candidate, IV, selection, mutable settings snapshot, or protection index. |

Use real shared JSON/crypto/token code with ephemeral test keys and an isolated settings
root. A capturing local publish boundary can assert the exact bytes without RabbitMQ;
label that as in-process contract coverage, not live broker E2E evidence. Add a disposable
broker check for publish confirmations, correlated reply failures, and waiter cleanup
before claiming end-to-end #40 completion. Preserve existing regression/E2E assertions.

The **less-than-50-ms overhead is an unverified acceptance target**, not a guarantee.
Benchmark the complete fitter, including grouping, candidate serialization, signatures,
encryption, and allocations, for fitting requests and representative oversized histories
around the reported 2.8-MB body, with many short turns, fewer large turns, tool chains,
Unicode, and media. Record environment, sample sizes, p50/p95/max, probe counts, and peak
allocations. Compare against one ordinary request preparation. Do not hide expensive
probes behind a mocked encoder or claim a measured result from asymptotic complexity.
If the target is missed, optimize measured costs without weakening the retention, exact
measurement, authentication, or failure contracts.
