# Protocol

This is the single reference for protocol conversion: how the three client-facing endpoints are parsed, which fields are retained, normalized, rejected, or passed through, what the internal canonical DTOs contain, and how the Copilot provider rebuilds a GitHub Copilot upstream Chat Completions, Responses, or Anthropic Messages request. Routing, account selection, sticky affinity, user binding, concurrency, and risk rules are documented in [routing.en.md](routing.en.md).

## Contents

- [Data Flow Boundary](#data-flow-boundary)
- [Upstream API Selection](#upstream-api-selection)
- [Same-Protocol Semantics And Compatibility Flags](#same-protocol-semantics-and-compatibility-flags)
- [Cross-Protocol Semantic Gates](#cross-protocol-semantic-gates)
- [Reasoning Parameter Policy](#reasoning-parameter-policy)
- [Client Protocol Fields](#client-protocol-fields)
- [Canonical Layer Fields](#canonical-layer-fields)
- [GitHub Copilot Upstream Request](#github-copilot-upstream-request)
- [Response Adaptation](#response-adaptation)
- [Loss And Distortion Notes](#loss-and-distortion-notes)

## Data Flow Boundary

The gateway does not forward client requests to Copilot as-is. Each request is parsed into an internal DTO, then rebuilt by the Copilot provider according to the upstream API selected by the model catalog.

```mermaid
flowchart LR
  C["Client"] --> E["/v1/chat/completions\n/v1/responses\n/v1/messages"]
  E --> P["protocol parser"]
  P --> R["CanonicalRequest"]
  R --> M["model catalog\nresolve upstream model/API"]
  M --> U["GitHub Copilot\n/chat/completions, /v1/responses, or /v1/messages"]
  U --> O["client protocol response"]
```

Client headers are not forwarded verbatim to Copilot. The provider generates upstream headers itself, including the account bearer token, editor/user-agent metadata, and GitHub API version. `X-GHCP-*`, session, and workspace headers are routing inputs; see [routing.en.md](routing.en.md). Native Messages reads typed `Anthropic-Version` and `Anthropic-Beta` values. Allowlisted beta tokens are forwarded; unknown beta tokens join the request's sampled dropped-field diagnostic without recording token values. Arbitrary client headers never cross the provider boundary, and filtering an optional beta does not relax canonical request or tool validation.

## Upstream API Selection

The model catalog maps the client-visible exposed model to an upstream model and may select `upstream_api`.

| Priority | Rule | Notes |
| --- | --- | --- |
| 1 | Explicit `upstream_api` | `responses`, `chat_completions`, `anthropic_messages`, and compatible aliases; highest priority |
| 2 | Explicit or cached `vendor` | `OpenAI` / `Azure OpenAI` normalize to OpenAI and use upstream Responses; Anthropic uses upstream Messages; Google, Microsoft, and xAI use upstream Chat Completions |
| 3 | Infer vendor from `upstream` / `name` / `exposed` | `gpt*`, `gpt-*`, and OpenAI o-series infer OpenAI; `gemini*` infers Google; `claude*`, `opus*`, `haiku*`, and `sonnet*` infer Anthropic; `MAI*` infers Microsoft; `grok*` / `xai*` infer xAI |
| 4 | No inference | Leave empty; the provider follows the downstream endpoint: `/v1/responses` uses Responses, other endpoints use Chat Completions |

Model resolution is gateway-wide and checks the upstream ID and display name as well as the exposed alias. It does not grant an account model access. `require_fresh` profiles additionally require current per-account model/API evidence; `allow_unknown` retains permissive routing, so operators must keep such pools consistent. See [Candidate Filtering](routing.en.md#candidate-filtering).

### Claude Code Custom Model Names

Claude Code can send its own `model` names in Anthropic Messages requests. The adaptation point is the model catalog, not the Copilot provider: configure the name Claude Code sends as `exposed`, and configure the real model ID returned by GitHub Copilot `/models` as `upstream`.

Example:

```json
[
  {
    "exposed": "sonnet",
    "upstream": "claude-sonnet-4-20250514",
    "vendor": "Anthropic",
    "upstream_api": "anthropic_messages",
    "enabled": true
  },
  {
    "exposed": "opus",
    "upstream": "claude-opus-4-20250514",
    "vendor": "Anthropic",
    "upstream_api": "anthropic_messages",
    "enabled": true
  }
]
```

In the Dashboard, open Models, click `Refresh from Copilot` to load the real models, then change `Exposed Model ID` to the name Claude Code should use. After saving, a Claude Code request with `model=sonnet` is mapped to `claude-sonnet-4-20250514` before it reaches Copilot.

On the Claude Code side, the model can be set with `/model <alias|name>`, the startup flag `claude --model <alias|name>`, the environment variable `ANTHROPIC_MODEL=<alias|name>`, or the `model` field in `~/.claude/settings.json` / `.claude/settings.json`. Claude Code often sends aliases rather than full Anthropic model IDs; in this gateway, those aliases should be configured as `exposed` model names.

| Claude Code model name | Recommended `model_catalog_json.exposed` | `model_catalog_json.upstream` should be | Notes |
| --- | --- | --- | --- |
| `sonnet` | `sonnet` | The Sonnet model ID returned by Copilot `/models`, for example `claude-sonnet-4-20250514` | Common daily-coding alias; the model catalog resolves it before the provider call |
| `sonnet[1m]` | `sonnet[1m]` | A Sonnet upstream that supports 1M context; if there is no separate 1M ID, map it to the same Sonnet ID first | Claude Code uses this name behind LLM gateways to request 1M context; actual support depends on the model capabilities Copilot exposes |
| `opus` | `opus` | The Opus model ID returned by Copilot `/models` | Complex reasoning alias |
| `opus[1m]` | `opus[1m]` | An Opus upstream that supports 1M context; if there is no separate 1M ID, map it to the same Opus ID first | Configure explicitly so the catalog does not reject the request |
| `haiku` | `haiku` | The Haiku model ID returned by Copilot `/models` | Low-latency/simple-task alias |
| `fable` | `fable` | The Fable model ID returned by Copilot `/models` | Configure only when the Copilot account can see a Fable-family model |
| `best` | `best` | Prefer Fable; map to Opus when Fable is unavailable | Claude Code's meaning is “Fable when available, otherwise latest Opus”; the gateway does not infer that automatically, so choose based on your account's visible models |
| Full model IDs, for example `claude-sonnet-5`, `claude-opus-4-8`, `claude-haiku-4-5` | The exact full ID the client sends | The matching real ID from Copilot `/models` | If Claude Code is pinned to a full model name, use that full name as `exposed`; if Copilot returns the same ID, `upstream` can be identical |
| Custom picker values, for example `my-gateway/claude-opus-4-8` | The exact custom string | The real model ID to send to Copilot | Applies to `ANTHROPIC_CUSTOM_MODEL_OPTION`; `exposed` must exactly match the string Claude Code sends |

Claude Code `2.1.238` recognizes `claude-opus-4-8` as adaptive-thinking capable, while the Copilot catalog for the verified account exposes `claude-opus-4.8`. Configure the deliberate client/upstream alias as follows:

```json
{"exposed":"claude-opus-4-8","upstream":"claude-opus-4.8","vendor":"Anthropic","upstream_api":"anthropic_messages","enabled":true}
```

Set Claude Code's `model`, `ANTHROPIC_MODEL`, and, when an Opus default is needed, `ANTHROPIC_DEFAULT_OPUS_MODEL` to `claude-opus-4-8`. CC Switch's Claude provider maps its `model` and `opusModel` fields to those environment variables, so both fields should use the exposed hyphenated ID. Its `reasoningEffort` field belongs to Codex providers and does not enable Claude effort. After Claude Code recognizes the model ID as effort-capable, select the level in Claude Code or pass `--effort medium`; an isolated `settings.json` value of `effortLevel:"medium"` was ignored by Claude Code `2.1.238`, which sent its default `high` instead.

With `--effort medium`, Claude Code `2.1.238` sends `thinking.type=adaptive`, `thinking.display=omitted`, `output_config.effort=medium`, and the `mid-conversation-system-2026-04-07` and `effort-2025-11-24` beta tokens. This exact request was accepted by Copilot for upstream `claude-opus-4.8`. The dotted client ID `claude-opus-4.8` and the current custom Sonnet `claude-sonnet-4.6` instead use fixed manual thinking and do not expose adjustable effort in Claude Code.

The authoritative source for `upstream` is the Dashboard Models page after `Refresh from Copilot`, not the examples above. Different accounts, seats, regions, or Copilot backend versions may expose different IDs. Anthropic vendor inference defaults to native Messages after live text, stream, tool-loop, conversion, and cancellation validation. Set `upstream_api="chat_completions"` explicitly to roll back one model.

## Same-Protocol Semantics And Compatibility Flags

“Same protocol” means typed semantic preservation, not byte forwarding. The gateway still parses and validates the body, maps the model, selects an account, enforces RPM and concurrency, generates authentication/security headers, normalizes usage, and validates stream termination.

| Path | Preserved in the same-protocol path | Deliberately normalized |
| --- | --- | --- |
| Responses to Responses | Structured `instructions`; ordered message/reasoning/function/custom/tool-search input and output items; item/call IDs, status, namespace, `previous_response_id`; response/item IDs and indexes in SSE; completed/incomplete/failed semantics | Model ID, auth and Copilot headers, overlong call IDs, the encrypted-reasoning include compatibility fallback, and provider-unsupported tool rejection |
| Messages to Messages | Ordered system/message blocks; text, image, tool use/result, `is_error`, thinking/signature, redacted thinking, cache breakpoints; native stop reason and usage; strict `message_stop` completion | Model ID, auth headers, beta allowlist, thinking/tool-choice conflict handling, and unsupported cache-control subfields |

The gateway preserves and forwards `previous_response_id`, but Copilot may reject stateful continuation. Responses tool loops should send explicit ordered `function_call` and `function_call_output` input items when that occurs.

The following PostgreSQL-backed feature flags are editable in Dashboard. They default to enabled, including when an older store has no row or a transient flag read fails; migration `015_copilot_compatibility_flags.sql` seeds explicit `true` values. Gateway caches reads for up to 60 seconds.

| Feature flag | Effect when enabled |
| --- | --- |
| `copilot_compat_anthropic_beta_enabled` | Applies the verified Copilot beta allowlist, including thinking, effort, and tool-streaming betas; the complete list lives with the direction policy |
| `copilot_compat_thinking_tool_choice_enabled` | Changes a forced native Messages tool choice to `auto` when thinking is enabled (`thinking.type` other than `disabled`) |
| `copilot_compat_cache_control_enabled` | Preserves an ephemeral cache breakpoint while removing unsupported subfields |
| `copilot_compat_vision_header_enabled` | Adds `Copilot-Vision-Request: true` when typed request content contains an image |

Changing a model catalog override back to `chat_completions` rolls native Messages back without a restart or schema rollback. Disabling an individual compatibility flag affects new requests after the feature-flag cache refresh.

## Cross-Protocol Semantic Gates

After model-catalog resolution, every non-native path must match one of the six explicit conversion policies below. The direction policies and Copilot Anthropic beta allowlist are owned together by `internal/protocol/request_policy.go`; parser-local field lists remain the wire schemas for their respective envelopes. Common text, image, function-tool, usage, and supported terminal semantics remain projectable. Ordinary clients prioritize a successful response: unknown optional fields in recognized request envelopes and known parameters that the target cannot represent are removed before provider dispatch. Open business objects such as JSON Schema, tool input/output, and metadata are not recursively filtered. Content discriminators, roles, required fields and types, tool lifecycle, identity, and terminal semantics that cannot be projected safely remain fail-closed.

| Direction | Main projection and identity boundary |
| --- | --- |
| Chat to Responses | Messages, images, function tools/results and reasoning text; Responses item IDs and lifecycle are synthesized |
| Chat to Messages | Messages, images and function tools/results; plain-text system/developer messages become top-level `system`, Anthropic blocks/lifecycle are synthesized |
| Responses to Chat | Message/text/image and function call/output items; Responses item/lifecycle identity is not preserved |
| Responses to Messages | Common content/tools plus the explicitly authorized signed-thinking bridge described below; unrelated Responses reasoning is not interchangeable with Anthropic thinking |
| Messages to Chat | Common text/image/tool content; Anthropic block/lifecycle identity is not preserved |
| Messages to Responses | Common text/image/tool content; native signed thinking does not gain the reverse direction's bridge authorization |

Request normalization and response validation are different contracts. Optional request thinking/cache metadata may be removed as listed under [Client Protocol Fields](#client-protocol-fields), while non-projectable response blocks or terminal semantics still fail closed. In particular, unsigned Chat reasoning is omitted when serving Messages; it is not synthesized into an Anthropic thinking block.

Request-side fidelity rules (enforced before routing and provider dispatch):

- Numbers keep their literal digits. Integers beyond 2^53 in tool schemas, replayed tool-call arguments, and tool input are forwarded unchanged on every route; only token limits and thinking budgets are read as numbers.
- Top-level field names match exactly. A key that differs from a known field only by case (for example `STREAM`) is an unknown field: it is removed, listed in the normalized-field diagnostic, and never overrides the exact field.
- A body above the configured limit always returns `413`, whether the limit is reached before or after the first JSON value; only real trailing JSON returns `400 trailing_json`.
- Messages upstream needs `tool_use.input` to be a JSON object. Replayed tool-call arguments that are not an object (invalid JSON, `null`, array, string, number; empty means `{}`) return `400` instead of being rewritten, and a Chat/Responses upstream tool call with such arguments served to a Messages client is a `502` protocol error. Chat and Responses targets carry arguments as a string and are not checked.
- A string Chat `stop` reaches Messages `stop_sequences` as a one-element array. Anything that is not a string or an array of strings, and a scalar `stop_sequences` from a Messages client, returns `400`.
- A named tool choice is accepted from Chat (`function.name`), Responses (`type:"function"` with a top-level `name`), and Messages (`tool`). A forced choice becomes `auto` on native Messages only when `thinking.type` is not `disabled`.
- On Responses to Chat/Messages routes every `function_call_output` must follow a `function_call` with the same `call_id` in the same request, and an array output may contain only text parts; an orphan output or an image/file part returns `400` with the JSON path. Native Responses routes, including `previous_response_id`, are unchanged.
- Chat to Responses maps `response_format` `text`, `json_object` and `json_schema` (`name`, `description`, `schema`, `strict`) to `text.format`; other shapes return `400`. The gateway consumes `stream_options.include_usage` instead of forwarding it; other `stream_options` keys are removed and listed in the diagnostic.
- Messages upstream cannot enforce structured output. A strict `json_schema` (`response_format.json_schema.strict` from Chat, `text.format.strict` from Responses) returns `400` with `strict_json_schema_not_representable` before dispatch; other `response_format`/`text` shapes are still removed and listed in the diagnostic.

The request validator runs before routing, RPM admission, or provider dispatch and returns `400 invalid_request_error`. The non-streaming response validator runs after typed upstream parsing but before client serialization; an incompatibility returns `502` and does not record durable success. The streaming validator runs before each canonical event reaches the downstream SSE writer; an incompatibility emits the endpoint's stream error shape and leaves the provider attempt as `outcome_unknown`.

Parser errors and semantic-gate errors include the conversion direction, JSON path, and stable reason. Unknown optional envelope fields are removed in place and accumulated as paths on the non-serialized canonical request, so they cannot leak through raw maps. Unknown union discriminators, roles, missing required fields, and invalid core types remain rejected. When at least one field or beta token is dropped, the gateway uses the normal `logging.success_sample_rate` / `GATEWAY_SUCCESS_LOG_SAMPLE_RATE` and the same server-request-ID sampling decision as the success access log. A selected request emits one `protocol_request_status` warning with status `normalized`, source, target, route, aggregate counts, and at most 16 deduplicated paths of at most 160 runes. Sensitive path components are replaced by a redaction marker; field values, beta tokens, request bodies, and credentials are never logged. Requests with no drops never enter this sampling path.

## Reasoning Parameter Policy

After model-catalog resolution, the gateway looks up an immutable embedded conversion profile by the exact `(upstream_model, upstream_api)` pair. [GitHub's supported-models page](https://docs.github.com/en/copilot/reference/ai-models/supported-models) is the authority for current Copilot model membership, release status, and advertised configurable reasoning. The dynamic Copilot `/models` result and `model_catalog_json` remain the authority for account availability and exact upstream IDs/APIs; [the client compatibility matrix](../compatibility/matrix.json) remains the authority for client/version contracts. The conversion matrix embedded in the source code neither exposes a model nor grants a client capability.

Request-side generation controls are normalized only when that exact conversion profile declares a verified target wire parameter and legal levels. For Messages -> OpenAI, explicit `output_config.effort` wins; `adaptive` requests `xhigh`, while manual budgets request `low` below 4,000, `medium` below 16,000, otherwise `high`. The requested level is retained when legal, otherwise raised to the nearest supported level, or capped at the model's highest level when the request exceeds it. Thus `max` becomes `xhigh` for GPT-5.5 but remains `max` for GPT-5.6. `thinking:disabled` injects no reasoning control. A Responses profile writes `reasoning.effort`; a Chat profile may write `reasoning_effort`. With no exact profile, the gateway injects neither. The source `thinking` and `output_config` fields are still removed and diagnosed before OpenAI serialization.

Only a downstream `/v1/responses` request resolved to an Anthropic Messages upstream can activate the adaptive-thinking bridge, and only when the exact profile declares `adaptive_by_default`. Sonnet 5 and the temporary reference-backed Opus 5 profile currently meet those conditions; native `/v1/messages` and Messages -> Responses never activate it. A first authorized request projects `thinking.type=adaptive`; explicit Responses effort is clamped to the model's declared Anthropic effort levels, and `temperature`/`top_p` are removed because Anthropic does not accept those sampling controls with thinking. A tool-result continuation enables adaptive thinking only when the matching signed thinking history was restored; without that history the route-local policy sends `thinking.type=disabled` rather than constructing an invalid interleaved-thinking turn. Only the current turn (the messages after the last real user message) decides this, so a finished unsigned tool turn earlier in the history does not disable thinking for a new user request. A replayed bridge reasoning item attaches to the first function call of its own assistant turn (consecutive reasoning and assistant message items), including when assistant text sits between them, and consecutive thinking blocks keep their original order; this does not widen which requests may restore signed thinking. Native `disabled` is accepted only when the exact Messages profile declares it.

Use the conversion matrix from the deployed source revision for the exact model list, allowed thinking/display/effort values, and evidence provenance. Catalog membership alone creates neither an active conversion profile nor routing eligibility. Reference-backed profiles must not be presented as direct Copilot probe evidence. In particular, Opus 5 currently shares Sonnet 5's reference configuration; its direct-API combination restrictions cannot be expressed by the independent-field schema and are not claimed as verified Copilot behavior.

The mapping above preserves generation-depth intent, not protocol identity. `display:"summarized"` is not converted to a Responses summary option because the verified gateway contract advertises `supports_reasoning_summary_parameter:false`. Other directions remain protocol-native unless separately capability-gated; the gateway does not infer Chat provider dialects from a model name.

On the response side, Chat reasoning text can be retained for Chat or rebuilt as a Responses reasoning item. When a Chat upstream serves a Messages client, unsigned Chat `reasoning_content` has no safe Anthropic thinking representation: the response policy omits it and continues with final text/tool output instead of synthesizing an unsigned thinking block. Only on the authorized Responses-entry -> Anthropic-upstream route, the returning Anthropic response may wrap a complete signed `thinking` block or complete redacted-thinking block into `reasoning.encrypted_content` under the `ghcp-anthropic-thinking-v1:` prefix; the optional summary carries visible thinking text. When that exact envelope returns before a matching function call on the same route, the gateway strictly decodes it and restores the original block ahead of `tool_use`. Native Messages retains typed block/signature semantics rather than byte forwarding, and Messages -> Responses retains its prior fail-closed thinking/signature behavior. The payload is base64-encoded transport state, not a confidentiality mechanism, and is never logged. Unknown prefixes, malformed envelopes, unsigned blocks, unrelated Responses reasoning, and thinking outside this route-local tool-history bridge remain fail-closed. This does not imply a unified request-side reasoning level.

## Client Protocol Fields

### OpenAI Chat Completions

Endpoint: `POST /v1/chat/completions`; internal `request_format=openai_chat`.

Retained and normalized:

| Request field | Canonical result | Notes |
| --- | --- | --- |
| `model` | `Model` | Resolved to the upstream model before routing |
| `stream` | `Stream` | Controls downstream SSE |
| `messages` | `Messages` | Preserves typed `role`, `name`, `content`, `tool_calls`, `tool_call_id`, reasoning, refusal, and audio fields on native Chat |
| `tools` | `Tools` | OpenAI `function` tools become canonical tools |
| `tool_choice` | `ToolChoice` | Preserved and written upstream |
| `max_tokens` / `max_completion_tokens` | `MaxTokens` | `max_tokens` wins; otherwise `max_completion_tokens` is used |
| `user` | `Metadata.user` | Secondary sticky input; `user_binding` pools prefer it as `user_id`; not written upstream as `user` |
| `session` / `metadata.session_id` / `metadata.session` / `metadata.conversation_id` | `Metadata` | Secondary sticky input; `session_binding` pools use `session_id` / `session` as `session_id` |

Retained in `Params` and written with the same name on a native Chat path:

```text
temperature, top_p, stop, seed, response_format,
reasoning_effort, parallel_tool_calls, stream_options,
max_completion_tokens, presence_penalty, frequency_penalty, logit_bias,
logprobs, top_logprobs, service_tier, modalities, audio
```

`max_completion_tokens` is retained only when the client used it and did not also send `max_tokens`; this preserves stricter o-series behavior on native Chat. Cross-protocol builders use canonical `MaxTokens` and rename it deterministically to Responses `max_output_tokens` or Messages `max_tokens`. `reasoning_effort` is passed through by name only and is not converted to Responses `reasoning` or Anthropic `thinking`.

When Chat is routed to Copilot Responses, `temperature`, `top_p`, and `stop` are removed by the centralized direction policy and recorded in the normalized-field diagnostic. Copilot Responses has rejected these sampling controls in reproducible probes; the provider also removes them as a final serialization guard. `response_format` is not forwarded under its Chat name on this route: the supported subset is written as Responses `text.format`, and `stream_options` is consumed.

Rejected or normalized: unknown optional fields in the top-level, message, content-part, image-URL, tool-call, tool, tool-choice, and cache-control envelopes are removed and sampled as described above; unknown discriminators and invalid core fields remain rejected. `metadata` keys other than `session_id` and `conversation_id` are omitted from routing metadata; image URLs are rejected unless they are `http`, `https`, or `data:image/*;base64,...`; requests are rejected when they contain more than 20 image parts or an image data URL larger than 20 MiB.

### OpenAI Responses API

Endpoint: `POST /v1/responses`; internal `request_format=openai_responses`.

Retained and normalized:

| Request field | Canonical result | Notes |
| --- | --- | --- |
| `model` | `Model` | Resolved to the upstream model before routing |
| `stream` | `Stream` | Controls downstream Responses SSE |
| `instructions` | `ResponsesInstructions` / `System` | Structured value is retained for Responses to Responses; text is also projected to `System` |
| `input` string | `SourceResponses` / `Messages` | Retained as a typed user item and projected to one user message |
| `input` array | `SourceResponses` / `Messages` / `System` | Ordered typed items retain IDs/status; a cross-protocol projection is built in parallel |
| `input[].type=additional_tools` | `SourceResponses[].Tools` / `Protocol.ResponsesLite` | Preserves nested Responses Lite function, custom, and namespace tools and records a typed protocol marker |
| `tools` | `Tools` | OpenAI/Responses tools become canonical tools |
| `tool_choice` | `ToolChoice` | Preserved and written upstream |
| `max_output_tokens` | `MaxTokens` | Written upstream as `max_output_tokens` |
| `previous_response_id` | `Metadata.previous_response_id` | Written upstream only when the upstream API is also Responses |
| `user` | `Metadata.user` | Secondary sticky input; `user_binding` pools prefer it as `user_id` |
| `session` / `metadata.session_id` / `metadata.session` / `metadata.conversation_id` | `Metadata` | Secondary sticky input; `session_binding` pools use `session_id` / `session` as `session_id` |

Parsed into `Params`:

```text
temperature, top_p, text, reasoning, reasoning_effort,
response_format, parallel_tool_calls, stream_options,
truncation, include, store, service_tier, context_management
```

The direction policy omits `temperature` and `top_p`, which the Copilot Responses endpoint does not accept, and records their JSON paths in the normalized-field diagnostic. The provider repeats this deletion as a final serialization guard. The other listed parameters are written to the upstream body with the same name when their selected direction supports them.

`reasoning` and `reasoning_effort` are passed through by name only; they are not converted to Anthropic `thinking`.

Responses `context_management` accepts only an array of typed compaction entries shaped as `{ "type": "compaction", "compact_threshold": <positive integer> }`. The gateway preserves this field by name only on Responses-to-Responses routes. Unknown optional entry fields are removed; a wrong container, unknown entry type, missing field, or non-positive/non-integer threshold is rejected before provider dispatch. Cross-protocol routes discard the parameter because they cannot preserve server-managed Responses compaction semantics.

Copilot Responses requests containing `include=reasoning.encrypted_content` use a bounded compatibility fallback regardless of client allowlisting. The provider removes only this unsupported include value; if the list then becomes empty, `include` is omitted. A `codex_exec/<major>.<minor>.<patch>` family User-Agent plus authenticated `codex-candidate` profile retains the declared-downgrade observation; the runtime allowlist does not pin one Codex version. All other clients receive a structured warning containing only request identity, route, and the controlled `provider_include_filtered` reason, plus an `applied_compatibility_fallback` compatibility metric. Exact CLI versions remain release-evidence identities, not request-routing keys. Other semantic validation remains unchanged.

Responses Lite clients may mark a request with `X-OpenAI-Internal-Codex-Responses-Lite: true` and place tools in a leading `additional_tools` developer input item. The gateway retains only this typed marker, never an arbitrary header map, and recognizes wire mode from that header, `additional_tools`, or the Codex family User-Agent above. Wire-mode detection is separate from declared-downgrade classification. For upstream Responses, nested tools are rebuilt in their original item and the marker header is forwarded. For upstream Chat, nested tools enter the same compatibility adapter.

Cross-protocol resume normalization is narrower than wire-mode detection. Only an authenticated, enabled `codex-candidate` profile combined with a syntactically valid `codex_exec/<major>.<minor>.<patch>` User-Agent may discard Responses reasoning-history items on a Chat/Messages route. On a Messages route it also consumes the private Lite marker and prepends `(continuing the conversation)` when compacted history starts with an assistant turn. A forged Lite header, a Codex User-Agent without the profile, or another profile does not receive this downgrade. This adaptation supports text/stream resume continuity only: it does not enable matrix-disabled `function_tools`, `compact`, or WebSocket capabilities, and Anthropic thinking/signature responses still fail closed because no verified round-trip encoding exists here.

Tools from OpenAI Responses requests are retained in the canonical tool record for diagnostics and conversion metadata. Before calling Copilot, the provider keeps `function` tools directly and uses a cc-switch-style adapter for `custom`, `tool_search`, and `namespace`: `custom` tools are wrapped as function tools with a fixed string `input` parameter and the original definition embedded in the description; `tool_search` is wrapped as a proxy function named `tool_search`; and `namespace` expands function and custom children into flattened `<namespace>___<tool>` function names. A strictly validated `web_search` tool is preserved only on a native Responses route, including its typed options; preview, dated, unknown, or cross-protocol web-search types are rejected rather than normalized. Forced `tool_choice` values must resolve to an actual projected tool and are rejected otherwise; neutral controls may be omitted when no valid tool remains. When upstream returns a tool call, the adapter restores the downstream Responses semantics: `custom_tool_call` uses `response.custom_tool_call_input.*` events, `tool_search` is emitted as a `tool_search_call` item, namespace child tools restore the original tool name with a `namespace` field, and native `web_search_call` action/lifecycle items remain typed Responses output. OpenAI Responses remote MCP tools with `type: "mcp"` are unsupported and rejected before provider dispatch because the gateway has no MCP discovery/execution adapter. Namespace `tools` and legacy `children` collections are both validated; MCP, unknown, malformed, or otherwise non-projectable children fail closed instead of being skipped. If adaptation produces no valid tools, neutral `tool_choice` and `parallel_tool_calls` are omitted. Use `scripts/probe_stream_mcp.py` to compare the SSE event shape for an MCP request against a no-tool baseline.

Immediately before serialization, the final upstream body is checked recursively across top-level `tools` and Responses Lite `additional_tools.tools`. Missing, `null`, empty, or whitespace-only `description` values on `function`, `custom`, `tool_search`, and `namespace` tools receive a stable non-empty fallback. Existing non-empty descriptions remain unchanged, and other tool types such as MCP and web search are not rewritten.

Conversions: when the upstream is also Responses, typed message, reasoning, function/custom/tool-search call and output items are rebuilt in their original order with identity/status fields. The compatibility adapter wraps unsupported custom/tool-search/namespace tools as functions. For cross-protocol use, direct `input_text`, `input_image`, `text`, and `image_url` items are grouped into a user message; function calls become assistant tool calls and outputs become tool messages; an output must follow a call with the same `call_id`, and non-text output parts are rejected rather than flattened into text. Non-conversation items never create synthetic empty user messages, and adjacent assistant text/function calls are grouped into one canonical tool turn. Other item families are rejected by the semantic gate unless the verified Codex resume downgrade above explicitly removes them.

Rejected or normalized: unknown optional fields in recognized item, content-part, image-URL, tool, tool-choice, context-management, and cache-control envelopes are removed; unknown item/content types and invalid core fields remain rejected. `metadata` keys other than `session_id` and `conversation_id` are omitted from routing metadata; image validation is the same as Chat Completions.

### Anthropic Messages

Endpoint: `POST /v1/messages`; internal `request_format=anthropic_messages`.

Retained and normalized:

| Request field | Canonical result | Notes |
| --- | --- | --- |
| `model` | `Model` | Resolved to the upstream model before routing |
| `stream` | `Stream` | Controls downstream Anthropic SSE |
| `system` string / array | `SystemBlocks` / `System` | Ordered typed blocks are retained; text is also projected to `System` |
| `messages` | `SourceMessages` / `Messages` / `System` | Native blocks are retained in order and a cross-protocol text/tool projection is built in parallel |
| `tools` | `Tools` | Preserves `name`, `description`, `input_schema`, and `cache_control`; consumes but does not forward the boolean `eager_input_streaming` client hint |
| `tool_choice` | `ToolChoice` | `any` maps to `required`; `tool` maps to an OpenAI function choice |
| `max_tokens` | `MaxTokens` | Written upstream as `max_tokens` for Chat and `max_output_tokens` for Responses |

Passed through to `Params`:

```text
temperature, top_p, top_k, stop, thinking, output_config, context_management, metadata
```

`stop_sequences` is renamed to `stop`. `thinking` and `output_config` remain native on Messages; on an OpenAI target their generation-depth intent is projected only when the exact resolved model profile declares `reasoning.effort` or `reasoning_effort`, then the source fields are removed. An unprofiled target removes them without injecting a provider dialect. `context_management` is removed on both OpenAI targets. `tool_choice.disable_parallel_tool_use:true` maps to OpenAI `parallel_tool_calls:false`; in the reverse direction an explicit OpenAI `false` maps to Anthropic `tool_choice.disable_parallel_tool_use:true` when tools exist. For streaming native Messages responses, an object-valued `context_management` field on the final `message_delta` event is preserved at the same location; a non-object value or the field on another event remains an upstream protocol error. Anthropic `metadata` remains an upstream body parameter; binding pools may also read `metadata.user_id` / `metadata.user` as `user_id` and `metadata.session_id` / `metadata.session` as `session_id`.

The typed parser recognizes `thinking.display` values `omitted` and `summarized`. Chat/Responses direction policy removes the complete Anthropic-only `thinking` object and reports `$.thinking` as normalized. Native Copilot Messages instead validates thinking type, budget support, display values, and effort levels against the exact model profile. Only requests without a profile use the conservative fallback permitting `display:"omitted"` and rejecting `summarized` at the semantic boundary. Other display values remain parser errors.

Native preservation includes `text`, `image`, `tool_use`, `tool_result`, tool-result `is_error`, `thinking` with signature, `redacted_thinking`, `cache_control`, and `context_management`. Cross-protocol conversion projects ordinary tool use/result, images, and text; thinking/redacted-thinking history, `is_error`, and Anthropic cache metadata are removed with path diagnostics because the OpenAI projections already omit them. Image-bearing tool-result content remains fail closed until a verified multimodal function-output contract exists.

Rejected or normalized: unknown optional fields in recognized message, block, image-source, function-tool, tool-choice, thinking, output-config, and cache-control envelopes are removed; unknown block/tool-choice/image-source discriminators and invalid core fields remain rejected. A boolean Cherry Studio `tools[].eager_input_streaming` hint is discarded, while a non-boolean value still returns a path-specific `400`. The `"[Circular]"` serialization placeholder is removed only in `cache_control` positions and does not affect the same string in message text or tool schemas. Empty/whitespace text blocks are omitted before Anthropic serialization; a request with no remaining message content is rejected locally instead of becoming an upstream 400. Converted parallel function calls/results are merged into one assistant tool-use turn followed by one user tool-result turn, with tool results ordered before ordinary user text. Image validation is the same as Chat Completions. Native Messages does not forward arbitrary headers or raw JSON fields.

## Canonical Layer Fields

`CanonicalRequest` is the boundary between protocol parsing and provider/router logic.

| Canonical field | OpenAI Chat source | Responses source | Anthropic source | Notes |
| --- | --- | --- | --- | --- |
| `Format` | endpoint | endpoint | endpoint | `openai_chat` / `openai_responses` / `anthropic_messages` |
| `UpstreamAPI` | model catalog | model catalog | model catalog | May be empty; provider falls back by downstream endpoint |
| `Model` | `model` | `model` | `model` | Resolved to upstream model before provider call |
| `ModelConversion` | none | none | none | Embedded exact-model parameter profile attached after catalog resolution; not client input or runtime availability |
| `Stream` | `stream` | `stream` | `stream` | Controls downstream response shape; provider streaming forces upstream `stream=true` |
| `System` | no separate field | `instructions` + `developer/system` input text | `system` | Upstream Chat prepends it as a system message; upstream Responses writes `instructions` |
| `Messages` | `messages` | `input` | `messages` | Content parts normalize to text/image/tool call/tool result shapes |
| `SourceResponses` / `ResponsesInstructions` | none | typed `input` items / `instructions` | none | Used only for Responses to Responses fidelity |
| `SourceMessages` / `SystemBlocks` | none | none | ordered native blocks | Used only for Messages to Messages fidelity |
| `Tools` | `tools` | `tools` | `tools` | Unified as `type/name/description/input_schema/cache_control` |
| `ToolChoice` | `tool_choice` | `tool_choice` | converted `tool_choice` | Some original protocol shapes cannot be preserved exactly |
| `MaxTokens` | `max_tokens` / `max_completion_tokens` | `max_output_tokens` | `max_tokens` | Renamed according to target upstream API |
| `Params` | allowlisted passthrough fields | allowlisted passthrough fields | allowlisted passthrough fields | Not arbitrary body passthrough; reasoning/thinking keeps its protocol-native shape |
| `Metadata` | `user`, selected `metadata` | `user`, selected `metadata`, `previous_response_id` | none | Used for sticky or Responses continuation; not forwarded wholesale |
| `Protocol` / `Compatibility` | none | Responses Lite marker | version/beta tokens plus evaluated feature flags | Typed policy inputs, never a generic header map |

`CanonicalResponse` retains the common text/tool projection and, for native paths, ordered Anthropic content blocks or Responses output items with identity/status. `StreamEvent` carries native response/message IDs, block/item indexes, signature deltas, stop/incomplete reasons, and usage while remaining projectable to other downstream protocols.

## GitHub Copilot Upstream Request

The provider uses `CanonicalRequest.UpstreamAPI` to select the upstream path. If it is empty, `openai_responses` defaults to `/v1/responses`; other request formats default to `/chat/completions`. Native Messages therefore requires an explicit model catalog override during rollout.

### Upstream Chat Completions

Path: `POST https://api.githubcopilot.com/chat/completions`.

| Upstream field | Source |
| --- | --- |
| `model` | `CanonicalRequest.Model` |
| `messages` | `System` prepended as a system message, followed by `Messages` |
| `tools` | Chat tools are rebuilt directly; top-level and `additional_tools` Responses tools pass through the compatibility adapter into function tool shapes |
| `tool_choice` | `ToolChoice`; neutral `auto`/`none` may be omitted without tools, while `required` or named choices must resolve during semantic validation |
| `max_tokens` / `max_completion_tokens` | `MaxTokens`, preserving `max_completion_tokens` when the client used that field |
| passthrough fields | `Params` copied by name |

If the valid upstream tool list is empty, neutral `auto`/`none` and `parallel_tool_calls` are omitted. A `required` or named choice without a matching projected tool has already been rejected by semantic validation. Some strict upstream Chat-compatible APIs reject tool controls without tools.

### Upstream Responses

Path: `POST https://api.githubcopilot.com/v1/responses`.

| Upstream field | Source |
| --- | --- |
| `model` | `CanonicalRequest.Model` |
| `input` | `SourceResponses`, including Responses Lite `additional_tools`, for same-protocol requests; otherwise `Messages` projected as Responses items |
| `instructions` | Structured `ResponsesInstructions` for same-protocol requests; otherwise `System` |
| `tools` | Top-level `Tools` rebuilt as Responses tool shapes; Responses Lite tools remain under `additional_tools.tools` |
| `tool_choice` | `ToolChoice`; neutral `auto`/`none` may be omitted without tools, while `required` or typed choices must resolve during semantic validation |
| `max_output_tokens` | `MaxTokens` |
| `previous_response_id` | `Metadata.previous_response_id` |
| passthrough fields | `Params` copied by name |

Content conversions during upstream rebuild:

| Canonical content | Chat upstream | Responses upstream |
| --- | --- | --- |
| text part | Message content as-is | `input_text` for user/tool, `output_text` for assistant |
| image part | `image_url` | `input_image`, preserving url/detail when present |
| assistant tool call | `tool_calls` | `function_call` input item |
| tool result | `tool` message + `tool_call_id` | `function_call_output` input item |
| `cache_control` | Retained where possible on tool/content part | Retained where possible on tool/content part |

For Copilot Responses upstream, overlong `call_id` values are deterministically shortened to stay within the upstream 64-character limit; matching `function_call_output` items use the same shortened ID.

If the valid upstream tool list is empty, neutral `auto`/`none` and `parallel_tool_calls` are omitted for Responses upstream too. A `required` or typed choice without a matching projected tool has already been rejected by semantic validation. Copilot Responses upstream currently rejects remote MCP tools (`type: "mcp"`), so the request validator rejects them before routing or provider dispatch.

### Upstream Anthropic Messages

Path: `POST https://api.githubcopilot.com/v1/messages`.

The provider rebuilds ordered `SystemBlocks` and `SourceMessages`, native tools/tool choice, `max_tokens`, stop sequences, thinking, and metadata. It sets `Anthropic-Version` to the typed client value or `2023-06-01`, filters beta tokens through the verified allowlist, and derives the vision header from typed image content. Authorization and Copilot identity headers remain server-generated. Stop sequences are always sent as `stop_sequences` string arrays, and `tool_use.input` is always a JSON object (see the request-side fidelity rules above).

## Response Adaptation

Upstream responses are parsed into `CanonicalResponse` or `StreamEvent`, then rebuilt for the original client endpoint.

| Client endpoint | Non-streaming response | Streaming response |
| --- | --- | --- |
| OpenAI Chat | `chat.completion` | `chat.completion.chunk` plus `[DONE]` |
| OpenAI Responses | `response` | `response.created`, `response.output_text.delta`, `response.completed`, and related events |
| Anthropic Messages | Anthropic message shape | `message_start`, `content_block_delta`, `message_delta`, `message_stop`, and related events |

Usage is normalized to input/output/cached/reasoning tokens for statistics, not Token quota enforcement; monetary totals, prices, and cost estimates are not exposed or used for admission. Canonical `InputTokens` is inclusive: fresh input plus cache reads plus cache writes. Chat and Responses therefore expose that inclusive total and their cached-token detail, while Anthropic output subtracts both cache buckets for `input_tokens` and emits them separately as `cache_read_input_tokens` / `cache_creation_input_tokens`. This keeps `fresh + cache_read + cache_creation == canonical input` across all nine routes. The internal source is explicitly `upstream`, `estimated`, or `missing` and is persisted in both the provider-attempt journal and usage ledger. Missing upstream usage is omitted from client JSON instead of being fabricated as a zero object; an explicitly present all-zero upstream object remains present. Responses stream usage includes OpenAI-style `input_tokens_details.cached_tokens` and `output_tokens_details.reasoning_tokens` and gateway cache extensions. Chat usage, streamed or not, carries non-zero `prompt_tokens_details.cached_tokens` and `completion_tokens_details.reasoning_tokens`; non-stream responses also keep the gateway extensions.

Streaming correctness rules are explicit: Chat `[DONE]` is accepted only after a validated non-empty final `finish_reason`, while EOF may complete only after that same terminal evidence; Responses upstream must emit `response.completed` or `response.incomplete`, and output/content/item done events are never response-level terminal evidence; native Messages succeeds only after `message_stop`. Malformed Chat SSE JSON terminates the stream, and Messages validates every content-block index and its start/delta/stop type lifecycle before accepting `message_stop`. Same-protocol Responses preserves upstream response IDs and output/content/summary indexes. GitHub Copilot may rotate `item_id` on every frame while retaining one `output_index`; after an explicit `response.output_item.added`, the gateway treats that index and item kind as authoritative, keeps the first item ID, and aliases later frame IDs so tokens do not become separate output items. Distinct implicit items and kind collisions remain separate or fail closed. Every downstream Responses JSON event receives a fresh monotonically increasing `sequence_number`; terminal text snapshots remain in their standard done/completed events but are never replayed as text deltas. Same-protocol Messages preserves block indexes, thinking signatures, tool IDs, stop reason, `stop_sequence`, and usage. Non-streaming Chat, Responses, and Messages bodies must contain exactly one JSON value followed by EOF. An incomplete Responses terminal is returned to the client and recorded as `incomplete`, not `success`. Failed events, read errors, malformed frames, trailing JSON, and premature EOF become protocol-level failures rather than fabricated successful completion.

Responses refusal items remain native Responses semantics. A non-streaming refusal routed to Chat or Messages is rejected before serialization. Streaming refusal events are treated as upstream protocol failures rather than text deltas, so refusal content is never disguised as ordinary cross-protocol output.

Cross-protocol terminal reasons are normalized only when equivalent: `end_turn`/`stop_sequence` to Chat `stop`, `tool_use` to `tool_calls`, and `max_tokens`/`length` to Responses `incomplete: max_output_tokens` or Chat `length`. A partially emitted tool call does not override `length`. Other source-specific terminal reasons fail closed.

Native Responses preserves per-item status separately from response status, including incomplete items. Terminal-only reasoning items retain their ID and encrypted continuation state even when the summary is empty. Message `phase` is preserved when replaying output as native Responses input; a phase that cannot be represented by a target protocol is rejected rather than silently dropped.

Response-side fidelity rules (enforced by the stream writers and the gateway finalizer):

- The response-level terminal state wins over tool presence: a Responses `incomplete: max_output_tokens` becomes Chat `finish_reason:"length"` or Messages `stop_reason:"max_tokens"` even when a function item completed, and completed items are kept.
- A Responses stream that fails or ends incomplete never fabricates success for open items. Only tool items whose native `output_item.done` arrived are completed; open tools get no `arguments.done` or `output_item.done`, appear as `incomplete` in the failed snapshot, and no usage object is invented when none was observed. Tools converted from Chat or Messages sources have no native done event, so they are treated as open on failure.
- A native Responses `output: []` stays empty for a Responses client, streaming and non-streaming. Only a Chat or Messages source that produced text is projected into a synthesized `message` item, which carries `id` and `status`.
- For a Messages upstream served to Chat or Responses clients, the initial text of `content_block_start` is delivered and Chat `tool_calls[].index` counts tool calls from zero independently of the Messages block index. Native Messages keeps the upstream block indexes. For every Chat client, each `tool_calls[].index` carries `id`, `type`, and `function.name` at most once; later deltas carry only `index` and `function.arguments`, as OpenAI clients concatenate deltas.
- A Chat upstream may split tool-call identity (`id`/`type` first, `name` and arguments later). For Responses and Messages clients the writer buffers those deltas until both `id` and `name` are known, bounded by the 8 MiB frame limit. A call that never completes its identity, or exceeds the bound, ends the stream with a protocol error (`incomplete_tool_call_identity`, `tool_call_identity_buffer_exceeded`). Messages content-block order follows identity-completion order. Such conversion failures are ledgered as `error` with `outcome_unknown` and do not penalize the account; only a failed write to the client connection is ledgered as `canceled`.
- Every Chat stream chunk carries `id`, `object`, `created`, and `model`, and the first chunk is `delta:{role:"assistant",content:""}`. Usage is sent only to clients that set `stream_options.include_usage:true`, as a separate chunk with `choices:[]` after the finish chunk and before `[DONE]`, with `prompt_tokens`, `completion_tokens`, `total_tokens` and, when non-zero, `prompt_tokens_details.cached_tokens` and `completion_tokens_details.reasoning_tokens`. The gateway always requests usage from a Chat upstream so the ledger stays complete, and consumes the client's choice.
- The usage ledger keeps the last usage snapshot observed on the upstream stream or response separately from the upstream outcome and the delivery state. On client cancellation, a client write failure, an upstream error event, or a conversion failure the attempt is finalized as `outcome_unknown` with that snapshot and its source (`missing` when nothing was observed). The gateway does not wait for a final frame, estimate usage, or write the database an extra time, and the concurrency lease is still released.
- A native Messages upstream `error` event reaches the client with its category only for the allowlist `overloaded_error` and `rate_limit_error` (Messages clients keep the name; Chat and Responses clients receive `server_error` or `rate_limit_exceeded`), with fixed gateway text rather than the upstream message. Every other category, including authentication and permission errors of the pooled account, stays the generic `stream_error` so an account fault is never presented as the client's own credential error.
- Upstream SSE framing accepts LF, CRLF, and lone CR line ends (including a CRLF split across reads), multi-line `data:` fields, and comments. Events remain limited to 8 MiB, and a partial event is scanned when it can complete rather than on every read.

For live gateway probes and the privacy boundary around raw frames, see [manual validation](runbooks/manual-validation.zh.md). A local diagnostic result does not establish a new client contract.

## Loss And Distortion Notes

- Unknown optional fields in recognized request envelopes and target-inexpressible parameters in the fixed cross-protocol table are removed. Unknown discriminators, roles, required fields, and invalid core types remain rejected with a direction and JSON path; dropped fields do not enter `Params` or reach Copilot.
- Client headers are not forwarded by default; auth, sticky, and account-binding inputs affect only gateway logic.
- `user`, `session`, `metadata.session_id`, and `metadata.conversation_id` are not forwarded upstream as `user`.
- `user_binding` uses OpenAI Chat/Responses `user`, Anthropic `metadata.user_id` / `metadata.user`, or `X-GHCP-User` as `user_id`; `session_binding` uses request/metadata session fields or session headers as `session_id`.
- Responses `previous_response_id` is preserved only when the target upstream API is Responses; a cross-protocol route is rejected before dispatch.
- Cross-protocol projections merge Responses `developer`/`system` input and Anthropic system text into one `System` string. Their same-protocol typed source fields retain ordered blocks/items.
- Chat plain-text `system`/`developer` messages become Anthropic top-level `system`; non-text content is rejected instead of being emitted as an invalid Anthropic message role.
- Anthropic `tool_choice.any` becomes OpenAI-style `required`; `tool_choice.tool` becomes a function choice.
- Anthropic `stop_sequences` is renamed to upstream `stop`; a returned `stop_sequence` value is omitted on Chat/Responses output while the equivalent terminal reason is preserved.
- Unknown Responses item/content types and unknown Anthropic block types are rejected rather than forwarded as arbitrary JSON.
- Native non-streaming Responses preserves message, reasoning, function, custom, and tool-search output items; an unknown upstream item family is a protocol error.
- Native Responses `reasoning.content` (`reasoning_text` parts) is relayed in place only on Responses → Responses, both in non-stream output and in stream item events, and is replayed upstream when a client sends it back in `input`. It is never merged into `summary`, never logged or persisted, and is not produced for Chat or Messages clients; the gateway adds no new disclosure beyond what the upstream already returned to this client.
- Non-stream upstream success bodies are size-capped and streams may carry optional deadlines and `: keepalive` SSE comments; see the `provider.max_response_bytes` and `provider.stream_*` rows in [operations](operations.en.md).
- Cross-protocol stream conversion rebuilds compatible shapes and declares source lifecycle/block/item identity omission as a known shape normalization. Anthropic cache metadata and equivalent stop-sequence values may be omitted; refusals, reasoning/thinking signatures without a verified bridge, non-final message phases, tool namespaces/types, and other non-representable semantics fail closed before their payload is written.