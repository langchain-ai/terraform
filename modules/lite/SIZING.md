# Sizing

> **Status:** current · **Last verified:** 2026-12-03

What each size carries, why, what it costs, and the measurements behind every number. A size is rated by
what its machine carries: the cost of a run was measured layer by layer, each size's machine chosen for the
shape of those costs, and its rating is the rate at which every layer stays inside its share of the machine
for as long as the load lasts. The data is [`install/sizes.yaml`](install/sizes.yaml), the arithmetic
[`install/sizing.tf`](install/sizing.tf), whose blocks follow [The computation](#the-computation). `make plan`
prints the result and refuses a machine that cannot hold it, before any machine exists; `make rated` proves
it on the machine.

## What each size carries

| `size` | Machine | Rated, the busiest minute | Kept a day, at the 7-day TTL | AWS, a month | Azure, a month | Google Cloud, a month |
|:--|:--|:--|:--|--:|--:|--:|
| `xs` | 2 vCPU, 16 GiB | 2.5 traces/s (25 runs/s) | 72,000 traces (720,000 runs) | about $439 | about $208 | about $196 |
| `s` | 4 vCPU, 32 GiB | 5 traces/s (50 runs/s) | 144,000 traces (1.44M runs) | about $674 | about $402 | about $383 |
| `m` | 8 vCPU, 64 GiB | 12.5 traces/s (125 runs/s) | 360,000 traces (3.6M runs) | about $1,283 | about $889 | about $860 |
| `l` | 16 vCPU, 128 GiB | 25 traces/s (250 runs/s) | 720,000 traces (7.2M runs) | about $2,496 | about $1,777 | about $1,725 |
| `xl` | 32 vCPU, 256 GiB | 50 traces/s (500 runs/s) | 1.44M traces (14.4M runs) | about $4,984 | about $3,560 | about $3,464 |

- **Rated** is the peak a size is sized for and stands behind, in application traffic: every run stored and
  readable within 30 s, a trace opened within 5 s, held past one run expiry, through a burst of 1.5 times it
  and an hour with ingest stopped ([How a size is rated](#how-a-size-is-rated)). The plan refuses a `runs_per_second` above a size's rating, and past
  `xl`'s points at a full deployment ([`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure),
  [`../baremetal`](../baremetal)).
- **Kept a day** is a third of the peak, all day: storage fills at the average, so a day at the peak takes
  three days of the disk's room. The retention moves the disk more than anything else ([The
  retention](#the-retention)).
- **The machine** is 8 GiB a vCPU at every size, memory optimized: r7i on AWS, Esv5 on Azure, n4-highmem on
  Google Cloud, or a machine of at least that on bare metal. The disk is the plan's: the volumes at the
  rating for the retention, at most 80% full.
- **A month** is the machine, its disks, a week of snapshots and an address at on-demand list prices ([The
  cost](#the-cost)). On every cloud the data disk is a provisioned one ([The disk](#the-disk)).

To pick a size, convert your load to runs a second at your own runs a trace and KiB a run, and take the
smallest size rated above your busiest minute; then soak it in your own traffic (`make soak`).

## Traces and runs

A **trace** is one request to an application: a user's question, an agent's task. A **run** is each step
inside it: the chain, each model call, each tool call. People count traces; what LangSmith does is per run
(each is written, queued, stored and indexed) and per byte. Mixing the two units is the most common sizing
mistake, so these pages state a load in traces a second and say the runs beside it.

The ratings are for **application traffic**, the load test's model of an application built on a chat model
and tools: **10 runs a trace on average** (median 4, p99 69) and **40 KiB a run** (median 17, p95 148),
calibrated to LangSmith's sampled production traces. So
**1 trace/s is 10 runs/s and 0.4 MiB/s.** To convert your own:

```
your runs/s  = your traces/s x your runs a trace          # a trace's run count is in LangSmith's trace view
your MiB/s   = your runs/s x your KiB a run / 1,024       # set payload_kib_per_run; the disk follows it
```

A coding agent's trace is the other extreme: about 1,300 runs, most of them tiny, so one of its traces is 130
of an application's in runs but about 36 in bytes. Size by runs a second, then check the disk by bytes.

## What a run costs, layer by layer

A rating is built from what a run costs each layer of LangSmith. Each cost is a property of the component, not
of the box: LangSmith 0.18 with ClickHouse off costs the same per run on a cloud module's install, summed over
its replicas.

| Layer | What it costs | So it follows |
|:--|:--|:--|
| CPU, every pod | 0.2 cores, plus 20 to 26 millicores a run/s | the rate: a burst ceiling |
| SmithDB's CPU | 9 to 15 millicores a run/s; 12 planned | the rate |
| ingest-queue's CPU | 3.6 to 4.4 millicores a run/s | the rate |
| RustFS's CPU | 2.1 to 2.7 millicores a run/s | the rate |
| platform-backend, Redis's CPU | 0.5 to 0.9 and 0.4 millicores a run/s | the rate |
| queue, Postgres | 0.13 and 0.03 cores, flat at every rate | nothing on the tracing path |
| Redis's memory | about 2.0 KB a run, held for the run expiry | the rate x the expiry: a sustained ceiling |
| SmithDB's memory | grows toward its limit by design; reads slow once it is there | about 100 MiB a run/s before reads slow |
| ingest-queue's memory | 200 MiB to 1 GiB in application traffic, 1.5 GiB in coding traffic | the payloads in flight, not the rate |
| The object store | 0.85 of the bytes a run sends in SmithDB's bucket, 0.37 in the blob bucket | bytes x the retention |
| Lag, sent to readable | about 5 s at p99 below 15 runs/s, 11 to 17 s above 20, on any machine | a constant of ingest's, well inside 30 s |

So a capacity is three numbers, not one: runs a second (Redis, ingest), bytes a second (CPU, SmithDB, the
disk) and the largest payload in flight (ingest-queue's memory). And every run a second needs about 4.5 GiB of
memory for each core of CPU it needs, counting Redis and SmithDB's working set: on 4 GiB a vCPU a machine runs
out of memory with CPU to spare, which is why every size is on 8.

## Two ceilings

A size has a ceiling for minutes and one for hours, set by different layers. CPU answers a rate at once, so a
short burst finds the first: `xs` carries well past its rating for minutes. Redis fills over a whole run expiry
before it levels, so only a hold finds the second, and it matters more than its number: Redis evicts nothing,
so once full it refuses writes and ingest stops, while every queue backlog reads 0 and nothing is killed. No
backlog gauge shows it; Redis's memory does, and the health dashboard and the load test watch it (the load
test stops the load at 80%).

```
Redis = runs/s x 2.0 KB x run expiry           # plus an hour of a stalled ingest's payloads
at 6 hours, 256 MiB holds 80% at 5 runs/s
at 2 hours, the same Redis holds 3 times that
```

At the chart's 6 hours, Redis would cap every size's sustained rate whatever its CPU allowed. Lite keeps a run's
record for 2 hours (`redis_runs_expiry_hours`) and sizes Redis for the rating at that expiry, about 66 MiB of
memory a run/s. The expiry is also the longest a run may take to end, or its feedback to arrive: later, ingest
skips it as expired. An application whose runs or feedback span hours sets it longer, and the plan sizes Redis
for it.

## The disk

<img alt="Box s at its rating of 50 runs a second on each cloud's disk. Left, each object write in milliseconds where it was read, against local NVMe's 2.8 to 4.9: gp3 at 26.1, 37 and 20.7, io2 at 14.5 with a 3 s flush and 22.8 with 1 s, pd-ssd at 33. Right, the share of runs stored of those sent: every run on NVMe, on io2 and on gp3 with its default workers; 70% on gp3 with more workers, 50% on pd-ssd, 23% on Premium SSD v1. Only NVMe, and io2 with a 3 s flush, held; io2 with a 1 s flush, 22.8 ms a write, fell behind." src="diagrams/disk.png">

A disk is sized by space, and on a cloud it is also chosen for latency. SmithDB writes each flush's objects to
RustFS one after another, and RustFS syncs each to disk, so a write's time is a chain of the disk's round trips.
On local NVMe a round trip is a fraction of a millisecond; on a network disk it is about one, and the chain
shows. Box `s` at its rating of 50 runs/s:

| Data disk | Load | Object writes/s | ms each | Disk busy | Lag p99 | Stored | Held |
|:--|:--|--:|--:|--:|--:|:--|:--|
| local NVMe, ext4 | `xs` to `l` on bare metal | 5 to 278 | 2.8 to 4.9 | | 4.5 to 11.7 s | all | yes |
| gp3, ext4, 1 s flush | AWS, r7i.xlarge | 219 | 26.1 | 25% | 126.3 s | all | no |
| gp3, ext4, 1 s flush, 128 workers | AWS, r7i.xlarge | 173 | 37.0 | 27% | 86.0 s | 70% | no |
| gp3, ext4, 3 s flush | AWS, r7i.xlarge | 154 | 20.7 | 14% | 46.7 s | all | no |
| io2, XFS, 3 s flush | AWS, r7i.xlarge | 156 | 14.5 | 4% | 28.7 s | all | yes |
| io2, XFS, 1 s flush | AWS, r7i.xlarge | 199 | 22.8 | 6% | 127.7 s | 99.99% | no |
| Premium SSD (v1), XFS, 1 s flush | Azure, E4s_v3 | | | 16% | 138 s | 23% | no |
| SSD persistent disk (pd-ssd), XFS | Google Cloud, n2-highmem-4 | | 33 | 6% | | 50% | no |

Every row sent feedback that extended the retention of each trace it reached, half the traces, where a plan
sizes 5% on extended retention: LangSmith writes such a trace again at the long TTL, so these runs wrote more
than the plan's load. From 2026-12-03 the load test extends only the plan's share (`extended_retention_pct`).
Nothing on those machines was saturated: CPU about half used, the disk at most 27% busy. The writes queued
behind the disk's latency, and more ingest workers only lengthened the queue. io2 with XFS cut each write's time
and the disk's busy time enough to hold. So every cloud's box, and every tenant's volumes, get a disk whose IOPS
are provisioned:

| Where | Data disk |
|:--|:--|
| a box on bare metal | yours: local NVMe is the disk the costs come from. A cloud VM run as bare metal needs provisioned IOPS too |
| a box on AWS | io2, 20 IOPS a rated run/s and at least 3,000; XFS |
| a box on Azure | Premium SSD v2 in one zone (`azure_zone`), its IOPS as io2's and 0.75 MB/s a rated run/s, at least 125; XFS |
| a box on Google Cloud | Hyperdisk Balanced on N4, its IOPS as io2's and 0.75 MiB/s a rated run/s, at least 140; XFS |
| a cluster's tenants | the box's disk on its cloud, a storage class a size at the size's IOPS and MB/s; XFS |

XFS is RustFS's own recommendation, and Lite formats every data disk it makes with it. Each disk holds 64 TiB,
so `xl` at the default retention fits one.

The flush follows the disk too. A longer flush writes fewer objects a second, and on a network disk each is a
chain of round trips, so every cloud's box and every tenant's volumes flush every 3 s; a box on a disk of your
own flushes every second, as every size held 3x on local NVMe (`install/sizes.yaml`, `data_disk`). Provisioned
IOPS alone did not hold: on io2 at 1 s box `s` fell behind and never caught up (lag p99 127.7 s, 72 of 240
traces never readable), where at 3 s it held (the table above). A run is readable up to 2 s later, inside the
30 s the rating allows; `smithdb_merge.l0_flush_ms` sets another.

## The sizes

<img alt="Each of the five sizes against its machine, at its rating and the default retention. xs, 25 runs a second on 2 vCPU, 16 GiB and 1,000 GiB: 1.26 of 1.36 vCPU, 11.1 of 12.8 GiB, 717 of 800 GiB of disk. s, 50 runs a second on 4 vCPU, 32 GiB and 2,000 GiB: 2.45 of 2.98 vCPU, 16.7 of 25.9 GiB, 1,392 of 1,600 GiB. m, 125 runs a second on 8 vCPU, 64 GiB and 5,000 GiB: 4.52 of 6.16 vCPU, 29.3 of 52.7 GiB, 3,407 of 4,000 GiB. l, 250 runs a second on 16 vCPU, 128 GiB and 10,000 GiB: 7.96 of 12.75 vCPU, 50.9 of 106.2 GiB, 6,783 of 8,000 GiB. xl, 500 runs a second on 32 vCPU, 256 GiB and 20,000 GiB: 14.86 of 25.93 vCPU, 94.1 of 214.2 GiB, 13,524 of 16,000 GiB. CPU comes nearest its allowance at xs, the disk at every larger size." src="diagrams/sizes.png">

At the default TTLs (7 days, 30 extended), each size at its rating, on bare metal with the disk shown:

| `size` | Machine | Peak runs/s | Runs a day | Requests of allowed | Volumes | Object store | Redis maxmemory |
|:--|:--|--:|--:|:--|--:|--:|--:|
| `xs` | 2 vCPU, 16 GiB, 1,000 GiB | 25 (2.5 traces/s) | 720,000 | 1.26 of 1.36 vCPU, 11.1 of 12.8 GiB | 677 GiB | 468 GiB | 1.2 GiB |
| `s` | 4 vCPU, 32 GiB, 2,000 GiB | 50 (5 traces/s) | 1,440,000 | 2.45 of 2.98 vCPU, 16.7 of 25.9 GiB | 1,352 GiB | 936 GiB | 2.4 GiB |
| `m` | 8 vCPU, 64 GiB, 5,000 GiB | 125 (12.5 traces/s) | 3,600,000 | 4.52 of 6.16 vCPU, 29.3 of 52.7 GiB | 3,367 GiB | 2,339 GiB | 6.1 GiB |
| `l` | 16 vCPU, 128 GiB, 10,000 GiB | 250 (25 traces/s) | 7,200,000 | 7.96 of 12.75 vCPU, 50.9 of 106.2 GiB | 6,743 GiB | 4,678 GiB | 12.1 GiB |
| `xl` | 32 vCPU, 256 GiB, 20,000 GiB | 500 (50 traces/s) | 14,400,000 | 14.86 of 25.93 vCPU, 94.1 of 214.2 GiB | 13,484 GiB | 9,356 GiB | 24.3 GiB |

A request is the measured use at the peak x 1.25, and the box lets requests reach 85% of what k3s leaves
allocatable; at its rating each size's measured CPU is 50 to 60% of what its pods may ask, so a burst of 1.5
times it still fits. `xs` runs no observability stack or Mission Control of its own, which is what fits it in
2 vCPU. Memory has room past `xs` by design: SmithDB's grows toward its limit, and Redis's follows the run
expiry you set.

## A cluster's sizes

A tenant is sized exactly as a box of its size: the same pods, requests, volumes and retention. Where it runs
decides the rest:

- **Its disks** are the box's: each volume comes from its size's storage class, the box's disk type at the
  box's IOPS and MB/s, never smaller than that disk can make at them (6 GiB at 3,000 IOPS on io2 and Hyperdisk
  Balanced). A box keeps every store on one disk and a tenant has a volume a store, so on AWS, where io2 bills
  each volume's IOPS, a tenant's four volumes cost about $195 a month each at the 3,000 floor; on AKS and GKE
  the first 3,000 IOPS are free.
- **On nodes of its own** its node is one of its size's machine, fitted with the same reservation and request
  ratio, so a size that fits a box fits its node. AKS reserves more of a node than k3s does; plan a tenant that
  fits with little room against the provider's allocatable.
- **On shared nodes** the pool is as many of size `l`'s machine (or `shared_instance_type`) as the shared
  tenants' requests fill, at the same reservation and 85%: four `l` tenants take four nodes' worth. EKS makes
  fixed one-node groups, since Lite runs no autoscaler there; on AKS and GKE that count is the pool's minimum,
  one more its maximum. A pod larger than one node is refused at plan time.
- **The cluster's own pieces**, a system pool of two to three 4-vCPU, 16-GiB machines and a Traefik a tenant
  (100m, 128 MiB), are not part of any tenant's size.

## The cost

At on-demand list prices (`install/sizes.yaml`), a month of 730 hours. On AWS, in us-east-1:

```
instance  = the size's type, hourly x 730               # or hourly_usd, your own price
disks     = 40 GiB system x $0.08 gp3
          + data disk x $0.125 io2                      # data disk = the volumes / 0.8, rounded up to 10 GiB
          + its IOPS x $0.065                           # 20 a rated run/s, at least 3,000
snapshots = the volumes x $0.05                         # incremental; the volumes bound them
address   = $0.005 x 730                                # the instance's fixed public address
```

| `size` | Instance | Instance | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | r7i.large | $96.58 | $304.45 | $33.85 | $3.65 | about $439 |
| `s` | r7i.xlarge | $193.16 | $409.45 | $67.60 | $3.65 | about $674 |
| `m` | r7i.2xlarge | $386.32 | $724.45 | $168.35 | $3.65 | about $1,283 |
| `l` | r7i.4xlarge | $772.63 | $1,381.95 | $337.15 | $3.65 | about $2,496 |
| `xl` | r7i.8xlarge | $1,545.26 | $2,760.70 | $674.20 | $3.65 | about $4,984 |

On AWS the data disk costs more than the instance at every size: io2 bills every IOPS, where Azure's and Google
Cloud's provisioned disks give the first 3,000 free.

On Azure, in eastus (the Retail Prices API, 2026-11-30 and 2026-12-01), the VM with the same vCPUs and memory,
the system disk a Premium SSD billed by its tier (P6, 64 GiB), and the data disk Premium SSD v2 billed by what
is provisioned:

```
data disk = its GiB x $0.0803
          + its IOPS past 3,000 x $0.00511             # 20 a rated run/s, at least 3,000
          + its MB/s past 125 x $0.04015               # 0.75 a rated run/s, at least 125
```

| `size` | VM size | VM | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | Standard_E2s_v5 | $91.98 | $78.46 | $33.85 | $3.65 | about $208 |
| `s` | Standard_E4s_v5 | $183.96 | $145.91 | $67.60 | $3.65 | about $402 |
| `m` | Standard_E8s_v5 | $367.92 | $348.27 | $168.35 | $3.65 | about $889 |
| `l` | Standard_E16s_v5 | $735.84 | $699.89 (5,000 IOPS, 188 MB/s) | $337.15 | $3.65 | about $1,777 |
| `xl` | Standard_E32s_v5 | $1,471.68 | $1,409.87 (10,000 IOPS, 375 MB/s) | $674.20 | $3.65 | about $3,560 |

Azure's snapshots are priced at AWS's $0.05 a GB: the price list has several snapshot meters, and which apply to
Azure Backup's operational tier is not settled. Read your own quote before relying on that column.

On Google Cloud, in us-central1 (the Cloud Billing Catalog API's Compute Engine SKUs, 2026-12-03), the N4 machine
with the same vCPUs and memory, and both disks Hyperdisk Balanced, billed by what is provisioned:

```
instance  = n4-highmem, $0.03119 a vCPU-hour + $0.00354 a GiB-hour, x 730
disks     = (40 GiB system + data disk) x $0.08
          + IOPS past 3,000 x $0.005 + MiB/s past 140 x $0.04     # l and xl only
snapshots = the volumes x $0.05                         # standard snapshots, in the region
address   = $0.005 x 730
```

| `size` | Machine type | Instance | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | n4-highmem-2 | $86.87 | $71.20 | $33.85 | $3.65 | about $196 |
| `s` | n4-highmem-4 | $173.74 | $138.40 | $67.60 | $3.65 | about $383 |
| `m` | n4-highmem-8 | $347.55 | $340.00 | $168.35 | $3.65 | about $860 |
| `l` | n4-highmem-16 | $695.11 | $689.52 | $337.15 | $3.65 | about $1,725 |
| `xl` | n4-highmem-32 | $1,390.14 | $1,396.40 | $674.20 | $3.65 | about $3,464 |

`make plan` prints the same for the box it plans, rounded up to the dollar. A machine of your own costs what you
pay for it.

## What runs on box `s`

| Pod | What it does | CPU | Memory (limit) |
|:--|:--|--:|--:|
| platform-backend | Go: the ingest API and auth | 50m | 308 MiB (616 MiB) |
| ingest-queue | Go: runs from Redis into SmithDB | 294m | 1.5 GiB (3 GiB) |
| queue | Python: LangSmith's background worker | 163m | 1.3 GiB (2.6 GiB) |
| backend | Python: the API the UI reads | 50m | 1.1 GiB (2.3 GiB) |
| frontend | the UI, and the nginx in front of every request | 55m | 154 MiB (410 MiB) |
| SmithDB | one pod: ingestion, queries, compaction | 788m | 6 GiB, reserved |
| Redis | runs waiting for ingest-queue, a record of each run, the queues | 50m | 3,316 MiB, reserved |
| Postgres | LangSmith's database and SmithDB's metastore | 100m | 768 MiB, reserved |
| RustFS | the object store: SmithDB's bucket and the blob bucket | 163m | 1 GiB (3 GiB) |
| Prometheus, Grafana, 4 collectors | observability | 190m | 880 MiB |
| Mission Control (2 pods) | health and diagnostics; strictly read-only | 350m | 384 MiB |
| CoreDNS, metrics-server | k3s's own | 200m | 140 MiB |
| **Total** | | **2.45 vCPU** | **16.7 GiB** |
| ace-backend | custom code evaluators | off: `code_evaluators = true` runs it | |
| playground | LLM-as-a-judge evaluators and the Playground | off: `llm_evaluators = true` runs it, at 100m and 1 GiB, not measured | |

The other sizes scale the same rows; `make plan` lists every pod. Two are set by what was measured, not by the
rate:

- **ingest-queue's workers.** It keeps a 2-CPU limit until its request passes it, and runs 32 workers a CPU of
  its limit (`ingest_workers_per_cpu`), 64 up to `l`. Each waits on SmithDB's flush (above, The disk), so their
  count, not CPU, sets how fast ingest drains; smith-go's default of 8 a CPU fell behind from 78 runs/s.
- **ingest-queue's memory.** Each worker holds its task's payload while it waits, so memory follows the workers
  and the largest payloads in flight: 1.5 GiB requested, 3 GiB limit, and Go told to collect at 90% of it
  (`GOMEMLIMIT`).

## What the chart runs, and what Lite keeps

Every default Lite changes in the chart, with the chart's value, Lite's and why, is one table in
[README.md, What Lite changes in the chart](README.md#what-lite-changes-in-the-chart); `make render` prints
what a given install hands each chart. The migrations, auth bootstrap and backfill check Jobs are kept: they set
up the database and the first admin.

SmithDB takes any setting as an environment variable (`SMITHDB_INGESTION__...`), and Lite sets its merge timing
that way (`smithdb_merge`); the rest stays at SmithDB's own until a run shows one is a limit.

Kept, in order of what they would save on box `s`:

- **Mission Control** (350m, 384 MiB): read-only, a health view and a diagnostics bundle. `mission_control = false`
  drops it; the health dashboard covers the same signals.
- **queue** (163m, 1.3 GiB): LangSmith's background worker, flat at every rate. The chart has no switch for it.
- **The observability stack** (190m, 880 MiB): what makes the alerts. `observability = false` drops it, as `xs`
  and a cluster's tenants do.
- **SmithDB's query cache**: `query_hot_days` (7) sizes it; 3 halves it where traces are read soon after they arrive.

## Each store

| Store | Holds | Grows with | Bounded by | Size |
|:--|:--|:--|:--|:--|
| RustFS, SmithDB's bucket | SmithDB's segments | runs a day x 0.85 of the bytes a run sends | SmithDB's deletes, about 5 days after the TTL | `object_store` |
| RustFS, blob bucket | payloads of 20 KiB or more, attachments | runs a day x 0.37 of the bytes a run sends | expiry rules on `ttl_s/`, `ttl_l/`; abandoned uploads aborted | `object_store` |
| SmithDB's query cache | recent segments, so reads skip RustFS | `query_hot_days` of writes | its volume | `smithdb_cache` |
| Redis | a run's payload until ingested, then a small record of it; the queues | the rate x the run expiry; a backlog | `maxmemory`, `noeviction` | `redis.maxmemory` |
| Postgres | orgs, projects, keys; SmithDB's segment metadata | use; the rate x the retention | compaction removes expired metadata | per size: 10, 10, 20, 50, 100 GiB |
| Prometheus | metrics | `prometheus_retention_days` | `retentionSize`, four fifths of its volume | per size: none, 10, 20, 40, 80 GiB |

On a box every volume is a folder on the data disk, not a quota; the plan keeps their sum within 80% of the
disk, and the health dashboard turns orange at 80% of each disk and alerts at 90%.

A store of your own (`stores`) has no volume or pod here and leaves the fit; the plan still computes what it
will hold, so `redis_maxmemory_mi`, `postgres_max_connections` and the object store's GiB are what to size the
managed one to.

**Redis.** From chart 0.18, with ClickHouse off, ingest deletes a run's payload once the run is stored and keeps
a small record of it until the run expiry, so late feedback can still find its run. That record measured 2.0 KB
a run at every rate and size; LangChain's own load test at 20,000 to 200,000 runs a second measured about 2.5
KB, and Lite plans the larger. On top it plans an hour of the peak's payloads for an ingest that stops (a
SmithDB restart, an object store outage): a stalled ingest held 6.0 KB a run. The run expiry is also the longest
stall that loses nothing, since a run waiting longer is skipped.

**SmithDB's memory.** One SmithDB pod divides its limit among its parts: 40% the query pool, 25% compaction, 20%
ingest, 10% the query cache, the rest for the runtime. It grows toward that limit as its caches fill, so the plan
reserves it: about 100 MiB a run/s of the rating, never under 4 GiB.

## The retention

The TTLs size the disk more than anything else, so `make up` asks for them, and a plan made without them says so
on every run. The object store at box `s` (`m` is 2.5 times each, `l` 5, `xl` 10):

| TTLs, days (short / extended) | 7 / 14 | 7 / 30 | 14 / 30 | 14 / 90 | 30 / 90 | 14 / 400 | 90 / 400 |
|:--|--:|--:|--:|--:|--:|--:|--:|
| Object store | 872 GiB | 936 GiB | 1,471 GiB | 1,712 GiB | 2,935 GiB | 2,959 GiB | 8,765 GiB |

Every number assumes 5% of traces on extended retention (`extended_retention_pct`) and 40 KiB a run
(`payload_kib_per_run`); the object store follows both in proportion. The chart refuses a long TTL under 14 days,
and so does the plan.

## Settings

| Setting (a box's `lite`, a cluster's tenant) | Default | Drives |
|:--|:--|:--|
| `size`, `machine` | `s`, the size's | the rating and every per-size number; `machine` for a box of another shape |
| `runs_per_second`, `readers` | the size's rating | LangSmith's pods, the object store, Redis; at most the size's rating |
| `short_ttl_days`, `long_ttl_days` | asked; 7 and 30 | LangSmith's TTLs, SmithDB's retention, the bucket's expiry rules, the object store |
| `extended_retention_pct` | 5 | the share of traces kept for the long TTL |
| `payload_kib_per_run`, `attachment_kib_per_run` | 40, 0 | what a run costs each store |
| `query_hot_days` | 7 | SmithDB's query cache |
| `smithdb_merge` | 1,000 ms, 1 minute, 10 s | how often SmithDB writes a small segment, and merges a partition's |
| `ingest_workers_per_cpu` | 32 | ingest-queue's workers, 64 on its 2-CPU limit |
| `redis_runs_expiry_hours` | 2 | how long a run's record is kept for late updates and feedback; Redis's memory |
| `postgres_max_connections` | derived (200) | Postgres's connection limit |
| `max_payload_mb`, `blob_min_kb` | 25, 20 | the largest request; the size a payload goes to RustFS at |
| `prometheus_retention_days` | 15 | days of metrics |
| `observability`, `mission_control` | on, but off at `xs` and for a cluster's tenants | the stack on the box |
| `code_evaluators` | off | ace-backend, for custom code evaluators LangSmith runs |
| `llm_evaluators` | off | playground, for LLM-as-a-judge evaluators LangSmith runs and the Playground |
| `resources`, `volumes` | none | a measured size in place of a computed one; a key that names no pod is refused |
| `emulate_machine` (a box's own, beside `lite`) | off | bare metal: every pod together held to the size's machine, to measure a smaller size on a larger box |

## The computation

```
inputs   peak runs/s (the rating unless set), readers, short and long TTL, extended %,
         payload_kib_per_run, attachments, the run expiry, the machine

# pods: from the measured cost of a run, at the peak
for each LangSmith service s, and SmithDB's and RustFS's CPU:  # ace-backend, playground only with their switches
    s.cpu = max(50m, (s.idle + s.per_run x the peak) x 1.25)    # or x readers, or fixed
    s.mem = s.measured_peak x 1.2                               # limit: 2x, at least 256 MiB above
    GOMEMLIMIT = 0.9 x s.limit, for the Go services             # platform-backend, ingest-queue
SmithDB's memory = per size, request = limit                    # it divides its limit among its parts
Postgres, RustFS's memory = per size                            # Redis below; observability fixed

# what a run costs (decimal KB), in proportion to what it sends
kb_sent = payload_kib_per_run x 1.024                       # 40 KiB: application traffic
kb = { smithdb: 0.85 x kb_sent, blob: 0.37 x kb_sent + attachments, redis: 0.15 x kb_sent }

# the volumes: storage fills at the average, and keeps each run its TTL
runs_a_day      = peak / 3 x 86,400
smithdb_days    = 95% x (short + 5) + 5% x (long + 5)       # SmithDB deletes about 5 days after the TTL
blob_days       = 95% x short + 5% x long                   # extended_retention_pct = 5
object_store    = runs_a_day x (kb.smithdb x smithdb_days + kb.blob x blob_days) x 1.2
smithdb_cache   = max(10 GiB, runs_a_day x kb.smithdb x query_hot_days x 1.2)
redis.maxmemory = max(256 MiB, peak x (2.5 KB x run expiry + kb.redis x 1 h) x 1.3)
redis.memory    = maxmemory / 0.75                          # request = limit: reserved
postgres.max_connections = round up to 50 of (2 API pods x 50 + 2 workers x 3 + 20) / 0.8, at least 100

# the fit
allowed   = (machine - reserved for k3s) x 0.85             # CPU and memory
requested = every pod's request                            <= allowed
volumes   = object_store + cache + Redis + Postgres + Prometheus
          <= 80% of the data disk, or volumes + 40 GiB system <= 80% of the one disk
                                                            # k3s evicts under 15% free, cleans images at 80%
data disk <= 65,536 GiB, the provider's largest             # io2, Premium SSD v2, Hyperdisk Balanced
peak      <= the size's rating                              # past xl's: a full deployment
on a cluster: each volume >= max(min_gi, IOPS past the free / 500 a GiB)   # the disk's own limit
```

## SmithDB's merges

SmithDB writes what it ingests as small segments, about one a second for each partition (a project on a day),
and merges a partition's segments into one on a timer or at 25,000 rows. Until then every read of that
partition scans every small segment, so a read's cost follows how many wait. On SmithDB's own 10-minute timer
hundreds wait at a box's rates and opening a trace slows to seconds; Lite merges every minute (`smithdb_merge`),
which keeps trace reads well under a second while compaction keeps up. A query that would scan more than 10,000
partitions is refused (HTTP 429); only a stats query across many projects at once sends one.

## How a size is rated

A size's rating comes from the costs above: the rate at which every layer stays inside its share of the size's
machine, CPU at 50 to 60% of what its pods may ask, Redis under 80% of its maxmemory for a whole run expiry, and
SmithDB's memory under the point its reads slow. Each cost was measured on one machine, each size installed from
no data and held to its machine, in the load test's application traffic: an application built on a chat model and
tools, calibrated to LangSmith's sampled production traces (median 4 runs a trace, mean 10, p99 69; 40 KiB a run
on average). `make rated` checks a rating on your own install: the rating past one run expiry, 1.5 times it for
half an hour, and an hour with ingest stopped ([OPERATE.md, Proving it works](OPERATE.md#proving-it-works)).

Where each kind of number comes from: the services' costs from Lite's own measurements; the Go services' 2-CPU
limit from terraform#513 (Michael Frederick, [@devfreddy-langchain](https://github.com/devfreddy-langchain)); peak factor 3, headroom 1.2 and the connection budget from
LangChain's sizing calculator ([`utils/langsmith-sizing`](../../utils/langsmith-sizing)); SmithDB's memory shares
and merge settings from its source; Redis's record a run from Lite's runs and LangChain's own load test at 20,000
to 200,000 runs a second; each cloud's prices from `install/sizes.yaml`, each with its source and date.
