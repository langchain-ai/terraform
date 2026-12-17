# LangSmith Lite

[![Checks](https://github.com/langchain-ai/terraform/actions/workflows/checks.yaml/badge.svg)](https://github.com/langchain-ai/terraform/actions/workflows/checks.yaml)
![Status: Preview](https://img.shields.io/badge/status-preview-blue)
![Terraform >= 1.12](https://img.shields.io/badge/terraform-%3E%3D1.12-844FBA?logo=terraform&logoColor=white)
![Kubernetes 1.36](https://img.shields.io/badge/kubernetes-1.36-326CE5?logo=kubernetes&logoColor=white)
![LangSmith chart 0.18](https://img.shields.io/badge/langsmith%20chart-0.18-1C3C3C)
![Clouds](https://img.shields.io/badge/runs%20on-bare%20metal%20%7C%20AWS%20%7C%20Azure%20%7C%20Google%20Cloud-2b2b2b)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

> **Status:** current · **Last verified:** 2026-12-03

Lite is a self-hosted LangSmith for one tenant, tracing only. Each install has its own LangSmith, Postgres,
Redis, object store, disk and credentials, sized for the load you name and the retention you keep. It runs
on one machine, a **box**, or as one of many **tenants** on a Kubernetes cluster, and the same Terraform
describes both: size `s` is the same pods and volumes on a box and on a tenant's node.

<img alt="Two panels. A full deployment: four tenants, each an organization in one LangSmith install whose services scale out over managed Postgres, Redis and object storage shared by all of them; separation is logical. LangSmith Lite: four tenants, each with its own install, its own LangSmith, Postgres, Redis and RustFS, its own disk and its own keys; separation is physical, each install one failure domain." src="diagrams/standard-vs-lite.png">

A full deployment keeps every tenant in one install, their rows side by side in shared, managed stores: right
for most installs, and the one that scales out and stays up. Lite answers two needs a full deployment does not:
a small, complete LangSmith on one machine, and tenants whose data, credentials and ingress are physically
apart. It installs the LangSmith chart and images LangChain publishes, and changes only what runs, where, and
at what size.

## Where it runs

| | Bare metal | AWS | Azure | Google Cloud |
|:--|:--|:--|:--|:--|
| **Box**, `box/` | a Linux machine you have | an EC2 instance Lite makes | a VM Lite makes | a Compute Engine instance Lite makes |
| **Cluster**, `cluster/` | a cluster you run (`existing`) | EKS, which Lite makes | AKS, which Lite makes | GKE, which Lite makes |

A **box** is for one team or customer that wants its own LangSmith on one machine, or anyone who needs one to
test against: one failure domain, backed up by daily snapshots on a cloud and by you on bare metal. A **cluster** is for many isolated tenants
operated together: each gets its own namespaces, stores, credentials, ingress and domain, on a node of its own
or a shared pool, and Lite can make the cluster or install tenants into one you run.

## What Lite changes in the chart

Lite installs the official `langsmith` chart (0.18, `install/pins.yaml`) and changes these of its defaults, the
same on every box and every cluster tenant on every cloud: both shapes render their values from one module,
`install/`. Each change is deliberate, made for one tenant's tracing on one machine's worth of nodes, and each
with a setting can be set back.

| | The chart's default | Lite | Why | Setting |
|:--|:--|:--|:--|:--|
| Trace retention | 14 days | 7 days | the largest lever on the disk, sized from it | `short_ttl_days` |
| Extended retention | 400 days | 30 days | SmithDB's long retention and the blob bucket's expiry follow it | `long_ttl_days` |
| A run's record in Redis | 6 hours | 2 hours | Redis holds the rate times this window: at 6 hours, `xs` at 45 runs/s filled Redis in 18 minutes and ingested nothing for 90 ([SIZING.md](SIZING.md#two-ceilings)) | `redis_runs_expiry_hours` |
| Trace store | ClickHouse; SmithDB off | SmithDB, one unified pod; ClickHouse off | one process for one machine's load | |
| SmithDB's flush of small segments | every 500 ms | every 3 s on a cloud's network disk, every second on a disk of your own | each flush's objects are written one after another, each synced: on io2 at 1 s box `s` fell behind and never caught up, at 3 s it held ([SIZING.md](SIZING.md#the-disk)) | `smithdb_merge` |
| SmithDB's merge of small segments | every 10 minutes plus up to 3 of jitter, checked every minute | every minute plus up to 10 s, checked every 30 s | at 10 minutes hundreds of segments waited and opening a trace took 17.8 s at p99 ([SIZING.md](SIZING.md#smithdbs-merges)) | `smithdb_merge` |
| Replicas | platform-backend 3, ingest-queue 3, backend 2 | one each, sized from the rate and the readers | one machine's worth of work; ingest-queue's 2-CPU limit stays | |
| ingest-queue's queue weights | ingestion, feedback and upgrades 1 each, LangSmith's own | ingestion 6, feedback 1 | feedback sent as a trace ends reaches SmithDB before its run and is retried; at equal weights a backlog of it held box `s`'s runs behind it, lag p99 54 s. The sizing package's `configure.queue_priorities`, which `make check` holds this to | |
| ingest-queue's workers | 16 at its 2-CPU limit, the service's own | 32 a CPU of its limit, 64 | 16 waiting on SmithDB's flush capped ingest at 78 runs/s on a third of a core | `ingest_workers_per_cpu` |
| Insights, Polly, the operator, Fleet's tool and trigger servers | on | off | products beyond tracing | |
| Playground, ace-backend | 1 replica each | 0; `llm_evaluators = true` runs playground, `code_evaluators = true` ace-backend | the evaluators LangSmith runs itself, not tracing ([Which evaluations run](#which-evaluations-run)) | `llm_evaluators`, `code_evaluators` |
| Postgres, Redis, object store | the chart's own Postgres and Redis | the bare-metal module's datastores chart beside it: Postgres, Redis (`noeviction`, RDB), RustFS 1.0.6 | stores on the tenant's own Retain volumes, sized from the plan; RustFS 1.0.1 kept its writes' memory until killed | |
| Sign-in | basic auth off | basic auth on, a generated first admin's login (`make access`) | a login from the first apply, with no identity provider to set up | `admin_email` |
| The frontend's Service | LoadBalancer | ClusterIP | reached through Lite's Traefik, `make access`, or the tenant's ingress | `access` |

Lite also adds what the chart leaves out: every pod waits for Postgres before it starts, the stores run at a
priority above the services, each Lite's namespaces admit only their own traffic and never the metadata
service, and Prometheus and Grafana carry a health dashboard and LangSmith's recommended SmithDB alerts.

## Sizes

| Size | Machine | Rated, busiest minute | AWS, a month | Azure, a month | Google Cloud, a month |
|:--|:--|--:|--:|--:|--:|
| `xs` | 2 vCPU, 16 GiB | 25 runs/s (2.5 traces/s) | $439 | $208 | $196 |
| `s` | 4 vCPU, 32 GiB | 50 runs/s (5 traces/s) | $674 | $402 | $383 |
| `m` | 8 vCPU, 64 GiB | 125 runs/s (12.5 traces/s) | $1,283 | $889 | $860 |
| `l` | 16 vCPU, 128 GiB | 250 runs/s (25 traces/s) | $2,496 | $1,777 | $1,725 |
| `xl` | 32 vCPU, 256 GiB | 500 runs/s (50 traces/s) | $4,984 | $3,560 | $3,464 |

Pick the smallest size rated at or above your busiest minute:

```
runs/s = traces/s at your busiest minute x runs a trace     # an application averages about 10
size   = the smallest whose rating >= runs/s
disk   = what that rate keeps for your TTLs                 # make plan prints it; the cost follows the disk
```

- **Rated** means every run stored and readable within 30 s, a trace opening within 5 s, held past one run expiry,
  through a burst of 1.5 times the rating and an hour of stalled ingest. `make rated` runs exactly that.
- **A trace is not a run.** A trace is one request to your application; a run is each step inside it.
  LangSmith's work is per run, so the ratings are in runs, and the traces beside them assume 10 runs a trace
  and 40 KiB a run ([SIZING.md, Traces and runs](SIZING.md#traces-and-runs)).
- **The month** is on-demand list price at the default retention (7 days, 30 for extended traces): the
  machine, its disks, a week of snapshots and an address. On every cloud the data disk is one whose IOPS are
  provisioned, because on a network disk without them SmithDB's writes queued ([SIZING.md, The
  disk](SIZING.md#the-disk)).
- **Retention moves the disk more than anything else.** At `s`, the object store is 936 GiB at the default
  and 1,471 GiB at 14 days ([SIZING.md, The retention](SIZING.md#the-retention)).

## Run a box

You need a LangSmith license key from your LangChain account team, and a Linux machine your laptop reaches by
ssh as a user with sudo, or credentials for AWS, Azure or Google Cloud ([OPERATE.md](OPERATE.md) lists the
tools and each cloud's permissions).

```bash
git clone https://github.com/langchain-ai/terraform && cd terraform/modules/lite/box
make use NAME=acme   # name the install; box/ holds any number, side by side
make up              # asks what it needs, shows the plan and the cost, asks once, installs (10 to 20 minutes)
make access          # every login, and tunnels to LangSmith, Grafana and Mission Control
make verify          # ten traces in and back out, hop by hop (2 minutes)
```

The first `make up` asks where the machine comes from, the size, the two TTLs, how LangSmith is reached and
the first admin's email, and saves the answers in `box/installs/acme/terraform.tfvars`. On a cloud it makes the
machine, its network and its login key itself.

## Run a cluster

Copy `cluster/terraform.tfvars.example` to `cluster/terraform.tfvars` and set `name`, `acme_email` (Let's
Encrypt's contact for the tenants' certificates), the cloud, `admin_cidrs` (who may reach the API server) and
the tenants, each with its size, its domain, and whether it gets a node of its own or shares a pool. `make up`
asks for the license key. The cloud's permissions and what it needs once are in [OPERATE.md, A
cluster](OPERATE.md#a-cluster).

```bash
cd modules/lite/cluster
make up                    # the cluster and its node pools, then every tenant with its own ingress
make access                # each tenant's login, and the address its domain must point at
make verify TENANT=acme    # traces into one tenant and back, through its own domain
```

## Know it works

| Command | Answers | Takes |
|:--|:--|--:|
| `make verify` | Do traces flow? Ten traces followed from the API to a query | 2 minutes |
| `make soak` | Does it hold its rated load, with readers, in an application's traffic? | 17 minutes |
| `make rated` | A box: does the size hold its rating past one run expiry, through a burst and a stall? | 5 hours a size |
| `make ceiling` | A box: where does the size stop above its rating? | 2 to 4 hours a size |

Each makes an API key for the run, revokes it after, and reports one verdict a promise: readable in time,
traces load in time, nothing lost, ingestion kept up. For a large size's rating, past what a laptop's upload
carries, `sender = true` sends from a throwaway machine beside the box or a node in the cluster
([OPERATE.md, Sending from a sender](OPERATE.md#sending-from-a-sender)).

## Which evaluations run

Every evaluation the SDK runs works on Lite by default; the evaluators LangSmith runs itself need a switch each.
Where an evaluator runs decides it, not whether it scores a dataset or live traces:

| Evaluation | Where the evaluator runs | On Lite |
|:--|:--|:--|
| Offline, with the SDK: `evaluate()` over a dataset, with code, LLM-as-a-judge ([openevals](https://docs.langchain.com/langsmith/openevals)) or pairwise evaluators | your process; LangSmith keeps the dataset, the experiment, its feedback and the comparison view | yes, by default |
| Human review: feedback from the SDK or the UI, annotation queues | people | yes, by default |
| Datasets from traces: a rule that adds sampled runs to a dataset or an annotation queue | LangSmith's `queue` | yes, by default |
| Custom code evaluators in the UI: online on a tracing project's runs, or bound to a dataset and run on each experiment | LangSmith's `ace-backend`, in Pyodide with its fixed packages and no network ([code evaluators](https://docs.langchain.com/langsmith/online-evaluations-code)) | `code_evaluators = true` |
| LLM-as-a-judge in the UI: [online](https://docs.langchain.com/langsmith/online-evaluations-llm-as-judge) or [bound to a dataset](https://docs.langchain.com/langsmith/llm-as-judge); an experiment run from the [Playground](https://docs.langchain.com/langsmith/run-evaluation-from-playground) | LangSmith's `playground`, calling your model provider | `llm_evaluators = true`, with egress to the provider and its key in the workspace's secrets |
| [Advanced code evaluators](https://docs.langchain.com/langsmith/advanced-code-evaluators) (packages, network); [trajectory model evaluators](https://docs.langchain.com/langsmith/online-evaluations-trajectory-model) | Sandboxes, which Lite does not run; LangSmith Cloud only | no |

So an application that scores its own outputs with the SDK, as most CI and regression suites do, needs nothing
turned on. The rules that run LangSmith's evaluators read runs from SmithDB, as every query in Lite does
([SmithDB feature availability](https://docs.langchain.com/langsmith/self-host-smithdb-features)).

## Questions people ask

**Is it a new chart or new images?** No. Lite installs the LangSmith chart from `langchain-ai/helm` and the images
it names, at the line in [`install/pins.yaml`](install/pins.yaml), with tracing on and every other product off.
What it changes is placement and size.

**How does it compare to a full deployment?** A full deployment ([scaling
guide](https://docs.langchain.com/langsmith/self-host-scale)) scales each service out over managed stores and
runs every product; Lite runs one replica a service, sized for a named load, beside its own stores. Past 500
runs/s, or for availability or another product, use a full deployment
([ARCHITECTURE.md, Beside the other modules](ARCHITECTURE.md#beside-the-other-modules)).

**Box or cluster?** A box for one tenant on one machine, with nothing shared and nothing to operate but the
machine. A cluster for many tenants run together: each on its own nodes or a shared pool, with its own ingress,
and Lite makes the cluster or installs into yours, such as an AKS cluster with a namespace for each customer.

**Who runs Prometheus and Grafana?** On a box Lite installs and configures them from their community charts,
with LangSmith's own dashboard and recommended SmithDB alerts; on a cluster it installs none, and the cluster's
own monitoring scrapes each tenant ([ARCHITECTURE.md, Observability](ARCHITECTURE.md#observability-comes-from-upstream-at-the-installed-release)).

**Can Lite run evaluations?** Yes: every evaluation the SDK runs, by default, and the evaluators LangSmith runs
itself with a switch each ([Which evaluations run](#which-evaluations-run)).

**Can Postgres, Redis and the object store be outside?** Yes, each on its own: `stores` in a box's `lite` or a
tenant's settings names a managed Postgres, Redis, or an S3 or Azure Blob store, and that store then leaves the
install, its sizing and its backups ([OPERATE.md, Stores of your own](OPERATE.md#stores-of-your-own)). A store
left out runs beside LangSmith as before.

**Air-gapped?** No: an install pulls k3s, the charts and the images from the internet.

**What does a tenant share on a cluster?** The Kubernetes control plane, the cluster network, the
administrators, the license key and one Terraform state; never its processes, stores, credentials or ingress
([ARCHITECTURE.md, Every tenant is held apart](ARCHITECTURE.md#every-tenant-is-held-apart)).

## What Lite is not

- **Not highly available.** A box is one machine and one failure domain; its data survives through daily
  snapshots, not replicas.
- **Not production stores, by default.** Postgres, Redis and the object store run beside LangSmith on the same
  disk; LangChain's docs call one in-cluster object store on one volume fit for proof and test ([Configure blob
  storage](https://docs.langchain.com/langsmith/self-host-blob-storage)). For production, move Postgres and the
  object store to managed ones with `stores` ([OPERATE.md, Stores of your own](OPERATE.md#stores-of-your-own)).
- **Not every product.** Tracing and evaluation: no Insights, Polly, Fleet, Sandboxes or LangGraph deployments.
  The evaluators LangSmith runs itself need a switch each, `code_evaluators` and `llm_evaluators` ([Which
  evaluations run](#which-evaluations-run)).
- **Not past `xl`.** Above 500 runs/s use a full deployment: [`../aws`](../aws), [`../gcp`](../gcp),
  [`../azure`](../azure) or [`../baremetal`](../baremetal). A Lite's data does not move to one in place.
- **Not supported by LangChain as infrastructure.** LangChain supports the LangSmith application under your
  agreement; the machines, their backups and their upgrades are yours.

## Read next

| Document | Read it for |
|:--|:--|
| [ARCHITECTURE.md](ARCHITECTURE.md) | how an install happens, a trace's path, where each piece comes from, tenant isolation, observability, security |
| [OPERATE.md](OPERATE.md) | each cloud's needs, what it makes and how it comes down; permissions; reaching, proving, watching, upgrading, backing up, fixing |
| [SIZING.md](SIZING.md) | what each size carries and costs, why, and the measurements behind every number |

| Path | Holds |
|:--|:--|
| `install/` | one Lite as data: its settings, `sizes.yaml` and `sizing.tf`, its releases and values, its health signals, its pins |
| `box/` | a box: its Terraform, `aws/`, `azure/` and `gcp/` (the machine, applied first), `machine/` (what runs on it) |
| `cluster/` | a cluster: its Terraform, `aws/`, `azure/` and `gcp/` (the cluster, applied first), `tenant/` |
| `lib/`, `bin/lite` | what every `make` verb runs |
| `experiments/`, `diagrams/` | `make rated` and `make ceiling` as data; the figures and `draw.py`, which draws them from the docs' own tables |
| [`../../utils/langsmith-load-test`](../../utils/langsmith-load-test) | the load test behind `verify`, `soak` and the experiments |

## Credits

- **Dzmitry Dubarau** ([@ddzmitry](https://github.com/ddzmitry)): the datastores chart every Lite's stores run
  on, the trace payload measurements, and the first Azure box run, which found the disk and trace-opening fixes.
- **David Cisneros** ([@DavoCoder](https://github.com/DavoCoder)): the GKE cluster and the Google Cloud box,
  whose soak moved Google Cloud to Hyperdisk, and the snapshot-role and shared-pool fixes.
- **Denis Karabanov** ([@denis-at-langchain](https://github.com/denis-at-langchain)): the review that made a
  replacing plan ask for the install's name, refused mistyped settings, gave each tenant its own namespaces, held
  the AWS policies to the install's own tag, kept the host key out of user data, and fixed the datastores chart
  for every bare-metal install.
- **Steffen Hausmann** ([@sthm](https://github.com/sthm)): LangSmith's recommended SmithDB alerts, which the
  health dashboard and its alerts follow.
- **Michael Frederick** ([@devfreddy-langchain](https://github.com/devfreddy-langchain)): terraform#513, the Go
  services' 2-CPU limit.
- **Ben Nagengast** ([@ben11211](https://github.com/ben11211)): the load test's run metadata shape.
- **Robin** ([robin-agent](https://github.com/apps/robin-agent)), LangChain's coding agent: its production
  traces calibrate the coding traffic, and its reviews of every change to this module.
