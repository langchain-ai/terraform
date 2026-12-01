# Sizing

> **Status:** current · **Last verified:** 2026-12-01 (plan output at each size; every size measured at 1 to 3 times the earlier design rate in application traffic)

What each size is sized for, what it was measured to hold, and how every pod and volume follows from the
load and the retention you name. The data is [`install/sizes.yaml`](install/sizes.yaml), the arithmetic
[`install/sizing.tf`](install/sizing.tf), whose blocks follow [The computation](#the-computation) in order
and by name. `make plan` prints the result and refuses a machine that cannot hold it, before any machine
exists. How each number was measured, and the runs behind it: [EVIDENCE.md](EVIDENCE.md).

## Traces and runs

A **trace** is one request to an application: a user's question, an agent's task. A **run** is each step
inside it: the chain, each model call, each tool call. People count traces; what a LangSmith install does
is per run (each is written, queued, stored and indexed) and per byte (each run's inputs and outputs).
Mixing the two units is the most common sizing mistake, so this page states a load in traces a second and
says the runs beside it.

Lite's numbers are for **application traffic**, the load test's model of an application built on a chat
model and tools: **10 runs a trace on average** (median 4, p99 69) and **40 KiB a run** (median 17, p95
148), calibrated to LangSmith's sampled traces and a customer's production week ([EVIDENCE.md, The
traffic](EVIDENCE.md#the-traffic)). So here **1 trace/s is 10 runs/s and 0.4 MiB/s.** To convert your own:

```
your runs/s  = your traces/s x your runs a trace          # a trace's run count is in LangSmith's trace view
your MiB/s   = your runs/s x your KiB a run / 1,024       # set payload_kib_per_run; the disk follows it
```

A coding agent's trace is the other extreme: about 1,300 runs, most of them tiny, so one of its traces is
130 of an application's in runs but about 36 in bytes (11 KiB a run, not 40) ([EVIDENCE.md, Coding
traffic](EVIDENCE.md#coding-traffic)). Size by runs a second, then check the disk by bytes.

## What each size holds

| `size` | Machine | Sized for, the busiest minute | Held for 10 minutes, measured | Kept for 14 days | On AWS, a month |
|:--|:--|:--|:--|:--|--:|
| `xs` | 2 vCPU, 16 GiB, 160 GiB | 0.2 traces/s (2 runs/s) | 0.3 traces/s (3.1 runs/s) | 5,760 traces (57,600 runs) a day | about $117 |
| `s` | 4 vCPU, 32 GiB, 560 GiB | 1 trace/s (10 runs/s) | 1.5 traces/s (14.7 runs/s) | 28,800 traces (288,000 runs) a day | about $260 |
| `m` | 8 vCPU, 64 GiB, 2,560 GiB | 5 traces/s (50 runs/s) | 7.5 traces/s (77.9 runs/s) | 144,000 traces (1.44M runs) a day | about $680 |
| `l` | 16 vCPU, 64 GiB, 5,120 GiB | 10 traces/s (100 runs/s) | 15 traces/s (153.4 runs/s) | 288,000 traces (2.88M runs) a day | about $1,171 |

- **Sized for** is the peak the plan sizes the pods, Redis and the disk for.
- **Held** is the highest step measured: 1.47 to 1.56 times the sized-for rate, `s` to `l` on about a
  quarter of their CPU, at 31, 34, 41 and 40 KiB a run. What a step is and how it was judged:
  [EVIDENCE.md, What is claimed](EVIDENCE.md#what-is-claimed). It is not where a size stops, nor how long
  it lasts. The plan refuses a `runs_per_second` above a size's held rate, and past `l`'s points at a full
  deployment ([`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure), [`../baremetal`](../baremetal)).
- **Kept for 14 days** is a third of the peak, all day: storage fills at the average, so a day at the peak
  takes three days of the disk's room. The TTLs move the disk more than anything else ([The
  retention](#the-retention)): 7 days keeps about 40% less.
- **On AWS** is a list price; which shapes have run for real is in [OPERATE.md](OPERATE.md), and the held
  rates are not yet a cloud machine's.

A peak held for the whole run expiry (6 hours) is also bounded by Redis, which keeps a record of each run
for it ([Each store](#each-store)): at most 7, 26, 132 and 263 runs/s at `xs` to `l`, each above the
size's held rate.

## The computation

```
inputs   peak runs/s, readers, short and long TTL, extended %, payload_kib_per_run, attachments, the machine

# pods: LangSmith's from the measured model; the rest per size, or fixed
for each LangSmith service s:                               # ace-backend only with code_evaluators
    s.cpu = max(50m, (s.idle + s.per_unit x s.work) x 1.5)  # work: runs/s, readers, or none
    s.mem = s.measured_peak x 1.2                           # limit: 2x, at least 256 MiB above
    GOMEMLIMIT = 0.9 x s.limit, for the Go services         # platform-backend, ingest-queue
SmithDB = per size, its memory request = its limit          # it divides its limit among its parts
Postgres, RustFS = per size                                 # Redis below; observability, Mission Control fixed

# what a run costs (decimal KB), in proportion to what it sends (measured, EVIDENCE.md)
kb_sent = payload_kib_per_run x 1.024                       # 40 KiB: application traffic
kb = { smithdb: 0.85 x kb_sent, blob: 0.37 x kb_sent + attachments, redis: 0.15 x kb_sent }

# the volumes: storage fills at the average, and keeps each run its TTL
runs_a_day      = peak / 3 x 86,400
smithdb_days    = 95% x (short + 5) + 5% x (long + 5)       # SmithDB deletes about 5 days after the TTL
blob_days       = 95% x short + 5% x long                   # extended_retention_pct = 5
object_store    = runs_a_day x (kb.smithdb x smithdb_days + kb.blob x blob_days) x 1.2
smithdb_cache   = max(10 GiB, runs_a_day x kb.smithdb x query_hot_days x 1.2)
redis.maxmemory = max(256 MiB, peak x (2.5 KB x run expiry + kb.redis x 1 h) x 1.3)
                                                            # a record a run for the expiry, and an hour of
                                                            # a stalled ingest's payloads (Each store)
redis.memory    = maxmemory / 0.75                          # request = limit: reserved
postgres.max_connections = round up to 50 of (2 API pods x 50 + 2 workers x 3 + 20) / 0.8, at least 100

# the fit
allowed   = (machine - reserved for k3s) x 0.85             # CPU and memory
requested = every pod's request                            <= allowed
volumes   = object_store + cache + Redis + Postgres + Prometheus
          <= 80% of the data disk, or volumes + 40 GiB system <= 80% of the one disk
                                                            # k3s evicts under 15% free, cleans images at 80%
peak      <= the size's held rate                           # past l's: a full deployment
```

## The sizes

<img alt="Each of the four sizes against its machine, at its design rate and the default retention. xs, 2 runs a second on 2 vCPU, 16 GiB and 160 GiB: 1.30 of 1.36 vCPU, 9.9 of 12.8 GiB, 126 of 128 GiB of disk. s, 10 runs a second on 4 vCPU, 32 GiB and 560 GiB: 2.24 of 2.98 vCPU, 14.7 of 25.9 GiB, 435 of 448 GiB. m, 50 runs a second on 8 vCPU, 64 GiB and 2,560 GiB: 4.36 of 6.16 vCPU, 27.4 of 52.7 GiB, 1,949 of 2,048 GiB. l, 100 runs a second on 16 vCPU, 64 GiB and 5,120 GiB: 7.65 of 12.75 vCPU, 47 of 51.8 GiB, 3,866 of 4,096 GiB. The disk comes nearest its allowance at every size; of CPU and memory, CPU at xs, s and m and memory at l. The allowance is 85% of what k3s leaves allocatable for CPU and memory, and 80% of the disk for the volumes and the system's 40 GiB." src="diagrams/sizes.png">

At the default TTLs (14 days, 30 extended), each size at its design rate:

| `size` | Machine | Peak runs/s | Runs a day | Requests of allowed | Volumes | Object store | Redis maxmemory |
|:--|:--|--:|--:|:--|--:|--:|--:|
| `xs` | 2 vCPU, 16 GiB, 160 GiB | 2 (0.2 traces/s) | 57,600 | 1.30 of 1.36 vCPU, 9.9 of 12.8 GiB | 86 GiB | 59 GiB | 256 MiB |
| `s` | 4 vCPU, 32 GiB, 560 GiB | 10 (1 trace/s) | 288,000 | 2.24 of 2.98 vCPU, 14.7 of 25.9 GiB | 395 GiB | 295 GiB | 944 MiB |
| `m` | 8 vCPU, 64 GiB, 2,560 GiB | 50 (5 traces/s) | 1,440,000 | 4.36 of 6.16 vCPU, 27.4 of 52.7 GiB | 1,909 GiB | 1,471 GiB | 4.6 GiB |
| `l` | 16 vCPU, 64 GiB, 5,120 GiB | 100 (10 traces/s) | 2,880,000 | 7.65 of 12.75 vCPU, 47.0 of 51.8 GiB | 3,826 GiB | 2,941 GiB | 9.2 GiB |

LangSmith's services ask their measured memory peak x 1.2 and their CPU x 1.5, and the box lets requests
reach 85% of what k3s leaves allocatable, so a request is the buffer on a measurement and the box keeps
15% more on top. `xs`, `s` and `m` keep 8 GiB a vCPU: SmithDB reserves the memory it divides among its
parts, and on a 16 GiB machine `s`'s 14.7 GiB of requests would pass the 12.3 GiB it allows. `xs` runs no
observability stack or Mission Control of its own, which is what fits it in 2 vCPU: its metrics are for a
Prometheus you run to scrape.

## A cluster's sizes

A tenant is sized exactly as a box of its size is: the same pods, requests, volumes and retention, from the
same computation. Where it runs decides the rest:

- **On nodes of its own** (`nodes = "dedicated"`) its node is one of its size's machine, the same instance
  type or VM size a box gets, and its pods are fitted to it with the same reservation and request ratio,
  so a size that fits a box fits its node. AKS reserves more of a node than k3s does; a tenant that fits
  with little room on a box should be planned against the provider's allocatable before it is relied on.
- **On shared nodes** the pool is sized from the sum of the shared tenants' computed CPU and memory
  requests, including resource overrides, not from their count or size names. Each node allows 85% of
  its machine's capacity after its size's CPU and memory reservation (`install/sizes.yaml`). The pool
  needs the larger of `ceil(total CPU / allowed CPU)` and `ceil(total memory / allowed memory)`, at
  least one node when there are shared tenants, zero otherwise. Four default size-`l` tenants therefore
  need four size-`l` nodes, not one. EKS makes that many fixed one-node groups, since Lite runs no
  autoscaler there; AKS uses that count as its minimum and allows one more node at its maximum.
  `shared_instance_type` defaults to size `l`'s machine; a custom type must be one of that cloud's
  types in `install/sizes.yaml`, so its capacity and reservation are known. Each shared pod must fit
  that type's allowed CPU and memory on a single node; adding nodes cannot fix a pod that is too big.
  The scheduler still places the pods: aggregate capacity does not guarantee a packing, and volume
  zones, provider-specific reservations and node loss can require more capacity. This is not a
  high-availability guarantee; check actual allocatable and scheduling before relying on the pool.
- **The cluster's own pieces** (its system pool, two to three 4-vCPU, 16-GiB machines for the add-ons and
  the one Traefik) are not part of any tenant's size.

Nothing on a cluster has been measured under load yet; every number above comes from the boxes' runs.

## The cost

On AWS and Azure, at on-demand list prices (`install/sizes.yaml`: AWS us-east-1 read 2026-11; Azure eastus
from its Retail Prices API, 2026-11-30), a month of 730 hours. On AWS:

```
instance  = the size's type, hourly x 730               # or hourly_usd, a negotiated price
disks     = (40 GiB system + data disk) x $0.08 gp3     # data disk = the volumes / 0.8, rounded up to 10 GiB
snapshots = the volumes x $0.05                         # incremental; the volumes bound them
address   = $0.005 x 730                                # the instance's fixed public address
```

| `size` | Instance | Instance | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | r7i.large | $96.58 | $12.00 | $4.30 | $3.65 | about $117 |
| `s` | r7i.xlarge | $193.16 | $43.20 | $19.75 | $3.65 | about $260 |
| `m` | r7i.2xlarge | $386.32 | $194.40 | $95.45 | $3.65 | about $680 |
| `l` | m7i.4xlarge | $588.67 | $386.40 | $191.30 | $3.65 | about $1,171 |

On Azure, the VM with the same vCPUs and memory, and each disk a Premium SSD billed by the smallest tier
that holds it (P6 64 GiB for the system; the data disk's P10 to P60):

| `size` | VM size | VM | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | Standard_E2s_v5 | $91.98 | $29.92 (P6, P10) | $4.30 | $3.65 | about $130 |
| `s` | Standard_E4s_v5 | $183.96 | $83.43 (P6, P20) | $19.75 | $3.65 | about $291 |
| `m` | Standard_E8s_v5 | $367.92 | $505.77 (P6, P50) | $95.45 | $3.65 | about $973 |
| `l` | Standard_D16s_v5 | $560.64 | $956.29 (P6, P60) | $191.30 | $3.65 | about $1,712 |

The disk is most of the difference between sizes past `s`, and it is the TTLs': at 7 days each data disk
is about 30% smaller. Azure's snapshots are priced at AWS's $0.05 a GB: the price list has several snapshot meters
and a vaulted backup's $10 a disk, and which apply to Azure Backup's operational tier is not settled. Read
your own quote before relying on that column.

`make plan` prints the same for the box it plans, rounded up to the dollar. A machine of your own costs
what you pay for it: the shape is what matters (Google Cloud's n2-highmem-2, -4 and -8 and n2-standard-16
have the vCPUs and memory of `xs` to `l`).

## What runs on box `s`

<img alt="Box s to scale, at 10 runs a second and 14 and 30 days of retention. Memory: 14.7 of its 32 GiB requested, against 25.9 GiB allowed; SmithDB's reserved 6 GiB is the largest request, then ingest-queue, queue, Redis and backend. CPU: 2.24 of its 4 vCPU requested, against 2.98 allowed; SmithDB's is the largest, then Mission Control's and queue's. Disk: 435 of its 560 GiB, the system's 40, the object store's 295 for SmithDB's segments and the payloads, and 100 for the other volumes, against the 448 GiB the plan fills to. Colours mark the namespace: LangSmith's, the stores', observability's and k3s's own." src="diagrams/the-box.png">

| Pod | What it does | CPU | Memory (limit) |
|:--|:--|--:|--:|
| platform-backend | Go: the ingest API and auth | 50m | 308 MiB (616 MiB) |
| ingest-queue | Go: runs from Redis into SmithDB | 143m | 1.5 GiB (3 GiB) |
| queue | Python: LangSmith's background worker | 195m | 1.3 GiB (2.6 GiB) |
| backend | Python: the API the UI reads | 50m | 1.1 GiB (2.3 GiB) |
| frontend | the UI, and the nginx in front of every request | 66m | 154 MiB (410 MiB) |
| SmithDB | one pod: ingestion, queries, compaction | 750m | 6 GiB, reserved |
| Redis | runs waiting for ingest-queue, a record of each run, the queues | 50m | 1,259 MiB, reserved |
| Postgres | LangSmith's database and SmithDB's metastore | 100m | 768 MiB, reserved |
| RustFS | the object store: SmithDB's bucket and the blob bucket | 100m | 1 GiB (3 GiB) |
| Prometheus, Grafana, 4 collectors | observability | 190m | 880 MiB |
| Mission Control (2 pods) | health and diagnostics; strictly read-only | 350m | 384 MiB |
| CoreDNS, metrics-server | k3s's own | 200m | 140 MiB |
| **Total** | | **2.24 vCPU** | **14.7 GiB** |
| ace-backend | custom code evaluators | off: `code_evaluators = true` runs it | |

The other sizes scale the same rows; `make plan` lists every pod. Two are set by what was measured, not
by the rate ([EVIDENCE.md, What changed because of a run](EVIDENCE.md#what-changed-because-of-a-run)):

- **ingest-queue's workers.** It asks 143m but keeps a 2-CPU limit, and runs 64 workers (32 a CPU,
  `ingest_workers_per_cpu`) on any machine. Each waits about a second on SmithDB's flush, so their count,
  not CPU, sets how fast ingest drains; smith-go's default of 8 a CPU, capped at the machine's, fell behind
  from 78 runs/s.
- **ingest-queue's memory.** Each worker holds its task's payload while it waits, so memory follows the
  workers and the largest payloads in flight, not the rate: 1.5 GiB requested, 3 GiB limit, and Go told to
  collect at 90% of it (`GOMEMLIMIT`).

## What the chart runs, and what Lite keeps

At chart 0.18, the chart's defaults against what Lite renders (`make render`; the plan lists the sizes):

| Chart default | Lite | Why |
|:--|:--|:--|
| platform-backend x3, ingest-queue x3, backend x2, frontend, queue | one each, sized from the rate or the readers | the tracing path; one box has no second node to spread onto |
| ClickHouse | off | SmithDB is the trace store at 0.18 |
| SmithDB as separate services (ingestion, query, compaction and its workers, a cluster manager, and stats-query, mutations and run rules where enabled) at the `small` tier | one unified pod, below that tier, merging every minute | one process for one machine's load ([EVIDENCE.md, SmithDB's merges](EVIDENCE.md#smithdbs-merges)) |
| Insights and Polly, each with its own Postgres and Redis | off | products beyond tracing |
| playground | 0 replicas, always | prompts against model providers, not tracing |
| ace-backend | 0 replicas; `code_evaluators = true` runs it | runs custom code evaluators only; nothing on the tracing path calls it |
| the operator, Fleet's tool and trigger servers | off | LangGraph deployments and Fleet |
| the chart's e2e test pod | off | the chart's own CI |
| migrations, auth bootstrap, backfill check (Jobs) | kept | they set up the database and the first admin |

Kept, in order of what they would save on box `s`:

- **Mission Control** (350m, 384 MiB, about 16% of `s`'s CPU requests): strictly read-only, a health
  view and a diagnostics bundle. `mission_control = false` drops it; the health dashboard covers the same
  signals.
- **queue** (195m, 1.3 GiB): LangSmith's Python background worker, measured at 0.13 cores and 1.0 GiB
  at every rate from 1 to 150 runs/s. The chart has no switch for it.
- **The observability stack** (190m, 880 MiB): what makes the alerts. `observability = false` drops it, as
  `xs` and a cluster's tenants do, where a Prometheus of your own scrapes the pods instead.
- **SmithDB's query cache**: `query_hot_days` (7) sizes it; 3 days halves it where traces are read soon
  after they arrive.

## Each store

| Store | Holds | Grows with | Bounded by | Size |
|:--|:--|:--|:--|:--|
| RustFS, SmithDB's bucket | SmithDB's segments | runs a day x 0.85 of the bytes a run sends | SmithDB's deletes, about 5 days after the TTL | `object_store` |
| RustFS, blob bucket | payloads of 20 KiB or more, attachments | runs a day x 0.37 of the bytes a run sends | expiry rules on `ttl_s/`, `ttl_l/`; abandoned uploads aborted | `object_store` |
| SmithDB's query cache | recent segments, so reads skip RustFS | `query_hot_days` of writes | its volume | `smithdb_cache` |
| Redis | a run's payload until ingested, then a small record of it; the queues | the rate x the run expiry; a backlog | `maxmemory`, `noeviction` | `redis.maxmemory` |
| Postgres | orgs, projects, keys; SmithDB's segment metadata | use; the rate x the retention | compaction removes expired metadata | per size: 10, 10, 20, 50 GiB |
| Prometheus | metrics | `prometheus_retention_days` | `retentionSize`, four fifths of its volume | per size: none, 10, 20, 40 GiB |

Every volume is a folder on the data disk (k3s's local-path), not a quota; the plan keeps their sum
within 80% of the disk, and the health dashboard turns orange at 80% of each disk and alerts at 90%
([OPERATE.md, Watching it](OPERATE.md#watching-it)).

**Redis.** From chart 0.18, with ClickHouse off as Lite runs it, ingest deletes a run's payload once the
run is stored and keeps a small record of it until the run expiry, so late feedback can still find its run.
That record measured 1.6 to 1.8 KiB a run whatever the payload; LangChain's own load test at 20,000 to
200,000 runs a second measured about 2.5 KB, and Lite plans the larger. On top it plans an hour of the
peak's payloads for an ingest that stops (a SmithDB restart, an object store outage): a stalled ingest
held 6.0 KB a run in Redis, and a stall of over two hours at `l`'s earlier design rate filled 52% of the earlier, smaller maxmemory with
nothing evicted. Redis evicts nothing: full, it refuses new runs, which the SDK retries. The run expiry is
also the longest stall that loses nothing, since a run waiting longer is skipped: lowering
`redis_runs_expiry_hours` shrinks Redis's records, and shortens that.

**SmithDB's memory.** One SmithDB pod divides its memory limit among its parts: 40% the query pool, 25%
compaction, 20% ingest, 10% the query cache, the rest for the runtime. It grows toward that limit as its
caches fill, so the limit is the size, and the plan reserves it.

## The retention

The TTLs size the disk more than anything else, so `make up` asks for them, and a plan made without them
says so on every run. The object store at box `s` (box `m` is five times each, `l` ten):

<img alt="The object store at box s's design rate for each pair of TTLs, short and extended: 175 GiB at 7 and 14 days, 295 GiB at the default 14 and 30, 343 GiB at 14 and 90, 587 GiB at 30 and 90, 592 GiB at 14 and 400, 1,753 GiB at 90 and 400: ten times from the shortest to the longest." src="diagrams/retention.png">

| TTLs, days (short / extended) | 7 / 14 | 14 / 30 | 14 / 90 | 30 / 90 | 14 / 400 | 90 / 400 |
|:--|--:|--:|--:|--:|--:|--:|
| Object store | 175 GiB | 295 GiB | 343 GiB | 587 GiB | 592 GiB | 1,753 GiB |

Every number assumes 5% of traces on extended retention (`extended_retention_pct`) and 40 KiB a run
(`payload_kib_per_run`); the object store follows both in proportion. The chart refuses a long TTL under
14 days, and so does the plan.

## Settings

| Setting (a box's `lite`, a cluster's tenant) | Default | Drives |
|:--|:--|:--|
| `size`, `machine` | `s`, the size's | the design load and every per-size number; `machine` for a box of another shape |
| `runs_per_second`, `readers` | the size's | LangSmith's pods, the object store, Redis; at most the size's held rate |
| `short_ttl_days`, `long_ttl_days` | asked; 14 and 30 | LangSmith's TTLs, SmithDB's retention, the bucket's expiry rules, the object store |
| `extended_retention_pct` | 5 | the share of traces kept for the long TTL |
| `payload_kib_per_run`, `attachment_kib_per_run` | 40, 0 | what a run costs each store |
| `query_hot_days` | 7 | SmithDB's query cache |
| `smithdb_merge` | 1,000 ms, 1 minute, 10 s | how often SmithDB writes a small segment, and merges a partition's ([EVIDENCE.md, SmithDB's merges](EVIDENCE.md#smithdbs-merges)) |
| `ingest_workers_per_cpu` | 32 | ingest-queue's workers, 64 on its 2-CPU limit |
| `redis_runs_expiry_hours` | 6 | how long a run waits for ingest before it is dropped, and its record kept; Redis's memory |
| `postgres_max_connections` | derived (200) | Postgres's connection limit |
| `max_payload_mb`, `blob_min_kb` | 25, 20 | the largest request; the size a payload goes to RustFS at |
| `prometheus_retention_days` | 15 | days of metrics |
| `observability`, `mission_control` | on, but off at `xs` and for a cluster's tenants | the stack on the box |
| `code_evaluators` | off | ace-backend, for custom code evaluators |
| `resources`, `volumes` | none | a measured size in place of a computed one |
| `emulate_machine` (a box's own, beside `lite`) | off | bare metal: every pod together held to the size's machine less its reservation, to measure a smaller size on a larger box (an experiment sets it for its own installs) |
