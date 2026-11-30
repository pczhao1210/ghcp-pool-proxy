# Protocol

本文是所有协议转换相关逻辑的唯一主文档：客户端三种入口协议如何解析，哪些字段保留、归一化、拒绝或透传，内部 canonical DTO 由哪些字段组成，以及最终发往 GitHub Copilot 时如何重建为上游 Chat Completions、Responses 或 Anthropic Messages 请求。路由、账号选择、sticky、user-binding、并发和风控规则见 [routing.zh.md](routing.zh.md)。

## 目录

- [数据流边界](#数据流边界)
- [上游 API 选择](#上游-api-选择)
- [同协议语义与兼容开关](#同协议语义与兼容开关)
- [跨协议语义门禁](#跨协议语义门禁)
- [推理参数策略](#推理参数策略)
- [入口协议字段](#入口协议字段)
- [归一化层字段](#归一化层字段)
- [发往 GitHub Copilot](#发往-github-copilot)
- [响应适配](#响应适配)
- [丢失与失真注意事项](#丢失与失真注意事项)

## 数据流边界

Gateway 不把客户端请求原样转发给 Copilot。所有请求都会先进入协议 parser，归一化为内部 DTO，再由 Copilot provider 根据模型目录选择的上游协议重新组装。

```mermaid
flowchart LR
  C["Client"] --> E["/v1/chat/completions\n/v1/responses\n/v1/messages"]
  E --> P["protocol parser"]
  P --> R["CanonicalRequest"]
  R --> M["model catalog\nresolve upstream model/API"]
  M --> U["GitHub Copilot\n/chat/completions、/v1/responses 或 /v1/messages"]
  U --> O["client protocol response"]
```

客户端 header 不会原样透传到 Copilot。Provider 会重新生成上游 header，包括账号 bearer token、editor/user-agent 和 GitHub API version。`X-GHCP-*`、session、workspace 等字段属于路由输入，见 [routing.zh.md](routing.zh.md)。原生 Messages 会读取 typed `Anthropic-Version` 和 `Anthropic-Beta`：白名单 beta 原样转发，未知 beta 被丢弃并并入该请求的采样 dropped-field 诊断，不记录 token 原值。任意客户端 header 仍不会跨过 provider 边界；过滤可选 beta 也不会放宽 canonical 请求或工具结构校验。

## 上游 API 选择

模型目录先把客户端传入的 exposed model 映射为 upstream model，并可决定 `upstream_api`。

| 优先级 | 规则 | 说明 |
| --- | --- | --- |
| 1 | 显式 `upstream_api` | `responses` / `chat_completions` / `anthropic_messages` / 兼容别名，优先级最高 |
| 2 | 显式或缓存 `vendor` | `OpenAI` / `Azure OpenAI` 归一化为 OpenAI，走上游 Responses；Anthropic 走上游 Messages；Google、Microsoft、xAI 走上游 Chat Completions |
| 3 | 从 `upstream` / `name` / `exposed` 推断 vendor | `gpt*`、`gpt-*` 和 OpenAI o-series 归为 OpenAI；`gemini*` 归为 Google；`claude*`、`opus*`、`haiku*`、`sonnet*` 归为 Anthropic；`MAI*` 归为 Microsoft；`grok*` / `xai*` 归为 xAI |
| 4 | 未能推断 | 保持空值，由 provider 按下游入口决定：`/v1/responses` 走 Responses，其它入口走 Chat Completions |

推断同时检查真实上游 ID、展示名和 exposed alias；目录映射本身不授予账号模型访问权限。`require_fresh` 还要求逐账号的模型/API 新鲜证据；`allow_unknown` 保留宽松路由，需要运维保持池内模型权限一致，见[候选账号过滤](routing.zh.md#候选账号过滤)。

### Claude Code 自定义模型名

Claude Code 可以在 Anthropic Messages 请求中发送自己的 `model` 名称。适配点是模型目录，而不是 Copilot provider：把 Claude Code 会发送的名称配置为 `exposed`，把 GitHub Copilot `/models` 返回的真实模型 ID 配置为 `upstream`。

示例：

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

Dashboard 中可在 Models 页点击 `Refresh from Copilot` 拉取真实模型，再把 `Exposed Model ID` 改成 Claude Code 需要的名称。保存后，Claude Code 请求里的 `model=sonnet` 会在进入 Copilot 前映射为 `claude-sonnet-4-20250514`。

Claude Code 侧可通过 `/model <alias|name>`、启动参数 `claude --model <alias|name>`、环境变量 `ANTHROPIC_MODEL=<alias|name>`，或 `~/.claude/settings.json` / `.claude/settings.json` 中的 `model` 字段设置模型。它常见会使用别名而不是完整 Anthropic model ID；在本系统里，这些别名应作为 `exposed` 名称配置。

| Claude Code model name | 建议 `model_catalog_json.exposed` | `model_catalog_json.upstream` 应填 | 说明 |
| --- | --- | --- | --- |
| `sonnet` | `sonnet` | Copilot `/models` 返回的 Sonnet 模型 ID，例如 `claude-sonnet-4-20250514` | 日常编码默认推荐别名；模型目录会在调用 provider 前完成解析 |
| `sonnet[1m]` | `sonnet[1m]` | 支持 1M 上下文的 Sonnet upstream；没有单独 1M ID 时可先映射到同一个 Sonnet ID | Claude Code 在 LLM gateway 场景会用这个名字选择 1M 上下文；上游是否真的支持取决于 Copilot 返回的模型能力 |
| `opus` | `opus` | Copilot `/models` 返回的 Opus 模型 ID | 复杂推理任务别名 |
| `opus[1m]` | `opus[1m]` | 支持 1M 上下文的 Opus upstream；没有单独 1M ID 时可先映射到同一个 Opus ID | 与 `sonnet[1m]` 类似，建议显式配置，避免模型目录拒绝请求 |
| `haiku` | `haiku` | Copilot `/models` 返回的 Haiku 模型 ID | 低延迟、简单任务别名 |
| `fable` | `fable` | Copilot `/models` 返回的 Fable 模型 ID | 仅当 Copilot 账号可见 Fable 类模型时配置；不可见时不要暴露 |
| `best` | `best` | 优先映射到 Fable；没有 Fable 时映射到 Opus | Claude Code 语义是“可用时 Fable，否则最新 Opus”；网关不会自动判断，需要按你的账号可用模型手动指定 |
| 完整模型 ID，例如 `claude-sonnet-5`、`claude-opus-4-8`、`claude-haiku-4-5` | 同客户端会发送的完整 ID | Copilot `/models` 中对应的真实 ID | 如果你在 Claude Code 中钉死完整模型名，就把完整名作为 `exposed`；若 Copilot 返回 ID 完全一致，则 `upstream` 可相同 |
| 自定义 picker 选项，例如 `my-gateway/claude-opus-4-8` | 同自定义字符串 | 实际要发给 Copilot 的模型 ID | 适用于 `ANTHROPIC_CUSTOM_MODEL_OPTION`；`exposed` 必须与 Claude Code 发出的字符串精确一致 |

Claude Code `2.1.238` 会把 `claude-opus-4-8` 识别为支持 adaptive thinking 的模型，而已验证账号的 Copilot 目录返回 `claude-opus-4.8`。应显式配置以下客户端/上游别名：

```json
{"exposed":"claude-opus-4-8","upstream":"claude-opus-4.8","vendor":"Anthropic","upstream_api":"anthropic_messages","enabled":true}
```

Claude Code 的 `model`、`ANTHROPIC_MODEL`，以及需要 Opus 默认值时的 `ANTHROPIC_DEFAULT_OPUS_MODEL` 都应设为 `claude-opus-4-8`。CC Switch 的 Claude provider 会把 `model` 和 `opusModel` 写入这些环境变量，因此两个字段都应使用连字符 exposed ID。其 `reasoningEffort` 字段属于 Codex provider，不能开启 Claude effort。Claude Code 根据模型 ID 判定支持 effort 后，应在 Claude Code 内选择档位或显式传入 `--effort medium`；实测 Claude Code `2.1.238` 会忽略孤立 `settings.json` 中的 `effortLevel:"medium"`，仍发送默认 `high`。

使用 `--effort medium` 时，Claude Code `2.1.238` 会发送 `thinking.type=adaptive`、`thinking.display=omitted`、`output_config.effort=medium`，以及 `mid-conversation-system-2026-04-07`、`effort-2025-11-24` 两个 beta token。该精确请求已由 Copilot 的 `claude-opus-4.8` 成功接受。客户端使用点号 ID `claude-opus-4.8` 或当前自定义 Sonnet `claude-sonnet-4.6` 时仍采用固定 manual thinking，Claude Code 不提供可调 effort。

`upstream` 的权威来源是 Dashboard Models 页的 `Refresh from Copilot` 结果，而不是上表中的示例。不同账号、seat、地区或 Copilot 后端版本可能返回不同 ID；配置时以实际可见模型为准。经过真实文本、流式、工具循环、协议转换和取消验证后，Anthropic vendor 推断默认走原生 Messages。要回滚某个模型，可显式设置 `upstream_api="chat_completions"`。

## 同协议语义与兼容开关

“同协议”指 typed 语义保真，不是字节透传。Gateway 仍会解析和校验 body、映射模型、选择账号、执行 RPM/并发规则、生成认证与安全 header、归一化 usage，并验证流式终态。

| 路径 | 同协议路径保留 | 明确归一化 |
| --- | --- | --- |
| Responses → Responses | 结构化 `instructions`；有序 message/reasoning/function/custom/tool-search 输入输出 item；item/call ID、status、namespace、`previous_response_id`；SSE response/item ID 与 index；completed/incomplete/failed 语义 | model ID、认证/Copilot header、过长 call ID、encrypted-reasoning include 兼容 fallback，以及 provider 不支持 tool 的前置拒绝 |
| Messages → Messages | 有序 system/message block；text、image、tool use/result、`is_error`、thinking/signature、redacted thinking、cache breakpoint；原生 stop reason、usage 和严格 `message_stop` 完成 | model ID、认证 header、beta 白名单、thinking/tool-choice 冲突处理和不支持的 cache-control 子字段 |

Gateway 会保留并转发 `previous_response_id`，但 Copilot 可能拒绝有状态续接。出现这种情况时，Responses 工具循环应显式发送有序的 `function_call` 与 `function_call_output` input item。

以下 Feature Flag 存在 PostgreSQL，可在 Dashboard 编辑。默认全部开启；旧库缺少键或临时读取失败时也按开启处理。Migration `015_copilot_compatibility_flags.sql` 会写入显式 `true`，Gateway 最长缓存 60 秒。

| Feature Flag | 开启后的作用 |
| --- | --- |
| `copilot_compat_anthropic_beta_enabled` | 应用已验证的 Copilot beta allowlist，包含 thinking、effort 与 tool streaming 等；完整列表与方向策略共同维护 |
| `copilot_compat_thinking_tool_choice_enabled` | 原生 Messages 同时开启 thinking（`thinking.type` 不是 `disabled`）与强制 tool choice 时，把 tool choice 改为 `auto` |
| `copilot_compat_cache_control_enabled` | 保留 ephemeral cache breakpoint，同时移除不支持的子字段 |
| `copilot_compat_vision_header_enabled` | typed 请求内容含图片时增加 `Copilot-Vision-Request: true` |

把模型目录 override 改回 `chat_completions` 即可回滚原生 Messages，无需重启或回滚 schema。单个兼容开关关闭后，在 Feature Flag cache 刷新后的新请求生效。

## 跨协议语义门禁

模型目录解析完成后，所有非原生路径必须匹配下面六个显式转换策略之一。方向策略与 Copilot Anthropic beta allowlist 统一由 `internal/protocol/request_policy.go` 管理；各 parser 的字段列表仍作为对应 envelope 的 wire schema 留在解析器内。公共 text、image、function tool、usage 和可映射终态继续投影。普通客户端以成功响应优先：已识别请求 envelope 中的未知可选字段，以及无法映射到目标协议的已知参数，会在 provider dispatch 前删除。JSON Schema、tool input/output、metadata 等开放业务对象不做递归过滤。无法安全投影的 content discriminator、role、必填字段与类型、tool lifecycle、identity 和终态语义仍会拒绝。

| 方向 | 主要投影与身份边界 |
| --- | --- |
| Chat → Responses | message、image、function tool/result 与 reasoning text；合成 Responses item ID 和 lifecycle |
| Chat → Messages | message、image 与 function tool/result；纯文本 system/developer 转为顶层 `system`，合成 Anthropic block/lifecycle |
| Responses → Chat | message/text/image 与 function call/output；不保留 Responses item/lifecycle identity |
| Responses → Messages | 公共内容/工具，以及下述显式授权的 signed-thinking bridge；无关 Responses reasoning 不能视为 Anthropic thinking |
| Messages → Chat | 公共 text/image/tool 内容；不保留 Anthropic block/lifecycle identity |
| Messages → Responses | 公共 text/image/tool 内容；原生 signed thinking 不会获得反向路由的 bridge 授权 |

请求归一化与响应校验是两份不同的合同。[入口协议字段](#入口协议字段)列出的可选请求 thinking/cache 元数据可以删除，但响应中无法表达的 block 或终态仍 fail closed。尤其是 Chat 上游服务 Messages 时会省略 unsigned reasoning，而不是伪造 Anthropic thinking block。

请求侧保真规则（在路由和 provider dispatch 之前执行）：

- 数字保留字面量。工具 schema、回放的工具调用参数和工具输入中超过 2^53 的整数在所有路由上原样转发；只有 token 上限和 thinking budget 会被当作数值读取。
- 顶层字段名精确匹配。仅大小写不同于已知字段的键（如 `STREAM`）按未知字段处理：被删除、进入 normalized-field 诊断，且不会覆盖精确字段。
- 超过配置上限的请求体一律返回 `413`，无论上限在第一个 JSON 值之前还是之后触发；只有真正的尾随 JSON 才返回 `400 trailing_json`。
- Messages 上游要求 `tool_use.input` 是 JSON 对象。回放的工具调用参数不是对象（非法 JSON、`null`、数组、字符串、数字；空串视为 `{}`）时返回 `400`，不再被改写；Chat/Responses 上游返回此类参数并要服务 Messages 客户端时，返回 `502` 协议错误。Chat 与 Responses 目标以字符串携带参数，不做此检查。
- Chat 的字符串 `stop` 以单元素数组发给 Messages `stop_sequences`；不是字符串或字符串数组的值，以及 Messages 客户端发来的标量 `stop_sequences`，返回 `400`。
- 带名字的 tool choice 接受 Chat（`function.name`）、Responses（`type:"function"` 加顶层 `name`）和 Messages（`tool`）。仅当 `thinking.type` 不是 `disabled` 时，原生 Messages 才把强制选择降为 `auto`。
- Responses → Chat/Messages 路由上，每个 `function_call_output` 必须跟在同一请求中具有相同 `call_id` 的 `function_call` 之后，数组形式的 output 只能包含文本部分；孤儿 output 或图片/文件部分返回带 JSON path 的 `400`。原生 Responses 路由（含 `previous_response_id`）不受影响。
- Chat → Responses 把 `response_format` 的 `text`、`json_object`、`json_schema`（`name`、`description`、`schema`、`strict`）映射为 `text.format`；其它形状返回 `400`。网关消费 `stream_options.include_usage` 而不转发；其它 `stream_options` 键被删除并进入诊断。
- Messages 上游无法强制结构化输出。strict `json_schema`（Chat 的 `response_format.json_schema.strict`、Responses 的 `text.format.strict`）在派发前返回 `400` 和 `strict_json_schema_not_representable`；其它 `response_format`/`text` 形状仍被删除并进入诊断。

Request validator 在路由、RPM 准入和 provider dispatch 前执行，不兼容请求返回 `400 invalid_request_error`。非流式 response validator 在 typed 上游解析后、客户端序列化前执行；不兼容时返回 `502`，且不记录 durable success。Stream validator 在每个 canonical event 进入下游 SSE writer 前执行；不兼容时写入对应入口的 stream error shape，并把 provider attempt 保留为 `outcome_unknown`。

Parser 和语义门禁错误会包含转换方向、JSON path 和稳定 reason。未知可选 envelope 字段会原地删除，并把路径聚合到不参与序列化的 canonical request，避免经 raw map 到达上游；未知 union discriminator、role、缺失必填字段和核心字段类型错误仍会拒绝。仅当至少丢弃一个字段或 beta token 时，Gateway 才复用普通成功 access log 的 `logging.success_sample_rate` / `GATEWAY_SUCCESS_LOG_SAMPLE_RATE`，并按同一个服务端 request ID 得出相同的稳定采样决定。命中的请求只输出一条 `protocol_request_status` WARN，状态为 `normalized`，包含 source、target、route、聚合计数和最多 16 个去重后的路径，每条最长 160 rune；敏感路径片段替换为遮蔽标记，且不记录字段值、beta token、请求正文或凭据。没有丢弃项的请求不会进入该采样路径。

## 推理参数策略

模型目录完成解析后，Gateway 按精确 `(upstream_model, upstream_api)` 查询不可变的内嵌转换 profile。[GitHub supported models 页面](https://docs.github.com/en/copilot/reference/ai-models/supported-models) 是当前 Copilot 支持名单、发布状态和官方 configurable reasoning 声明的事实源。动态 Copilot `/models` 与 `model_catalog_json` 仍决定账号实际可用性及精确 upstream ID/API；[客户端兼容矩阵](../compatibility/matrix.json) 仍决定客户端/版本合同。源码内嵌的模型转换矩阵不会发布模型，也不会授予客户端能力。

请求侧生成控制只在该精确 profile 声明已验证目标 wire 参数和合法档位时归一。Messages -> OpenAI 中显式 `output_config.effort` 优先；`adaptive` 请求 `xhigh`，manual budget 小于 4,000 / 小于 16,000 / 其它分别请求 `low` / `medium` / `high`。请求档位合法时原样保留；否则提升到不低于请求的最近合法档，超过模型最高档时取最高档。因此 GPT-5.5 的 `max` 降为 `xhigh`，GPT-5.6 的 `max` 保持不变。`thinking:disabled` 不注入 reasoning。Responses profile 写入 `reasoning.effort`，Chat profile 可写入 `reasoning_effort`；没有精确 profile 时两者都不注入。源 `thinking` 与 `output_config` 在 OpenAI 序列化前仍会删除并记录诊断。

adaptive-thinking bridge 只有在下游入口为 `/v1/responses`、模型目录目标为 Anthropic Messages、且精确 profile 声明 `adaptive_by_default` 时才启用；当前 Sonnet 5 与临时采用 reference 配置的 Opus 5 满足条件。原生 `/v1/messages` 与 Messages -> Responses 绝不会进入该逻辑。获授权的首轮会投影 `thinking.type=adaptive`，显式 Responses effort 按模型声明档位钳位，并删除 Anthropic thinking 不接受的 `temperature`/`top_p`。工具结果续轮只有在恢复了匹配的 signed thinking 历史后才继续 adaptive；缺少历史时由 route-local policy 发送 `thinking.type=disabled`。该判断只看当前轮（最后一条真实 user 消息之后的消息），因此历史中已结束的无签名工具轮不会让新的 user 请求被禁用 thinking。回放的 bridge reasoning item 关联到所在 assistant 轮（连续的 reasoning 与 assistant message item）的第一个 function call，中间夹有 assistant 文本也一样；连续的 thinking 块保持原顺序。这不扩大可恢复 signed thinking 的请求范围。原生 `disabled` 只有在精确 Messages profile 声明后才会被接受。

精确模型清单、thinking/display/effort 合法值与证据来源以部署版本对应的转换矩阵为准，不在文档重复维护。仅目录成员既不建立 active conversion profile，也不授予路由资格；reference profile 不等于 Copilot 实测证据。特别是 Opus 5 当前沿用 Sonnet 5 的 reference 配置，直连 API 的组合限制无法由独立字段 schema 表达，不应宣称为已验证的 Copilot 行为。

上述映射保留的是生成深度意图，不是协议身份。`display:"summarized"` 不会转换为 Responses summary 参数，因为已验证 Gateway 合同明确为 `supports_reasoning_summary_parameter:false`。其它方向仍保持协议原生，除非另有能力门禁；Gateway 不按模型名猜测 Chat provider 方言。

响应方向中，Chat reasoning text 可保留到 Chat，或重建为 Responses reasoning item。Chat 上游服务 Messages 客户端时，unsigned Chat `reasoning_content` 无法安全表示为 Anthropic thinking；response policy 会省略它并继续交付 final text/tool，不会伪造无签名 thinking block。仅在已授权的 Responses入口 → Anthropic上游路由中，返回方向的完整 signed `thinking` 或 redacted-thinking block才会以 `ghcp-anthropic-thinking-v1:` 前缀包装进 `reasoning.encrypted_content`；下一轮同一路由可在匹配 function call前恢复。原生 Messages继续按原生 block/signature透传，Messages → Responses继续保持原有 thinking/signature fail closed。payload只是 base64 transport state，不提供保密性，也不会进入日志。未知前缀、畸形 envelope、无签名 block、无关 Responses reasoning，以及 route-local bridge之外的 thinking继续 fail closed。这不代表请求侧存在统一 reasoning level。

## 入口协议字段

### OpenAI Chat Completions

入口：`POST /v1/chat/completions`，内部 `request_format=openai_chat`。

保留并归一化：

| 请求字段 | 归一化结果 | 说明 |
| --- | --- | --- |
| `model` | `Model` | 之后由模型目录映射为 upstream model |
| `stream` | `Stream` | 决定下游是否返回 SSE |
| `messages` | `Messages` | 原生 Chat 保留 typed `role`、`name`、`content`、`tool_calls`、`tool_call_id`、reasoning、refusal 和 audio 字段 |
| `tools` | `Tools` | OpenAI `function` tool 转为 canonical tool |
| `tool_choice` | `ToolChoice` | 保留并写入上游请求 |
| `max_tokens` / `max_completion_tokens` | `MaxTokens` | `max_tokens` 优先；没有时使用 `max_completion_tokens` |
| `user` | `Metadata.user` | sticky 备用输入；`user_binding` pool 会优先把它作为 `user_id`；不写入上游 `user` |
| `session` / `metadata.session_id` / `metadata.session` / `metadata.conversation_id` | `Metadata` | sticky 备用输入；`session_binding` pool 使用 `session_id` / `session` 作为 `session_id` |

保留到 `Params`，并在原生 Chat 路径的上游 body 中原名写出：

```text
temperature, top_p, stop, seed, response_format,
reasoning_effort, parallel_tool_calls, stream_options,
max_completion_tokens, presence_penalty, frequency_penalty, logit_bias,
logprobs, top_logprobs, service_tier, modalities, audio
```

只有客户端使用 `max_completion_tokens` 且没有同时发送 `max_tokens` 时才保留该字段，以维持原生 Chat 的 o-series 等严格行为。跨协议 builder 使用 canonical `MaxTokens`，并确定性改名为 Responses `max_output_tokens` 或 Messages `max_tokens`。`reasoning_effort` 只按原名透传，不会转换为 Responses `reasoning` 或 Anthropic `thinking`。

Chat 路由到 Copilot Responses 时，`temperature`、`top_p` 和 `stop` 由集中方向策略删除，并进入 normalized-field 诊断。可复现探针已经证明 Copilot Responses 会拒绝这些采样控制；Provider 在最终序列化时仍重复删除，作为最后防线。该路由上 `response_format` 不再以 Chat 字段名转发：受支持的子集写为 Responses `text.format`，`stream_options` 由网关消费。

拒绝或归一化：顶层、message、content part、image URL、tool call、tool、tool choice 与 cache-control envelope 中的未知可选字段会删除并按上述方式采样；未知 discriminator 和非法核心字段仍会拒绝。`metadata` 里除 `session_id`、`conversation_id` 外的键不会进入路由 metadata；图片 URL 不是 `http`、`https` 或 `data:image/*;base64,...` 时拒绝请求；图片 part 总数超过 20 或 data URL 超过 20 MiB 时拒绝请求。

### OpenAI Responses API

入口：`POST /v1/responses`，内部 `request_format=openai_responses`。

保留并归一化：

| 请求字段 | 归一化结果 | 说明 |
| --- | --- | --- |
| `model` | `Model` | 之后由模型目录映射为 upstream model |
| `stream` | `Stream` | 决定下游是否返回 Responses SSE |
| `instructions` | `ResponsesInstructions` / `System` | Responses → Responses 保留结构化值，同时把文本投影到 `System` |
| `input` string | `SourceResponses` / `Messages` | 保留为 typed user item，并投影为一条 user message |
| `input` array | `SourceResponses` / `Messages` / `System` | typed item 按顺序保留 ID/status，同时生成跨协议投影 |
| `input[].type=additional_tools` | `SourceResponses[].Tools` / `Protocol.ResponsesLite` | 保留 Responses Lite 嵌套的 function、custom 和 namespace 工具，并标记 typed 协议模式 |
| `tools` | `Tools` | OpenAI/Responses tool 转为 canonical tool |
| `tool_choice` | `ToolChoice` | 保留并写入上游请求 |
| `max_output_tokens` | `MaxTokens` | 上游 Responses 写为 `max_output_tokens` |
| `previous_response_id` | `Metadata.previous_response_id` | 仅当上游也走 Responses 时写回上游请求 |
| `user` | `Metadata.user` | sticky 备用输入；`user_binding` pool 会优先把它作为 `user_id` |
| `session` / `metadata.session_id` / `metadata.session` / `metadata.conversation_id` | `Metadata` | sticky 备用输入；`session_binding` pool 使用 `session_id` / `session` 作为 `session_id` |

解析到 `Params`：

```text
temperature, top_p, text, reasoning, reasoning_effort,
response_format, parallel_tool_calls, stream_options,
truncation, include, store, service_tier, context_management
```

方向策略会删除 Copilot Responses 上游不接受的 `temperature` 和 `top_p`，并把 JSON path 记录到 normalized-field 诊断；Provider 在最终序列化时再次删除。列表中的其它参数只在所选方向支持时按原名写入上游请求 body。

`reasoning` 和 `reasoning_effort` 只按原名透传；不会转换为 Anthropic `thinking`。

Responses `context_management` 只接受 `{ "type": "compaction", "compact_threshold": <正整数> }` 组成的数组。Gateway 仅在 Responses -> Responses 路径按原名保留该字段；未知可选 entry 字段会删除，容器错误、未知 entry type、字段缺失以及非正数或非整数阈值仍会在 provider dispatch 前拒绝。跨协议路径会丢弃该参数，因为目标协议不能保留 Responses 服务端 compaction 语义。

Copilot Responses 请求包含 `include=reasoning.encrypted_content` 时，无论客户端是否在白名单内，都会走有界兼容 fallback。Provider 只删除这个不支持的 include 值，列表因此为空时才省略 `include`。`codex_exec/<major>.<minor>.<patch>` 家族 User-Agent 与已认证 `codex-candidate` profile 的组合仍记录为 declared downgrade；运行时白名单不再钉死一个 Codex 版本。其它客户端记录一条结构化 WARN，只包含请求标识、route 和受控的 `provider_include_filtered` reason，同时递增 `applied_compatibility_fallback` 兼容指标。精确 CLI 版本继续作为发布证据身份，不进入请求路由键；其它语义校验保持不变。

Responses Lite 客户端可通过 `X-OpenAI-Internal-Codex-Responses-Lite: true` 标记请求，并把工具放在 `input` 首部的 `additional_tools` developer item 中。Gateway 只保存这个 typed 标记，不保存任意 header map；wire mode 可由该 header、`additional_tools` 或上述 Codex 家族 User-Agent 识别，但 wire mode 与 declared-downgrade 分类相互独立。目标为上游 Responses 时，嵌套工具在原 item 中重建且标记头继续转发；目标为上游 Chat 时，嵌套工具进入同一兼容 adapter。

跨协议恢复归一比 wire-mode 检测更严格：只有已认证且启用的 `codex-candidate` profile 与合法 `codex_exec/<major>.<minor>.<patch>` User-Agent 同时出现时，Chat/Messages 路由才可丢弃 Responses reasoning 历史 item；Messages 路由还会消费私有 Lite 标记，并在 compact 后历史以 assistant 开始时前置 `(continuing the conversation)`。伪造 Lite header、只有 Codex User-Agent 或其它 profile 都不能获得该降级。该适配只保证 text/stream resume 连续性，不会开启 matrix 中禁用的 `function_tools`、`compact` 或 WebSocket；Anthropic thinking/signature 响应仍 fail closed，因为当前没有已验证的往返编码。

OpenAI Responses 请求中的工具会保留在 canonical tool 记录中，用于诊断和转换元数据。发往 Copilot 上游时，Provider 直接保留 `function`，并对 `custom`、`tool_search`、`namespace` 使用 cc-switch 风格的 adapter：`custom` 包装成带固定 `input` 字符串参数的 function tool，并把原始定义写入 description；`tool_search` 包装成名为 `tool_search` 的 proxy function；`namespace` 展开其中的 function 和 custom 子工具，并把名称扁平化为 `<namespace>___<tool>`。经过严格校验的 `web_search` 只在原生 Responses 路径保留其 typed options；preview、带日期后缀、未知或跨协议的 web-search 类型会明确拒绝，不做猜测性规范化。强制 `tool_choice` 必须能解析到实际投影后的工具，否则在 dispatch 前拒绝；没有有效工具时只会省略中性的控制项。上游返回 tool call 后，adapter 会把转换后的 function 名称还原为 Responses 下游语义：`custom_tool_call` 使用 `response.custom_tool_call_input.*` 事件，`tool_search` 输出 `tool_search_call` item，namespace 子工具恢复原始 tool 名称并带回 `namespace` 字段，原生 `web_search_call` 的 action/lifecycle 则保持 typed Responses 输出。OpenAI Responses remote MCP tool（`type: "mcp"`）不受支持；由于 Gateway 没有 MCP discovery/执行 adapter，请求会在 provider dispatch 前拒绝。Namespace 的 `tools` 与 legacy `children` 集合都会验证；MCP、未知、畸形或其它不可投影 child 会 fail closed，不再被跳过。如果适配后没有有效 tool，会同时省略中性的 `tool_choice` 和 `parallel_tool_calls`。可用 `scripts/probe_stream_mcp.py` 对比 MCP 请求和无工具 baseline 的 SSE 事件形状。

最终上游 body 在序列化前会递归检查顶层 `tools` 和 Responses Lite `additional_tools.tools`。`function`、`custom`、`tool_search`、`namespace` 的 `description` 缺失、为 `null`、空字符串或纯空白时会补稳定的非空说明；已有非空说明保持不变，MCP、web search 等其它工具类型不改写。

转换：上游同为 Responses 时，会按原顺序重建 typed message、reasoning、function/custom/tool-search call/output item，并保留 identity/status；不支持的 custom/tool-search/namespace tool 仍通过兼容 adapter 包装成 function。跨协议时，顶层 text/image item 会合并成 user message，function call 转为 assistant tool call，output 转为 tool message（output 必须跟在具有相同 `call_id` 的 call 之后，非文本 output 部分被拒绝而不是压平成文本）；非 conversation item 不会生成幽灵空 user message，相邻 assistant 文本/function call 会合并为同一工具回合。其它 item 家族由语义门禁拒绝，除非上述 verified Codex resume 降级明确删除。

拒绝或归一化：已识别 item、content part、image URL、tool、tool choice、context-management 和 cache-control envelope 中的未知可选字段会删除；未知 item/content type 与非法核心字段仍会拒绝。`metadata` 除 `session_id`、`conversation_id` 外不会进入路由 metadata；图片校验规则与 Chat Completions 相同。

### Anthropic Messages

入口：`POST /v1/messages`，内部 `request_format=anthropic_messages`。

保留并归一化：

| 请求字段 | 归一化结果 | 说明 |
| --- | --- | --- |
| `model` | `Model` | 之后由模型目录映射为 upstream model |
| `stream` | `Stream` | 决定下游是否返回 Anthropic SSE |
| `system` string / array | `SystemBlocks` / `System` | 有序 typed block 保留，text 另行投影到 `System` |
| `messages` | `SourceMessages` / `Messages` / `System` | 原生 block 按顺序保留，同时生成跨协议 text/tool 投影 |
| `tools` | `Tools` | 保留 `name`、`description`、`input_schema`、`cache_control`；布尔 `eager_input_streaming` 作为客户端 hint 消费但不转发 |
| `tool_choice` | `ToolChoice` | `any` 映射为 `required`；`tool` 映射为 OpenAI function choice |
| `max_tokens` | `MaxTokens` | 上游 Chat 写为 `max_tokens`；上游 Responses 写为 `max_output_tokens` |

透传到 `Params`：

```text
temperature, top_p, top_k, stop, thinking, output_config, context_management, metadata
```

其中 `stop_sequences` 会重命名为 `stop`。`thinking` 与 `output_config` 在原生 Messages 保持原样；目标为 OpenAI 时，仅当精确模型 profile 声明 `reasoning.effort` 或 `reasoning_effort` 才投影生成深度意图，随后删除源字段；没有 profile 的目标只删除，不注入 provider 方言。`context_management` 在两个 OpenAI 目标都会删除。`tool_choice.disable_parallel_tool_use:true` 映射为 OpenAI `parallel_tool_calls:false`；反向转换时，显式 OpenAI `false` 在存在工具时映射为 Anthropic `tool_choice.disable_parallel_tool_use:true`。原生 Messages 流式响应会把最终 `message_delta` 上 object 类型的 `context_management` 保留在相同位置；非 object 值或其它事件上的同名字段仍视为上游协议错误。Anthropic `metadata` 仍是上游 body 参数；绑定池也会读取 `metadata.user_id` / `metadata.user` 作为 `user_id`，读取 `metadata.session_id` / `metadata.session` 作为 `session_id`。

Typed parser 识别 `thinking.display` 的 `omitted` 与 `summarized`。Chat/Responses 目标由方向策略删除完整 Anthropic-only `thinking` 对象，并把 `$.thinking` 记录为 normalized；原生 Copilot Messages 则按精确模型 profile 校验 thinking type、budget、display 与 effort。仅在没有 profile 时采用只允许 `display:"omitted"` 的保守 fallback，此时 `summarized` 在 semantic boundary 被拒绝。其它 display 值仍属于 parser 错误。

原生保真范围包括 `text`、`image`、`tool_use`、`tool_result`、tool-result `is_error`、带 signature 的 `thinking`、`redacted_thinking`、`cache_control` 和 `context_management`。跨协议投影普通 tool use/result、图片和文本；thinking/redacted-thinking 历史、`is_error` 与 Anthropic cache metadata 会带 path 诊断删除，因为 OpenAI 投影本来就不携带它们。带图片的 tool-result content 在取得已验证的多模态 function-output 合同前继续 fail closed。

拒绝或归一化：已识别 message、block、image source、function tool、tool choice、thinking、output config 与 cache-control envelope 中的未知可选字段会删除；未知 block/tool-choice/image-source discriminator 与非法核心字段仍会拒绝。Cherry Studio 生成的布尔 `tools[].eager_input_streaming` 会被丢弃，非布尔值仍返回带字段路径的 `400`；只在 `cache_control` 位置出现的 `"[Circular]"` 序列化占位符会被清除，不影响正文或 tool schema 中的同名字符串。发往 Anthropic 前会删除空/纯空白 text block；删除后没有有效 message content 的请求在本地拒绝，不再变成上游 400。转换后的并行 function call/result 会合并为一条 assistant tool-use turn 和紧随的一条 user tool-result turn，且 tool_result 排在普通 user 文本之前。图片校验规则与 Chat Completions 相同。原生 Messages 不转发任意 header 或 raw JSON 字段。

## 归一化层字段

`CanonicalRequest` 是协议层和 provider/router 之间的边界。

| Canonical 字段 | OpenAI Chat 来源 | Responses 来源 | Anthropic 来源 | 说明 |
| --- | --- | --- | --- | --- |
| `Format` | endpoint | endpoint | endpoint | `openai_chat` / `openai_responses` / `anthropic_messages` |
| `UpstreamAPI` | 模型目录 | 模型目录 | 模型目录 | 可为空；provider 会按下游入口兜底 |
| `Model` | `model` | `model` | `model` | 写入上游前已解析为 upstream model |
| `ModelConversion` | 无 | 无 | 无 | 模型目录解析后附加的内嵌精确模型参数 profile；不是客户端输入，也不决定运行时可用性 |
| `Stream` | `stream` | `stream` | `stream` | 只决定下游响应格式；provider 流式请求会强制上游 `stream=true` |
| `System` | 无独立字段 | `instructions` + `developer/system` input 文本 | `system` | 上游 Chat 会把它前置为一条 system message；上游 Responses 写为 `instructions` |
| `Messages` | `messages` | `input` | `messages` | 内容 part 会统一为 text/image/tool call/tool result 表达 |
| `SourceResponses` / `ResponsesInstructions` | 无 | typed `input` item / `instructions` | 无 | 仅用于 Responses → Responses 保真 |
| `SourceMessages` / `SystemBlocks` | 无 | 无 | 有序原生 block | 仅用于 Messages → Messages 保真 |
| `Tools` | `tools` | `tools` | `tools` | 统一为 `type/name/description/input_schema/cache_control` |
| `ToolChoice` | `tool_choice` | `tool_choice` | `tool_choice` 转换后 | 不是所有协议的原始形状都能完整保留 |
| `MaxTokens` | `max_tokens` / `max_completion_tokens` | `max_output_tokens` | `max_tokens` | 写到上游时按目标 API 改名 |
| `Params` | 白名单透传字段 | 白名单透传字段 | 白名单透传字段 | 不是 arbitrary body；只包含 parser 明确收集的字段；reasoning/thinking 保持协议原生形状 |
| `Metadata` | `user`、部分 `metadata` | `user`、部分 `metadata`、`previous_response_id` | 无 | 用于 sticky 或 Responses continuation；不会整体发往上游 |
| `Protocol` / `Compatibility` | 无 | Responses Lite 标记 | version/beta token 与已计算开关 | typed policy 输入，不是通用 header map |

`CanonicalResponse` 保留公共 text/tool 投影；原生路径还保留有序 Anthropic content block 或带 identity/status 的 Responses output item。`StreamEvent` 可携带原生 response/message ID、block/item index、signature delta、stop/incomplete reason 和 usage，同时仍可投影到其它下游协议。

## 发往 GitHub Copilot

Provider 按 `CanonicalRequest.UpstreamAPI` 选择上游路径；为空时，`openai_responses` 默认走 `/v1/responses`，其它入口默认走 `/chat/completions`。因此灰度期原生 Messages 必须使用显式模型目录 override。

### 上游 Chat Completions

路径：`POST https://api.githubcopilot.com/chat/completions`。

| 上游字段 | 来源 |
| --- | --- |
| `model` | `CanonicalRequest.Model` |
| `messages` | `System` 前置为 system message，再追加 `Messages` |
| `tools` | Chat 工具直接重建；Responses 的顶层及 `additional_tools` 工具经兼容 adapter 重建为 function tool shape |
| `tool_choice` | `ToolChoice`；无工具时可省略中性的 `auto`/`none`，`required` 或具名选择必须先通过语义验证并解析到实际工具 |
| `max_tokens` / `max_completion_tokens` | `MaxTokens`；客户端使用 `max_completion_tokens` 时保留该字段名 |
| 透传字段 | `Params` 原名复制 |

如果最终有效的上游 tool 列表为空，会省略中性的 `auto`/`none` 和 `parallel_tool_calls`；没有匹配投影工具的 `required` 或具名选择已由语义验证拒绝。一些严格的 Chat 兼容上游会拒绝“没有 tools 但带工具控制参数”的请求。

### 上游 Responses

路径：`POST https://api.githubcopilot.com/v1/responses`。

| 上游字段 | 来源 |
| --- | --- |
| `model` | `CanonicalRequest.Model` |
| `input` | 同协议请求使用 `SourceResponses`，包括 Responses Lite `additional_tools`；其它请求把 `Messages` 投影为 Responses item |
| `instructions` | 同协议请求使用结构化 `ResponsesInstructions`；其它请求使用 `System` |
| `tools` | 顶层 `Tools` 重建为 Responses tool shape；Responses Lite 工具保留在 `additional_tools.tools` |
| `tool_choice` | `ToolChoice`；无工具时可省略中性的 `auto`/`none`，`required` 或 typed 选择必须先通过语义验证并解析到实际工具 |
| `max_output_tokens` | `MaxTokens` |
| `previous_response_id` | `Metadata.previous_response_id` |
| 透传字段 | `Params` 原名复制 |

上游重建时的内容转换：

| Canonical 内容 | Chat 上游 | Responses 上游 |
| --- | --- | --- |
| text part | 原样放入 message content | user/tool 为 `input_text`，assistant 为 `output_text` |
| image part | `image_url` | `input_image`，保留 url/detail |
| assistant tool call | `tool_calls` | `function_call` input item |
| tool result | `tool` message + `tool_call_id` | `function_call_output` input item |
| `cache_control` | 尽量保留在 tool/content part | 尽量保留在 tool/content part |

对于 Copilot Responses 上游，过长的 `call_id` 会被稳定缩短，以满足上游 64 字符限制；对应的 `function_call_output` 会使用同一个缩短后的 ID。

如果最终有效的上游 tool 列表为空，Responses 上游也会省略中性的 `auto`/`none` 和 `parallel_tool_calls`；没有匹配投影工具的 `required` 或 typed 选择已由语义验证拒绝。当前 Copilot Responses 上游会拒绝 remote MCP tool（`type: "mcp"`），因此 request validator 会在路由或 provider dispatch 前拒绝这类请求。

### 上游 Anthropic Messages

路径：`POST https://api.githubcopilot.com/v1/messages`。

Provider 从 `SystemBlocks` 和 `SourceMessages` 重建有序原生 block，并重建原生 tools/tool choice、`max_tokens`、stop sequences、thinking 和 metadata。`Anthropic-Version` 使用 typed 客户端值，缺省为 `2023-06-01`；beta token 经过已验证白名单；vision header 从 typed 图片内容推导。Authorization 与 Copilot identity header 始终由服务端生成。stop sequences 始终以 `stop_sequences` 字符串数组发送，`tool_use.input` 始终是 JSON 对象（见上文请求侧保真规则）。

## 响应适配

上游响应先解析为 `CanonicalResponse` 或 `StreamEvent`，再按客户端原始入口重建为对应协议。

| 客户端入口 | 非流式响应 | 流式响应 |
| --- | --- | --- |
| OpenAI Chat | `chat.completion` | `chat.completion.chunk` + `[DONE]` |
| OpenAI Responses | `response` | `response.created`、`response.output_text.delta`、`response.completed` 等事件 |
| Anthropic Messages | Anthropic message shape | `message_start`、`content_block_delta`、`message_delta`、`message_stop` 等事件 |

Usage 会统一为 input/output/cached/reasoning tokens，仅用于统计，不再用于 Token 配额控制；金额、价格与费用估算不再输出或用于准入。Canonical `InputTokens` 采用 inclusive 口径，即 fresh input + cache read + cache write；因此 Chat/Responses 输出 inclusive 总量与 cached detail，而 Anthropic 输出会从 `input_tokens` 扣除两个 cache 子桶，并分别写入 `cache_read_input_tokens` / `cache_creation_input_tokens`。九条路由均满足 `fresh + cache_read + cache_creation == canonical input`。内部来源明确为 `upstream`、`estimated` 或 `missing`，并同时持久化到 provider-attempt journal 与 usage ledger。上游缺失 usage 时，客户端 JSON 会省略该字段，不再伪造零值对象；上游显式返回的全零对象仍会保留。Responses 流式 usage 会同时包含 OpenAI 风格的 `input_tokens_details.cached_tokens`、`output_tokens_details.reasoning_tokens`，以及网关扩展的 cache 字段。Chat usage 无论是否流式，非零时都包含 `prompt_tokens_details.cached_tokens` 与 `completion_tokens_details.reasoning_tokens`；非流式响应还保留网关扩展字段。

流式完成语义是显式的：Chat 只有在先收到已校验的非空最终 `finish_reason` 后才接受 `[DONE]`，EOF 也只能在已有同一终态证据时完成；Responses 上游必须出现 `response.completed` 或 `response.incomplete`，output/content/item done 事件都不能作为 response 级终态证据；原生 Messages 只有收到 `message_stop` 才成功。畸形 Chat SSE JSON 会立即终止；Messages 在接受 `message_stop` 前会校验每个 content block index 的 start/delta/stop 类型与生命周期。同协议 Responses 保留上游 response ID 与 output/content/summary index。GitHub Copilot 可能在同一 `output_index` 的每帧轮换 `item_id`；收到显式 `response.output_item.added` 后，Gateway 以该 index 和 item kind 为准，保留首帧 item ID，并把后续 frame ID 归为别名，避免每个 token 被拆成独立 output item。真实的隐式多 item 与 kind 冲突仍保持分离或 fail closed。所有下游 Responses JSON event 都会获得从 0 单调递增的 `sequence_number`；标准 done/completed 终态快照仍携带完整文本，但不会被重新播放成 text delta。同协议 Messages 保留 block index、thinking signature、tool ID、stop reason、`stop_sequence` 和 usage。Chat、Responses、Messages 非流 body 都必须只含一个 JSON 值，随后为 EOF。Responses incomplete 会返回客户端，并按 `incomplete` 而非 `success` 记账。failed event、读错误、畸形 frame、尾随 JSON 和提前 EOF 都会形成协议失败，不会伪造成功终态。

Responses refusal item 保持为原生 Responses 语义。非流式 refusal 如果路由到 Chat 或 Messages，会在序列化前拒绝；流式 refusal event 会成为上游协议失败而不是 text delta，因此不会被伪装成普通跨协议输出。

跨协议终态只在语义等价时归一化：`end_turn`/`stop_sequence` 转为 Chat `stop`，`tool_use` 转为 `tool_calls`，`max_tokens`/`length` 转为 Responses `incomplete: max_output_tokens` 或 Chat `length`。已输出部分工具调用不能覆盖 `length`。其它来源协议专属终态 fail closed。

原生 Responses 分别保留 response 与输出项的状态，包括 incomplete 输出项。只存在于终态快照的 reasoning 项，即使摘要为空也保留其 ID 和加密续接状态。将输出回放为原生 Responses 输入时保留 message `phase`；目标协议无法表达的 phase 会被拒绝，而不是静默删除。

响应侧保真规则（由流写入器与网关收尾逻辑执行）：

- 响应级终态优先于工具项是否存在：Responses `incomplete: max_output_tokens` 即使已有 completed 的 function item，也转为 Chat `finish_reason:"length"` 或 Messages `stop_reason:"max_tokens"`，已完成的 item 保留。
- Responses 流失败或不完整结束时不为未结束的 item 伪造成功：只有收到原生 `output_item.done` 的工具 item 才算完成；仍开放的工具不发 `arguments.done` / `output_item.done`，在失败快照中为 `incomplete`，未观测到 usage 时不伪造 usage。来自 Chat 或 Messages 源的工具没有原生 done 事件，失败时一律视为开放。
- 原生 Responses 的 `output: []` 对 Responses 客户端保持为空（流式与非流式一致）；只有产生了文本的 Chat 或 Messages 源才会合成 `message` item，且带 `id` 与 `status`。
- Messages 上游服务 Chat 或 Responses 客户端时，`content_block_start` 自带的初始文本会送达，Chat `tool_calls[].index` 从 0 开始按工具计数，与 Messages block index 无关。原生 Messages 保留上游 block index。所有 Chat 客户端的每个 `tool_calls[].index` 至多输出一次 `id`、`type` 与 `function.name`，后续增量只带 `index` 与 `function.arguments`，因为 OpenAI 客户端会拼接增量。
- Chat 上游可能把工具身份分帧（先 `id`/`type`，后 `name` 与参数）。面向 Responses 与 Messages 客户端时，写入器缓存这些增量直到 `id` 与 `name` 都已知，缓存上限复用 8 MiB 帧上限；身份始终不全或超限时以协议错误结束（`incomplete_tool_call_identity`、`tool_call_identity_buffer_exceeded`）。Messages content block 顺序按身份补全顺序。这类转换失败账本记为 `error`（`outcome_unknown`），不惩罚账号；只有写客户端连接失败才记为 `canceled`。
- Chat 流的每个 chunk 都带 `id`、`object`、`created`、`model`，首个 chunk 为 `delta:{role:"assistant",content:""}`。只有设置了 `stream_options.include_usage:true` 的客户端才会收到 usage：它位于 finish chunk 之后、`[DONE]` 之前，是单独的 `choices:[]` chunk，含 `prompt_tokens`、`completion_tokens`、`total_tokens`，非零时附 `prompt_tokens_details.cached_tokens` 与 `completion_tokens_details.reasoning_tokens`。网关对 Chat 上游始终请求 usage 以保证账本完整，并消费客户端的选择。
- 用量账本把“上游流或响应上最后观测到的 usage 快照”与上游结果、交付状态分开保存。客户端取消、客户端写失败、上游 error 事件或转换失败时，该次尝试以 `outcome_unknown` 收尾并带该快照及其来源（未观测到则为 `missing`）；不等待末帧、不估算、不多写一次数据库，并发租约仍会释放。
- 原生 Messages 上游的 `error` 事件仅在白名单 `overloaded_error` 与 `rate_limit_error` 时把类别带给客户端（Messages 客户端保持原名；Chat 与 Responses 客户端分别收到 `server_error` 与 `rate_limit_exceeded`），文案使用网关固定文本而非上游原文。其余类别（包括池内账号的认证、权限错误）一律保持通用 `stream_error`，避免把账号故障伪装成客户端自己的凭据错误。
- 上游 SSE 分帧接受 LF、CRLF 与单独的 CR 换行（含 CRLF 被切在两次 read 之间）、多行 `data:` 与注释；单个事件仍限 8 MiB，未完成事件只在可能完成时才扫描，而不是每次 read 都重扫。

真实网关探针与原始 frame 的隐私边界见[人工验证](runbooks/manual-validation.zh.md)，不把一次本地调试结果当作新的客户端合同。

## 丢失与失真注意事项

- 已识别请求 envelope 中的未知可选字段和跨协议固定表中的不可表达参数会被删除；未知 discriminator、role、必填字段和非法核心类型仍会带方向与 JSON path 被拒绝，丢弃字段不会进入 `Params` 或到达 Copilot。
- 客户端 header 默认不透传；认证、sticky、account-binding 等输入只影响 Gateway 自身逻辑。
- `user`、`session`、`metadata.session_id`、`metadata.conversation_id` 不会成为上游 `user`。
- `user_binding` 使用 OpenAI Chat/Responses 的 `user`、Anthropic `metadata.user_id` / `metadata.user` 或 `X-GHCP-User` 作为 `user_id`；`session_binding` 使用 request/metadata session 字段或 session header 作为 `session_id`。
- Responses 的 `previous_response_id` 只有在目标上游 API 也是 Responses 时才会保留；跨协议路由会在 dispatch 前拒绝。
- 跨协议投影会把 Responses `developer`/`system` input 和 Anthropic system text 合并为一个 `System` 字符串；同协议 typed source 字段仍保留有序 block/item。
- Chat 的纯文本 `system`/`developer` message 会变成 Anthropic 顶层 `system`；非文本内容会被拒绝，而不是写成非法 Anthropic message role。
- Anthropic `tool_choice.any` 会变成 OpenAI 风格 `required`；`tool_choice.tool` 会变成 function choice。
- Anthropic `stop_sequences` 会改名为上游 `stop`；返回的具体 `stop_sequence` 值在 Chat/Responses 输出中省略，但保留等价终态原因。
- 未知 Responses item/content type 和未知 Anthropic block type 会被拒绝，不会作为任意 JSON 透传。
- 原生非流式 Responses 保留 message、reasoning、function、custom、tool-search output item；未知上游 item 家族属于协议错误。
- 原生 Responses 的 `reasoning.content`（`reasoning_text` 片段）仅在 Responses → Responses 时原位转发（非流输出与流式 item 事件），客户端在 `input` 中回放时也会原样发往上游；不会并入 `summary`，不写日志、不持久化，也不会输出给 Chat 或 Messages 客户端；网关不披露超出上游已返回给该客户端的内容。
- 非流式上游成功响应体有大小上限；流可配置可选的期限与 `: keepalive` SSE 注释，见 [operations](operations.zh.md) 中 `provider.max_response_bytes` 与 `provider.stream_*` 行。
- 跨协议流会重建兼容 shape，并把来源 lifecycle/block/item identity 的省略声明为已知 shape 归一化；Anthropic cache metadata 与等价 stop-sequence 值可省略，refusal、没有已验证桥接的 reasoning/thinking signature、非 final message phase、tool namespace/type 等不可表达语义会在 payload 写出前 fail closed。