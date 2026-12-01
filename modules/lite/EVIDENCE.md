# Evidence

> **Status:** current · **Last verified:** 2026-12-01 (results `20261130T184911Z`, `20261201T004609Z`, `20261201T052410Z`)

What each published number rests on: how a size is measured, the traffic it is measured with, what the
runs showed, what changed because of them, and what is not yet measured. [SIZING.md](SIZING.md) states the
numbers; this page is where they come from. Each run is named for its UTC start, as an experiment
names its folder under `results/`, which stays on the machine that ran it.

## What is claimed

<img alt="Each size's highest step of application traffic held, as a multiple of the rate it is sized for, on one axis. xs held 0.3 traces a second (3.1 runs), 1.55 times its 0.2; s 1.5 traces a second (14.7 runs), 1.47 times its 1; m 7.5 (77.9 runs), 1.56 times its 5; l 15 (153.4 runs), 1.53 times its 10. One ten-minute step each, the highest tried, not where any size stops." src="diagrams/held.png">

**Held** is a size's highest step measured: one 10-minute step of application traffic, on an emulated
machine of the size's shape on one bare-metal server, judged as below (results `20261130T184911Z`; the
numbers in [SIZING.md, What each size holds](SIZING.md#what-each-size-holds)). How long a size sustains it,
and where each stops, is the `ceiling` experiment's to measure ([What is not yet
measured](#what-is-not-yet-measured)).

## How a size is measured

On one server (a 32-core Threadripper 9970X, 93 GiB, a PCIe 5 NVMe), chart 0.18. An experiment (`make ceiling`)
installs each size from no data, holds every pod together to the size's machine less its reservation
(`emulate_machine`, through k3s's kubepods slice), runs `make verify`, then soaks it at each step of the
experiment's definition in [`experiments/`](experiments): a multiple of the size's design rate for some
minutes, with readers opening traces, after a 2-minute ramp. The load test ([`utils/langsmith-load-test`](../../utils/langsmith-load-test))
sends from the laptop over ssh, with an API key it makes and revokes, and reads the install every 15 s.

A step **holds** when the load test's judge says it does ([its
README](../../utils/langsmith-load-test/README.md#does-it-work-and-what-does-it-hold)): every run stored,
readable within 30 s and a trace opened within 5 s at p99 over at least 200 traces, the ingest backlog not
still climbing, no container restarted, Redis under 80% of its maxmemory, and the test itself having sent
what it was asked.

## The experiments

An experiment measures every size it names the same way: each from no data on a box on bare metal, held to
the size's machine, `make verify`, then its steps in application traffic. Each is a file in
[`experiments/`](experiments) and a target of its own name in `box/`, and `make help` there lists them with
what each answers. It deletes the box's data for each size, so it asks for the install's name.

| Command | Answers | Steps | Sizes | Takes | Last run |
|:--|:--|:--|:--|:--|:--|
| `make ceiling` | Where does each size stop, and how long does it hold its peak? | 1, 2, 3, 4, 6, 8, 12, 16, 24 times the design rate, 10 minutes each, until one does not hold; then the highest that held for two hours | xs, s, m, l | two to four hours a size | not yet |
| `make durability` | Does a size come through an ingest stall, and hours of load? | the design rate for 10 minutes; for 30 with ingest stopped for 10 of them; then for two hours | l | about three hours | `20261201T052410Z`, at 51.6 runs/s, the earlier design rate; ingest not restarted (fixed); runs again |

Each run writes one page, `results/<run>/report/report.html`: stamped with the definition, the commit, the
chart versions and the LangSmith build, then each size's highest step held, its long hold, and the first
step that did not hold with why, then every step and the figures. `make report ARGS=results/<run>`, in
`modules/lite`, draws it again.

A new experiment is a new file: `about` (one line, what it answers, which `make help` prints), `label`,
`traffic` (`application`, or the load test's `simple` or `coding`), `sizes`, and `steps`, each a `rate`
(a multiple of the size's design rate), its `minutes` and optionally `stall_minutes` (ingest stopped part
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
0.5 times today's design rate twice (the repeat not shown), then 1 and 1.5 times it, 10 minutes a step.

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
rates are therefore at lighter bytes than the sizing assumes; the `ceiling` run repeats them.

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

### An ingest stall

`durability` stops ingest-queue for 10 minutes of a 30-minute step at `l`, then holds two hours
(`20261201T052410Z`, at 51.6 runs/s, `l`'s earlier design rate). It never started ingest-queue again: macOS's bash runs no EXIT trap for a function
sent to the background, which is where the restart was, so nothing was stored for the rest of the run
(fixed in `lib/prove.sh`). What it did measure: Redis held 455,945 waiting runs, 6.0 KB each, growing about
16 MiB a minute, peaking at 52% of its maxmemory with nothing evicted. The ten-minute warm-up
held, 34,083 of 34,083 stored.

## What changed because of a run

| Change | What failed before | Results |
|:--|:--|:--|
| ingest-queue runs 64 workers (32 a CPU of its 2-CPU limit) on any machine | smith-go's 8 a CPU, capped at the machine's CPUs, gave 16 workers each waiting on SmithDB's flush: application traffic fell behind from 78 runs/s on 0.32 of 2 cores (at `l` 2x, the oldest task 304 s, 13,225 runs not stored a minute after) | `20261130T014714Z` |
| SmithDB merges a partition every minute, not every 10 | each read scans every small segment waiting for its merge: up to 527 waited, and opening a trace took up to 17.8 s at p99; at every minute it stays within 0.16 s | `20261126T204323Z`, `20261130T014714Z` |
| RustFS 1.0.6 | 1.0.1 kept the memory it took until killed at its 8 GiB limit, then restarted 11 times; 34,897 runs lost | `20261130T095922Z` |
| ingest-queue 3 GiB, GOMEMLIMIT at 90% | restarted at 1,500 of 1,536 MiB in coding traffic | `20261201T004609Z` |
| the stores' bytes from the bytes a run sends | the sizing calculator's mix planned 25.7 KB a run; application traffic keeps about 50 across its steps (55 at `l` 1.5x), coding about 11 | `20261130T184911Z`, `20261201T004609Z` |
| each size's design rate doubled | every size held about three times the old one, `s` to `l` on about a quarter of their CPU | `20261130T184911Z` |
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

## What is not yet measured

- **Where each size stops, and for how long it holds.** Every size held the highest step tried. The
  `ceiling` experiment climbs each size 1, 2, 3, 4, 6, 8, 12, 16 and 24 times its design rate until a step
  does not hold, names what failed, then holds the highest for two hours.
- **A stall drained.** How long the backlog of a 10-minute stall takes to clear: `durability`, run again.
- **A real application's arrival:** runs as two events, traces spread over their duration.
- **A cloud machine.** Every run is on one server whose cores and NVMe are faster than a cloud vCPU and
  disk; a box on AWS or Azure, and any cluster, is tested offline only.
- **A full retention.** The object store after a TTL's expiry, and Redis at its expiry: a step is minutes.

| Number | Source |
|:--|:--|
| LangSmith's services (idle and per-unit cores, memory) | `20261126T010357Z`, `20261126T204323Z`; frontend and backend, which follow readers, the bare-metal lab (2026-10-31, 2026-11-01, Reed Bender) |
| The 2-CPU limit on the Go services | ingest-queue throttled in 98% of periods under 1 CPU at 4.3 traces/s (2026-10-22; terraform#513, Michael Frederick); its workers follow the limit (Dzmitry Dubarau, 2026-10-12) |
| What a run keeps in each store | `20261130T184911Z` and `20261201T004609Z`, weighted by runs |
| Redis's record a run, a stall's payloads | `20261126T204323Z` to `20261201T052410Z`; LangChain's load test at 20,000 to 200,000 runs/s (2.5 KB a run) |
| SmithDB's memory shares, merge timer, row trigger, fanout limit | SmithDB's source (v18) |
| Peak factor 3, headroom 1.2, Redis 1.3, the connection budget | LangChain's sizing calculator ([`utils/langsmith-sizing`](../../utils/langsmith-sizing)) |
| SmithDB, Postgres, RustFS per size | the bare-metal module's tested profiles; RustFS's 6 GiB at `m` from the lab, where 2 GiB was killed 9 times |
| The traffic | LangSmith's sampled trace data and a customer's production week (application); SmithDB's runs export of LangChain's production coding agents, measured by Robin (coding); [`params.yaml`](../../utils/langsmith-sizing), `load.traffic` |
