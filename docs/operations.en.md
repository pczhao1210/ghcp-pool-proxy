# Operations Guide

This guide covers the delivered VM and Kubernetes deployment paths, shared-state multi-process behavior, startup, migrations, monitoring, alerts, and troubleshooting.

## Contents

- [Runtime Topology](#runtime-topology)
- [VM Deployment](#vm-deployment)
- [Cluster Deployment](#cluster-deployment)
- [Main Configuration](#main-configuration)
- [Multi-Account Environment Isolation](#multi-account-environment-isolation)
- [Dashboard and Admin Authentication](#dashboard-and-admin-authentication)
- [Control-Plane API Groups](#control-plane-api-groups)
- [Release and Migration](#release-and-migration)
- [Daily Checks](#daily-checks)
- [Gateway Error Mapping](#gateway-error-mapping)
- [Usage and Cache Observability](#usage-and-cache-observability)
- [Operations Workflows](#operations-workflows)
- [Alert Priority](#alert-priority)
- [Troubleshooting](#troubleshooting)
- [Rollback Principles](#rollback-principles)

## Runtime Topology

```mermaid
flowchart TD
  Operator["Operator"] -->|"http://localhost:8001/"| Dashboard["Dashboard"]
  Dashboard -->|"Bearer token"| Admin["admin :8001 /admin/*"]
  Client["Client / SDK"] -->|"http://localhost:8000/v1/*"| Gateway["gateway :8000"]
  Gateway --> PG[(PostgreSQL)]
  Gateway --> Redis[(Redis)]
  Admin --> PG
  Worker["worker"] --> PG
  Worker -->|"Copilot Metrics"| GitHub["GitHub API"]
  Gateway --> Metrics["GET /metrics"]
```

## VM Deployment

Use `deploy/deploy.sh` from the release package to deploy on a Linux VM. The script consumes fixed Docker Hub images and does not run source builds, tests, or smoke checks.

Both VM and cluster entry points accept `--release-manifest FILE`, `--install-missing`, and the `deploy` action alias. `RELEASE_MANIFEST` is the shared environment form; `RELEASE_MANIFEST_FILE` remains a compatibility alias. Missing prerequisites prompt before installation unless `--install-missing` is supplied. Cluster `--yes` accepts deployment confirmations but does not imply installation consent; VM data deletion still requires `GHCP_RESET_CONFIRM=reset`.

```bash
deploy/deploy.sh --start
```

Startup flow:

- Checks Linux, Docker, Docker Compose, `curl`, and related dependencies.
- Creates the default persistent root at host `~/ghcp_proxy` and bind-mounts PostgreSQL/Redis data directories into containers. It records the configured data directories in a `.ghcp-pool-proxy-data` marker under that root, which `reset` later requires.
- Creates `~/ghcp_proxy/config.yaml` and `~/ghcp_proxy/.env` automatically on first start; `generate-config` can create the YAML in advance. Neither command overwrites an existing file. When PostgreSQL data already exists, `start` refuses to generate new secrets for a missing or incomplete `.env` (`POSTGRES_PASSWORD`, `ADMIN_TOKEN`, `CREDENTIAL_MASTER_KEY`); restore the matching `.env` from backup instead.
- Stops when an existing persistent directory is missing its YAML, rather than silently restoring default configuration.
- Validates the bundled non-sensitive release manifest against the bundled schema, derives and directly pulls the four runtime `repository@sha256:...` references from that manifest, and also pulls the PostgreSQL and Redis images.
- Starts PostgreSQL and Redis, then waits for health checks.
- Runs the dedicated manifest-backed migration image with a file-mounted DSN. Before migrating from a different earlier schema, it refuses to continue while Gateway, Admin, or Worker containers are still running: drain requests, run `deploy/deploy.sh --stop`, then retry; `GHCP_DRAIN_CONFIRM=drained` overrides the check once you have drained the writers yourself. Empty databases receive `001_init.sql` followed by incremental migrations to the target schema; recognized schema versions 1 through 9 reconcile through `010_legacy_schema_reconciliation.sql`; version 10 and later use their numbered migration path. Partial schemas and unmarked version-10-or-later schemas fail closed.
- Starts gateway, admin, and worker.
- Starts a log collector that writes compose logs hourly to `~/ghcp_proxy/logs/ghcp-proxy-YYYYMMDD-HH.log` with 30-day retention by default.

Tail logs:

```bash
deploy/deploy.sh --logs
```

Stop services while preserving persistent data:

```bash
deploy/deploy.sh --stop
```

Reset VM PostgreSQL and Redis data while preserving `.env` and `config.yaml`:

```bash
GHCP_RESET_CONFIRM=reset deploy/deploy.sh --reset
deploy/deploy.sh --start
```

`--reset` deletes data only after proving what it owns. It refuses when `.env` is missing; when the PostgreSQL and Redis directories are identical or nested; when either directory would also remove the data root, `.env`, `config.yaml`, logs, runtime state, the Compose file, or `$HOME`; when the `.ghcp-pool-proxy-data` marker is missing or records different directories (a legacy install runs `--start` once to write it); when running containers mount other host paths; or when `docker compose down` fails or leaves containers behind. Each refusal states its reason and deletes nothing.

For local development, use `./start.sh --reset`; it resets Docker Compose volumes and rebuilds the database using the initial snapshot and subsequent manifest-backed migrations.

For source-tree validation, `./start.sh --new` runs Go tests unless `--skip-tests` is set, rebuilds the app images, recreates gateway/admin/worker, and runs HTTP smoke checks. `make up` runs the same script with `--new --skip-tests --skip-smoke`, so an empty database is initialized through the script's configuration generation and migration order. The smoke client profile has a concrete `pool_id`: with `PROVIDER=fake` it targets the seeded local smoke pool; with `PROVIDER=copilot` it targets the shared pool named by `SMOKE_POOL_ID` (a UUID that must already exist). Without `SMOKE_POOL_ID` a real-provider run refuses unless `--skip-smoke` is set, and the smoke client is disabled rather than bound to a shared pool. The smoke payload includes stable `user` and `session` identifiers so binding-pool errors are easier to diagnose.

The development stack is loopback-only. Gateway, Admin, and Worker ports bind to `127.0.0.1` (`DEV_BIND_ADDR` overrides it; `DEV_BIND_ALL=1` binds `0.0.0.0` and prints a warning), and PostgreSQL and Redis are not published to the host. Development defaults (`dev-admin-token`, the built-in credential master key, and the default API key) are accepted only with `PROVIDER=fake`; with `PROVIDER=copilot`, `start.sh` refuses to continue until `ADMIN_TOKEN` and `CREDENTIAL_MASTER_KEY` are set to non-default values, and a smoke run also needs a non-default `API_KEY`. The final summary never prints `API_KEY` or `ADMIN_TOKEN`. Changing `CREDENTIAL_MASTER_KEY` on an existing development database invalidates credentials stored under the previous key: re-onboard them or run `./start.sh --reset`.

VM Docker persistence:

- PostgreSQL data is stored under `~/ghcp_proxy/data/postgres` by default.
- Redis AOF data is stored under `~/ghcp_proxy/data/redis` by default.
- Logs are stored under `~/ghcp_proxy/logs`, split hourly, with `LOG_RETENTION_DAYS=30` by default.
- Logs consume disk in two places: Docker `json-file` keeps up to about `50 MB × 3` per container in the VM Compose file (about 750 MB across five services), while the hourly collector duplicates service output under `~/ghcp_proxy/logs` for 30 days with no byte cap. The source-development Compose file relies on Docker daemon defaults and has no Compose-level rotation limit.
- `~/ghcp_proxy/config.yaml` contains non-secret startup settings and is maintained as mode `0644` so unprivileged service containers can read its bind mount.
- Deployment secrets and ports are stored in `~/ghcp_proxy/.env`. Do not rotate `CREDENTIAL_MASTER_KEY` casually after storing credentials.
- `~/ghcp_proxy/.env` records the current release package `SCHEMA_VERSION` for operations visibility; the installed database version is stored in `system_settings.schema_version`.
- These are host paths. PostgreSQL and Redis use them through Docker Compose bind mounts; persistent directories are not created inside the images.

### 100-Account Single-VM Sizing

The accounts table, Admin API, and dashboard do not impose a hard total-account limit, so 100 accounts do not require a wider database field or a raised batch limit. Account records themselves are small; size capacity by concurrent model requests and SSE streams rather than by registered accounts. New accounts default to concurrency `6`, which gives 100 accounts a theoretical 600 shared-account slots. Binding pools default to concurrency `10`, giving 100 users that each bind one account a theoretical 1000 binding slots. These are account-side ceilings, not recommended single-VM operating points.

RPM defaults are `60` per account and `6000` globally, matching the sum of 100 account limits. The global rate limit accepts at most 6000 starts in a rolling minute, or about 100 starts/second if evenly distributed. A Redis Lua script atomically removes expired entries, checks both windows, and admits a start; rejected attempts consume neither window's capacity. A transport-level replay of the same admission does not consume capacity twice. Negative `BUDGET_MAX_RPM_*` values are rejected at startup and fail closed in the checker; `0` still means unlimited. The gateway does not wait in a server-side queue: it returns 429 immediately and expects clients to retry with backoff and jitter, avoiding queued requests holding connections and memory. RPM limits starts but does not cap active streams, and client traffic still has no gateway-wide active-request lease. Monetary and Token quotas are removed; billing and consumption limits are managed in GitHub.

The following sizes assume PostgreSQL, Redis, gateway, admin, and worker all run on one VM and the workload is interactive coding rather than sustained batch traffic. They are starting points for load testing, not unbenchmarked throughput guarantees.

| Workload | vCPU / RAM | Persistent data disk | Intended range |
| --- | --- | --- | --- |
| Light load | `2 vCPU / 4 GiB` | `20 GB SSD / 2000 IOPS` | Development, trial use, or normally no more than about 20 active requests; limited compute and retention headroom |
| Recommended 100-account baseline | `4 vCPU / 8 GiB` | `128–256 GiB / 3000 IOPS` | About 20–80 active requests, normal interactive coding traffic, and colocated data services |
| 100 RPS validation profile | `16 vCPU / 32 GiB` | `256–512 GiB / 3000 IOPS` | Use only with a workload-specific latency test; ledger batching, incremental rollups, partition retention, and log sampling are active |
| I/O-constrained profile | `16–32 vCPU / 32–64 GiB` | `>=5000 IOPS` | Use only when measurements show sustained disk queue or latency saturation; disk capacity does not replace write-path checks |

Default capacity controls for 100 accounts:

| Control | Default | Operational intent |
| --- | --- | --- |
| New account `max_concurrency` | `6` | Support parallel tools and subagents on shared traffic while retaining per-account protection |
| New binding-pool `binding_max_concurrency` | `10` | Allow one bound user to run a group of subagents; an unavailable or saturated bound account still does not rebind automatically |
| Account / global RPM | `60` / `6000` | Allow 100 accounts to reach their individual RPM limits; the atomic sliding window rejects excess starts without a server-side wait queue |
| PostgreSQL pool | `12` per process, at most `36` across gateway/admin/worker | Leave headroom under PostgreSQL's usual connection budget and reduce per-connection RAM pressure |
| Token probes | `5` concurrent, `2` starts/second | Drain a 100-account startup backlog in roughly a minute without an external API spike |
| Usage writer | queue `10000`, batch `500`, threshold `100`, interval `250ms` | Tune from queue age, rejected enqueue attempts, and materialization latency |
| Logging | `info`, successful-request sample `0.01` | Keep errors while limiting CPU and disk amplification |

Migration 018 changes only the database defaults. It does not rewrite existing account or pool concurrency. A Dashboard-saved `budget_max_rpm_global` also continues to override the new `6000` startup fallback, so existing deployments that saved `600` must change it explicitly.

On Azure, place PostgreSQL, Redis AOF, and application logs on a dedicated data disk so they do not contend with the OS disk. Premium SSD v2 includes a `3000 IOPS / 125 MB/s` baseline and allows capacity and performance to be configured separately, so test the 100-RPS profile within that baseline instead of assuming `8000–12000 IOPS` is required. With capacity-coupled Premium SSD v1, P20 provides `512 GiB / 2300 IOPS / 150 MB/s` and P30 provides `1 TiB / 5000 IOPS / 200 MB/s`; use measurements of disk latency and queue depth to select the tier. Also verify that the selected VM's aggregate data-disk IOPS and throughput limits meet the disk configuration.

During a steady load test, target sustained disk IOPS below 60–70% of the quota, PostgreSQL commit latency p95 below `5 ms`, and no persistent disk-queue growth. If the workload misses those targets at 3000 IOPS, first verify that ledger writes are batched, rollups no longer rescan data, and successful request logs are sampled before increasing the disk tier. Production capacity must also leave room for snapshots, WAL, and backups rather than allocating the entire data disk to PostgreSQL.

Capacity estimates must use the exact release schema and measured workload. Include provider-attempt/dispatch ownership, usage outbox/materialization, binding touches and renewals, rollups, checkpoints, and Redis AOF. A ledger-row-only estimate cannot bound total WAL or IOPS; journals and outbox still write after consumption quotas were removed. See [dispatch lease overhead](routing.en.md#rate-limits-and-concurrency).

WAL is normally recycled, while archived WAL requires separate retention capacity (`archive days × measured daily WAL`). Reserve space for Redis AOF, logs, snapshots, and recovery too. The sizing table is a load-test starting point, not a throughput guarantee; account concurrency, upstream connection limits, or request duration may saturate before disk bandwidth.

Primary bottlenecks and scaling order:

1. **Disk capacity and write latency**: the gateway durably journals attempts and uses a bounded queue to accelerate batch materialization into `usage_ledger`; PostgreSQL generates data pages and WAL for both. Redis uses AOF `everysec`, and both Docker JSON logs and the hourly log collector consume disk. By default the worker retains seven UTC-day raw partitions, 90 UTC-day hourly-rollup partitions, and the current month plus 13 complete prior months of monthly-partitioned daily rollups; pruning only drops whole partitions. A 20-GB disk still lacks headroom for WAL, snapshots, and recovery, so expand to at least 128–256 GiB and alert at 70% utilization. Stable operation inside the 3000-IOPS baseline is a load-test target for sustained 100 RPS, not an unbenchmarked throughput guarantee.
2. **RAM**: 4 GiB must hold the host, five containers, PostgreSQL cache, Redis data, connection buffers, and request bodies. Long conversations, concurrent streams, and dashboard aggregation raise peaks. Move to 16 GiB when resident memory stays above 75%, swap is used, or OOM events occur; do not use swap as normal traffic capacity.
3. **CPU**: registered account count consumes almost no CPU. JSON protocol conversion, SSE event forwarding, logging, database queries, and background rollups grow with request and event rate. With two cores, gateway competes directly with PostgreSQL and worker. Move from four to eight cores, or separate the data services, when CPU stays above 70% or the run queue remains above the vCPU count.
4. **Redis/PostgreSQL round trips and connections**: a model request performs several Redis routing, concurrency, and sticky/binding operations, plus durable attempt/dispatch/finalization writes. Binding traffic also touches PostgreSQL to refresh or allocate bindings. The materialization queue flushes when backlog reaches 100 records, is capped at 500 records per batch, and otherwise schedules a partial batch every 250 ms; database stalls can extend actual residence time. Gateway, admin, and worker each default to at most 12 PostgreSQL connections, for a theoretical single-VM total of 36. When connection acquisition waits or database latency grows, inspect slow queries, binding traffic, queue drops, and storage latency before increasing the pool.
5. **Long connections and network**: SSE often uses little CPU while holding sockets, memory, and account concurrency for a long time. The Copilot HTTP transport defaults to at most 256 connections per host, so one gateway process cannot realize either 600 shared slots or 1000 binding slots. On 4C8G, investigate sustained `ghcp_copilot_active_streams > 80`; treat about 128 as a conservative scale-out boundary rather than raising the 256 transport ceiling first. Separate gateway from PostgreSQL/Redis and then scale gateway horizontally for further growth.

Use sustained 10–15 minute signals rather than one-minute spikes: CPU above 70%, resident memory above 75% or any swap, active streams above 80, PostgreSQL acquisition waits with pools near 12, Redis p95 above about `5 ms`, usage queue above 2000 or oldest age above one second, or any usage-record drop. These are investigation and load-test triggers, not independent proof that a larger VM is the only fix.

Scale in this order: first upgrade the current VM to 4C8G and expand the disk, then observe at least one representative work week. If database write latency dominates, move PostgreSQL to dedicated SSD storage or a managed instance first. If CPU, active SSE streams, or per-host connections dominate, add gateway instances next. More gateway instances do not add account-side capacity, and every instance must share PostgreSQL and Redis.

## Cluster Deployment

Use the cluster entry point from the runtime package; it consumes the same immutable release manifest as the VM deployment:

```bash
deploy/deploy-cluster.sh local apply
deploy/deploy-cluster.sh azure apply
```

`local` checks Docker, Kind, kubectl, and Kustomize, offers to install missing Linux components with the detected package manager and `sudo` when required, then creates or reuses the `ghcp-local` Kind cluster. It applies the disposable `test` overlay with in-cluster PostgreSQL and Redis. Treat it as migration, readiness, and protocol validation only; deleting the Kind cluster deletes its data.

`azure` checks Azure CLI, kubectl, Kustomize, and jq, then interactively selects `create` or `reuse` for the resource group, VNet, AKS subnet, delegated PostgreSQL subnet, private-endpoint subnet, AKS, PostgreSQL Flexible Server, and Azure Managed Redis. Bracketed prompt values are accepted on Enter. Interactive reuse lists visible resource groups, same-region networks/services, and subnets from the selected VNet as numbered choices; Enter selects `[1]`, while `0` allows manual input. Non-interactive reuse requires the resource-group name and complete ARM IDs in environment variables. Reuse fails on mismatched resource type, subscription, resource region, state, subnet, or service contract; the resource group's metadata location is only the default resource region. Creation compiles `deploy/azure/main.bicep`, runs Azure what-if, and requires an explicit confirmation before apply. The script restores the caller's original Azure subscription on exit.

For a new AKS cluster, Bicep creates a user-assigned control-plane identity, grants its principal the built-in Network Contributor role at the node-subnet scope, and makes cluster creation depend on that assignment. The operator therefore needs permission to create managed identities and role assignments on that subnet. Reusing Redis does not change its SKU or database policy, but the deployment still creates a private endpoint, private DNS zone/link, and zone group for the selected VNet; the operator needs the corresponding network and private-link permissions.

After infrastructure resolution, the script obtains the AKS context and refuses to continue unless the active kubectl context's API server is the selected AKS cluster, so a leftover context can never receive the Secrets. It then writes namespace-scoped application and migration Secrets from hidden inputs, renders release-manifest digests, runs the migration Job, applies workloads, and waits for rollout. Success means the Deployments are verified ready; model requests are not verified. The script runs no smoke check, so run `scripts/gateway_smoke.sh` against a staging Client (and the compatibility, ingress/TLS, and observability acceptance steps your environment owns) before treating the release as accepted. A Secret rotation without a release change still restarts the application: the apply step stamps the runtime Secret's `resourceVersion` (never its value) on every pod template, and the Deployments roll when it changes. Temporary parameter and Secret files use mode `0600` and are removed on exit. Do not put credentials in command-line arguments, shell history, checked-in parameter files, or logs.

This Azure baseline provisions only VNet/subnets, AKS, PostgreSQL, Managed Redis, and their required private connectivity. A successful Bicep build, fake render, or what-if is not live-environment acceptance. Before production apply, independently approve and validate subscription/region quota, Azure Policy, subnet permissions, DNS, ingress/TLS, observability, backup/restore, HA, cost, and rollback ownership. The entry point does not provide destroy automation.

## Main Configuration

Configuration has two authorities. Local source deployments use the ignored repository `config.yaml` created by `start.sh`; VM deployments use `~/ghcp_proxy/config.yaml` created by `deploy.sh generate-config`. Provider endpoints, OAuth endpoints, timeouts, connection/queue sizing, and logging are startup-only YAML settings: Dashboard displays their effective values as read-only, and changes require a process restart. Deployment secrets, host paths, ports, listen addresses, and database/Redis addresses remain in `~/ghcp_proxy/.env`. Custom deployments follow environment > YAML > built-in defaults; VM Compose injects deployment values from `.env` and reads application startup settings from YAML.

For VM startup changes, stop incoming traffic and use `deploy/deploy.sh stop && deploy/deploy.sh start` during a maintenance window. This causes downtime. `start` alone uses Compose `up` and does not guarantee a restart when only a bind-mounted YAML file changes. Local source deployments use `./start.sh restart`.

Older generated YAML may quote `github.opencode_device_flow_enabled` or `health.enabled`. Preserve the intended setting but change these fields to unquoted `true`/`false` before restarting. Updating the deployment script does not rewrite existing configuration. Cold backup and restore procedures are available in the [Traditional Chinese VM runbook](runbooks/azure-vm-operations.zh-TW.md#5-備份還原與搬遷).

RPM limits, feature flags, model catalog, gateway public URL, client/GitHub fallback keys, and usage retention are stored in PostgreSQL and remain editable in Dashboard. For retention, a DB value overrides the YAML or environment startup fallback, which overrides the built-in default. Worker refreshes retention before each maintenance pass, currently every five minutes; no restart is required. Lowering a non-zero window can permanently drop older complete partitions, while `0` disables pruning for that tier.

Dashboard Events opens in the focused `Changes` view, which excludes routine credential-expiry and auto-reactivation-start notifications before pagination. `All events` preserves access to the complete audit stream. Older events load on demand with `Load earlier events` (`limit=100`, `offset` = rows already shown, de-duplicated by event id); switching the view restarts at the first page, and a failed load is shown as an error rather than as an empty list. The credential warning worker now records at most one audit event for each `credential_id + expires_at`; renewing a credential creates a new warning cycle. Existing duplicate rows are retained rather than deleted.

The recommended Copilot compatibility flags are `copilot_compat_anthropic_beta_enabled`, `copilot_compat_thinking_tool_choice_enabled`, `copilot_compat_cache_control_enabled`, and `copilot_compat_vision_header_enabled`. Migration 015 seeds all four as `true`; Gateway treats missing/unreadable values as enabled and caches a resolved value for up to 60 seconds. These flags control reviewed request compatibility rules, not selection of the upstream wire protocol. Anthropic models use native Messages by default and are rolled back per model with `upstream_api=chat_completions`.

| Variable / Setting | Description |
| --- | --- |
| `GATEWAY_ADDR` | Gateway listen address |
| `gateway.read_timeout` | Maximum time to read a request, default `30s` |
| `gateway.read_header_timeout` | Maximum time to read request headers, default `5s` |
| `gateway.write_timeout` | Overall response write timeout; default `0s` keeps long SSE streams open |
| `gateway.idle_timeout` | Keep-alive idle timeout, default `120s` |
| `GATEWAY_BIND_ADDR` / `ADMIN_BIND_ADDR` | VM host interfaces for published Gateway/Admin ports; both default to `127.0.0.1`. Use SSH forwarding or a TLS-terminating private ingress; never expose plaintext Admin on an untrusted network. |
| `WORKER_METRICS_ADDR` | Worker health and retention-metrics listen address, default `:8002`; VM Compose publishes it only on host `127.0.0.1` |
| `WORKER_ROLES` | Comma-separated Worker loops: `all` (default), `credential-warning`, `health`, `metrics-sync`, `usage-rollup`, `provider-attempts`, `binding-expiry`, or `capability-sync`. Both Compose baselines pass this variable through. Kubernetes runs `metrics-sync` in the dedicated `ghcp-org-sync-worker`; only the production Copilot overlay adds `capability-sync` to the general Worker, while fake-provider overlays omit it. Capability fencing uses PostgreSQL and does not require Redis. The `health` role (included in `all`) requires a valid Redis configuration: it exits at startup with an explicit error instead of running without Redis. |
| `ORG_SYNC_ENABLED` | Enables GitHub organization metrics and seat sync. Defaults to `false`; when disabled, the Worker does not process sync work and the related Admin API routes return `404`. VM writes a missing value without replacing an existing `.env` value. Kind and Azure pass the same environment variable to their Kustomize runtime ConfigMap. |
| `ORG_SYNC_REPORT_HOSTS` | Optional comma-separated hosts (`example.com` or `*.example.com`) that metrics sync may download signed usage reports from in addition to public hosts. Empty by default. When the GitHub API base URL is HTTPS, downloads require HTTPS, a public host, and at most 3 redirects, each revalidated; the `Authorization` header and cookies are never sent to the download host, and API calls never follow redirects to another host. Only Compose/Kustomize files that pass this variable through apply it. |
| `CAPABILITY_SYNC_MATRIX_PATH` | Versioned compatibility matrix used by `capability-sync`; source default `compatibility/matrix.json`, packaged Worker default `/srv/ghcp/compatibility/matrix.json` |
| `CAPABILITY_SYNC_INTERVAL` / `CAPABILITY_SYNC_RUN_TIMEOUT` / `CAPABILITY_SYNC_LEASE_DURATION` | Capability collection cadence and fencing deadlines; defaults `1h`, `10m`, and `11m` |
| `CAPABILITY_EVIDENCE_TTL` | Persisted account-model evidence freshness window, default `24h`; must exceed the sync interval |
| `ADMIN_ADDR` | Admin listen address |
| `admin.read_timeout` / `ADMIN_READ_TIMEOUT` | Maximum time to read a complete Admin request, default `30s` |
| `admin.read_header_timeout` / `ADMIN_READ_HEADER_TIMEOUT` | Maximum time to read Admin request headers, default `5s` |
| `admin.write_timeout` / `ADMIN_WRITE_TIMEOUT` | Maximum Admin response write duration, default `60s` |
| `admin.idle_timeout` / `ADMIN_IDLE_TIMEOUT` | Admin keep-alive idle timeout, default `120s` |
| `ADMIN_TOKEN` | Admin API authentication token |
| `POSTGRES_DSN` | PostgreSQL connection string |
| `REDIS_ADDR` | Redis address |
| `REDIS_CLIENT_MODE` | Redis topology: `single`, `sentinel`, or `cluster` |
| `REDIS_PROTOCOL_VERSION` | Redis writer protocol: `1` by default; `2` only through the drained-writer Admin cutover procedure |
| `REDIS_ADDRS` | Sentinel or Cluster seed endpoints; required instead of `REDIS_ADDR` for those modes |
| `REDIS_TLS` | Enable native Redis TLS; non-Cluster modes also require `REDIS_TLS_SERVER_NAME` |
| `SCHEMA_VERSION` | Target schema version for the current release package; written to `.env` by `deploy.sh`, while the installed DB version is stored in `system_settings.schema_version` |
| `maintenance.raw_retention_days` | Raw-ledger daily partition fallback, default `7`; set to `0` to disable automatic pruning |
| `maintenance.hourly_retention_days` | Hourly-rollup UTC daily partition fallback, default `90`; set to `0` to disable automatic pruning |
| `maintenance.daily_retention_months` | Complete prior daily-rollup month fallback, default `13`, in addition to the current month; set to `0` to disable automatic pruning |
| `maintenance.partition_ahead_days` | Number of ledger daily partitions the worker creates ahead, default `7` |
| `maintenance.provider_attempt_retention_days` | Opt-in pruning of completed, materialized provider attempts; env `PROVIDER_ATTEMPT_RETENTION_DAYS`. Default `0` keeps them forever; otherwise `7`–`3650`. Startup-only, not a Dashboard setting. See [provider attempt retention](#provider-attempt-retention) |
| `usage_writer.queue_size` | Gateway in-memory usage queue capacity, default `10000` |
| `usage_writer.batch_size` | Maximum records per materialization batch, default `500` |
| `usage_writer.flush_threshold` | Burst backlog that triggers an immediate batch, default `100`, capped at batch size |
| `usage_writer.flush_interval` | Maximum wait below the threshold, default `250ms`; use `100ms` only as a low-latency load-test profile |
| `usage_writer.enqueue_timeout` | Maximum enqueue wait when the queue is full, default `50ms` |
| `usage_writer.write_timeout` | Timeout for one materialization batch attempt, default `5s` |
| `logging.success_sample_rate` | Successful access-log sample rate, default `0.01`; errors are always logged |
| `provider.type` | Upstream provider type, `copilot` by default for VM deployment |
| `provider.base_url` / `provider.timeout` | Optional Copilot endpoint override and upstream timeout |
| `provider.max_response_bytes` (`COPILOT_MAX_RESPONSE_BYTES`) | Cap on a non-stream upstream success body, default and `0` = `32 MiB`; negative values are rejected. An oversize body returns a controlled upstream protocol error (`response_too_large`, HTTP 502) with no upstream content |
| `provider.stream_first_frame_timeout` / `provider.stream_idle_timeout` (`COPILOT_STREAM_FIRST_FRAME_TIMEOUT` / `COPILOT_STREAM_IDLE_TIMEOUT`) | Optional deadlines for the first upstream byte and for silence between bytes; default `0` (off), negative rejected. Expiry closes the upstream stream and reports `network_timeout`. At most two timers per stream, refreshed on each read; while a slow client keeps the stream buffer full, expiry re-arms instead of closing, so downstream backpressure never penalizes the account |
| `provider.stream_keepalive_interval` (`COPILOT_STREAM_KEEPALIVE_INTERVAL`) | Optional SSE comment (`: keepalive`) written to the client after this much upstream silence; default `0` (off), otherwise at least `30s` (at most two small writes per minute per silent stream) |
| `postgres_pool.max_open_connections` | Maximum PostgreSQL connections opened by each application process, default `12` |
| `CREDENTIAL_MASTER_KEY` | Credential encryption master key |
| `github.oauth_client_id` | Optional override for the GitHub OAuth App client ID used by dashboard Device Flow. Defaults to the built-in GitHub OAuth Client ID. |
| `github.oauth_scopes` | Device Flow scopes, default `read:user` |
| `github.opencode_device_flow_enabled` / `GITHUB_OPENCODE_DEVICE_FLOW_ENABLED` | Enables the additional fixed OpenCode upstream Device Flow profile. Default `false`; changing it requires restarting Admin, Gateway, and Worker. The OpenCode client ID, scope, User-Agent, and GitHub API version are controlled constants rather than client input. |
| `github.login_base_url` | GitHub login base URL, default `https://github.com` |
| `github.api_base_url` | GitHub API base URL, default `https://api.github.com` |
| `github.copilot_token_url` | Copilot bearer token exchange endpoint |
| `GITHUB_TOKEN_FILE` | Read-only GitHub token file for the `metrics-sync` Worker role; no `GITHUB_TOKEN` or database-setting fallback is used |
| `DASHBOARD_DIR` | Dashboard static asset directory served by admin |
| `model_catalog_json` | Strict model catalog contract for exposed names, upstream model IDs, upstream API, enabled status, optional Copilot effective token limits (`context_window_tokens`, `max_prompt_tokens`, `max_output_tokens`, `max_non_streaming_output_tokens`), and `long_context_supported`; Copilot refresh sets the capability only when `/models` declares `billing.token_prices.long_context.max_prompt_tokens`, then applies the larger prompt limit and derived context window. Invalid JSON, unknown fields, negative or overflowing limits, empty IDs, duplicate exposed IDs, and unknown APIs are rejected before storage. The capability is catalog metadata; clients still select long-context request semantics. |
| `logging.level` / `logging.format` | Log level and format |

## Multi-Account Environment Isolation

The current implementation isolates GitHub Copilot accounts across account records, credentials, pools, and hot state.

```mermaid
flowchart TD
  Client["Client API Key"] --> Profile["Client Profile"]
  Profile -->|"required pool_id"| Pool["Backend Pool"]
  Pool --> AccountA["GitHub Account A"]
  Pool --> AccountB["GitHub Account B"]
  AccountA --> CredA[(Encrypted Credential A)]
  AccountB --> CredB[(Encrypted Credential B)]
  AccountA --> CacheA["Token Cache account_id=A"]
  AccountB --> CacheB["Token Cache account_id=B"]
  Pool --> Sticky["Redis Sticky Map pool/model/format/affinity"]
```

- Each account is a separate `accounts` row, credentials are bound through `credentials.account_id`, and no global Copilot token is used.
- After VS Code Device Flow, the account's GitHub OAuth token and exchanged short-lived Copilot bearer are stored as encrypted payload under that account. After OpenCode Device Flow, the GitHub OAuth token is stored as the direct Copilot bearer with `auth_profile=opencode` and no synthetic expiry.
- Before a request, the gateway reads `account_id` from router selection, then loads and caches the token by that `account_id`.
- Pool membership is managed by `pool_accounts`; each account belongs to at most one pool and each client profile points to exactly one pool.
- Redis sticky keys include pool, model, request format, and affinity hash; sticky only affects account reuse within the same scope.
- Organization/enterprise seat accounts should fill `account_source`, `org_id`, and `seat_status`; the router filters unavailable seats. `account_source` must be `personal`, `org_business_seat`, or `enterprise_seat`: Admin rejects anything else with `400`, a personal account must not set `org_id`, the router never selects an account with an unknown source, and migration 022 adds a database CHECK. Find legacy rows with `SELECT id, name, account_source FROM accounts WHERE account_source NOT IN ('personal','org_business_seat','enterprise_seat');`. The migration never fails on such rows: it leaves the constraint `NOT VALID` and logs a notice. Until a row is repaired, PostgreSQL rejects every UPDATE of it (including health and risk updates) because the constraint is evaluated per updated row, so repair promptly: set a valid `account_source`, then run `ALTER TABLE accounts VALIDATE CONSTRAINT accounts_account_source_check;`.
- Per-account model evidence is published into the Router snapshot. Ordinary client profiles default to `allow_unknown`, and the Dashboard does not expose an entitlement selector. Controlled allowlisted profiles may retain `require_fresh` through backend configuration/API for fail-closed account/model/API filtering.

For `require_fresh`, use the Admin capability API or Worker sync state to confirm fresh evidence for at least one active account. Unknown, stale, or mismatch evidence can leave the route unavailable. With `allow_unknown`, model access differences can still reach the provider, so keep those pools homogeneous. A Copilot `403` is classified as `permission_denied` and may increase that account's risk state.

Recommended isolation practices:

1. Split pools by tenant, purpose, risk tier, and model access, such as `team-a-copilot`, `team-b-copilot`, and `sandbox-copilot`.
2. Run Device Flow separately for each GitHub account and do not reuse manual tokens.
3. Assign each client profile to its concrete pool to prevent accidental cross-team account sharing.
4. Periodically sync Business/Enterprise seat status and move invalid accounts to `quarantined` or `revoked`.
5. Use a dedicated `CREDENTIAL_MASTER_KEY` in production; do not use the compose default development key.

## Dashboard and Admin Authentication

- Dashboard static pages are served by admin at root, default `http://localhost:8001/`. VM releases publish this port on host loopback only; use the documented SSH tunnel or a private TLS ingress.
- `/admin/*` APIs require `Authorization: Bearer <ADMIN_TOKEN>`.
- The dashboard attaches the admin token to API requests; static pages themselves should not carry sensitive data.
- In container images, dashboard dist is copied to `/srv/dashboard`; `DASHBOARD_DIR` can point to a custom build.

## Control-Plane API Groups

All endpoints below require the Admin bearer token. The detailed request and response contracts are defined by the handlers and tests; this index is for operations navigation.

| Area | Endpoints |
| --- | --- |
| Accounts and credentials | `/admin/accounts`, account state actions, credential import, and Device Flow |
| Pools and bindings | `/admin/pools`, account assignments, pool-account details, and binding release |
| Client profiles and settings | `/admin/client-profiles`, `/admin/settings`, and model-catalog configuration |
| GitHub organization data | organization, seat, metrics, and synchronization-request endpoints |
| Operations views | usage summaries, client usage, compatibility, model capabilities, and audit events |

## Release and Migration

```mermaid
flowchart TD
  A["prepare configuration"] --> B["run database migrations"]
  B --> C["deploy gateway"]
  B --> D["deploy admin"]
  B --> E["deploy worker"]
  C --> F["check /healthz and /readyz"]
  D --> G["check dashboard and admin API"]
  E --> H["check probes and sync jobs"]
```

- Run database migrations before deploying services.
- Before and after applying migrations, the runner verifies that the tables, primary keys, and columns required at the recorded `schema_version` (for schema 10 and later, including the schema 19–22 objects) exist, and refuses to continue when a marker claims a schema its objects do not match. Repair or restore the database; do not edit the marker to pass the check.- This revision targets schema `22`: migration `020` separates in-progress capability evidence from published generations, `021` adds request lifecycle ownership, and `022` adds the nullable `deleted_at` retirement column to `accounts`, `backend_pools` and `client_profiles` and a `CHECK` on `accounts.account_source` (`personal`, `org_business_seat`, `enterprise_seat`). The constraint is added `NOT VALID` and validated only when no account has another value; otherwise the upgrade still succeeds, the constraint stays `NOT VALID`, and any write to an offending row is rejected until you repair it (see the `account_source` audit query below) and run `ALTER TABLE accounts VALIDATE CONSTRAINT accounts_account_source_check`. Historical migrations and monetary columns are retained. Use the migration runner for both fresh databases and upgrades; running only the initial snapshot no longer creates the target schema. Drain old Gateway requests and stop old Workers before upgrading, then deploy the matching Gateway/Admin/Worker release together; mixed-version lifecycle and capability writers are not supported. The deployment scripts enforce this: `deploy/deploy.sh` refuses to migrate while the previous Gateway/Admin/Worker containers are running, and `deploy/k8s/apply.sh` refuses while any writer Deployment has replicas and the Namespace annotation `ghcp-pool-proxy.io/schema-version` (written after each successful rollout) is missing or differs from the target schema. Scale the writers to zero and rerun; set `GHCP_DRAIN_CONFIRM=drained` only after you have drained them yourself.
- Before stopping old Workers, finish pending request/usage reconciliation and drain old Gateway requests. Remove `budget-recovery` from explicit `WORKER_ROLES` lists and obsolete daily-token/reservation environment settings before starting this release. Historical quota columns and settings remain inert; do not flush shared Redis or delete usage history. Account for the dispatch-renewal overhead documented in [routing](routing.en.md#rate-limits-and-concurrency) when sizing PostgreSQL.
- Prefer admin workflows for changing pool membership, client profiles, and RPM thresholds.
- Client creation and key rotation commit the authentication hash, retrievable encrypted key, and audit entry together. If encryption or persistence fails, the operation fails without partially rotating the key. An unchanged inactive pool permits client maintenance or disablement; creation, pool changes, and re-enabling still require an active pool. Pool changes serialize with binding creation and renewal and reject clients with live bindings.
- Dashboard refreshes preserve unsaved configuration/model drafts and fence obsolete responses. Impact previews distinguish pool/client scope and destructive retention changes. A successful save means persisted configuration, not proof that every Gateway has loaded it; verify observations separately.
- In multi-instance deployments, Redis and PostgreSQL must be available before services start. If the initial Redis ping or a later command fails, readiness returns `503`; RPM and distributed concurrency checks fail closed, while sticky affinity and binding caches fall back to ordinary routing or PostgreSQL. The retained Redis client resumes normal operation automatically after recovery. If Redis was down at startup, the gateway retries verification of the existing PostgreSQL/Redis coordination manifest in the background (backoff capped at 30 s) and opens atomically once it matches; a missing or mismatching manifest keeps it closed and is never rebuilt automatically. Per request the gateway issues one manifest `GET` (no PING); in Redis Cluster mode topology is refreshed in the background every 5 s and fails closed when the verdict is older than 15 s, while `/readyz` still checks live.
- The schema contract uses `backend_pools.allocation_mode` values `shared`, `user_binding`, and `session_binding`; user bindings use `user_id_*` columns, while session bindings use the separate `account_session_bindings` table.

## Daily Checks

| Check | Description |
| --- | --- |
| `GET /healthz` | Liveness check |
| `GET /readyz` | Readiness check. Worker `/readyz` returns JSON: PostgreSQL and Redis dependency state, plus per enabled role `last_completed_at` and `oldest_pending_age_seconds` where a durable source exists: `usage-rollup` (both), `health` (last token probe; due unclaimed probes), `metrics-sync` (last completed org sync request; pending or running requests), `capability-sync` (last completed evidence version, omitted while it is the seeded `0`; pending refresh requests), `provider-attempts` and `binding-expiry` (backlog age only); `credential-warning` omits both. Only the `health` role validates the Redis coordination manifest; metrics/capability-only instances do not depend on Redis. Backlog age is informational and never fails readiness |
| `GET /version` | Public Gateway `version`, `build_time`, and `git_revision`; no schema, configuration, or credentials |
| `GET /metrics` | Gateway metrics check with `Authorization: Bearer <ADMIN_TOKEN>` |
| Dashboard | Inspect account status, pool status, error events, token usage, cache hit rate, and sync status |

Every Gateway response carries `X-Request-ID`. The access log and `provider request dispatch` event use the same `request_id`; the latter also records `request_format`, `model`, `upstream_api`, `pool_id`, `account_id`, `client_profile_id`, `client_version`, `runtime_version`, `responses_lite`, and `stream`, but never the request body, credentials, Authorization, or configuration values. Confirm the running version, then search the VM hourly logs using the request ID observed by the client:

```bash
curl -fsS http://127.0.0.1:8000/version
grep -R --fixed-strings '<request-id>' ~/ghcp_proxy/logs
```

## Gateway Error Mapping

Clients receive standard AI gateway semantics through `external_status`, `external_code`, and a neutral `external_message`. The gateway log event `gateway error mapped` preserves operational fields: `internal_status`, `internal_code`, `internal_message`, `external_status`, `external_code`, `external_message`, and, when available, context such as `model`, `account_id`, `pool_id`, and `redis_rebind_reason`.

| Internal status / code | Internal condition | External status / code | External message | Operations note |
| --- | --- | --- | --- | --- |
| `413 invalid_request_error` | JSON request body exceeds `32 MiB` | `413 invalid_request_error` | Request body limit message | Reduce embedded images, tool payloads, or conversation history before retrying |
| `503 no_available_accounts` / `503 user_binding_exhausted` / `503 session_binding_exhausted` | Empty routing candidates, exhausted internal concurrency, or no binding-pool capacity | `429 rate_limited` | `rate limit exceeded; please retry later` | Use `internal_message`, `account_id`, and `pool_id` to distinguish capacity, binding, and concurrency causes |
| `503 route_unavailable` / `503 client_pool_not_configured` | Assigned client pool missing, inactive, or unavailable | `503 service_unavailable` | `model route unavailable` or client-pool configuration message | Check the client profile `pool_id`, pool status, and model catalog configuration |
| `400 missing_user_id` / `400 invalid_user_id` | User-binding pool lacks or receives an invalid `user_id` | `400 invalid_request_error` | `user identifier is required` / `user identifier is invalid` | Prefer OpenAI `user` or Anthropic `metadata.user_id` / `metadata.user` |
| `400 missing_session_id` / `400 invalid_session_id` | Session-binding pool lacks or receives an invalid `session_id` | `400 invalid_request_error` | `session identifier is required` / `session identifier is invalid` | Prefer `metadata.session_id` / `metadata.session`, or header `X-GHCP-Session-ID` |
| `503 user_binding_unavailable` / `503 session_binding_unavailable` | Binding dependency failure, such as PostgreSQL or cache access | `503 service_unavailable` | `service temporarily unavailable` | Check PostgreSQL, Redis, and binding table state |
| `503 rate_limit_unavailable` | Rate-limit state is unreadable | `503 service_unavailable` | `gateway limit state unavailable` | Check the RPM checker, Redis/PostgreSQL, and configuration sync |
| `429 global_rate_limited` / `429 account_rate_limited` | Global or internal resource-level RPM limit hit | `429 rate_limited` | `rate limit exceeded; please retry later` | Resource scope is hidden from clients; logs retain global/account granularity |
| `502 upstream_error` | Upstream model provider failure | `502 upstream_error` | `model provider error` | Internal logs and usage ledger keep the original failure classification |
| `500 stream_error` | SSE writer or streaming response initialization failed | `500 stream_error` | `stream response unavailable` | Check response writing, proxying, and client connection state |
| Unmapped internal code | Other errors passed through the mapping function | Same as internal | Same as internal | Default passthrough; review new error types for neutralization needs |

Upstream Copilot 4xx responses are classified before account health is updated. Authentication, permission, rate-limit, quota, network, and 5xx failures can still affect risk. Invalid request and generic upstream 4xx classifications are recorded in metrics and usage, but they do not increase account risk because they usually come from request shape, model compatibility, or client parameters rather than account health. A model-entitlement rejection may arrive as `403 permission_denied`; the gateway records it against the selected account and does not fail over to another account. For streaming calls, an upstream SSE read error or premature EOF before a completion marker is treated as a failed request and must not be emitted as a successful `[DONE]` terminator. Client cancellation interrupts blocked stream event delivery, closes the upstream response, and releases local and Redis concurrency reservations. Chat accepts `[DONE]` or EOF after a validated non-empty final `finish_reason`. Responses requires `response.completed` or `response.incomplete`; `response.output_text.done`, `response.content_part.done`, and `response.output_item.done` never prove response-level completion on their own.

For a local `rate_limited` response, check the gateway log fields `internal_code`, `account_id`, and `pool_id`, then inspect the configured global/account RPM limits and retry with backoff. Upstream GitHub quota failures are still classified, but the proxy has no local daily-token or monetary quota to raise.

## Usage and Cache Observability

After a request completes, its provider-attempt finalization durably records the usage materialization outbox. The gateway's bounded queue accelerates materialization of those specific attempts in batches (up to 500 records, with a 250 ms partial-batch interval); it is not the source of truth. The shared materializer inserts ledger rows and completes the claimed outbox batch in one PostgreSQL transaction. Worker compensation also uses this materializer to recover attempts missed by the queue. This path uses set-based SQL, not PostgreSQL `COPY`. With the real Copilot provider, it parses upstream token usage and records input tokens, cached input tokens, cache write tokens, output tokens, and reasoning tokens.

Billing and consumption limits belong to GitHub. The proxy no longer enforces monetary or Token quotas, reserves or settles quota, estimates charges, or displays monetary usage. Historical quota database columns remain untouched for data preservation but are not read or updated by the current runtime. Remove obsolete quota environment variables from deployment configuration. Token usage statistics and client usage output remain available. Runtime configuration read failures return an explicit error rather than displaying default limits as successfully observed values.

Worker materialization runs separately every five seconds, stopping after ten batches of 500 or a two-second work budget, whichever comes first. This bounds catch-up work without promising a measured throughput. Rollup, retention, and aggregate backlog metrics remain on the five-minute maintenance cadence. The dashboard exposes `/admin/usage/materialization` backlog, error/conflict counts, oldest pending age, and last successful materialization separately from token totals. A delayed materialization does not mean no requests occurred.

Pool diagnostics use authenticated `GET /admin/pools/{id}/diagnostics`, optionally with paired `model=<upstream model id>&upstream_api=<api>` parameters. They observe account/seat/membership state, active binding occupancy, model evidence, live Redis leases, and RPM counters. Redis inspection is read-only, pipelined, limited to 200 accounts, and has a two-second timeout; the whole endpoint has a five-second timeout. It never calls Copilot or reserves capacity. Missing Redis state is reported as unavailable, not zero load. RPM exhaustion is evaluated only against valid database overrides; absent limits and Gateway startup defaults are unknown. These observations are not an atomic Gateway snapshot or an admission guarantee: bindings may serve their owner, model evidence is mandatory only for `require_fresh`, and configuration propagation is not verified.

The dashboard Metrics tab shows these key indicators over the selected window:

| Metric | Operational use |
| --- | --- |
| Requests / Input / Output | Measures traffic and token consumption for the window |
| Cache Hit Rate | Shows whether sticky/cache affinity is producing cache reads |
| Cached Input / Cache Write | Separates cache-read tokens from cache-write tokens |
| Reasoning Tokens | Identifies reasoning-model token consumption |
| Token Details | Preserves upstream token type and count without monetary metadata |

Prometheus text metrics also include cached/cache read tokens, cache write tokens, reasoning tokens, and cache hit ratio permille. If cache hit rate stays low, check client profile sticky policy, affinity strategy, session headers, and rebind/overflow metrics.

The Metrics tab lists GitHub Metrics sync health per organization from `GET /admin/github/orgs` and one batch `GET /admin/github/orgs/sync-requests?sync_type=metrics&limit=20` (the newest `limit` requests per organization, 1–100, default 20, in a single query; `sync_type` is optional and must be `metrics` or `seats`; `404` when the org-sync control plane is off): last successful sync, pending metrics requests, retries (attempts after the first) and a masked last error (URLs and tokens redacted, truncated). `Not enabled` (the `copilot_metrics_sync_enabled` flag, per-org metrics, or the org-sync control plane is off) is shown separately from `Sync failing` and `Status unavailable` (request failed).

Dashboard account, pool, and client saves preserve edits made while a prior save is in flight. The generated Codex startup script uses one-shot `-c` overrides; it does not replace the user's existing Codex configuration.

When validating the 3000-IOPS target, also watch the gateway usage-write queue:

| Metric | Acceptance signal |
| --- | --- |
| `ghcp_usage_queue_depth` / `ghcp_usage_queue_capacity` | Depth must not trend upward or remain near the `10000` capacity |
| `ghcp_usage_queue_rejected_total{reason="full"}` | Must remain `0` in a steady load test; growth means database throughput is behind request throughput |
| `ghcp_usage_records_dropped_total` | Fast-path queue rejection/drop count; should remain `0`. Investigate enqueue/shutdown failures and outbox materialization; a queue drop alone does not prove durable usage loss |
| `ghcp_usage_batches_total{status="error"}` | Must remain `0`; growth indicates materialization timeout or database write failure |
| `ghcp_usage_batch_duration_count` / `ghcp_usage_batch_duration_microseconds_total` / `ghcp_usage_batch_duration_microseconds_max` | Tracks materialization batch count, average, and worst case; correlate sustained growth with PostgreSQL commit latency and disk queue |
| `ghcp_usage_queue_oldest_age_milliseconds` / `ghcp_usage_queue_residence_microseconds_max` | Must not keep growing across multiple flush intervals |
| `ghcp_usage_batch_retries_total` / `ghcp_usage_batch_consecutive_failures` | Retries should not grow in steady state and consecutive failures should be `0` |
| `ghcp_usage_batch_last_success_timestamp` | Must keep advancing so a shallow but stalled queue is visible |
| `ghcp_usage_last_batch_size` | At 100 RPS, steady state is normally tens of records per 250 ms, up to `500` during bursts |
| `ghcp_usage_records_written_total` | Must continue to track completed requests that require accounting |
| `ghcp_usage_partitions_dropped_total{granularity="raw|hourly|daily"}` | Advances by whole partitions at expiry and must not be replaced by large DELETE operations |
| `ghcp_usage_retention_errors_total` / `ghcp_usage_retention_last_success_timestamp` | Retention errors should stay at `0`, and last success should advance about every five minutes |
| `ghcp_provider_attempt_storage_bytes{table}` | Attempt journal and outbox growth; see [provider attempt retention](#provider-attempt-retention) |

Scrape retention metrics from the worker at `http://127.0.0.1:8002/metrics`; usage-writer and Copilot transport metrics remain on the gateway `/metrics` endpoint and require `Authorization: Bearer <ADMIN_TOKEN>`. Use the Copilot transport metrics to decide whether the current per-host limit of `256` connections actually needs to increase:

| Metric | Acceptance signal |
| --- | --- |
| `ghcp_copilot_http_responses_total{protocol="h2"}` | Normal production traffic should be predominantly HTTP/2; track the `http/1.1` downgrade share |
| `ghcp_copilot_connection_wait_milliseconds_bucket` | Calculate GetConn p95 from the histogram; sustained waits are evidence of pool saturation |
| `ghcp_copilot_connections_acquired_total{reused,was_idle}` | Derives connection reuse and idle-reuse rates |
| `ghcp_copilot_open_tcp_connections` | Consider raising the limit only when this approaches `256` while connection wait also rises |
| `ghcp_copilot_active_requests{kind}` / `ghcp_copilot_active_streams` | Separates ordinary requests from long-lived SSE occupancy |
| `ghcp_copilot_dial_duration_*` / `ghcp_copilot_tls_handshake_duration_*` | Distinguishes pool wait, TCP dial, and TLS handshake latency |
| `ghcp_copilot_tls_negotiated_total{protocol}` | Verifies that TLS ALPN negotiates `h2` |

Treat the workload as stable at 3000 IOPS only when these queue signals remain healthy, sustained disk IOPS stay below 60–70% of quota, PostgreSQL commit latency p95 is below `5 ms`, and disk queue depth does not trend upward. The `ingested_at` incremental-rollup watermark ensures queued records arriving after a short database interruption still reach hourly and daily rollups.

Query granularity:

| Granularity | Description |
| --- | --- |
| `raw` | Reads the partitioned `usage_ledger` table, request-accurate and best for short ranges inside the default seven-day retention window |
| `hourly` | Reads UTC-day-partitioned `usage_rollup_hourly`, retained for 90 days by default and useful for multi-day trends |
| `daily` | Reads UTC-month-partitioned `usage_rollup_daily`, retaining the current month and 13 complete prior months by default for long-term trends and reconciliation |
| `auto` | Uses raw within one hour, hourly within 90 days, and daily beyond 90 days, so the default 24-hour dashboard does not scan a full day of raw ledger data |

Admin APIs support absolute date ranges: `/admin/usage/summary?from=2026-06-01&to=2026-06-23&granularity=auto`. Date-only `to` values use half-open range semantics and are advanced to the next UTC midnight, so `to=2026-06-23` includes the full June 23 day. The Usage Rollup Worker runs every five minutes and processes data up to `now()-2m` to avoid edge jitter from freshly written requests. Raw pruning uses `min(now-retention, rollup watermark)` as its safe boundary, while hourly and daily retention only drops complete UTC day/month partitions. Since schema `19`, there is no auxiliary legacy ledger table or compatibility view; an upgrade refuses to continue until any legacy ledger has been emptied by the prior retention window.

Retention can be changed under Dashboard Config without restarting services. The UI asks for confirmation when a new non-zero value shortens the current window because the next maintenance pass can make that deletion irreversible.

### Provider Attempt Retention

`provider_attempts` and `usage_materialization_outbox` are durable request journals, not partitioned, and are not covered by ledger retention. The worker `usage-rollup` role reports their size every five minutes and, only when `maintenance.provider_attempt_retention_days` is non-zero, deletes a bounded amount of old history. The setting is read at Worker startup; restart Worker to change it.

A row is deleted only when the attempt is `completed`, both its creation and finalization are older than the window, and its outbox row is `materialized` for longer than the window. Deleting the attempt cascades to its outbox row; outbox rows are never deleted alone. `outcome_unknown`, `rejected`, `abandoned`, and open attempts, plus `pending`/`error`/`conflict` outbox rows, are always kept. `usage_ledger`, rollups, and Dashboard totals are unaffected because they do not reference attempts. One pass deletes at most 50 batches of 2000 rows within 30 seconds (about 28.8M rows/day); reaching that limit logs a warning and continues on the next pass.

| Metric | Meaning |
| --- | --- |
| `ghcp_provider_attempt_storage_bytes{table}` / `ghcp_provider_attempt_storage_estimated_rows{table}` | Total relation size and planner row estimate (from the last `ANALYZE`) for `provider_attempts` and `usage_materialization_outbox` |
| `ghcp_provider_attempt_retention_days` | Active window; `0` means pruning is disabled |
| `ghcp_provider_attempts_pruned_total` | Attempts deleted; their outbox rows go with them |
| `ghcp_provider_attempt_retention_last_success_timestamp` | Last pass that finished or deferred at its limit; absent while disabled |
| `ghcp_usage_retention_errors_total{stage="provider_attempt_prune|provider_attempt_storage_stats"}` | Should stay `0` |

PostgreSQL `DELETE` does not shrink files: autovacuum makes the space reusable, so after enabling retention the byte gauge flattens instead of dropping. Run `VACUUM FULL` or `pg_repack` in a maintenance window only if disk must actually be returned. The proxy does not know disk capacity, so derive the trend in Prometheus against a budget you choose (`BUDGET_BYTES`):

```promql
# Daily growth
sum(deriv(ghcp_provider_attempt_storage_bytes[1d])) * 86400
# Days until the budget is reached
(BUDGET_BYTES - sum(ghcp_provider_attempt_storage_bytes))
  / clamp_min(sum(deriv(ghcp_provider_attempt_storage_bytes[1d])) * 86400, 1)
```

Warn when fewer than 30 days remain and treat fewer than 7 days as critical. Enable retention, extend the disk, or reduce the window before then. Worker readiness `last_completed_at` for `usage-rollup` reads the newest outbox `materialized_at`; it can disappear if there is no traffic for the whole window, while `ghcp_usage_materialization_last_success_timestamp` keeps its last value.

## Operations Workflows

### Account Onboarding, Grouping, and Offboarding

```mermaid
stateDiagram-v2
  [*] --> pending
  pending --> active: import valid credential
  active --> degraded: elevated risk or short failures
  active --> quarantined: risk crosses the quarantine threshold in one step
  active --> revoked: admin offboarding
  degraded --> active: successful upstream re-admission probe
  degraded --> recovery: create recovery task
  degraded --> quarantined: risk continues rising
  degraded --> revoked: admin offboarding
  quarantined --> recovery: recover API
  quarantined --> revoked: admin offboarding
  recovery --> active: token and upstream probes succeed
  recovery --> degraded: transient probe failure from degraded
  recovery --> quarantined: credential or quarantined recovery failure
  revoked --> [*]
```

State meanings:

| State | Description |
| --- | --- |
| `pending` | Waiting for validation after account creation |
| `active` | Credential is valid and account can be routed |
| `degraded` | Removed from routing until successful upstream re-admission or explicit recovery |
| `recovery` | Recovery task in progress |
| `quarantined` | Routing paused until recovery or credential reimport |
| `revoked` | Fully offboarded, no automatic recovery |

Token acquisition alone does not prove that the account can run a model. A successful token probe only lowers risk and may make a degraded account eligible for re-admission; only a successful upstream model probe changes it back to `active`. Probe requests use dedicated Worker paths and do not consume client usage, RPM, sticky affinity, or bindings. PostgreSQL claims and health-version fencing reject stale completions, and Redis enforces global concurrency and start-rate limits across Worker instances. Limiter deferrals update only the next due time, avoiding per-second attempt and audit writes.

Onboarding

1. Create the account in the dashboard or Admin API.
2. Use Device Flow or manual credential import for GitHub Copilot login credentials.
3. Worker runs the first probe; success keeps `active`, while failure may move to `degraded` or `quarantined`.
4. Add the account to one pool so it can be routed; a move atomically replaces that membership.

Device Flow:

```mermaid
sequenceDiagram
  participant D as Dashboard
  participant A as Admin API
  participant G as GitHub Device Flow
  participant C as Copilot Token API
  participant P as PostgreSQL

  D->>A: start {auth_profile: vscode|opencode}
  A->>G: Request device code with fixed profile contract
  G-->>A: user_code / verification_uri
  A-->>D: return code, URL, and auth_profile
  D->>G: operator authorizes on GitHub
  D->>A: complete {device_code, auth_profile}
  A->>G: Poll OAuth token
  G-->>A: GitHub access token
  alt vscode profile
    A->>C: Exchange Copilot bearer token
    C-->>A: Copilot token / expires_at
  else opencode profile
    A->>C: Validate /models with direct OAuth bearer
    C-->>A: visible model list
  end
  A->>P: encrypt token, profile, and mode under account
```

The Dashboard queries `/admin/auth-profiles` and exposes separate **VS Code** and **OpenCode** actions only when each profile is enabled. OpenCode start is available only when `github.opencode_device_flow_enabled` is true. An empty start body and a complete body without `auth_profile` retain the legacy `vscode` default. Always echo the profile returned by start when completing a new integration.

API examples:

```bash
curl -s http://localhost:8001/admin/accounts/{account_id}/device-flow/start \
  -H "Authorization: Bearer dev-admin-token" \
  -H "Content-Type: application/json" \
  -d '{"auth_profile":"opencode"}' \
  -X POST

curl -s http://localhost:8001/admin/accounts/{account_id}/device-flow/complete \
  -H "Authorization: Bearer dev-admin-token" \
  -H "Content-Type: application/json" \
  -d '{"device_code":"DEVICE_CODE_FROM_START","auth_profile":"opencode"}'
```

If complete returns `202` with `error=authorization_pending`, the user has not finished GitHub authorization yet; call complete again later. If it returns `409 expired_token`, start again.

Account model capability evidence:

```bash
curl -s "http://localhost:8001/admin/accounts/{account_id}/model-capabilities?model=gpt-5.5&upstream_api=responses" \
  -H "Authorization: Bearer dev-admin-token"

curl -s "http://localhost:8001/admin/pools/{pool_id}/model-capabilities?model=gpt-5.5&upstream_api=responses" \
  -H "Authorization: Bearer dev-admin-token"

curl -s http://localhost:8001/admin/accounts/{account_id}/model-capabilities/refresh \
  -H "Authorization: Bearer dev-admin-token" \
  -X POST
```

Capability queries classify evidence as `fresh`, `stale`, `unknown`, or `mismatch`. `fresh` requires model visibility, a passed probe, unexpired evidence, and an evidence version equal to the latest fully completed Worker run. A refresh returns `202`; Admin persists the request and the `capability-sync` Worker consumes it under the existing PostgreSQL lease and credential-generation fencing. Admin never probes Copilot in the request path. A completed refresh references its evidence version; an incomplete run records `failed/sync_failed` without exposing the upstream error. Pool consistency is true only when every active account in the active membership set has `fresh` evidence for the requested model and API. Responses and audit entries contain no credential generation or raw upstream body.

Grouping

1. Create a pool and choose its allocation mode and load-balancing strategy.
2. Add or move accounts from the Pool page and verify max concurrency, weights, and binding state. Release active bindings before moving accounts.
3. Assign each client to one concrete pool. Sticky remains a within-pool preference and cannot override health, RPM limits, or seat validity.

Offboarding

1. First move the account to `quarantined` or `revoked` to stop new routing.
2. Clear pool memberships and sticky affinity so it is not selected again.
3. For full deletion, use `DELETE /admin/accounts/{id}`. Deletion is a retirement: the row is kept with `deleted_at` set and `status='revoked'` so historical `provider_attempts`, usage, and audit records keep their identity and readable name, while credentials (including ciphertext), pool memberships, seat links, recovery tasks, bindings, and model-capability rows are removed in one transaction. Retired accounts disappear from lists, details, and routing; a second `DELETE` returns `404`.
   - `DELETE /admin/client-profiles/{id}` retires a client the same way: it is disabled, its bindings and stored key are cleared, and `api_key_hash` becomes the tombstone `retired:<id>`, so the old key stops authenticating immediately and the same key can be issued again.
   - `DELETE /admin/pools/{id}` retires a pool only when it has no live member accounts and no live clients, and returns `409` otherwise; remove the members and move or retire the clients first.
   - Rows are not physically purged in this release, and Redis-side cleanup follows the existing delete path.
4. For temporary removal, use `quarantined` and restore to `active` after recovery.

Recovery task flow:

```mermaid
flowchart TD
  A["operator clicks Recover or calls Admin API"] --> B["create recovery_tasks row"]
  B --> C["account enters recovery"]
  C --> D["Worker claims one due task with a lease"]
  D --> E{"token acquisition succeeds?"}
  E -->|"yes"| F{"minimal upstream model probe succeeds?"}
  F -->|"yes"| G["transactionally reset risk and activate account"]
  E -->|"account failure"| H["fail task and restore degraded or quarantined"]
  F -->|"account failure"| H
  E -->|"system or limiter"| I["release claim and schedule retry"]
  F -->|"system or limiter"| I
```

### Model ID Mapping, Aliases, and Hidden Models

| Field | Description |
| --- | --- |
| `exposed` | Model name visible to clients |
| `upstream` | Actual upstream model ID sent to GitHub Copilot |
| `upstream_api` | Optional upstream endpoint: `chat_completions`, `responses`, or `anthropic_messages`; release-matrix entries must set it explicitly |
| `name` | Optional display name refreshed from Copilot `/models` |
| `vendor` | Optional model vendor refreshed from Copilot `/models`; `OpenAI` infers Responses and `Anthropic` infers Messages |
| `enabled` | Whether the model is returned by `/v1/models` and allowed in requests |

GitHub Copilot upstream endpoint selection is mixed, not globally Responses by default. The server normalizes an explicit `upstream_api`; when it is omitted for a non-release entry, the single server catalog contract infers it from `vendor`, `upstream`, `name`, and `exposed`. Admin GET returns the normalized catalog plus `upstream_api_explicit`, and Dashboard consumes that DTO without maintaining its own vendor or API inference rules.

The catalog is global. For `require_fresh` client profiles, Router and binding paths additionally require fresh per-account model evidence; `allow_unknown` profiles retain the permissive policy. When collecting optional target-environment evidence, the collector requires exact matrix/profile/pool references and fresh evidence for every active or binding-reserved account. This does not make real-account collection mandatory for the credential-free release gate; see [compatibility evidence](../compatibility/README.md).

```mermaid
flowchart LR
  A["Dashboard Models / Settings"] --> B["PATCH /admin/settings/model_catalog_json"]
  B --> V["strict server validation"]
  V --> C[(system_settings)]
  C --> I["Admin normalized catalog DTO"]
  I --> A
  C --> D["GET /v1/models"]
  C --> E["request model resolution"]
  E --> F{"exposed enabled?"}
  F -->|"yes"| G["map to upstream model + upstream_api"]
  F -->|"no"| H["400 invalid_model"]
```

Example configuration:

```json
[
  {"exposed":"gpt-4o","upstream":"gpt-4o","enabled":true},
  {"exposed":"claude-sonnet","upstream":"claude-sonnet-4-20250514","enabled":true},
  {"exposed":"o3","upstream":"o3-mini","enabled":false}
]
```

### GitHub Login Token Expiry and Refresh

GitHub Copilot login credentials can expire or become invalid. PATs may have custom expiry dates, and tokens unused for over one year may be removed by GitHub. Expired or revoked tokens usually return `401` on next use.

- Check whether `credentials.expires_at` is approaching.
- Warn administrators before tokens expire so they can refresh or reimport credentials.
- VS Code credentials automatically exchange a new short-lived Copilot bearer while their stored GitHub OAuth token remains valid. OpenCode direct-OAuth credentials have no local refresh expiry.
- An OpenCode `401` conditionally expires the rejected credential generation and all older active credentials for the account, then publishes cache invalidation. A delayed response cannot expire a newer generation, and the gateway does not fall back to an older VS Code credential. Start a new OpenCode Device Flow to restore the account.

## Alert Priority

```mermaid
flowchart TD
  A["alert triggered"] --> B{"impacts request availability?"}
  B -->|"yes"| C["prioritize gateway, Redis, Postgres, and active accounts"]
  B -->|"no"| D["handle sync, metric drift, config issues"]
  C --> E{"credential or seat invalid?"}
  E -->|"yes"| F["recover or remove account"]
  E -->|"no"| G["check routing, concurrency, and RPM"]
```

| Priority | Description |
| --- | --- |
| High | Insufficient active accounts, gateway 5xx, Redis P99 spike, Postgres pool exhaustion, seat invalidation |
| Medium | Persistently low sticky hit rate, abnormal rebind/overflow, Copilot Metrics sync delay |
| Low | Dashboard display issues, non-critical statistic delays |

## Troubleshooting

### Layered Protocol Diagnosis

| Symptom | Check first |
| --- | --- |
| Path-specific `400` | Parser/direction policy, required types, and the exact source/target route |
| No exposed model or eligible account | Catalog, client profile, fixed pool, then the `require_fresh` account allowlist |
| Fake upstream receives nothing | Request validation and provider support gates before changing routing |
| Upstream `200`, downstream `502` | Typed envelope, item identity, status and terminal validation |
| Partial SSE followed by failure | Source event state machine versus downstream projection; never replay a partially delivered request or fabricate completion |
| Correct text, unexpected usage/health | Delivery outcome and usage source (`upstream`, `estimated`, `missing`), then journal/outbox materialization |
| Fixed CLI passes but release is blocked | Matrix, build, schema, manifest, report freshness and release-specific attestation |

Trace one minimal case through client/version → source format → exposed/upstream model → target API → profile/pool → canonical data → upstream events → downstream delivery. Compare adjacent layers, not an open-ended audit of every protocol. Keep only sanitized identifiers and metadata in shared diagnostics; [manual validation](runbooks/manual-validation.zh.md) defines the raw-report boundary.

### Account Cannot Be Routed

1. Check whether the account is still `active`.
2. Check whether concurrency has reached the limit.
3. Check RPM limits, risk score, and seat status.
4. Check whether the sticky target needs rebind.

### Low Sticky Hit Rate

1. Confirm that sticky is enabled in the client profile.
2. Check whether `sticky_session_header`, Claude Code/Codex session headers, or the derived affinity key are stable.
3. Check whether overflow triggers frequently.
4. Check whether account additions/removals caused large affinity migration.

### Copilot Metrics Sync Delay

1. Check whether `ghcp-org-sync-worker` is alive and ready.
2. Check `/admin/github/orgs/{id}/sync-requests` for a pending request, lease retry, or last error.
3. Check whether `copilot_metrics_sync_enabled` is enabled for scheduled work and whether `GITHUB_TOKEN_FILE` is mounted in the sync Worker.
4. Check the usage-report metadata request and every signed report download; an invalid or partial report is retried without replacing the latest snapshot. Signed download URLs are never written to `last_error` or logs; a blocked download host is reported as a policy error, and `ORG_SYNC_REPORT_HOSTS` can allow an additional report host.
5. Check PostgreSQL request claims, snapshot upserts, and maintenance lease errors.

Metrics sync path:

```mermaid
flowchart TD
  A["hourly trigger"] --> B{"copilot_metrics_sync_enabled?"}
  B -->|"yes"| Q[(org_sync_requests)]
  B -->|"no"| C["skip scheduled enqueue"]
  D["manual Admin POST"] --> Q
  Q --> E["Worker claim with lease"]
  E --> F{"GITHUB_TOKEN_FILE available?"}
  F -->|"no"| G["release for retry"]
  F -->|"yes"| H["request and validate 28-day report"]
  H --> I["fenced snapshot upsert and completion audit"]
  I --> J["singleton maintenance reconcile"]
  J --> K{"drift > 10%?"}
  K -->|"yes"| L["deduplicated audit event"]
```

## Rollback Principles

- Prefer a scoped configuration rollback and verify its refresh/restart requirements.
- For binary rollback, select the complete prior release and its immutable image digests. Check schema compatibility first: an older image is not automatically safe against a newer database, and the migration runner is not a general downgrade tool.
- Drain requests and stop incompatible writers before switching versions. If database restoration is required, restore a consistent backup and its matching configuration/master key rather than copying live data; see [cold backup and restore](runbooks/azure-vm-operations.zh-TW.md).
- Verify build identity, schema, readiness, request success rate, routing distribution, and account status after recovery. Preserve an audit trail of the operator action.
- Every recovery or removal operation should leave an audit trail. Admin writes that only touch PostgreSQL (account, pool, and membership changes, retirement, organization creation, direct setting updates, and manual organization sync enqueues) commit their audit record in the same transaction, so a failed audit write rolls the change back. Releasing a user or session binding also clears Redis: the release commits with a `*_binding.release_requested` intent carrying `operation_id = release:<binding id>`, followed by `*_binding.released` on success or `*_binding.release_cleanup_failed` when Redis cleanup fails (the API returns `503` and a retry completes the cleanup). An intent without a matching outcome marks an interrupted release to re-check.
