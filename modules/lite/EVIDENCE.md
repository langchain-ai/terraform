# Evidence

> **Status:** current · **Last verified:** 2026-12-02

What each published number rests on: how a size is measured, the traffic it is measured with, what the
runs showed, and what changed because of them. [SIZING.md](SIZING.md) states the
numbers; this page is where they come from. Each run is named for its UTC start, as an experiment
names its folder under `results/`, which stays on the machine that ran it.

## What is claimed

**Rated** is the peak a size is sized for and stands behind ([SIZING.md, What each size
carries](SIZING.md#what-each-size-carries)). Each rating is set from the costs of a run measured layer by
layer ([What the runs showed](#what-the-runs-showed)): the rate at which every layer stays inside its share
of the size's machine, CPU at 50 to 60% of what its pods may ask, Redis under 80% of its maxmemory for a
whole run expiry, SmithDB's memory under the point its reads slow. `make rated` proves a rating on an
install: the rating past one run expiry, 1.5 times it for half an hour, and an hour with ingest stopped.
`make ceiling` finds where a size stops above it.

## How a size is measured

On one server (a 32-core Threadripper 9970X, 93 GiB, a PCIe 5 NVMe), chart 0.18. An experiment installs
each size from no data, holds every pod together to the size's machine less its reservation
(`emulate_machine`, through k3s's kubepods slice), runs `make verify`, then soaks it at each step of the
experiment's definition in [`experiments/`](experiments): a multiple of the size's rating for some
minutes, with readers opening traces, after a 2-minute ramp. On AWS or Azure the instance is the size's
machine, so an experiment runs the installed size alone, on its own instance. An experiment's installs keep
runs a day: retention sizes only the volumes, and a run of hours writes a small part of them. The load test ([`utils/langsmith-load-test`](../../utils/langsmith-load-test))
sends from the laptop over ssh, with an API key it makes and revokes, and reads the install every 15 s.

A step **holds** when the load test's judge says it does ([its
README](../../utils/langsmith-load-test/README.md#does-it-work-and-what-does-it-hold)): every run stored,
readable within 30 s and a trace opened within 5 s at p99 over at least 200 traces, the ingest backlog not
still climbing, no container restarted, Redis under 80% of its maxmemory, and the test itself having sent
what it was asked. The judge reads Redis at every sample, not only at the end, and stops the load at the
first reading past 80%: held past it, a full Redis stopped ingest with every backlog at 0 ([An xs ladder
to its ceiling](#an-xs-ladder-to-its-ceiling)).

## The experiments

An experiment measures every size it names the same way: each from no data, on a box on bare metal held to
the size's machine or on AWS or Azure on the size's own instance, `make verify`, then its steps in
application traffic. Each is a file in
[`experiments/`](experiments) and a target of its own name in `box/`, and `make help` there lists them with
what each answers. It deletes the box's data for each size, so it asks for the install's name.

| Command | Answers | Steps | Sizes | Takes |
|:--|:--|:--|:--|:--|
| `make rated` | Does each size hold its rating past one run expiry, a burst and an hour's stalled ingest? | the rating for 150 minutes; 1.5 times it for 30; the rating for 90 with ingest stopped for 60 of them | xs, s, m, l, xl | about five hours a size |
| `make ceiling` | Where does each size stop above its rating, and how long does it hold its peak? | 1, 1.25, 1.5, 2, 2.5, 3, 4 times the rating, 10 minutes each, until one does not hold; then the highest that held for 150 minutes, past one run expiry | xs, s, m, l, xl | two to four hours a size |

Each run writes one page, `results/<run>/report/report.html`: stamped with the definition, the commit, the
chart versions and the LangSmith build, then each size's highest step held, its long hold, and the first
step that did not hold with why, then every step and the figures. `make report ARGS=results/<run>`, in
`modules/lite`, draws it again.

A new experiment is a new file: `about` (one line, what it answers, which `make help` prints), `label`,
`traffic` (`application`, or the load test's `simple` or `coding`), `sizes`, and `steps`, each a `rate`
(a multiple of the size's rating), its `minutes` and optionally `stall_minutes` (ingest stopped part
way); `until: first-fail` stops a size at its first step that does not hold, and `hold: <minutes>` then
runs the highest that held for that long. A definition with anything it cannot run is refused before any
data is deleted, and `make check` fails until this table lists it.

## The traffic

Lite is measured with the load test's **application** traffic, an application built on a chat model and
tools, as customers run one: a root holding the new message and the answer, a model node a turn with its
wrapper chains and its model call, and a tool run a call; every model call carries the conversation so far.
Each trace is drawn at random, so no two are alike, and the draws are calibrated to real traces:

| | Runs a trace | A run's inputs and outputs | Where the bytes are |
|:--|:--|:--|:--|
| LangSmith's sampled traces (Dec 2025 to Mar 2026); a customer's production week (Nov 2026) | median 3 to 4, mean 9 to 11, p99 73 to 95 | about 16 KB median, 180 p95, 42 mean | non-root chains about 70%, model calls about 28% |
| Application traffic, 20,000 traces planned | median 4, mean 10.2, p99 69 | 16.8 KiB median, 148 p95, 40 mean | chains 68%, model calls 28% |

Over 20 projects, with 23 metadata keys a run (the median of LangChain's coding agent in production):
SmithDB writes a segment a project each flush and indexes every key, so one project and no metadata, as
the first experiments sent, understated its work.

**Coding traffic** is LangChain's own coding agent in production over 5.8 days: about 1,300 runs a trace
(median 803, p99 8,481), 98% of them tiny framework chains, and model calls of 300 KB at the median and 5.8
MB at p99 that carry 99% of the bytes; about 11 KiB a run on average, a lower bound, since its source does
not export most chains' inputs. Over those days the agent averaged 89 runs/s and 0.068 traces/s.

Three ways the test is kinder or harsher than a real application, each still open:

- **A run arrives as one event.** The test sends each trace's runs back to back, and the SDK merges a
  run's start and end into one write when both are in a batch (`langsmith/client.py`, "combine post and
  patch dicts where possible"). A real model call or agent loop that outlasts a batch arrives as two, which
  ingest joins.
- **A trace arrives at once.** A real one spreads its runs over its duration, with many open together; the
  test's burst is harsher on ingest-queue's memory, kinder on the number of traces in flight.
- **Coding traffic's bytes are a lower bound,** as above.

## What the runs showed

Application traffic (`20261130T184911Z`, commit 3e48286e): 383,669 runs sent, 383,669 stored. Each size ran
0.5 times the design rate it had then twice (the repeat not shown), then 1 and 1.5 times it, 10 minutes a
step.

| `size` | Runs/s | Traces/s | KiB a run | MiB/s | Cores used | Lag p99 | Held |
|:--|--:|--:|--:|--:|--:|--:|:--|
| `xs` | 0.9 | 0.10 | 22.9 | 0.02 | not read | 4.8 s | yes |
| `xs` | 2.0 | 0.20 | 25.1 | 0.05 | not read | 4.9 s | yes |
| `xs` | 3.1 | 0.30 | 31.1 | 0.09 | not read | 4.5 s | yes |
| `s` | 5.3 | 0.50 | 31.3 | 0.15 | 0.38 | 4.9 s | yes |
| `s` | 10.2 | 1.00 | 33.8 | 0.31 | 0.36 | 5.2 s | yes |
| `s` | 14.7 | 1.50 | 34.3 | 0.45 | 0.44 | 4.9 s | yes |
| `m` | 24.5 | 2.50 | 37.0 | 0.81 | 0.88 | 11.4 s | yes |
| `m` | 51.6 | 5.00 | 41.4 | 1.91 | 1.49 | 11.0 s | yes |
| `m` | 77.9 | 7.50 | 40.9 | 2.85 | 2.01 | 10.7 s | yes |
| `l` | 51.6 | 5.00 | 41.4 | 1.91 | 1.79 | 8.2 s | yes |
| `l` | 103.7 | 10.00 | 41.0 | 3.81 | 2.95 | 10.4 s | yes |
| `l` | 153.4 | 15.00 | 39.8 | 5.46 | 3.88 | 10.9 s | yes |

A run's bytes are drawn from a long tail, so a step of few traces draws fewer of the large ones: `xs` and
`s` sent 23 to 34 KiB a run where `m` and `l` sent about 40, the traffic's mean. The small sizes' held
rates are therefore at lighter bytes than the sizing assumes; `xs`'s ladder below reached 41 KiB a run.

`s` at 14.7 runs/s was recorded as falling behind when it ran: 2 tasks were waiting at its end, the oldest
under a second. A backlog that small is noise, and the judge now needs 20 to call it one. Every trace
opened within 0.16 s at p99, and no read was refused.

### Coding traffic

`s`, `m` and `l` ran 1, 2 and 3 times the earlier design rate (`20261201T004609Z`; `xs` did not run): 708,469
runs sent and stored, at the same runs a second as application traffic. `s` and `l` held every step; `m`
held 2 times and failed 3. At `m`, 77.5 runs/s, ingest-queue reached 1,500
of its then 1,536 MiB and restarted; one trace followed during the restart took 35.6 s, which failed the
step. Its workers hold each task's payload while they wait, and a coding agent's model calls run to MB:
its peak memory was 1,331 to 1,500 MiB at every size and rate, against 961 MiB at most in application
traffic. Its memory is now 1.5 GiB requested and 3 GiB limited, and Go collects at 90% of the limit; `m`
has not run coding traffic since.

### What each resource follows

The two traffics at 153 runs/s on `l` load the box differently, because each resource follows its own unit:

| At `l`, 153 runs/s | Application | Coding | So it follows |
|:--|--:|--:|:--|
| KiB a run sent, MiB/s | 40, 5.46 | 10, 1.48 | |
| cores, all pods | 3.88 | 0.75 | bytes |
| SmithDB's memory | 9.1 GiB | 1.9 GiB | bytes |
| the object store, a run | 55 KB | 11 KB | bytes: 0.85 of them in SmithDB's bucket, 0.37 in the blob bucket |
| disk written | 36 MiB/s | 7.1 MiB/s | bytes |
| Redis, a run | 1.66 KiB | 1.58 KiB | runs |
| ingest-queue's memory | 961 MiB | 1,418 MiB (at 1x) | the largest payloads in flight |

A capacity is therefore three numbers, not one: runs a second (Redis, ingest), bytes a second (CPU,
SmithDB, the disk) and the largest payload (ingest-queue's memory). Lite states traces a second at a stated
runs a trace and KiB a run, which carries all three.

### An xs ladder to its ceiling

`make ceiling` at `xs`, before the ratings, at its first design rate of 2 runs/s (`20261201T172721Z`, app
0.18.2026120100): nine 10-minute steps from 1 to 24 times it, every one held, every run stored. Each layer's
cost a run is a straight line through them, and Redis's bytes a run are flat:

| Runs/s | Traces/s | KiB a run | Cores, LangSmith and the stores | SmithDB | ingest-queue | RustFS | Redis, a run | Lag p99 | Trace read p99 | SmithDB's memory |
|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| 1.8 | 0.18 | 25.1 | 0.33 | 0.064 | 0.009 | 0.010 | 2.21 KB | 4.9 s | 0.05 s | 359 MiB |
| 3.8 | 0.37 | 29.9 | 0.24 | 0.064 | 0.015 | 0.014 | 2.01 KB | 4.9 s | 0.04 s | 600 MiB |
| 5.9 | 0.55 | 31.2 | 0.28 | 0.089 | 0.022 | 0.019 | 1.88 KB | 5.0 s | 0.09 s | 1,027 MiB |
| 7.9 | 0.73 | 33.3 | 0.33 | 0.119 | 0.029 | 0.023 | 1.89 KB | 5.2 s | 0.12 s | 1,718 MiB |
| 10.8 | 1.10 | 32.1 | 0.39 | 0.163 | 0.037 | 0.029 | 1.98 KB | 5.2 s | 0.14 s | 2,068 MiB |
| 14.4 | 1.47 | 34.7 | 0.44 | 0.195 | 0.048 | 0.036 | 1.96 KB | 5.3 s | 0.17 s | 2,586 MiB |
| 21.6 | 2.20 | 36.8 | 0.67 | 0.345 | 0.088 | 0.059 | 2.04 KB | 13.7 s | 0.35 s | 3,573 MiB |
| 30.0 | 2.93 | 41.8 | 0.86 | 0.451 | 0.122 | 0.081 | 2.02 KB | 14.0 s | 0.44 s | 3,978 MiB |
| 45.4 | 4.40 | 41.2 | 1.08 | 0.550 | 0.185 | 0.114 | 1.98 KB | 16.7 s | 1.21 s | 3,957 MiB |

Fitted over these steps: every pod 0.19 cores plus 20.5 millicores a run/s (R² 0.97), SmithDB 12.4,
ingest-queue 4.1, RustFS 2.5. The same fits over `20261130T184911Z`'s steps at `s`, `m` and `l` give
SmithDB 8.8 to 14.6, ingest-queue 3.6 to 4.4, RustFS 2.1 to 2.7 and platform-backend 0.7 to 0.9, and Redis
1,900 to 2,100 bytes a run from 4.9 to 141 runs/s.
Trace reads slowed as SmithDB's memory reached its 4 GiB limit, from 30 runs/s.

Then the highest, 45.4 runs/s, held for two hours, stopped by hand at 112 minutes:

| Minute | Redis | of maxmemory | SmithDB rows flushed a second | platform-backend cores | ingest-queue cores | queue restarts |
|--:|--:|--:|--:|--:|--:|--:|
| 5 | 194 MiB | 76% | 53 | 0.02 | 0.13 | 0 |
| 10 | 219 MiB | 85% | 75 | 0.03 | 0.20 | 0 |
| 15 | 243 MiB | 95% | 77 | 0.04 | 0.20 | 0 |
| 20 | 256 MiB | 100% | 44 | 0.13 | 0.28 | 0 |
| 25 | 256 MiB | 100% | 0 | 0.34 | 0.52 | 1 |
| 30 | 256 MiB | 100% | 0 | 0.33 | 0.53 | 1 |
| 45 | 256 MiB | 100% | 4 | 0.32 | 0.49 | 3 |
| 60 | 256 MiB | 100% | 0 | 0.35 | 0.50 | 6 |
| 75 | 256 MiB | 100% | 0 | 0.35 | 0.52 | 8 |
| 90 | 256 MiB | 100% | 0 | 0.36 | 0.55 | 10 |
| 110 | 256 MiB | 100% | 0 | 0.36 | 0.53 | 13 |

Redis grew 1.65 KB a run at 45.4 runs/s; the ladder's running total predicted 190 MiB at the hold's start,
and 175 MiB was read. Full, with `noeviction`, it refused writes: SmithDB flushed nothing for 90 minutes
while every queue's backlog read 0, the queue pod exited cleanly and restarted every 7 minutes, and nothing
was killed for memory. With ingest stopped, compaction merged the 520 segments waiting in about 5 minutes.
RustFS's memory rose from 499 to 1,130 MiB over those 90 minutes, with reads its only load. Whether the API
refused the sender's runs, or accepted them and lost them, was not recorded: the judge now stops the load
at 80%, before it can happen.

### Where the lag steps

Lag p99, sent to readable, steps from about 5 s to 11 to 17 s between 14 and 22 runs/s, and SmithDB's rows
flushed a run from 2.0 to 2.6 at the same rate, on `xs`, `m` and `l` alike: machines of 2 to 16 cores, with
CPU under half of each at it. A knee at one rate on every machine is a constant, not a resource. It is not
SmithDB's merge trigger of 25,000 rows a partition (`crates/smithdb-ingestion/src/config.rs`), since Lite
merges every minute, long before a partition gathers that many. Two constants are the same on every size:
ingest-queue's 64 workers, each waiting on SmithDB's flush, and SmithDB's 1-second small segments. Lag
stays within its 30 s target on either side.

### An ingest stall

The first stall run stops ingest-queue for 10 minutes of a 30-minute step at `l`, then holds two hours
(`20261201T052410Z`, at 51.6 runs/s, `l`'s first design rate; `make rated` now runs an hour's stall). It never started ingest-queue again: macOS's bash runs no EXIT trap for a function
sent to the background, which is where the restart was, so nothing was stored for the rest of the run
(fixed in `lib/prove.sh`). What it did measure: Redis held 455,945 waiting runs, 6.0 KB each, growing about
16 MiB a minute, peaking at 52% of its maxmemory with nothing evicted. The ten-minute warm-up
held, 34,083 of 34,083 stored.

### On a cloud disk

The first box on AWS, `s` on r7i.xlarge at its rating of 50 runs/s, fell behind where the local NVMe never
had. Four soaks, each 15 minutes after a 2-minute ramp, changed one thing at a time (`make soak`, folders
under `build/soak/`; the object store's figures from SmithDB's own timer, averaged over the middle 60%):

| Soak | Object writes/s | ms each | Volume busy | Lag p50 / p95 / p99 | Stored | Verdict |
|:--|--:|--:|--:|:--|:--|:--|
| gp3, ext4, 64 workers, 1 s flush (`20261202T005809Z`) | 219 | 26.1 | 25% | 26.7 / 121.7 / 126.3 s | all | fail |
| gp3, ext4, 128 workers, 1 s flush (`20261202T021305Z`) | 173 | 37.0 | 27% | 17.7 / 77.8 / 86.0 s | 35,126 of 50,118 | fail |
| gp3, ext4, 64 workers, 3 s flush (`20261202T024401Z`) | 154 | 20.7 | 14% | 13.1 / 29.0 / 46.7 s | all | fail |
| io2, XFS, 64 workers, 3 s flush (`20261202T042004Z`) | 156 | 14.5 | 4% | 12.5 / 24.1 / 28.7 s | all | pass |

On the local NVMe the same writes took 2.8 to 4.9 ms, at up to 278 a second, in every step that held (`20261130T014714Z`). Nothing on the AWS
box was saturated: the machine's CPU about half used, no store throttled, EBS's own counters at 1.1 ms a
write. Doubling the workers lowered the rate and raised each write's time, a queue in front of one serial
step: ext4 commits its journal one transaction at a time and each of RustFS's fsyncs waits on one. A longer
flush cut the writes a run needs, and io2 with XFS cut each write's time by 30% and the disk's busy time to
4%, enough to pass with 1.3 s to spare at p99. The 14.5 ms left is not the disk, and is still three to
five times the local NVMe disk.

## What changed because of a run

| Change | What failed before | Results |
|:--|:--|:--|
| ingest-queue runs 64 workers (32 a CPU of its 2-CPU limit) on any machine | smith-go's 8 a CPU, capped at the machine's CPUs, gave 16 workers each waiting on SmithDB's flush: application traffic fell behind from 78 runs/s on 0.32 of 2 cores (at `l` 2x, the oldest task 304 s, 13,225 runs not stored a minute after) | `20261130T014714Z` |
| SmithDB merges a partition every minute, not every 10 | each read scans every small segment waiting for its merge: up to 527 waited, and opening a trace took up to 17.8 s at p99; at every minute it stays within 0.16 s | `20261126T204323Z`, `20261130T014714Z` |
| RustFS 1.0.6 | 1.0.1 kept the memory it took until killed at its 8 GiB limit, then restarted 11 times; 34,897 runs lost | `20261130T095922Z` |
| ingest-queue 3 GiB, GOMEMLIMIT at 90% | restarted at 1,500 of 1,536 MiB in coding traffic | `20261201T004609Z` |
| the stores' bytes from the bytes a run sends | the sizing calculator's mix planned 25.7 KB a run; application traffic keeps about 50 across its steps (55 at `l` 1.5x), coding about 11 | `20261130T184911Z`, `20261201T004609Z` |
| each size's design rate doubled | every size held about three times the old one, `s` to `l` on about a quarter of their CPU | `20261130T184911Z` |
| sizes rated by what their machine carries, every pod's CPU from application traffic's cost a run x 1.25 | design rates were chosen first, then the boxes sized to them: every size held 3 times its, `xs` 24 times; at 1.5 on simple traffic's costs, `xs`'s pods asked 114% of its CPU for 0.71 cores of use | `20261130T184911Z`, `20261201T172721Z` |
| every size on 8 GiB a vCPU, `l` on 128 GiB, and `xl` | on 64 GiB, `l` runs out of memory at 253 runs/s with 70 more of CPU idle, by the measured costs | `20261201T172721Z` |
| a run's record kept 2 hours, and Redis sized for the rating at that expiry | at 6 hours and 256 MiB, `xs` held at 45 runs/s filled Redis in 18 minutes, then ingested nothing for 90 | `20261201T172721Z` |
| the load test stops the load when Redis passes 80% | judged only once a step ended, a 2-hour hold ran on 90 minutes after Redis filled, every backlog at 0 | `20261201T172721Z` |
| on an Azure box the data disk is Premium SSD v2, its IOPS and MB/s from the rating | on Premium SSD, `s` at its rating stored 11,424 of 50,118 runs, each write about 2.9 ms and SmithDB's ingest calls timing out; on an E4s_v3, whose older CPU was not ruled out (Dzmitry Dubarau, terraform#591) | terraform#591 |
| on an AWS box the data disk is io2, and every data disk Lite formats is XFS | on gp3 and ext4, `s` at its rating stored every run but lag p99 was 46.7 s even with a 3 s flush; at 1 s the backlog grew without end ([On a cloud disk](#on-a-cloud-disk)) | `20261202T024401Z`, `20261202T042004Z` |
| every pod waits for Postgres | a pod started before Postgres admitted it gave up on its first refusal | `20261129T221406Z` |

### SmithDB's merges

SmithDB writes what it ingests as small segments, one about every second for each partition (a project
on a day), and merges a partition's segments into one L1 segment on a timer or at 25,000 rows. Until then
every read of that partition scans every small segment. On SmithDB's own timer (10 minutes, plus up to 3
at random) the pile reached 527 at `s`, opening a trace took up to 17.8 s at p99, and the merge itself
stalled ingest for a minute. Lite merges every minute (`smithdb_merge`): over 20 projects the pile is
counted across them, but a read scans one project's partition, and every trace read stayed within 0.16 s
at p99 while compaction kept up, with SmithDB at 2.4 cores of its 8-core limit at `l` 3x (`20261130T184911Z`). A query that would scan more
than 10,000 partitions is refused (HTTP 429); only a stats query across many projects, which no page sends,
was.

## Where each number comes from

| Number | Source |
|:--|:--|
| LangSmith's services (idle and per-unit cores, memory) | `20261126T010357Z`, `20261126T204323Z`; frontend and backend, which follow readers, the bare-metal lab (2026-10-31, 2026-11-01, Reed Bender) |
| The 2-CPU limit on the Go services | ingest-queue throttled in 98% of periods under 1 CPU at 4.3 traces/s (2026-10-22; terraform#513, Michael Frederick); its workers follow the limit (Dzmitry Dubarau, 2026-10-12) |
| What a run keeps in each store | `20261130T184911Z` and `20261201T004609Z`, weighted by runs |
| Redis's record a run, a stall's payloads | `20261126T204323Z` to `20261201T172721Z`; LangChain's load test at 20,000 to 200,000 runs/s (2.5 KB a run) |
| SmithDB's memory shares, merge timer, row trigger, fanout limit | SmithDB's source (v18) |
| Peak factor 3, headroom 1.2, Redis 1.3, the connection budget | LangChain's sizing calculator ([`utils/langsmith-sizing`](../../utils/langsmith-sizing)) |
| SmithDB's and RustFS's CPU | their cost a run, `20261130T184911Z` and `20261201T172721Z` |
| SmithDB's memory, Postgres, RustFS's memory per size | about 100 MiB a run/s for SmithDB, where `xs`'s reads slowed past it (`20261201T172721Z`); the rest the bare-metal module's tested profiles; RustFS's 6 GiB at `m` from the lab, where 2 GiB was killed 9 times |
| The traffic | LangSmith's sampled trace data and a customer's production week (application); SmithDB's runs export of LangChain's production coding agents, measured by Robin (coding); [`params.yaml`](../../utils/langsmith-sizing), `load.traffic` |
