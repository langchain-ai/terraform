# LangSmith Lite: a tenant's LangSmith, on a box or a cluster

> **Status:** Example · **Last verified:** 2026-11-30 (a box installed, verified and soaked on an Arch-family server: every size from 1 to 3 times its design rate, 2026-11-26 to 30; a cluster tested offline)

A Lite is one tenant's self-hosted LangSmith, tracing only: its own LangSmith, Postgres, Redis and
object store, its own credentials, sized from the load and the retention you name. It comes in two shapes:

| Shape | What it is | Where it comes from (`cloud`) | Run it from |
|:--|:--|:--|:--|
| **Box** | one Lite on one machine: k3s, every store beside the app, Prometheus and Grafana with a health dashboard and LangSmith's recommended alerts, and Mission Control, installed from your laptop over ssh | `baremetal` (a machine you have), `aws` (an EC2 instance Lite makes), `azure` (a VM Lite makes) | `box/` |
| **Cluster** | many Lites on one Kubernetes cluster, each a **tenant** with its own namespaces, data, credentials and domain, on nodes of its own or shared, behind one ingress | `aws` (EKS), `azure` (AKS), `existing` (a cluster you run) | `cluster/` |

Both are the same Lite (`install/`): the same releases, values and sizes, so a size means the same thing
on a box and on a tenant's own node. A box is for a team that wants its own LangSmith on one machine, or
anyone who needs one to test against; a cluster is for many isolated Lites managed together, one a
customer.

The box has run on one machine so far, magus, an Arch-family server, where every one of 1,079,858
runs sent at 1 to 3 times each size's design rate was stored, the sizing follows what those runs used,
and on it every size held 3 times its design rate in light traffic; the experiments in an application's
and a coding agent's traffic come next ([SIZING.md, What the experiments
measured](SIZING.md#what-the-experiments-measured);
[OPERATE.md](OPERATE.md#what-the-first-install-confirms) has what the first installs still confirm). The
cluster, and the box on AWS and Azure, are tested offline and not yet installed on a real cloud. Lite is
**not** highly available (a box is one failure domain), **not** a production blueprint, and **not** an
installer LangChain supports: LangChain supports the LangSmith application under your agreement, and you
own the machines, their backups and their upgrades. Past size `l` is a full deployment: a cloud module
([`../aws`](../aws), [`../gcp`](../gcp), [`../azure`](../azure)) or the bare-metal module on a cluster
([`../baremetal`](../baremetal)).

## Where Lite fits

<img alt="Two panels. A full deployment, the cloud modules or the bare-metal module on a cluster: four tenants, each an organization, use one LangSmith install whose services scale out (platform-backend and backend 2 or 3 to 10 by HPA, ingest-queue 3 to 10 by KEDA, SmithDB a pod per role), over managed Postgres, Redis and object storage outside the cluster, in which every tenant's rows are interleaved: separation is logical. LangSmith Lite: four tenants, each with its own install, its own LangSmith, Postgres, Redis and RustFS, its own disk and its own keys: separation is physical, up to 50 runs a second an install, tracing only, each install one failure domain." src="diagrams/standard-vs-lite.png">

A full deployment is one LangSmith for many tenants: each is an organization in one install, and its rows
sit beside every other tenant's in shared managed stores that scale out. Lite turns that around: one Lite
a tenant, each with its own LangSmith, Postgres, Redis, RustFS, volumes and credentials, so no two tenants
share a process, a database or a key. That is the shape for data that must stay apart, one Lite a
customer, and its cost is one Lite's: a machine of 2 to 16 vCPU as a box, or a tenant's share of a
cluster ([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)).

Chart 0.18, tracing only, one replica of each pod and no autoscalers.

## Quick start

You need:

- on your laptop (macOS or Linux): `terraform` 1.11+, `helm` 3.12+, `python3` 3.9+, `ssh` and `curl`;
  for `verify` and `soak` also `kubectl` 1.28+ and `uv` 0.13.4+ (each verb checks what it needs);
- for a box, a Linux machine your laptop reaches by ssh key, as a user with sudo ([OPERATE.md, The
  machine](OPERATE.md#the-machine)), or AWS or Azure credentials for Lite to make one: on AWS allowed
  what [`box/aws/iam-policy.json`](box/aws/iam-policy.json) grants ([OPERATE.md, AWS
  permissions](OPERATE.md#aws-permissions)), on Azure Contributor ([OPERATE.md, Azure
  permissions](OPERATE.md#azure-permissions)); for a cluster, the same credentials, or a kubeconfig for
  a cluster you run;
- a LangSmith license key, from your LangChain account team.

A box:

```bash
git clone https://github.com/langchain-ai/terraform && cd terraform/modules/lite/box
make up        # asks what it needs, shows the plan, asks once more, then installs (10 to 20 minutes expected)
make access    # every login, and the tunnels to the UIs
```

The first `make up` asks for what a box cannot run without (where the machine comes from, its address and
ssh user, the size, the retention, how it is reached, the first admin's email) and the license key. It
keeps the answers in `box/terraform.tfvars`, the box's own at the top and the Lite's in its `lite = { ... }`
block, and the key in `box/.secrets.env` (mode 600); the settings most boxes change are in
`box/terraform.tfvars.example`, every box setting in [`box/variables.tf`](box/variables.tf) and every field
of `lite` in [`install/variables.tf`](install/variables.tf). Then open http://localhost:8080 and log in with
`admin_email` and the password `make access` prints (it holds the tunnels open), and in another terminal
run `make verify`. Size `xs` runs no Grafana or Mission Control, so `make access` shows only LangSmith's
login there.

Any setting can be given on the command line instead, and is saved with the rest:
`make up size=m ssh_host=203.0.113.10 ssh_user=ubuntu short_ttl_days=30`. With `YES=1` nothing is asked:
what is missing fails and names what to pass, the plan applies without the question, and the license key
comes from `TF_VAR_langsmith_license_key`, so a script runs `YES=1 make up` the same way. To send your
own traces: [OPERATE.md, Sending traces](OPERATE.md#sending-traces).

A cluster: copy `cluster/terraform.tfvars.example` to `cluster/terraform.tfvars`, name the tenants, then

```bash
cd terraform/modules/lite/cluster
make up                    # on AWS or Azure: makes the cluster and a node pool for each dedicated tenant, then every tenant
make verify TENANT=acme    # traces into one tenant and back, through its own domain
```

([OPERATE.md, A cluster](OPERATE.md#a-cluster)).

| Verb | Where | Does |
|:--|:--|:--|
| `up` | box, cluster | makes it match its settings: asks what is missing (a box), plans, applies what changed, installs. Again after a change, or to finish one that stopped |
| `plan` | box, cluster | the same plan, shown and not applied: nothing changes |
| `preflight` | box | whether a machine can be the box: read-only, no root |
| `verify` | box, cluster (`TENANT=`) | do traces flow? Ten traces followed hop by hop; where they stop, that workload's logs |
| `soak` | box, cluster (`TENANT=`) | does it hold its design load? `STEP=1` on a box: the rate it holds, and what breaks first |
| `experiment` | box | `EXPERIMENT=<name>`, a definition in `experiments/`: each size from no data, held to its machine, verify, then each of its steps |
| `access`, `status`, `down` | box, cluster | use it, read it, delete it (on a cluster `TENANT=` deletes one tenant) |
| `secrets`, `values`, `tf` | box, cluster | change the license key; what is installed; any Terraform command |
| `check`, `render`, `pins`, `report`, `compare` | the module, `modules/lite` | its own gates; every release through its real chart; the chart lines; the runs as figures; experiments side by side |

Each verb prints a heading, one line a step ending ok or FAILED, and the next command; a step's output
goes to `build/logs/`, shown only when it fails. `VERBOSE=1 make plan` prints the whole plan.

## Sizes

| `size` | Machine | Peak runs/s | On AWS, a month |
|:--|:--|--:|:--|
| `xs` | 2 vCPU, 16 GiB, 100 GiB | 1 | r7i.large, about $110 |
| `s` | 4 vCPU, 32 GiB, 200 GiB | 5 | r7i.xlarge, about $217 |
| `m` | 8 vCPU, 64 GiB, 640 GiB | 25 | r7i.2xlarge, about $464 |
| `l` | 16 vCPU, 64 GiB, 1,280 GiB | 50 | m7i.4xlarge, about $737 |

A run is one span: a trace of 10 calls at one trace a second is 10 runs/s, and 30,000 runs a month is
0.01 runs/s, well inside `xs`. **Retention is your choice to make:** the TTLs size the disk more than
anything else, so `make up` asks for them. On a cluster, a tenant on nodes of its own gets a node of its
size's machine; [SIZING.md](SIZING.md) has every pod, volume and cost, the same shapes on Azure and Google
Cloud, and how each follows from the load and the TTLs.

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
| [SIZING.md](SIZING.md) | every number: the computation, each size, each store, the retention's effect, the cost, the settings |
| [OPERATE.md](OPERATE.md) | the machine and the AWS and Azure permissions, access, a real endpoint (DNS, certificates, SSO), proving it works, watching it, changing it, its data, a cluster, and when one stops |

| Path | Holds |
|:--|:--|
| `install/` | one Lite, as data both shapes install: its settings (`variables.tf`), `sizing.tf` with `sizes.yaml`, `releases.tf` and `values.tf`, `health.yaml` (the alerts and the health dashboard), `secrets.tf`, `pins.yaml`, `tests/` |
| `box/` | a box: its Terraform (`main.tf` gives the Lite its platform, `bundle.tf` renders k3s's bundle, `disks.tf`, `hosts.tf`: what machine it needs), `aws/` and `azure/` (the machine, each a Terraform of its own, applied first), `machine/` (what runs on the machine: `checks.sh`, also `make preflight`, and `install.sh`), `Makefile`, `tests/` |
| `cluster/` | a cluster: its Terraform (`main.tf`: the tenants, their node placement and storage, `ingress.tf`: the one Traefik, `tenant/`: one tenant applied with Helm, `charts/objects`), `aws/` and `azure/` (EKS and AKS with a node pool for each dedicated tenant, each a Terraform of its own, applied first), `Makefile`, `tests/` |
| `Makefile`, `bin/lite` | the module's own verbs, and the one command behind every Makefile |
| `lib/` | what the verbs do (`deploy.sh`, `operate.sh`, `prove.sh` for a box, `cluster.sh` for a cluster, `develop.sh`, `versions.sh`), shared plumbing (`common.sh`, `ui.sh`), and their Python (`settings.py`: a box's questions; `summary.py`: the plan; `prove.py`: the key for verify and soak), its tests (`tests/`) and its gate (`quality.py`: complexity under 15, CRAP under 30) |
| `experiments/`, `diagrams/` | the experiments' definitions; the docs' figures and `draw.py`, which draws them from the numbers the docs and the code hold, and `make check` fails when one no longer matches |
| [`../baremetal/charts/datastores`](../baremetal/charts/datastores) | the Postgres, Redis and RustFS chart, shared with the bare-metal module |
| [`../../utils/langsmith-load-test`](../../utils/langsmith-load-test) | the load test behind `verify` and `soak` |
