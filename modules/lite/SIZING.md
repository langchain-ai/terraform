# Sizing

> **Status:** current · **Last verified:** 2026-12-02

What each size carries, why, and how every pod and volume follows from its rating and the retention you
name. A size is rated by what its machine carries: the costs of a run were measured layer by layer, each
size's machine was chosen for the shape of those costs, and its rating is the rate at which every layer
stays inside its share of the machine for as long as the load lasts. The data is
[`install/sizes.yaml`](install/sizes.yaml), the arithmetic [`install/sizing.tf`](install/sizing.tf), whose
blocks follow [The computation](#the-computation) in order and by name. `make plan` prints the result and
refuses a machine that cannot hold it, before any machine exists; `make rated` proves it on the machine.
How each number was measured, and the runs behind it: [EVIDENCE.md](EVIDENCE.md).

## What each size carries

| `size` | Machine | Rated, the busiest minute | Kept a day, at the 7-day TTL | AWS, a month | Azure, a month | Google Cloud, a month |
|:--|:--|:--|:--|--:|--:|--:|
| `xs` | 2 vCPU, 16 GiB | 2.5 traces/s (25 runs/s) | 72,000 traces (720,000 runs) | about $439 | about $208 | about $282 |
| `s` | 4 vCPU, 32 GiB | 5 traces/s (50 runs/s) | 144,000 traces (1.44M runs) | about $674 | about $402 | about $554 |
| `m` | 8 vCPU, 64 GiB | 12.5 traces/s (125 runs/s) | 360,000 traces (3.6M runs) | about $1,283 | about $889 | about $1,275 |
| `l` | 16 vCPU, 128 GiB | 25 traces/s (250 runs/s) | 720,000 traces (7.2M runs) | about $2,496 | about $1,777 | about $2,544 |
| `xl` | 32 vCPU, 256 GiB | 50 traces/s (500 runs/s) | 1.44M traces (14.4M runs) | about $4,984 | about $3,560 | about $5,079 |

- **Rated** is the peak a size is sized for and stands behind, in application traffic ([Traces and
  runs](#traces-and-runs)): every run stored and readable within 30 s, a trace opened within 5 s, held past
  one run expiry, through a burst of 1.5 times it and an hour with ingest stopped. `make rated` runs those
  three on the install ([EVIDENCE.md, The experiments](EVIDENCE.md#the-experiments)). The plan refuses a
  `runs_per_second` above a size's rating; past `xl`'s it points at a full deployment
  ([`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure), [`../baremetal`](../baremetal)).
- **Kept a day** is a third of the peak, all day: storage fills at the average, so a day at the peak takes
  three days of the disk's room. The retention moves the disk more than anything else, and it is yours to
  set ([The retention](#the-retention)).
- **The machine** is 8 GiB a vCPU at every size, memory optimized: r7i on AWS, Esv5 on Azure, n2-highmem on Google Cloud, any machine
  with at least the same on bare metal. The disk is the plan's: the volumes at the rating for the
  retention, at most 80% full ([The sizes](#the-sizes)).
- **A month** is the instance, the disks, a week of snapshots and an address at on-demand list prices
  ([The cost](#the-cost)). On AWS the data disk is io2, more than half of each month's bill
  ([The disk](#the-disk)).

To pick a size, convert your load to runs a second at your own runs a trace and KiB a run, and take the
smallest size rated above your busiest minute. A load test of your own traffic against it is `make soak`.

## What a run costs, layer by layer

These are the costs a size's rating is built from. They were measured on Lite, one replica of each
workload on one machine, but each is a property of the component, not of the box: LangSmith 0.18 with
ClickHouse off costs the same per run on a cloud module's install or on bare metal, summed over its
replicas. Every one was measured in application traffic, on every size from 0.8 to 141 runs/s and on `xs`
from 1.8 to 45 runs/s ([EVIDENCE.md, What the runs showed](EVIDENCE.md#what-the-runs-showed)).

<img alt="Two charts from xs's ladder of application traffic, 1.8 to 45.4 runs a second. Left: the cores each layer used against runs a second, each a straight line: SmithDB rising to 0.55 cores, ingest-queue to 0.19, RustFS to 0.11, all of LangSmith and the stores together to 1.08. Right: the bytes Redis keeps for each run, flat near 2.0 KB at every rate." src="diagrams/costs.png">

| Layer | What it costs | Measured | So it follows |
|:--|:--|:--|:--|
| CPU, every pod | 0.2 cores, plus 20 to 26 millicores a run/s | straight from 0.8 to 153 runs/s on every size (R² 0.97); 40 to 50 runs/s a core | the rate: a burst ceiling |
| SmithDB's CPU | 9 to 15 millicores a run/s; 12 planned | the largest part of the per-run cost at every size | the rate |
| ingest-queue's CPU | 3.6 to 4.4 millicores a run/s | every size | the rate |
| RustFS's CPU | 2.1 to 2.7 millicores a run/s | every size | the rate |
| platform-backend, Redis's CPU | 0.5 to 0.9 and 0.4 millicores a run/s | every size | the rate |
| queue, Postgres | 0.13 and 0.03 cores; 30 of 200 connections | flat at every rate and size | nothing on the tracing path |
| Redis's memory | 2.0 KB a run (1.9 to 2.2) for the run expiry | flat from 0.8 to 141 runs/s, every size | the rate x the expiry: a sustained ceiling |
| SmithDB's memory | grows toward its limit by design; reads slow once it is there | `xs`'s 4 GiB full from 30 runs/s, trace reads 0.05 s at 1.8 runs/s, 1.21 s at 45; `l` at 140 runs/s used 9.3 of 24 GiB, reads 0.13 s | about 100 MiB a run/s before reads slow |
| ingest-queue's memory | 200 MiB below 15 runs/s, up to 960 MiB | `xs` at 45 and `l` at 95 to 140 runs/s alike | the payloads in flight, not the rate |
| The object store | 0.85 of the bytes a run sends in SmithDB's bucket, 0.37 in the blob bucket | every size, weighted by runs | bytes x the retention |
| Lag, sent to readable | p99 about 5 s below 15 runs/s, 11 to 17 s above 20 | at the same rate on machines of 2 to 16 cores | a constant of ingest's, not a resource ([EVIDENCE.md](EVIDENCE.md#where-the-lag-steps)) |

Two things follow for any install. A capacity is three numbers, not one: runs a second (Redis, ingest),
bytes a second (CPU, SmithDB, the disk) and the largest payload in flight (ingest-queue's memory). And
every run a second needs about 4.5 GiB of memory for each core of CPU it needs, counting Redis at a 2-hour
expiry, SmithDB's working set and the services' buffers: a machine with less memory a core than that runs
out of memory with CPU to spare. On 4 GiB a vCPU, `l` carried 253 runs/s by memory with 70 more of CPU idle;
every size is on 8 GiB a vCPU for that reason.

## Two ceilings

A size has a ceiling for minutes and one for hours, and they are set by different layers. CPU answers a
rate at once, so a short step finds the burst ceiling: `xs` carried 24 times its first design rate, 45.4
runs/s, for ten minutes on 1.08 of its 1.36 allowed cores, every run stored. Redis fills over a whole run
expiry before it levels, so only a hold finds the sustained one. Held at 45.4 runs/s, `xs`'s Redis passed
80% of its 256 MiB at minute 7.5 and filled at minute 18 (see [An xs ladder to its ceiling](EVIDENCE.md#an-xs-ladder-to-its-ceiling)).

<img alt="xs held at 45.4 runs a second for two hours. Top: Redis's memory climbing from 194 MiB to its 256 MiB maxmemory by minute 20 and flat there after. Bottom: SmithDB's rows flushed a second, 53 to 77 while Redis filled, then zero from minute 25 to the end, while platform-backend's CPU rose tenfold and the queue pod restarted 13 times." src="diagrams/hold.png">

What happened next is why the ceiling matters more than its number. Redis evicts nothing, so once full it
refused writes, and ingest stopped altogether: SmithDB flushed no rows for 90 minutes, while every queue
backlog read 0, platform-backend's CPU rose tenfold, and the queue pod exited and restarted every 7
minutes. Nothing was killed for memory and no gauge of a backlog showed it. The load test now reads Redis
every 15 seconds and stops the load at 80%, so a step past the sustained ceiling ends there with the
reason, instead of reading as healthy ([the load test's README](../../utils/langsmith-load-test/README.md)).

The arithmetic of the sustained ceiling is the run expiry's:

```
Redis = runs/s x 2.0 KB x run expiry           # plus an hour of a stalled ingest's payloads
at 6 hours, 256 MiB holds 80% at 5 runs/s      # xs, its first plan: 2.5 times its first design rate
at 2 hours, the same Redis holds 3 times that
```

At the chart's 6 hours, Redis as it was planned would have capped every size's sustained rate near 1.9
times its first design rate, whatever its CPU allowed: `xs` showed it. Lite keeps a run's record for 2 hours (`redis_runs_expiry_hours`) and sizes Redis
for the rating at that expiry, which costs about 66 MiB of memory a run/s of the rating. The expiry is also
the longest a run may take to end, or its feedback to arrive, after it starts: later than that, ingest
skips it as expired. An application whose runs or feedback span hours sets it longer, and the plan sizes
Redis for it.

## The disk

A disk is sized by space, and on a cloud it is also chosen for latency. SmithDB writes each flush's
objects to RustFS one after another, and RustFS syncs each to disk, so a write's time is a chain of the
disk's round trips. On local NVMe a round trip is a fraction of a millisecond; on a network disk it is
about a millisecond, and the chain shows. Box `s` on AWS, at its rating:

| Data disk | Load | Object writes/s | ms each | Disk busy | Lag p99 | Held |
|:--|:--|--:|--:|--:|--:|:--|
| local NVMe, ext4 | `xs` to `l` on bare metal, every step that held | 5 to 278 | 2.8 to 4.9 | | 4.5 to 11.7 s | yes |
| gp3, ext4 | `s` on AWS, 50 runs/s, 3 s flush | 154 | 20.7 | 14% | 46.7 s | no |
| io2, XFS | `s` on AWS, 50 runs/s, 3 s flush | 156 | 14.5 | 4% | 28.7 s | yes |

<img alt="Box s on AWS at 50 runs a second, four soaks. Left, each object write in milliseconds against a band for local NVMe at 2.8 to 4.9: gp3 and ext4 at a 1 s flush 26.1, with 128 workers 37, at a 3 s flush 20.7; io2 and XFS at a 3 s flush 14.5. Right, lag p99 against the 30 s promise: 126.3, 86 and 46.7 s for the three gp3 soaks, which did not hold, and 28.7 s for io2, which held." src="diagrams/disk.png">

Nothing on the AWS box was saturated: CPU half used, no pod throttled, the volume at most 27% busy.
The writes queued behind the disk's latency, and more ingest workers only lengthened the queue
([EVIDENCE.md, On a cloud disk](EVIDENCE.md#on-a-cloud-disk)). So Lite chooses each disk for it:

| Where | Data disk |
|:--|:--|
| a box on bare metal | yours: local NVMe is the disk every size's costs come from. A cloud VM run as bare metal (Google Cloud) needs a disk of the same latency: pd-ssd, or Hyperdisk with provisioned IOPS, as io2 and Premium SSD v2 on AWS and Azure |
| a box on AWS | io2, its IOPS 20 a rated run/s and at least 3,000; XFS |
| a box on Azure | Premium SSD v2 in one zone (`azure_zone`), its IOPS as io2's and its MB/s 0.75 a rated run/s, at least 125; XFS |
| a box on Google Cloud | SSD persistent disk (pd-ssd), its IOPS its size's, none provisioned; XFS. Not measured against the ratings: Hyperdisk Balanced, the provisioned disk, attaches to N2 only after Google's account team allows it |
| a cluster's tenants | the box's disk on its cloud, a storage class a size: io2 (EKS) and Premium SSD v2 (AKS) at the size's IOPS and MB/s, SSD persistent disk (GKE); XFS |

XFS is RustFS's own recommendation, and Lite formats every data disk it makes with it. io2 costs three
to four times gp3 ([The cost](#the-cost)) and holds 64 TiB in one volume, so `xl`'s 16,860 GiB at the
default retention fits one disk. The 14.5 ms left on io2 is still three to five times NVMe's with the disk
4% busy, so the rest is RustFS's own work a write. Both AWS rows ran SmithDB's flush every 3 s
(`smithdb_merge`), which cuts the writes a second by about a third; on gp3 at the default 1 s the backlog grew without
end.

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

## The computation

```
inputs   peak runs/s (the rating unless set), readers, short and long TTL, extended %,
         payload_kib_per_run, attachments, the run expiry, the machine

# pods: from the measured cost of a run (What a run costs), at the peak
for each LangSmith service s, and SmithDB's and RustFS's CPU:  # ace-backend only with code_evaluators
    s.cpu = max(50m, (s.idle + s.per_run x the peak) x 1.25)    # or x readers, or fixed
    s.mem = s.measured_peak x 1.2                               # limit: 2x, at least 256 MiB above
    GOMEMLIMIT = 0.9 x s.limit, for the Go services             # platform-backend, ingest-queue
SmithDB's memory = per size, request = limit                    # it divides its limit among its parts
Postgres, RustFS's memory = per size                            # Redis below; observability fixed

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
                                                            # a stalled ingest's payloads ([Each store](#each-store))
redis.memory    = maxmemory / 0.75                          # request = limit: reserved
postgres.max_connections = round up to 50 of (2 API pods x 50 + 2 workers x 3 + 20) / 0.8, at least 100

# the fit
allowed   = (machine - reserved for k3s) x 0.85             # CPU and memory
requested = every pod's request                            <= allowed
volumes   = object_store + cache + Redis + Postgres + Prometheus
          <= 80% of the data disk, or volumes + 40 GiB system <= 80% of the one disk
                                                            # k3s evicts under 15% free, cleans images at 80%
data disk <= the provider's largest: 65,536 GiB on AWS (io2), Azure (Premium SSD v2) and Google Cloud (pd-ssd)
peak      <= the size's rating                              # past xl's: a full deployment
```

A request is the measured use at the peak x 1.25, and the rating leaves its own room: at its rating each
size's measured CPU is 50 to 60% of what its pods may ask, so a burst of 1.5 times it still fits.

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

LangSmith's services ask their measured memory peak x 1.2 and their CPU x 1.25, and the box lets requests
reach 85% of what k3s leaves allocatable. `xs` runs no observability stack or Mission Control of its own,
which is what fits it in 2 vCPU: its metrics are for a Prometheus you run to scrape. Memory has room at
every size past `xs` by design: SmithDB's grows toward its limit, and Redis's follows the run expiry you
set.

## A cluster's sizes

A tenant is sized exactly as a box of its size is: the same pods, requests, volumes and retention, from the
same computation. Where it runs decides the rest:

- **Its disks** are the box's: each of its volumes is made from its size's storage class, the box's data disk
  type at the box's IOPS and MB/s (`lite-retain-<size>`, `lite-scratch-<size>`). A box keeps every store on
  one disk and a tenant has a volume a store, so on AWS, where io2 bills each volume's IOPS, a tenant's four
  volumes cost about $195 a month each at the 3,000 floor, against one for a box; on AKS the 3,000 IOPS and
  125 MB/s a Premium SSD v2 volume needs at most sizes are free.
- **On nodes of its own** (`nodes = "dedicated"`) its node is one of its size's machine, the same instance
  type or VM size a box gets, and its pods are fitted to it with the same reservation and request ratio,
  so a size that fits a box fits its node. AKS reserves more of a node than k3s does; a tenant that fits
  with little room on a box should be planned against the provider's allocatable before it is relied on.
- **On shared nodes** the pool is as many of its machine (size `l`'s, or `shared_instance_type`, another
  size's) as the shared tenants' requests fill, CPU or memory, at the same reservation and 85% as a box:
  four `l` tenants take their own nodes' worth, not one. EKS makes them fixed one-node groups, since
  Lite runs no autoscaler there; on AKS it is the pool's minimum, one more its maximum. A pod larger
  than one node is refused at plan time. The sum is not a packing: the scheduler places the pods, and a
  pool sized this way can still leave one unplaced.
- **The cluster's own pieces** (its system pool, two to three 4-vCPU, 16-GiB machines for the add-ons and
  nothing of a tenant's) are not part of any tenant's size; a tenant's Traefik asks 100m and 128 MiB beside it.

## The cost

On AWS, Azure and Google Cloud, at on-demand list prices (`install/sizes.yaml`: AWS us-east-1; Azure eastus from its
Retail Prices API, 2026-11-30 and 2026-12-01), a month of 730 hours. On AWS:

```
instance  = the size's type, hourly x 730               # or hourly_usd, a negotiated price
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

The data disk is io2 ([The disk](#the-disk)), more than the instance at every size.

On Azure, the VM with the same vCPUs and memory, the system disk a Premium SSD billed by its tier (P6, 64
GiB), and the data disk Premium SSD v2 billed by what is provisioned:

```
data disk = its GiB x $0.0803                          # Premium SSD v2, eastus, Retail Prices API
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

The disk is most of the cost past `s`, and it is the retention's. Azure's snapshots are priced
at AWS's $0.05 a GB: the price list has several snapshot meters and a vaulted backup's $10 a disk, and which
apply to Azure Backup's operational tier is not settled. Read your own quote before relying on that column.

On Google Cloud, in us-central1, the machine with the same vCPUs and memory, the system disk a balanced
persistent disk and the data disk an SSD persistent disk, each billed by its GiB:

```
instance  = n2-highmem, N2's $0.031611 a vCPU-hour + $0.004237 a GiB-hour, x 730   # not read from the price list
disks     = 40 GiB system x $0.10 pd-balanced
          + data disk x $0.17 pd-ssd                   # its IOPS follow its size, none provisioned
snapshots = the volumes x $0.05                         # standard snapshots, in the region
address   = $0.005 x 730
```

| `size` | Machine type | Instance | Disks | Snapshots | Address | Total |
|:--|:--|--:|--:|--:|--:|--:|
| `xs` | n2-highmem-2 | $95.63 | $148.50 | $33.85 | $3.65 | about $282 |
| `s` | n2-highmem-4 | $191.26 | $291.30 | $67.60 | $3.65 | about $554 |
| `m` | n2-highmem-8 | $382.59 | $719.70 | $168.35 | $3.65 | about $1,275 |
| `l` | n2-highmem-16 | $765.11 | $1,437.10 | $337.15 | $3.65 | about $2,544 |
| `xl` | n2-highmem-32 | $1,530.23 | $2,870.20 | $674.20 | $3.65 | about $5,079 |

The disks and snapshots are from Google's disk pricing page (2026-12-02); the machines are N2's rate a vCPU and
a GiB, not read from the price list. Check them before relying on that column.

`make plan` prints the same for the box it plans, rounded up to the dollar. A machine of your own costs
what you pay for it.

## What runs on box `s`

<img alt="Box s to scale, at its rating of 50 runs a second and 7 and 30 days of retention. Memory: 16.7 of its 32 GiB requested, against 25.9 GiB allowed; SmithDB's reserved 6 GiB is the largest request, then Redis's 3.2 GiB, ingest-queue, queue and backend. CPU: 2.45 of its 4 vCPU requested, against 2.98 allowed; SmithDB's is the largest, then Mission Control's and ingest-queue's. Disk: 1,392 of its 2,000 GiB, the system's 40, the object store's 936 for SmithDB's segments and the payloads, and 416 for the other volumes, against the 1,600 GiB the plan fills to. Colours mark the namespace: LangSmith's, the stores', observability's and k3s's own." src="diagrams/the-box.png">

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

The other sizes scale the same rows; `make plan` lists every pod. Two are set by what was measured, not
by the rate ([EVIDENCE.md, What changed because of a run](EVIDENCE.md#what-changed-because-of-a-run)):

- **ingest-queue's workers.** It keeps a 2-CPU limit until its request passes it, and runs 32 workers a CPU
  of its limit (`ingest_workers_per_cpu`), 64 at the sizes up to `l`. Each waits about a second on
  SmithDB's flush, so their count, not CPU, sets how fast ingest drains; smith-go's default of 8 a CPU,
  capped at the machine's, fell behind from 78 runs/s.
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
| a run's record in Redis for 6 hours | 2 hours, Redis sized for it | Redis's memory is the rate x the expiry ([Two ceilings](#two-ceilings)) |
| Insights and Polly, each with its own Postgres and Redis | off | products beyond tracing |
| playground | 0 replicas, always | prompts against model providers, not tracing |
| ace-backend | 0 replicas; `code_evaluators = true` runs it | runs custom code evaluators only; nothing on the tracing path calls it |
| the operator, Fleet's tool and trigger servers | off | LangGraph deployments and Fleet |
| the chart's e2e test pod | off | the chart's own CI |
| migrations, auth bootstrap, backfill check (Jobs) | kept | they set up the database and the first admin |

SmithDB takes any of its settings as an environment variable (`SMITHDB_INGESTION__...`), and Lite sets
its merge timing that way (`smithdb_merge`). Others that shape a box, such as the memory shares of one
pod and the row count that triggers a merge, are left at SmithDB's own until a run shows one is a limit.

Kept, in order of what they would save on box `s`:

- **Mission Control** (350m, 384 MiB, about 14% of `s`'s CPU requests): strictly read-only, a health
  view and a diagnostics bundle. `mission_control = false` drops it; the health dashboard covers the same
  signals.
- **queue** (163m, 1.3 GiB): LangSmith's Python background worker, measured at 0.13 cores and 1.0 GiB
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
| Postgres | orgs, projects, keys; SmithDB's segment metadata | use; the rate x the retention | compaction removes expired metadata | per size: 10, 10, 20, 50, 100 GiB |
| Prometheus | metrics | `prometheus_retention_days` | `retentionSize`, four fifths of its volume | per size: none, 10, 20, 40, 80 GiB |

Every volume is a folder on the data disk (k3s's local-path), not a quota; the plan keeps their sum
within 80% of the disk, and the health dashboard turns orange at 80% of each disk and alerts at 90%
([OPERATE.md, Watching it](OPERATE.md#watching-it)).

**Redis.** From chart 0.18, with ClickHouse off as Lite runs it, ingest deletes a run's payload once the
run is stored and keeps a small record of it until the run expiry, so late feedback can still find its run.
That record measured 2.0 KB a run (1.9 to 2.2) at every rate and size; LangChain's own load test at 20,000
to 200,000 runs a second measured about 2.5 KB, and Lite plans the larger. On top it plans an hour of the
peak's payloads for an ingest that stops (a SmithDB restart, an object store outage): a stalled ingest
held 6.0 KB a run in Redis. Redis evicts nothing: full, it refuses writes and ingest stops ([Two
ceilings](#two-ceilings)). The run expiry is also the longest stall that loses
nothing, since a run waiting longer is skipped.

**SmithDB's memory.** One SmithDB pod divides its memory limit among its parts: 40% the query pool, 25%
compaction, 20% ingest, 10% the query cache, the rest for the runtime. It grows toward that limit as its
caches fill, so the limit is the size, and the plan reserves it: about 100 MiB a run/s of the rating, never
under 4 GiB.

## The retention

The TTLs size the disk more than anything else, so `make up` asks for them, and a plan made without them
says so on every run. The object store at box `s` (box `m` is 2.5 times each, `l` 5, `xl` 10):

<img alt="The object store at box s's rating for each pair of TTLs, short and extended: 872 GiB at 7 and 14 days, 936 GiB at the default 7 and 30, 1,471 GiB at 14 and 30, 1,712 GiB at 14 and 90, 2,935 GiB at 30 and 90, 2,959 GiB at 14 and 400, 8,765 GiB at 90 and 400: ten times from the shortest to the longest." src="diagrams/retention.png">

| TTLs, days (short / extended) | 7 / 14 | 7 / 30 | 14 / 30 | 14 / 90 | 30 / 90 | 14 / 400 | 90 / 400 |
|:--|--:|--:|--:|--:|--:|--:|--:|
| Object store | 872 GiB | 936 GiB | 1,471 GiB | 1,712 GiB | 2,935 GiB | 2,959 GiB | 8,765 GiB |

Every number assumes 5% of traces on extended retention (`extended_retention_pct`) and 40 KiB a run
(`payload_kib_per_run`); the object store follows both in proportion. The chart refuses a long TTL under
14 days, and so does the plan.

## Settings

| Setting (a box's `lite`, a cluster's tenant) | Default | Drives |
|:--|:--|:--|
| `size`, `machine` | `s`, the size's | the rating and every per-size number; `machine` for a box of another shape |
| `runs_per_second`, `readers` | the size's rating | LangSmith's pods, the object store, Redis; at most the size's rating |
| `short_ttl_days`, `long_ttl_days` | asked; 7 and 30 | LangSmith's TTLs, SmithDB's retention, the bucket's expiry rules, the object store |
| `extended_retention_pct` | 5 | the share of traces kept for the long TTL |
| `payload_kib_per_run`, `attachment_kib_per_run` | 40, 0 | what a run costs each store |
| `query_hot_days` | 7 | SmithDB's query cache |
| `smithdb_merge` | 1,000 ms, 1 minute, 10 s | how often SmithDB writes a small segment, and merges a partition's ([EVIDENCE.md, SmithDB's merges](EVIDENCE.md#smithdbs-merges)) |
| `ingest_workers_per_cpu` | 32 | ingest-queue's workers, 64 on its 2-CPU limit |
| `redis_runs_expiry_hours` | 2 | how long a run's record is kept, for its late updates and feedback, and how long a run waits for ingest; Redis's memory |
| `postgres_max_connections` | derived (200) | Postgres's connection limit |
| `max_payload_mb`, `blob_min_kb` | 25, 20 | the largest request; the size a payload goes to RustFS at |
| `prometheus_retention_days` | 15 | days of metrics |
| `observability`, `mission_control` | on, but off at `xs` and for a cluster's tenants | the stack on the box |
| `code_evaluators` | off | ace-backend, for custom code evaluators |
| `resources`, `volumes` | none | a measured size in place of a computed one |
| `emulate_machine` (a box's own, beside `lite`) | off | bare metal: every pod together held to the size's machine less its reservation, to measure a smaller size on a larger box (an experiment sets it for its own installs) |
