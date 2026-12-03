# LangSmith Lite

> **Status:** Example · **Last verified:** 2026-12-02

Lite is a self-hosted LangSmith for one tenant, tracing only. Each install has its own LangSmith,
Postgres, Redis, object store, disk and credentials, sized for the load you name and the retention you
keep. It runs on one machine, a **box**, or as one of many **tenants** on a Kubernetes cluster. The same
Terraform describes both, so size `s` means the same pods on a box and on a tenant's node.

<img alt="Two panels. A full deployment: four tenants, each an organization in one LangSmith install whose services scale out over managed Postgres, Redis and object storage shared by all of them; separation is logical. LangSmith Lite: four tenants, each with its own install, its own LangSmith, Postgres, Redis and RustFS, its own disk and its own keys; separation is physical, each install one failure domain." src="diagrams/standard-vs-lite.png">

A full deployment keeps every tenant in one install, with their rows side by side in shared stores. Lite
gives each tenant its own application processes, datastores, and datastore credentials. A box has its
own machine. Cluster tenants share the Kubernetes control plane, ingress, license key, and Terraform
state, even when they use dedicated nodes. What it gives up is in [What Lite is not](#what-lite-is-not).

## Where it runs

| | Bare metal | AWS | Azure | Google Cloud |
|:--|:--|:--|:--|:--|
| **Box**, `box/` | a Linux machine you have | an EC2 instance Lite makes | a VM Lite makes | a Compute Engine instance Lite makes |
| **Cluster**, `cluster/` | a cluster you run (`existing`) | EKS, which Lite makes | AKS, which Lite makes | GKE, which Lite makes |

A box is for one team or one customer that wants its own LangSmith on one machine, or anyone who needs
one to test against. A cluster is for many isolated tenants operated together: each gets its own
namespaces, stores, credentials and domain, on a node of its own or a shared pool.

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

- **Rated** means every run stored and readable within 30 s, with a trace opening within 5 s, held for
  hours, through a burst of 1.5 times the rating and an hour of stalled ingest. `make rated` runs exactly
  that on your install.
- **A trace is not a run.** A trace is one request to your application; a run is each step inside it.
  LangSmith's work is per run, so the ratings are in runs and the traces beside them assume 10 runs a
  trace and 40 KiB a run ([SIZING.md, Traces and runs](SIZING.md#traces-and-runs)).
- **The month** is on-demand list price at the default 7-day retention: instance, disks, a week of
  snapshots and a public address. On AWS the data disk is io2 and costs more than the instance at every
  size; on gp3, `s` fell behind at its rating ([EVIDENCE.md, On a cloud disk](EVIDENCE.md#on-a-cloud-disk)).
- **Retention moves the disk more than anything else.** At `s`, the object store is 936 GiB at the
  default 7 days and 1,471 GiB at 14 ([SIZING.md, The retention](SIZING.md#the-retention)).

How every pod and volume follows from the rating, and what each layer costs a run:
[SIZING.md](SIZING.md).

## Run a box

You need a LangSmith license key from your LangChain account team, and one of: a Linux machine your
laptop reaches by ssh as a user with sudo, AWS credentials, Azure credentials, or Google Cloud credentials
([OPERATE.md](OPERATE.md) lists the tools and the permissions each cloud needs).

```bash
git clone https://github.com/langchain-ai/terraform && cd terraform/modules/lite/box
make use NAME=acme   # name the install; box/ holds any number, side by side
make up              # asks what it needs, shows the plan and the cost, asks once, installs (10 to 20 minutes)
make access          # every login, and tunnels to LangSmith, Grafana and Mission Control
make verify          # ten traces in and back out, hop by hop (2 minutes)
```

The first `make up` asks where the machine comes from, the size, the two TTLs, how LangSmith is reached
and the first admin's email, and saves the answers in `box/installs/acme/terraform.tfvars`. To decide them
up front, copy `terraform.tfvars.example` there and edit it; `make up` then asks only for what is
missing. On AWS, Azure and Google Cloud it makes the machine, its network and its login key itself.

## Run a cluster

Copy `cluster/terraform.tfvars.example` to `cluster/terraform.tfvars`, choose the cloud, and list the
tenants, each with its size, its domain, and whether it gets a node of its own or shares a pool.

```bash
cd terraform/modules/lite/cluster
make up                    # the cluster and its node pools, then every tenant with its own ingress
make access                # each tenant's login, and the address its domain must point at
make verify TENANT=acme    # traces into one tenant and back, through its own domain
```

## Know it works

| Command | Answers | Takes |
|:--|:--|--:|
| `make verify` | Do traces flow? Ten traces followed from the API to a query | 2 minutes |
| `make soak` | Does it hold its rated load, with readers, in an application's traffic? | 17 minutes |
| `make rated` | Does the size hold its rating for hours, through a burst and a stall? | 5 hours a size |
| `make ceiling` | Where does the size stop above its rating? | 2 to 4 hours a size |

Each command makes an API key for the run and revokes it after, and reports one verdict a promise:
readable in time, traces load in time, nothing lost, ingestion kept up. `make` in `box/` or `cluster/`
lists every verb; [OPERATE.md](OPERATE.md) is the runbook for each cloud.

## What Lite is not

- **Not highly available.** A box is one machine and one failure domain; its data survives through daily
  snapshots, not replicas.
- **Not production stores.** Postgres, Redis and the object store run beside LangSmith on the same disk.
  LangChain's docs call one in-cluster object store on one volume fit for proof and test ([Configure
  blob storage](https://docs.langchain.com/langsmith/self-host-blob-storage)).
- **Not every product.** Tracing only: no playground, Insights, Polly, Fleet or LangGraph deployments.
  Custom code evaluators run with `code_evaluators = true`.
- **Not past `xl`.** Above 500 runs/s, or for any of the above, use a full deployment:
  [`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure) or [`../baremetal`](../baremetal). A
  Lite's data does not move to one in place.
- **Not supported by LangChain as an installer.** LangChain supports the LangSmith application under
  your agreement; the machines, their backups and their upgrades are yours.

## Read next

| Document | Read it for |
|:--|:--|
| [ARCHITECTURE.md](ARCHITECTURE.md) | how an install happens, how a trace moves through it, what runs and why, security, a cluster |
| [SIZING.md](SIZING.md) | what a run costs each layer, how the sizes follow, the two ceilings, disks, retention, cost |
| [OPERATE.md](OPERATE.md) | each cloud's needs, what it makes and how it comes down; reaching, watching, upgrading, backing up, fixing |
| [PERMISSIONS.md](PERMISSIONS.md) | the least privilege each shape and cloud's identity needs, and how to create it |
| [EVIDENCE.md](EVIDENCE.md) | the runs behind every number, and what changed because of them |

| Path | Holds |
|:--|:--|
| `install/` | one Lite as data: its settings, `sizes.yaml` and `sizing.tf`, its releases and values, its alerts, its pins |
| `box/` | a box: its Terraform, `aws/`, `azure/` and `gcp/` (the machine, applied first), `machine/` (what runs on it) |
| `cluster/` | a cluster: its Terraform, `aws/`, `azure/` and `gcp/` (the cluster, applied first), `tenant/` |
| `lib/`, `bin/lite` | what every `make` verb runs |
| `experiments/`, `diagrams/` | `make rated` and `make ceiling` as data; the figures and `draw.py`, which draws them from the docs' own tables |
| [`../../utils/langsmith-load-test`](../../utils/langsmith-load-test) | the load test behind `verify`, `soak` and the experiments |
