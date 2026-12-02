# LangSmith Lite: a tenant's LangSmith, on a box or a cluster

> **Status:** Example · **Last verified:** 2026-12-01 (a box installed, verified and soaked on an Arch-family server: every size measured in application traffic, `xs` to 24 times its first design rate; sizes rated from those runs; a cluster tested offline)

A Lite is one tenant's self-hosted LangSmith, tracing only: its own LangSmith, Postgres, Redis and
object store, its own credentials, on a size rated for the load you name and sized for the retention you
keep. It comes in two shapes:

| Shape | What it is | Where it comes from (`cloud`) | Run it from |
|:--|:--|:--|:--|
| **Box** | one Lite on one machine: k3s, every store beside the app, Prometheus and Grafana with a health dashboard and LangSmith's recommended alerts, and Mission Control, installed from your laptop over ssh | `baremetal` (a machine you have), `aws` (an EC2 instance Lite makes), `azure` (a VM Lite makes) | `box/` |
| **Cluster** | many Lites on one Kubernetes cluster, each a **tenant** with its own namespaces, data, credentials and domain, on nodes of its own or shared, behind one ingress | `aws` (EKS), `azure` (AKS), `gcp` (GKE), `existing` (a cluster you run) | `cluster/` |

Both are the same Lite (`install/`): the same releases, values and sizes, so a size means the same thing
on a box and on a tenant's own node. A box is for a team that wants its own LangSmith on one machine, or
anyone who needs one to test against; a cluster is for many isolated Lites managed together, one a
customer.

The box has run on one machine so far, an Arch-family server, where every layer's cost a run was measured
in an application's traffic, every run stored, and each size is rated from those costs ([SIZING.md, What
each size carries](SIZING.md#what-each-size-carries); [EVIDENCE.md](EVIDENCE.md)). `make rated` proves a
size's rating on its install. The cluster, and the box on AWS and Azure, are tested offline and not yet
installed on a real cloud. Lite is
**not** highly available (a box is one failure domain), **not** a production blueprint, and **not** an
installer LangChain supports: LangChain supports the LangSmith application under your agreement, and you
own the machines, their backups and their upgrades. Past size `xl` is a full deployment: a cloud module
([`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure)) or the bare-metal module on a cluster
([`../baremetal`](../baremetal)).

## Where Lite fits

<img alt="Two panels. A full deployment, the cloud modules or the bare-metal module on a cluster: four tenants, each an organization, use one LangSmith install whose services scale out (platform-backend and backend 2 or 3 to 10 by HPA, ingest-queue 3 to 10 by KEDA, SmithDB a pod per role), over managed Postgres, Redis and object storage outside the cluster, in which every tenant's rows are interleaved: separation is logical. LangSmith Lite: four tenants, each with its own install, its own LangSmith, Postgres, Redis and RustFS, its own disk and its own keys: separation is physical, each sized for up to 10 traces a second (100 runs), tracing only, each install one failure domain." src="diagrams/standard-vs-lite.png">

A full deployment is one LangSmith for many tenants: each is an organization in one install, and its rows
sit beside every other tenant's in shared managed stores that scale out. Lite turns that around: one Lite
a tenant, each with its own LangSmith, Postgres, Redis, RustFS, volumes and credentials, so no two tenants
share a process, a database or a key. That is the shape for data that must stay apart, one Lite a
customer, and its cost is one Lite's: a machine of 2 to 16 vCPU as a box, or a tenant's share of a
cluster ([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)).

Chart 0.18, tracing only, one replica of each pod and no autoscalers.

## Quick start

You need a LangSmith license key from your LangChain account team, the tools [OPERATE.md](OPERATE.md)
lists (`terraform`, `helm`, `kubectl`, `uv` and a few more; each verb checks what it needs), and one of: a
Linux machine your laptop reaches by ssh key as a user with sudo, AWS or Azure credentials for Lite to make
one, or a Kubernetes cluster for many. Each has a runbook in [OPERATE.md](OPERATE.md): what it needs, what
it makes, what it costs and how it comes down.

A box:

```bash
git clone https://github.com/langchain-ai/terraform && cd terraform/modules/lite/box
make use NAME=my-lite   # the install's name: box/ holds any number, each its own
make up        # asks what it needs, shows the plan, asks once more, then installs (10 to 20 minutes)
make access    # every login, and the tunnels to the UIs
make verify    # traces in and back out, hop by hop
```

The first `make up` asks for what the box cannot run without (where the machine comes from, its address
and ssh user, the size, the two TTLs, how LangSmith is reached, the first admin's email; on AWS and Azure
also the region, the ssh key and who may ssh in) and keeps the answers in the install's
`box/installs/<name>/terraform.tfvars`, which any setting on the command line adds to (`make up size=m`).
`box/` holds any number of installs side by side, each its own name: `make use NAME=<name>` selects one. With `YES=1` nothing is asked: what is missing
fails and names what to pass. Then open http://localhost:8080 and log in with `admin_email` and the
password `make access` prints.

A cluster: copy `cluster/terraform.tfvars.example` to `cluster/terraform.tfvars`, name the tenants, then

```bash
cd terraform/modules/lite/cluster
make up                    # on AWS or Azure: the cluster and a node pool for each dedicated tenant, then every tenant
make verify TENANT=acme    # traces into one tenant and back, through its own domain
```

| Verb | Where | Does |
|:--|:--|:--|
| `up` | box, cluster | makes it match its settings: asks what is missing (a box), plans, applies what changed, installs. Again after a change, or to finish one that stopped |
| `plan` | box, cluster | the same plan, shown and not applied: nothing changes |
| `preflight` | box | whether a machine can be the box: read-only, no root |
| `verify` | box, cluster (`TENANT=`) | do traces flow? Ten traces followed hop by hop; where they stop, that workload's logs |
| `soak` | box, cluster (`TENANT=`) | does it hold its rated load? `STEP=1` on a box: the rate it holds, and what breaks first |
| `rated`, `ceiling` | box | an experiment, a file each in `experiments/`: whether each size holds its rating past a run expiry, a burst and a stall; where it stops above it ([EVIDENCE.md, The experiments](EVIDENCE.md#the-experiments)). On bare metal each size from no data, held to its machine; on AWS or Azure the installed size |
| `access`, `status`, `down` | box, cluster | use it, read it, delete it (on a cluster `TENANT=` deletes one tenant) |
| `secrets`, `values`, `tf` | box, cluster | change the license key; what is installed; any Terraform command |
| `check`, `render`, `pins`, `report` | the module, `modules/lite` | its own gates; every release through its real chart; the chart lines; runs as figures |

Each verb prints a heading, one line a step ending ok or FAILED, and the next command; a step's output
goes to `build/logs/`, shown only when it fails. `VERBOSE=1 make plan` prints the whole plan.

## Sizes

| `size` | Machine | Rated, the busiest minute | On AWS, a month | On Azure, a month |
|:--|:--|:--|:--|:--|
| `xs` | 2 vCPU, 16 GiB | 2.5 traces/s (25 runs/s) | r7i.large, about $439 | Standard_E2s_v5, about $275 |
| `s` | 4 vCPU, 32 GiB | 5 traces/s (50 runs/s) | r7i.xlarge, about $674 | Standard_E4s_v5, about $525 |
| `m` | 8 vCPU, 64 GiB | 12.5 traces/s (125 runs/s) | r7i.2xlarge, about $1,283 | Standard_E8s_v5, about $1,497 |
| `l` | 16 vCPU, 128 GiB | 25 traces/s (250 runs/s) | r7i.4xlarge, about $2,496 | Standard_E16s_v5, about $2,889 |
| `xl` | 32 vCPU, 256 GiB | 50 traces/s (500 runs/s) | r7i.8xlarge, about $4,984 | Standard_E32s_v5, about $5,764 |

**A trace is not a run:** a trace is one request to an application, a run each step inside it. These rates
are an application's traffic, about 10 runs a trace; convert yours with [SIZING.md, Traces and
runs](SIZING.md#traces-and-runs). **Rated** is the peak a size stands behind for as long as it lasts, a
burst of 1.5 times it and an hour's stalled ingest included; how each rating follows from what a run costs
each layer is [SIZING.md, What each size carries](SIZING.md#what-each-size-carries). **Retention is your
choice:** the TTLs size the disk more than anything else, so `make up` asks for them; the month above is
at 7 days. [SIZING.md](SIZING.md) has every pod, volume and cost.

Questions people ask first, and where each is answered:

| Question | Answer |
|:--|:--|
| What does Lite leave out? | Every product off the tracing path: the playground, Insights, Polly, Fleet, LangGraph deployments; custom code evaluators run with `code_evaluators = true`. Datasets and experiments the SDK runs use the same API, but nothing here has measured them ([SIZING.md, What the chart runs](SIZING.md#what-the-chart-runs-and-what-lite-keeps)) |
| Can Postgres and the object store be managed services? | Not yet; where it plugs in: [ARCHITECTURE.md, Security, known limits](ARCHITECTURE.md#security) |
| How is it upgraded, one install or a hundred? | [OPERATE.md, Changing and upgrading it](OPERATE.md#changing-and-upgrading-it) |
| How much disk does a retention take? | [SIZING.md, The retention](SIZING.md#the-retention) |
| Can many Lites share a cluster, each on nodes of its own? | Yes: a cluster, each tenant on a node pool of its own or on shared nodes ([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)) |
| What if it is down? | A box is one failure domain: snapshots and `pg_dumpall` ([OPERATE.md, Keeping its data](OPERATE.md#keeping-its-data)) |

## The rest

| Read | For |
|:--|:--|
| [ARCHITECTURE.md](ARCHITECTURE.md) | how a box installs, how a trace moves, why each piece, security, a cluster, and Lite beside the other modules |
| [SIZING.md](SIZING.md) | what each size carries and why, what a run costs each layer, the two ceilings; the computation, each store, the retention's effect, the cost, the settings |
| [EVIDENCE.md](EVIDENCE.md) | where those numbers come from: how a size is measured, the traffic against real workloads, what the runs showed, what is not yet measured |
| [OPERATE.md](OPERATE.md) | the machine and the AWS and Azure permissions, access, a real endpoint (DNS, certificates, SSO), proving it works, watching it, changing it, its data, a cluster, and when one stops |

| Path | Holds |
|:--|:--|
| `install/` | one Lite, as data both shapes install: its settings (`variables.tf`), `sizing.tf` with `sizes.yaml`, `releases.tf` and `values.tf`, `health.yaml` (the alerts and the health dashboard), `secrets.tf`, `pins.yaml`, `tests/` |
| `box/` | a box: its Terraform (`main.tf` gives the Lite its platform, `bundle.tf` renders k3s's bundle, `disks.tf`, `hosts.tf`: what machine it needs), `aws/` and `azure/` (the machine, each a Terraform of its own, applied first), `machine/` (what runs on the machine: `checks.sh`, also `make preflight`, and `install.sh`), `Makefile`, `tests/` |
| `cluster/` | a cluster: its Terraform (`main.tf`: the tenants, their node placement and storage, `ingress.tf`: the one Traefik, `tenant/`: one tenant applied with Helm, `charts/objects`), `aws/` and `azure/` (EKS and AKS with a node pool for each dedicated tenant, each a Terraform of its own, applied first), `Makefile`, `tests/` |
| `Makefile`, `bin/lite` | the module's own verbs, and the one command behind every Makefile |
| `lib/` | what the verbs do (`deploy.sh`, `operate.sh`, `prove.sh` for a box, `cluster.sh` for a cluster, `develop.sh`, `versions.sh`), shared plumbing (`common.sh`, `ui.sh`), and their Python (`settings.py`: a box's questions; `summary.py`: the plan; `prove.py`: the key for verify and soak), its tests (`tests/`) and its gate (`quality.py`: complexity under 15, CRAP under 30) |
| `experiments/`, `diagrams/` | the experiments' definitions (`rated`, `ceiling`); the docs' figures and `draw.py`, which draws them from the numbers the docs and the code hold, and `make check` fails when one no longer matches |
| [`../baremetal/charts/datastores`](../baremetal/charts/datastores) | the Postgres, Redis and RustFS chart, shared with the bare-metal module |
| [`../../utils/langsmith-load-test`](../../utils/langsmith-load-test) | the load test behind `verify` and `soak` |
