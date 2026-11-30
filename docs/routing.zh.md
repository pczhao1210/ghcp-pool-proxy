# Routing 规则

本文是 Gateway 路由的唯一主文档，覆盖固定 Client-Pool 归属、pool 分配模式、sticky、负载均衡、并发、risk score 和 sticky 指标。协议字段如何解析、转换、丢弃或透传见 [protocol.zh.md](protocol.zh.md)。

## 目录

- [执行顺序](#执行顺序)
- [固定 Pool 归属](#固定-pool-归属)
- [Pool 分配模式](#pool-分配模式)
- [候选账号过滤](#候选账号过滤)
- [负载均衡策略](#负载均衡策略)
- [Sticky 亲和](#sticky-亲和)
- [Sticky Overflow 与并发](#sticky-overflow-与并发)
- [Risk Score 与账号状态](#risk-score-与账号状态)
- [限流与并发](#限流与并发)
- [指标](#指标)
- [调优建议](#调优建议)

## 执行顺序

```mermaid
flowchart TD
  A["请求进入 Gateway"] --> B["认证 API key / client profile"]
  B --> C["协议 parser -> CanonicalRequest"]
  C --> D["模型目录 exposed -> upstream"]
  D --> E["校验 canonical 请求语义"]
  E --> F["使用 client profile pool_id"]
  F --> G{"pool allocation_mode"}
  G -->|"user_binding / session_binding"| H["standard identifier -> DB/Redis binding"]
  G -->|"shared"| I["计算 affinity key / 查 sticky target"]
  H --> J["强制选择绑定账号"]
  I --> K["preferred sticky 或负载均衡选择"]
  J --> L["Redis 并发 lease"]
  K --> L
  L --> M["记录 attempt 并原子执行全局及账号 RPM 准入"]
  M -->|"准入成功且 journal 已确认"| N["调用 Copilot provider"]
  M -->|"账号拒绝；shared 或本次新建 binding"| G
  N --> O["记录 usage / risk / sticky 指标"]
```

路由热路径使用内存快照，数据来源于 PostgreSQL。Gateway 启动时加载一次 pool、pool account 和 active account bindings，之后每 30 秒刷新。Redis 用于 sticky map、account-binding 热缓存、并发 lease 和分布式热状态。

## 固定 Pool 归属

路由只有一条确定的归属链：

```text
API key -> enabled client profile -> 一个具体 pool -> 一个可用账号
```

规则：

1. 每个 client profile 必须有 `pool_id`。API key 只有解析到 enabled profile 和具体 pool 后才能路由。
2. 指定 pool 必须存在且 active。pool 缺失、disabled 或容量耗尽时 fail closed；Gateway 不会回退到其它 pool。
3. 协议和模型目录只负责请求格式与模型映射，不参与选 pool。同一 Client 的 Chat Completions、Responses 和 Anthropic Messages 请求始终进入同一个 pool。
4. 每个账号只能属于零个或一个 pool，PostgreSQL 使用账号 membership 唯一约束保证这一点。
5. 移动账号必须调用带 `expected_pool_id` 的 batch assignment API。移动在一个事务中完成；stale membership 会回滚整批操作；active user/session binding 会阻止移动，必须先 Release。
6. `RouteContext` 只携带已分配的 `pool_id` 和解析后的 model；Router 只在这个 pool 内选账号。

## Pool 分配模式

Pool 有三种分配模式。

| `allocation_mode` | 行为 |
| --- | --- |
| `shared` | 多用户共享池内账号；sticky 是偏好，负载和健康可以触发 rebind |
| `user_binding` | 按标准请求 `user_id` 把用户绑定到一个账号；绑定 active 期间账号独占 |
| `session_binding` | 按标准请求 `session_id` 把会话绑定到一个账号；绑定 active 期间账号独占 |

### Binding Pool

`user_binding` 和 `session_binding` pool 的绑定关系以 PostgreSQL 为事实源，Redis 只做热缓存。绑定 key 分别是：

```text
user_binding: client_profile_id + pool_id + lower(trim(user_id))
session_binding: client_profile_id + pool_id + lower(trim(session_id))
```

规则：

- `user_id` 优先读取 OpenAI Chat/Responses 的 `user` 字段、Anthropic `metadata.user_id` 或 `metadata.user`；`X-GHCP-User` 可作为 header fallback。
- `session_id` 优先读取请求 `session_id` / `session` 或 `metadata.session_id` / `metadata.session`；`X-GHCP-Session-ID` 和 `X-Claude-Code-Session-Id` 可作为 header fallback。
- 同一 `client_profile_id + pool_id + user_id/session_id` 只能有一个 active binding。
- 同一账号同一时间只能被一个 active binding 占用。
- 首次绑定只从该 pool 中选择未被 active binding 占用的账号。
- 首次绑定账号排序：低账号 `priority`、低 `risk_score`、高 pool membership `weight`、低账号 `id`。
- 每次命中会刷新 `last_used_at` 和 `expires_at`；默认 `user_binding` 7 天不用后过期，`session_binding` 5 分钟不用后过期；pool 的 `binding_ttl_seconds` 可覆盖默认值。
- 绑定池使用 pool 的 `binding_max_concurrency` 作为有效并发上限，默认值是 10，不修改账号原始 `max_concurrency`。
- 已准入 binding 通过过期或 Dashboard pool 展开详情中的手动 `Release` 解除；本次新建 binding 若准入失败则回滚。Release 或回滚会为该 binding ID 在 Redis 留下 30 分钟墓碑，因此在释放之前读取过该 binding 的路由刷新无法写回其预留或 user/session 目标；这类刷新会被丢弃并基于最新状态重试。若刷新发现账号被一个 PostgreSQL 已不再列为 active 的 binding 占用，会按持有者自身 ID 清理该预留并重试一次。
- 绑定账号不可用、seat 不可用或达到并发上限时请求失败，不会自动换到其它账号。
- 普通 `shared` pool 会避开 active binding 占用账号。

## 候选账号过滤

普通选择和绑定账号强制选择都必须通过候选过滤。

| 检查 | 当前行为 |
| --- | --- |
| Pool 状态 | pool 必须存在且 `status` 为空或 `active` |
| Account 状态 | 只有 `active` 账号可用 |
| Seat 状态 | org/business/enterprise seat 只接受空值、`active`、`assigned` |
| Reserved 账号 | active binding 占用的账号不可被 shared pool 选择；绑定请求只允许自己的 required account |
| 进程内并发 | `current_concurrency < effective_max_concurrency`；绑定池优先使用 pool 的 `binding_max_concurrency`，否则使用账号 `max_concurrency`；非正数按 1 处理 |
| 排除列表 | sticky overflow、并发 rebind 时可临时排除旧账号 |
| 账号级模型权限 | `require_fresh` profile 要求解析后的 upstream model/API 具备当前完整版本的 `available/passed` 证据；缺失、旧版、过期、失败或 mismatch 都会拒绝 |

候选集为空时会进入 Gateway 错误映射；对外状态码与内部路由原因的对应关系见 [operations.zh.md](operations.zh.md)。

模型目录控制 Gateway 对外暴露的模型。Schema 19 保存逐账号 discovery/probe 证据，client profile 显式选择 `model_entitlement_policy=allow_unknown` 或 `require_fresh`。严格请求从最近一次完整 evidence version 捕获不可变 allowlist；普通、sticky、required-account、Redis 并发重选、RPM 重选，以及 user/session binding 创建与恢复都复用它。已有 binding 的账号不再合格时会 fail closed，不会静默创建第二条 binding。证据 expiry 在请求 plan 创建时判断。`allow_unknown` 是兼容默认值，不按证据过滤，因此这类 pool 仍应保持模型集合一致。

## 负载均衡策略

`load_balance_strategy` 归 pool 所有，只在指定 pool 内的普通选择中使用。user/session binding 的首次绑定账号选择使用独立排序，不走这些策略。

| 策略 | 排序逻辑 | 适用场景 |
| --- | --- | --- |
| `risk_weighted` | 低 `risk_score`、低当前并发、高 membership `weight`、低账号 `priority` | 默认策略，健康优先 |
| `least_concurrency` | 低当前并发、高 `weight`、低 `risk_score`、低账号 `priority` | 账号质量接近，希望摊平即时负载 |
| `round_robin` | 按账号 `priority`、`id` 排序后轮询 | 测试、均匀试探、风险差异小的池 |

如果 sticky target 仍在候选集中，Router 会先选 sticky target，再考虑上述排序。因此 sticky 是候选集上的优先偏好，不是绕过过滤的安全通道。

## Sticky 亲和

Sticky map 按 pool、model 与哈希后的亲和输入隔离。当前 Redis protocol v2 的正向 key 为：

```text
ghcp:v2:e<epoch>:{sticky:<affinity_hash>}:forward:<pool_id>:<model> -> account_id
```

请求成功后写入或刷新 sticky target；账号级反向索引与过期索引用于失效和清理。这些是版本化的内部 key，不是运维 API；旧 `sticky:*` key 属于 protocol v1，不可混入 v2 恢复流程。

Sticky policy（`sticky_mode`）：

| 策略 | 行为 |
| --- | --- |
| `none` | 不生成 affinity key，不使用 sticky |
| `soft` | 默认；优先 sticky target，但允许负载过高时 overflow |
| `strict` | 尽量保持同一账号；仍不能绕过账号状态、seat 或硬并发限制 |

Affinity strategy（`affinity_strategy`）：

| 策略 | 行为 |
| --- | --- |
| `session_then_prefix` | 默认；优先使用第一个可用的 session key，没有时 fallback 到 prompt prefix hash |
| `prefix_only` | 忽略 session key，始终使用 system prompt、首个 user 上下文和 tools schema 的 hash，适合 prompt cache 亲和 |

Session key 优先级：

1. client profile 自定义 `sticky_session_header`
2. `X-Claude-Code-Session-Id`
3. `X-GHCP-Session-ID`
4. `X-Session-ID`
5. `X-Conversation-ID`
6. `X-Claude-Code-Agent-Id`
7. `X-Claude-Code-Parent-Agent-Id`
8. `X-GHCP-Workspace`
9. `X-GHCP-Project`
10. body metadata 中的 `session_id`、`conversation_id`、`user`

`session_then_prefix` 没有 session key 时会 fallback 到 prefix hash；`prefix_only` 始终使用 prefix hash 并忽略 session header。Affinity key 默认包含 client profile、协议、模型和 session/prefix 材料，只保存 hash，不保存 prompt 明文。`sticky_mode` 只接受 `soft`、`strict` 和 `none`；需要 prefix 亲和时使用 `affinity_strategy=prefix_only`。

## Sticky Overflow 与并发

并发有两层：Router 的进程内计数用于快速过滤和排序；Redis lease 是多 gateway 实例下的硬门槛。Gateway 在选中账号后使用当前 protocol/epoch 的账号命名空间申请租约（v2 为 `ghcp:v2:e<epoch>:{acct:<account_id>}:concurrency`）。容量拒绝表示达到跨实例并发上限；Redis 错误则作为依赖故障 fail closed，不能等同于容量已满。

Soft sticky 下，如果 sticky target 可用，Gateway 会检查“当前请求进入前已有并发”的负载比例：

```text
load_ratio = existing_concurrency_before_this_request / max_concurrency
```

当 `load_ratio > max_sticky_load_ratio` 且存在替代账号时，Gateway 会释放旧账号并 overflow 到其它候选账号。默认 `max_sticky_load_ratio` 是 `0.85`。`strict` 模式只跳过这个比例型 overflow，不会突破 `max_concurrency`。

如果 required user/session binding 账号达到有效并发上限，请求直接失败；不会 rebind。

## Risk Score 与账号状态

Risk score 是账号级健康分，数值越高风险越高。候选过滤只接受 `active` 账号，因此进入 `degraded`、`quarantined`、`revoked` 后都不会再接请求。

默认失败增量：

| 事件 | 分值变化 |
| --- | --- |
| `auth_expired` / 上游 401 | `+20` |
| `permission_denied` / 上游 403 | `+20` |
| `rate_limited` / 上游 429 | `+10` |
| `upstream_5xx` | `+5` |
| `network_error` / `network_timeout` | `+3` |
| 其它失败 | `+5` |
| 成功请求或探针成功 | `-1`，最低到 0 |

状态阈值：

| 条件 | 目标状态 | 路由影响 |
| --- | --- | --- |
| `risk_score >= 70` | `degraded` | 不再进入候选集 |
| `risk_score >= 90` | `quarantined` | 不再进入候选集，等待恢复或人工处理 |
| 恢复成功 | `active` 且 risk 重置 | 重新进入候选集 |

状态机允许 `active -> quarantined` 直接隔离：`active` 账号单次失败后 `risk_score` 达到或超过隔离阈值（90）时，不经过 `degraded` 直接进入 `quarantined`；分值在 70–89 时进入 `degraded`，继续升高后再 `degraded -> quarantined`。

## 限流与并发

Gateway 在选择账号并通过并发准入后，在 Redis 中原子检查并占用全局及账号级 RPM 窗口容量；账号拒绝不会占用全局容量。全局限流拒绝立即终止；账号级拒绝可在同一不可变 route plan 内尝试其它合格账号，并排除已拒绝账号，不跨 pool，也不重试已派发的上游调用。已有 user/session binding 在绑定账号上 fail closed；新建 binding 只有在未被并发请求接用时才允许回滚。候选耗尽时保留原限流错误；依赖故障返回 503。Redis 并发耗尽与绑定冲突和本地计数路径一样返回 429；Redis 错误或预留结果未决返回 503。粘性负载规避只是软偏好：其它候选全部准入失败后，粘性账号获得最后一次尝试（仅多一轮准入，绝不重复上游调用）。Provider attempt journal 继续用于派发所有权和 usage 持久化。

代理不再提供费用或 Token 配额；费用与消费额度由 GitHub 后台管理。RPM 保护默认开启：`BUDGET_MAX_RPM_PER_ACCOUNT=60`，100 账号聚合上限为 `BUDGET_MAX_RPM_GLOBAL=6000`；任一值设为 `0` 可关闭对应 RPM 检查。RPM 使用 Redis 原子滑动窗口，窗口满时直接返回 429，不在 Gateway 内等待。Gateway 会周期性刷新 Dashboard 保存的 RPM 设置，环境变量只是启动默认值；数据库中已保存的 RPM 值仍优先。历史配额设置不再生效，也不在 Admin API 或 Dashboard 中展示。

合法的客户端显式输出上限保持原值，包括 `max_tokens`、Chat `max_completion_tokens` 和 Responses `max_output_tokens`。省略输出上限时保留 provider 行为，不再添加配额派生的输出上限。模型上下文/输出限制、协议校验和 thinking `budget_tokens` 属于模型及请求语义，继续保留。

Token、缓存、reasoning tokens 和 token type/count 统计继续用于监控与对账。不再执行 Token 预留、结算、退款、配额补偿或 Redis 恢复时的日配额重建。Request journal、usage outbox/ledger 和聚合仍保留；删除配额并不代表取消所有逐请求数据库写入。

Redis 数据集恢复或协议切换仍是 operator 控制的维护操作：重新接流前必须排空 writer 并满足 RPM/lease 安全窗口。协调器从 PostgreSQL 的 active binding 重建 binding 状态，并跳过 Redis 中已有释放墓碑的 binding，避免重建期间完成的释放被撤销；但不会自动等待该静默窗口，也不再重建每日 Token 计数。

派发所有权使用一分钟 PostgreSQL lease，活跃请求每 20 秒续租。有效 lease 可防止长流被过期 attempt 对账误终结；丢失所有权时取消上游调用并明确报错，不处罚账号。绑定接用标记与派发在同一事务提交。相较无绑定派发，绑定派发增加三次 PostgreSQL 往返；每个活跃 attempt 每 20 秒增加一次续租更新。Protocol-v2 亲和写入会清理过期反向索引项，并保留其余有效条目的 TTL。

Router 本身不读取 usage 账本；它只处理指定 pool、账号状态、seat、reserved binding 和并发。

## 指标

基础请求、token 和账号指标始终可用。Sticky 细化指标仅在 `advanced_metrics_enabled=true` 时上报。

| 指标 | 含义 | 关键 label |
| --- | --- | --- |
| `ghcp_sticky_hits_total` | 成功复用 sticky target | `model`、`pool` |
| `ghcp_sticky_rebinds_total` | sticky target 缺失、不可用、已满或需要迁移 | `model`、`pool` |
| `ghcp_sticky_overflows_total` | sticky target 因负载比例过高分流 | `model`、`pool` |

## 调优建议

- 长会话 coding 客户端优先使用 `soft` sticky + 稳定 session ID；账号容量很小或必须极强亲和时再考虑 `strict`。
- 批处理或短请求适合 `soft + risk_weighted`，让健康和低并发优先。
- 需要按用户独占账号时使用 `user_binding` pool，并确保 `user_id` 稳定且低基数；需要短会话独占时使用 `session_binding` pool，并确保 `session_id` 能随会话稳定传入。
- 小池不要把 risk 阈值调得过低，否则短暂错误可能耗尽所有账号。
- 观察 `no_available_accounts`、sticky hit/rebind/overflow、429、401/403、账号状态变化和成功率后再调策略。