# Routing Rules

This is the primary gateway routing document. It covers fixed client-to-pool assignment, pool allocation modes, sticky affinity, load balancing, concurrency, risk score, and sticky metrics. Protocol parsing, conversion, discarded fields, and upstream passthrough parameters are documented in [protocol.en.md](protocol.en.md).

## Contents

- [Execution Order](#execution-order)
- [Fixed Pool Ownership](#fixed-pool-ownership)
- [Pool Allocation Modes](#pool-allocation-modes)
- [Candidate Filtering](#candidate-filtering)
- [Load Balancing](#load-balancing)
- [Sticky Affinity](#sticky-affinity)
- [Sticky Overflow And Concurrency](#sticky-overflow-and-concurrency)
- [Risk Score And Account State](#risk-score-and-account-state)
- [Rate Limits And Concurrency](#rate-limits-and-concurrency)
- [Metrics](#metrics)
- [Tuning Guidance](#tuning-guidance)

## Execution Order

```mermaid
flowchart TD
  A["Gateway receives request"] --> B["Authenticate API key / client profile"]
  B --> C["Protocol parser -> CanonicalRequest"]
  C --> D["Model catalog exposed -> upstream"]
  D --> E["Validate canonical request semantics"]
  E --> F["Use client profile pool_id"]
  F --> G{"pool allocation_mode"}
  G -->|"user_binding / session_binding"| H["standard identifier -> DB/Redis binding"]
  G -->|"shared"| I["Compute affinity key / read sticky target"]
  H --> J["Select bound account"]
  I --> K["Preferred sticky or load-balanced selection"]
  J --> L["Redis concurrency lease"]
  K --> L
  L --> M["Journal attempt and atomically admit global + account RPM"]
  M -->|"admitted and journal acknowledged"| N["Call Copilot provider"]
  M -->|"account rejection; shared or newly created binding"| G
  N --> O["Record usage / risk / sticky metrics"]
```

The routing hot path uses an in-memory snapshot sourced from PostgreSQL. The gateway loads pools, pool accounts, and active account bindings at startup, then refreshes every 30 seconds. Redis stores sticky maps, account-binding hot cache, concurrency leases, and other hot distributed state.

## Fixed Pool Ownership

Routing follows one deterministic ownership chain:

```text
API key -> enabled client profile -> one concrete pool -> one eligible account
```

Rules:

1. Every client profile has a required `pool_id`. API keys do not route until they resolve to an enabled profile with a concrete pool.
2. The assigned pool must exist and be active. An absent, disabled, or exhausted pool fails closed; the gateway never falls back to another pool.
3. Protocol and model catalog resolution do not select a pool. The same client stays in its assigned pool for Chat Completions, Responses, and Anthropic Messages requests.
4. Each account belongs to zero or one pool. PostgreSQL enforces this with a unique account membership constraint.
5. Account moves use the batch assignment API with `expected_pool_id`. The move is one transaction, stale membership aborts the full batch, and an active user/session binding blocks the move until released.
6. `RouteContext` carries the assigned `pool_id` and resolved model. The router only selects an account inside that pool.

## Pool Allocation Modes

| `allocation_mode` | Behavior |
| --- | --- |
| `shared` | Users share pool accounts; sticky affinity is a preference and may rebind under load or health changes |
| `user_binding` | A standard request `user_id` is bound to one account; while active, the account is exclusive to that binding |
| `session_binding` | A standard request `session_id` is bound to one account; while active, the account is exclusive to that binding |

For binding pools:

- `user_id` comes from OpenAI Chat/Responses `user`, Anthropic `metadata.user_id`, or Anthropic `metadata.user`; `X-GHCP-User` is a header fallback.
- `session_id` comes from request `session_id` / `session` or `metadata.session_id` / `metadata.session`; `X-GHCP-Session-ID` and `X-Claude-Code-Session-Id` are header fallbacks.
- Binding keys are `client_profile_id + pool_id + lower(trim(user_id))` and `client_profile_id + pool_id + lower(trim(session_id))` respectively.
- One user/session id can have only one active binding per client profile and pool.
- One account can be occupied by only one active binding at a time.
- First binding selects an unbound account ordered by low account `priority`, low `risk_score`, high pool membership `weight`, and low account `id`.
- Each hit refreshes `last_used_at` and `expires_at`; defaults are 7 idle days for `user_binding` and 5 idle minutes for `session_binding`; pool `binding_ttl_seconds` may override this.
- Binding pools use pool `binding_max_concurrency` as the effective concurrency limit, defaulting to 10, without changing the account's original `max_concurrency`.
- Admitted bindings are released by expiration or manual Dashboard `Release`; a newly created binding is rolled back if admission fails. A release or rollback leaves a 30-minute Redis tombstone for that binding ID, so a router refresh that read the binding before the release cannot write its reservation or user/session target back; such a refresh is discarded and retried on fresh state. If a refresh finds an account reserved by a binding that PostgreSQL no longer lists as active, it clears that reservation by the holder's own ID and retries once.
- If the bound account is unavailable or at concurrency limit, the request fails instead of rebinding.
- Shared pools avoid accounts occupied by active bindings.

## Candidate Filtering

All ordinary and required-account selections must pass these filters.

| Check | Current behavior |
| --- | --- |
| Pool status | Pool must exist and have empty or `active` status |
| Account status | Only `active` accounts are eligible |
| Seat status | Org/business/enterprise seats must be empty, `active`, or `assigned` |
| Reserved account | Active binding accounts are unavailable to shared pools; binding requests may use only their own required account |
| Process concurrency | `current_concurrency < effective_max_concurrency`; binding pools prefer pool `binding_max_concurrency`, otherwise account `max_concurrency`; non-positive values are treated as 1 |
| Exclusion set | Sticky overflow and concurrency rebinding may temporarily exclude the old account |
| Per-account model access | `require_fresh` profiles require current complete-version `available/passed` evidence for the resolved upstream model/API; missing, old, expired, failed, or mismatch evidence is rejected |

An empty candidate set enters gateway error mapping; see [operations.en.md](operations.en.md) for the client-facing status and internal routing reason mapping.

The model catalog controls the models exposed by the gateway. Schema 19 stores per-account discovery and probe evidence. A client profile explicitly selects `model_entitlement_policy=allow_unknown` or `require_fresh`. Strict requests capture one immutable allowlist from the latest fully completed evidence version; ordinary, sticky, required-account, Redis concurrency rebinding, RPM retry, and user/session binding create/restore all reuse it. An existing binding whose account is no longer eligible fails closed without creating a second binding. Evidence expiry is evaluated when the request plan is created. `allow_unknown` is the compatibility default and does not filter by evidence, so those pools should remain model-homogeneous.

## Load Balancing

`load_balance_strategy` is owned by the pool and applies to ordinary selection inside that assigned pool. User/session-binding first assignment uses its own deterministic ordering.

| Strategy | Ordering | Use case |
| --- | --- | --- |
| `risk_weighted` | Lower `risk_score`, lower current concurrency, higher membership `weight`, lower account `priority` | Default health-first routing |
| `least_concurrency` | Lower current concurrency, higher `weight`, lower `risk_score`, lower account `priority` | Similar account quality with immediate load spreading |
| `round_robin` | Rotate after sorting by account `priority` and `id` | Tests, probing, or low risk variance pools |

If a sticky target remains in the candidate set, the router selects it before strategy ordering. Sticky is therefore an eligible-account preference, not a bypass.

## Sticky Affinity

Sticky mappings are scoped by pool, model and the hashed affinity input. Under the current Redis protocol v2, the forward key is:

```text
ghcp:v2:e<epoch>:{sticky:<affinity_hash>}:forward:<pool_id>:<model> -> account_id
```

Successful requests write or refresh the target. Per-account reverse and expiry indexes support invalidation and pruning. These are versioned internal keys, not an operator API; legacy `sticky:*` keys belong to protocol v1 and must not be mixed into v2 recovery.

Sticky policy (`sticky_mode`):

| Policy | Behavior |
| --- | --- |
| `none` | Do not build an affinity key and do not use sticky routing |
| `soft` | Default; prefer sticky target but allow load-ratio overflow |
| `strict` | Prefer the same account; still cannot bypass account state, seat validity, or hard concurrency |

Affinity strategy (`affinity_strategy`):

| Strategy | Behavior |
| --- | --- |
| `session_then_prefix` | Default; use the first available session key, falling back to a prompt prefix hash |
| `prefix_only` | Ignore session keys and use a hash of the system prompt, first user context, and tool schema for prompt-cache affinity |

Session key order:

1. Client profile `sticky_session_header`
2. `X-Claude-Code-Session-Id`
3. `X-GHCP-Session-ID`
4. `X-Session-ID`
5. `X-Conversation-ID`
6. `X-Claude-Code-Agent-Id`
7. `X-Claude-Code-Parent-Agent-Id`
8. `X-GHCP-Workspace`
9. `X-GHCP-Project`
10. Body metadata keys `session_id`, `conversation_id`, and `user`

With `session_then_prefix`, a missing session key falls back to a prefix hash. `prefix_only` always uses the prefix hash and ignores session headers. The affinity key includes client profile, protocol, model, and session/prefix material; only hashes are stored. Valid `sticky_mode` values are `soft`, `strict`, and `none`; use `affinity_strategy=prefix_only` to request prefix affinity.

## Sticky Overflow And Concurrency

Concurrency has two layers: the router's process-local counter is a fast filter and ordering signal; the Redis lease is the hard gate across gateway instances. After selecting an account, the gateway reserves a lease in the current protocol/epoch account namespace (`ghcp:v2:e<epoch>:{acct:<account_id>}:concurrency` for v2). A capacity rejection means the account is full across instances; Redis errors instead fail closed as dependency failures.

In soft sticky mode, if the sticky target is eligible, the gateway checks load that existed before the current request:

```text
load_ratio = existing_concurrency_before_this_request / max_concurrency
```

When `load_ratio > max_sticky_load_ratio` and another candidate exists, the gateway releases the old account and overflows to another account. The default `max_sticky_load_ratio` is `0.85`. `strict` skips this ratio-based overflow only; it never exceeds `max_concurrency`.

If a required user/session binding account reaches its effective concurrency limit, the request fails and does not rebind.

## Risk Score And Account State

Risk score is account health. Higher means riskier. Candidate filtering accepts only `active` accounts, so `degraded`, `quarantined`, and `revoked` accounts do not receive requests.

Default deltas:

| Event | Delta |
| --- | --- |
| `auth_expired` / upstream 401 | `+20` |
| `permission_denied` / upstream 403 | `+20` |
| `rate_limited` / upstream 429 | `+10` |
| `upstream_5xx` | `+5` |
| `network_error` / `network_timeout` | `+3` |
| Other failures | `+5` |
| Successful request or probe | `-1`, floored at 0 |

Thresholds:

| Condition | Target state | Routing effect |
| --- | --- | --- |
| `risk_score >= 70` | `degraded` | Removed from candidates |
| `risk_score >= 90` | `quarantined` | Removed from candidates until recovery or manual handling |
| Recovery succeeds | `active` with reset risk | Re-enters candidates |

The state machine allows direct `active -> quarantined` isolation: when a single failure takes `risk_score` of an `active` account to the quarantine threshold (90) or above, it is quarantined without first passing through `degraded`. Otherwise a score between 70 and 89 moves it to `degraded`, and `degraded -> quarantined` happens once the score keeps rising.

## Rate Limits And Concurrency

After account selection and concurrency admission, the gateway atomically checks and consumes global and account RPM capacity in Redis. A rejected account does not consume global capacity. Global rate-limit rejections stop immediately. An account-level rejection may try another eligible account in the same immutable route plan, excluding previously rejected accounts; it never falls back to another pool or retries an upstream call. Existing user/session bindings fail closed on their bound account. A newly created binding can be rolled back only while no concurrent request has adopted it. Exhausting candidates returns the original rate-limit error; dependency failures return 503. Redis concurrency exhaustion and binding conflicts return 429 exactly like the local counter path, while Redis errors or unresolved reservation outcomes return 503. Stickiness-load avoidance is a soft preference: when every other candidate fails admission, the sticky account gets one final attempt (one extra admission round, never a repeated upstream call). Provider attempts remain journaled for dispatch ownership and usage persistence.

The proxy has no monetary or Token quotas. Billing and consumption limits are managed in GitHub. RPM protection remains enabled through `BUDGET_MAX_RPM_PER_ACCOUNT=60` and the 100-account aggregate cap `BUDGET_MAX_RPM_GLOBAL=6000`; set either value to `0` to disable that RPM check. RPM uses an atomic Redis sliding window: a full window returns 429 immediately without waiting in the gateway. Gateway refreshes Dashboard-saved RPM settings periodically, while environment values are startup defaults. A previously saved database RPM value continues to override the startup default. Retired quota settings are ignored and hidden from the Admin API and Dashboard.

Valid explicit client output limits remain unchanged, including `max_tokens`, Chat `max_completion_tokens`, and Responses `max_output_tokens`. Omitted limits retain provider behavior; the proxy does not impose a quota-derived output cap. Model context/output limits, protocol validation, and thinking `budget_tokens` remain model/request semantics, not consumption quotas.

Token usage, cache usage, reasoning tokens, and token type/count details remain available for monitoring and reconciliation. There are no Token reservations, settlements, refunds, compensation workers, or daily-quota reconstruction during Redis recovery. Request journals, usage outbox/ledger writes, and rollups remain; removing quotas does not eliminate all per-request database work.

Redis dataset recovery/cutover remains an operator-controlled maintenance operation: drain writers and observe the RPM/lease safety window before reopening traffic. The coordinator rebuilds binding state from active PostgreSQL bindings, skipping any binding whose release tombstone is already in Redis so a release that lands mid-rebuild is not undone, but does not automatically wait for that quiet window or reconstruct daily Token counters.

Dispatch ownership has a one-minute PostgreSQL lease, renewed every 20 seconds while a request is active. A valid lease prevents stale-attempt reconciliation from ending a long stream; ownership loss cancels upstream work and surfaces an explicit failure without penalizing the account. Binding adoption and dispatch commit together. Bound dispatch adds three PostgreSQL round trips relative to unbound dispatch; lease maintenance adds one update per 20 seconds per active attempt. Protocol-v2 affinity writes prune expired reverse-index entries and preserve the TTL of remaining live entries.

The router itself does not read usage ledgers; it handles the assigned pool, account status, seats, reserved bindings, and concurrency.

## Metrics

Basic request, token, and account metrics are always available. Detailed sticky metrics require `advanced_metrics_enabled=true`.

| Metric | Meaning | Key labels |
| --- | --- | --- |
| `ghcp_sticky_hits_total` | Sticky target reused | `model`, `pool` |
| `ghcp_sticky_rebinds_total` | Sticky target missing, unavailable, full, or moved | `model`, `pool` |
| `ghcp_sticky_overflows_total` | Sticky target moved due to high load ratio | `model`, `pool` |

## Tuning Guidance

- Long-lived coding-client sessions should use `soft` sticky with a stable session ID; use `strict` only when stronger affinity is worth lower flexibility.
- Batch and short requests usually work well with `soft + risk_weighted`.
- Use `user_binding` when accounts must be exclusive per user and `session_binding` when short-lived sessions need exclusive accounts; keep `user_id` / `session_id` stable and low-cardinality for the intended scope.
- Avoid very low risk thresholds for small pools, or transient errors can exhaust capacity.
- Tune after observing `no_available_accounts`, sticky hit/rebind/overflow, 429, 401/403, account state changes, and success rate.