# Architecture

> **Status:** current · **Last verified:** 2026-12-03

How a Lite is built: one install described as data, applied to a machine of its own or to a cluster of
tenants; how a trace moves through it; where every piece comes from and what Lite decides itself; how
tenants are held apart; and where its dashboards and alerts come from. The runbook is
[OPERATE.md](OPERATE.md), the numbers [SIZING.md](SIZING.md).

## One install, two shapes

<img alt="A matrix of where Lite runs. Rows: a box, one Lite on one machine, installed over ssh with k3s; a cluster, many Lites each a tenant, installed with Helm. Columns: bare metal, AWS, Azure, Google Cloud. A box on bare metal is a Linux machine you have; on AWS an r7i instance with an io2 data disk; on Azure an Esv5 VM with a Premium SSD v2 data disk; on Google Cloud an n4-highmem instance with a Hyperdisk Balanced data disk; each cloud box with daily snapshots, a bare-metal one backed up by you. A cluster on bare metal is one you run, existing; on AWS EKS, on Azure AKS, on Google Cloud GKE, each Lite makes, with each size's storage class on the box's disk and each tenant backed up by the cloud's own backup service. Beneath both rows, one install/ module: the same pods, volumes and retention for a size on a box and on a tenant's node." src="diagrams/two-shapes.png">

Every Lite is the module in `install/`: its settings, its sizing, its releases and their values, its
credentials. It knows nothing of where it runs. A shape hands it a platform (storage classes, an ingress,
the machine its pods are fitted to, the nodes they are held to) and installs what it returns, so size `s`
is the same pods and volumes on a box and on a tenant's node.

| | Box (`box/`) | Cluster (`cluster/`) |
|:--|:--|:--|
| Kubernetes | k3s, installed on the machine over ssh | EKS (`cloud = aws`), AKS (`azure`), GKE (`gcp`), each made by its own root in `cluster/<cloud>`; or one you run (`existing`) |
| The machine | yours (`baremetal`), or one `box/aws`, `box/azure` or `box/gcp` makes, applied first | a node pool per dedicated tenant, of its size's machine, and a shared pool |
| How releases go on | k3s's helm-controller, from a bundle sent over ssh | Helm, from the laptop through the cluster's API, once a tenant (`cluster/tenant`) |
| Ingress | k3s's Traefik | a Traefik a tenant, behind its own load balancer, or your controller with `ingress_class` |
| Storage | one data disk, a folder a volume (local-path), Retain for the stores | a Retain class a size on the cluster's CSI driver, the box's disk at the size's IOPS |
| Backups | on a cloud, the data disk's daily snapshots; on bare metal, yours | the cloud's own: AWS Backup, Azure Backup and Backup for GKE, a tenant restored alone |
| Observability | Prometheus, Grafana and Mission Control on the box | the cluster's own monitoring ([Observability](#observability-comes-from-upstream-at-the-installed-release)) |

Kubernetes is one minor on both: k3s's on a box, and `cluster_kubernetes` in [`install/pins.yaml`](install/pins.yaml)
on EKS and AKS, which a test holds to k3s's; GKE runs its Stable channel.

## A box installs itself from one bundle

<img alt="Two lanes. On the laptop, bin/lite: 1 ask what the settings lack; 2 resolve each chart line against the live Helm repositories to an exact version; 3 terraform plan sizes every pod and volume, checks the fit and renders the bundle; 4 show the plan and ask once, where make plan stops; 5 terraform apply makes the credentials and, on AWS, Azure or Google Cloud, the machine first. One ssh session, with sudo asked once, carries the bundle to the box, where box/machine/install.sh runs as root: the checks again; on a cloud the data disk mounted at k3s's storage folder; k3s at the pinned version; the node Ready; with emulate_machine every pod held to the size's machine; with FRESH=1 this install's releases, namespaces and volumes removed; namespaces, their policies, the storage class and Traefik; every credential applied server-side; the ssh user's kubeconfig, the operator's and not admin; each release's HelmChart in order, the stores first; every LangSmith deployment available; and what an earlier install had and this one lacks removed. A cluster has no machine and no ssh: cluster/ applies the same Lite with Helm, once a tenant." src="diagrams/install.png">

Terraform has no Kubernetes or Helm provider on a box. It sizes the install, renders a bundle and makes
the credentials; one ssh session carries the bundle, and k3s's own controllers do the rest: k3s applies
whatever is in `/var/lib/rancher/k3s/server/manifests`, and its helm-controller installs each `HelmChart`
there, the stores first. So the plan runs before any machine exists, a second `make up` changes only what
differs, an install stopped part way continues where it stopped, and the box keeps running without the
laptop. [`install/releases.tf`](install/releases.tf) says what each release is; `box/bundle.tf` how it
reaches k3s.

A cluster is planned in two steps. Its root in `cluster/<cloud>` makes the cluster and a node pool for
each dedicated tenant, from a request `cluster/` writes before the cluster exists; then `cluster/` makes
each size's storage classes and installs every tenant with Helm: its objects (namespaces, network
policies, Secrets), its stores, LangSmith and its own Traefik. On a cluster you run, the first step is
your kubeconfig.

## A trace is accepted at once and stored by SmithDB

<img alt="A run written, in order: 1 and 2, an SDK sends it through Traefik to frontend, the nginx in front of every request; 3, on /runs, platform-backend accepts it and answers 202; 4, it keeps the run and a task in Redis, and a payload of 20 KiB or more in RustFS's blob bucket; 5 and 6, ingest-queue takes the task, writes the run to SmithDB, one pod, and deletes its payload from Redis, keeping a small record for late feedback; 7 and 8, SmithDB writes small segments, merges them every minute, records each in its metastore in Postgres, and stores its file in RustFS. A read: a reader reaches backend through Traefik and frontend on /api, which asks SmithDB for runs, recent segments from its query cache on local disk, and Postgres for orgs, projects and keys. queue, LangSmith's background worker, reads Redis and Postgres beside the path." src="diagrams/trace-path.png">

Each store holds one kind of data with one bound on it ([SIZING.md, Each store](SIZING.md#each-store)).
Two behaviours on this path set how an install behaves under load. From chart 0.18, ingest deletes a run's
payload from Redis once SmithDB has it, so Redis holds payloads only while ingest is behind, plus a small
record of each run for the run expiry. And SmithDB writes small segments and merges them on a timer, so a
read's cost follows how many wait: Lite merges every minute, not SmithDB's 10
([SIZING.md, SmithDB's merges](SIZING.md#smithdbs-merges)).

Redis, Postgres and SmithDB reserve their memory (request equals limit), and the stores run at a priority
above the app's, so a node short of memory evicts an app pod, which restarts with no loss, before a store.

## What runs, and where each piece comes from

A fact the platform owns is read from it at the installed release, so a new chart release brings its own;
Lite writes down only what it decides.

| Piece | From | What Lite sets |
|:--|:--|:--|
| LangSmith | the `langsmith` chart, from `langchain-ai/helm` | tracing only, one replica a service sized from the rate or the readers, SmithDB as one unified pod merging every minute, a run's record kept 2 hours ([README.md, What Lite changes in the chart](README.md#what-lite-changes-in-the-chart)) |
| Postgres, Redis, RustFS | the bare-metal module's `charts/datastores` (Dzmitry Dubarau, [@ddzmitry](https://github.com/ddzmitry)), shared, not copied | each store's size from the plan, RustFS's image (1.0.6; 1.0.1 kept its memory until killed), abandoned uploads aborted after 7 days |
| One Postgres | the datastores chart | LangSmith's database and SmithDB's metastore as two databases on one instance |
| Prometheus, kube-state-metrics, node-exporter | `prometheus-community/prometheus` | retention by days and by size, node-exporter off the host's network, no lifecycle API, no Alertmanager or Pushgateway |
| Redis and Postgres exporters | `prometheus-community`'s two exporter charts | the stores' addresses and passwords, scrape annotations |
| Grafana | `grafana-community/grafana` | the datasource, the dashboards and the alert rules ([Observability](#observability-comes-from-upstream-at-the-installed-release)) |
| Mission Control | the `mission-control` chart from `langchain-ai/helm`, its image tag the chart's `appVersion` | strictly read-only, its own login, chat off |
| Traefik, a tenant's | `traefik/traefik` | its RBAC held to its namespaces, its Ingress class, one replica on its own volume, Let's Encrypt |
| k3s | its installer, at the release tag pinned | Traefik, servicelb, local-path and metrics-server as one binary carries them |

[`install/pins.yaml`](install/pins.yaml) holds every chart line, image and version, and nothing else does. Before each plan Lite resolves a
line against the live Helm repository to an exact version, and an install keeps the exact versions it last
applied until you ask for an upgrade (`UPGRADE=1`), so changing a setting never upgrades a chart. What stays
a contract with each chart is the names of the values Lite sets and the Secret keys it reads; `make render`
renders every release at the resolved versions with the plan's values, so a chart that renamed a value
fails there, before it reaches a machine.

## Every tenant is held apart

<img alt="One cluster, two tenants side by side, acme and globex, each a column of nested boundaries. Each tenant has an ingress namespace holding its own Traefik, with its own load balancer, domain and Let's Encrypt certificate, its RBAC held to its own namespaces; below it the tenant's LangSmith namespace, which admits only its own namespaces, matched by name and by the tenant's instance label; below that its data namespace, Postgres, Redis and RustFS on its own Retain volumes, which admits only its LangSmith namespace; and beneath, a node of its own for a dedicated tenant, labelled and tainted for it alone, or the shared pool. Between the two tenants a refused crossing: no namespace of one admits the other's. Along the bottom, what the tenants share: the API server and etcd, the cluster network where network policies are the wall, the administrators, the license key and one Terraform state." src="diagrams/tenants.png">

A box is a machine of its own, and a tenant on a cluster is held apart by namespaces, network policy,
credentials and, when it asks, nodes. Each Lite's namespaces carry its name (`<ns>` is its `namespace`,
by default its `name`) and its instance label, `langsmith-lite/instance=<name>`:

| Namespace | Holds | Admits traffic from |
|:--|:--|:--|
| `<ns>` | LangSmith's pods, SmithDB, Mission Control | its own namespaces that exist: itself, `-observe`, `-tunnel`, `-ingress`, each matched by name and instance label; on a cluster of your own, your controller's namespace |
| `<ns>-data` | Postgres, Redis, RustFS | `<ns>` and `<ns>-observe` (the datastores chart's policies) |
| `<ns>-observe` | Prometheus, Grafana and the exporters, on a box | itself |
| `<ns>-tunnel` | cloudflared, with `access = tunnel` on a box | nothing: it only dials out |
| `<ns>-ingress` | the tenant's own Traefik, on a cluster | anyone: it serves the internet |

On a cluster every tenant's pods are also refused the node's metadata address (169.254.169.254), and the
plan refuses two tenants whose namespaces would collide, since a tenant's policies admit its own by name.

**Each tenant has its own ingress.** A Traefik in `<ns>-ingress` takes only Ingresses carrying its own
class (`lite-<name>`), watches only its tenant's namespace, holds only Roles in its own namespaces, and runs
behind its own load balancer with its own Let's Encrypt account, certificate and 4 GiB volume, on the
tenant's node when it has one. One tenant's internet-facing pod, routes and certificates share nothing
with another's. On a cluster of your own, `ingress_class` routes the tenants through your controller instead.

**A dedicated tenant has nodes of its own.** With `nodes = "dedicated"` a tenant gets a pool of one node
of its size's machine (on `existing`, the node you name), labelled and tainted `langsmith-lite/tenant=<name>`,
and every Deployment, Job and store of it carries that selector and toleration from the first install. No
other tenant's pod can schedule there: CPU, memory, the kernel and local disk are its own. Shared tenants
are held apart by the same policies and credentials, not by the machine.

**What tenants share.** The API server and etcd (every tenant's Secrets, encrypted at rest), the cluster
network, where network policies are the wall (EKS's VPC CNI, AKS's Cilium and GKE's Dataplane V2 enforce
them), the administrators, the license key, the upgrades, and one Terraform state holding every tenant's
generated credentials. Kubernetes administrators can read each tenant's Helm release record, which holds its
Secrets.

**The limits a cluster meets.** AKS allows 100 node pools a cluster, so at most 98 dedicated tenants beside
the system and shared pools; EKS allows 30 managed node groups by default, a raisable quota; both are
checked at plan time. Past them, another cluster: each is one folder of settings and state, run from the
same pins. A dedicated tenant costs about what a box of its size does, so what a cluster buys is operating
tenants together, not a lower price.

## Observability comes from upstream, at the installed release

<img alt="Where an install's observability comes from. Left, the sources, each read at the version the install runs: LangChain's helm repository at the chart's release tag, its LangSmith dashboard and SmithDB's scrape values; grafana.com's community dashboards for Node Exporter, Redis and PostgreSQL at pinned revisions; install/health.yaml, LangSmith's recommended SmithDB alerts and the bounds the plan sized; the Prometheus, Grafana and exporter charts from their community repositories. Middle, on a box: Prometheus scrapes LangSmith by the chart's annotations, the kubelet's per-container use, node-exporter and the two exporters, every 15 seconds, labelled with the install's name; Grafana reads it, with a LangSmith Lite folder holding the health dashboard, the chart's own dashboard and the three community dashboards, and an alert rule on every health signal; Mission Control reads the install's namespaces through the API, strictly read-only. Right, on a cluster: none of it is installed; the cluster's own Prometheus scrapes each tenant's pods by the same annotations, and health.yaml is the list of signals and levels to alert on." src="diagrams/observability.png">

Lite builds no dashboard or metric of its own except the health dashboard; every other piece is LangChain's
or the community's, read at the version the install runs.

| What | Source | How it arrives |
|:--|:--|:--|
| LangSmith's metrics | the chart's scrape annotations, from `examples/langsmith-observability/components/smithdb/prometheus-values.yaml` at the chart's release tag | applied as a second values layer on LangSmith's release |
| The LangSmith Self-Hosted dashboard | the chart's `grafana-dashboard.json` at the same tag ([observability bundle](https://docs.langchain.com/langsmith/self-host-observability-dashboards)) | Grafana loads it by URL |
| Node Exporter Full, Redis, PostgreSQL | grafana.com dashboards 1860, 763 and 9628, at the revisions in `install/pins.yaml` | Grafana loads them by id |
| The health dashboard and its alerts | [`install/health.yaml`](install/health.yaml): LangSmith's [recommended SmithDB alerts](https://docs.langchain.com/langsmith/self-host-smithdb-alerts) (Steffen Hausmann, [@sthm](https://github.com/sthm)), alert 7's levels moved by the install's flush, the object writes' time levelled from the disk table, and the bounds the plan sized | `install/values.tf` renders a panel and an alert rule from each signal, so the two never disagree |

**On a box**, Prometheus scrapes every 15 seconds: LangSmith's pods by the chart's annotations, the kubelet's
per-container use, kube-state-metrics, node-exporter and the two exporters, each series labelled with the
install's name (`langsmith_lite_instance`), so one Prometheus could federate many. Grafana's "LangSmith Lite"
folder holds the health dashboard first: one tile a signal, green, orange (the early signal) or red (an
alert fires), across ingestion, writes and queries, compaction, stores and pods, and capacity. Each signal is
one Grafana alert rule at its critical level; where alerts go is the operator's to set (a contact point:
email, Slack, a pager). Mission Control, LangChain's operator UI, reads the install's two namespaces through
the API with `strictReadOnly`, which removes every write verb from its RBAC; it gives a health view and the
diagnostics bundle for a support case. Size `xs` runs neither stack nor Mission Control, so it fits 2 vCPU.

**On a cluster** Lite installs none of it. The cluster's own monitoring (Amazon Managed Service for
Prometheus, Azure Monitor's managed Prometheus, Google Cloud Managed Service for Prometheus, or yours) scrapes
each tenant's pods by the same annotations, and `install/health.yaml` is the list of signals and levels to
alert on, each grouped by namespace so one alert names one tenant.

Not collected: logs. SmithDB's panics (its alert 13) are in its logs, which Lite does not keep.

## Security

| Concern | What Lite does |
|:--|:--|
| Credentials | Terraform generates every one (`install/secrets.tf`) into its local, gitignored state. The license key and a tunnel token are typed once into the install's `.secrets.env` (mode 600) and reach Terraform as environment variables, never arguments. On a box no credential is in a Helm value; on a cluster each tenant's Secrets are a Helm release's values, so they are in its release record, a Secret in the tenant's namespace, and in Terraform's state. None is in a log; a saved plan is mode 600 and removed once applied or declined. |
| On a box | The bundle travels inside ssh and is deleted after the install. Secrets are applied server-side (a client-side apply copies them into an annotation), and k3s encrypts them at rest. |
| ssh | A machine Lite makes generates its own host key at first boot; `make up` reads the public key from its console (EC2's console output, Azure's boot diagnostics, Compute Engine's serial port) and checks it from the first ssh, so no private key leaves the machine. A machine of your own is checked against `ssh_host_key` when it is set, and otherwise trusted on first use and refused if its key changes. ssh is open only to `admin_cidrs`. |
| Root | sudo, asked once a command, runs the install and the removal and nothing after: k3s and its config, the data disk's mount, k3s's manifests. Every other verb reads through the operator's kubeconfig. |
| The operator's kubeconfig | Read the install, its logs, port-forward and exec in its own namespaces, and scale ingest-queue (the experiments' stall); not cluster-admin and not `nodes/proxy`. Exec into a pod reads what its environment holds, the stores' passwords among them, so this kubeconfig is as secret as they are. A sender gets a token of its own account, minted for the run: it expires in 12 hours and can mint nothing, so a copy cannot renew itself. k3s's admin kubeconfig stays root-only. |
| The network | Every namespace refuses traffic but from where it is needed ([Every tenant is held apart](#every-tenant-is-held-apart)). Grafana, Prometheus, Mission Control and the stores have no port on the box. |
| Logins | LangSmith's first admin, Grafana's admin and Mission Control's login are generated passwords; Grafana has no anonymous access. `make verify` and `make soak` make an API key for the run and revoke it, pass or fail. |
| The sender | With `sender = true`, a throwaway machine beside a box or a node in a cluster that the load test runs from. It holds the load test, the operator's kubeconfig and the first admin's login for one run and removes them after; a box's sender reaches the box over ssh with your forwarded agent, so the login key never lands on it, and a cluster's runs as a ServiceAccount whose Roles reach each tenant's two namespaces alone ([OPERATE.md, Sending from a sender](OPERATE.md#sending-from-a-sender)). |
| Cloud identities | Each cloud's operator identity is held to least privilege, and no operator role can grant itself a role ([OPERATE.md, Permissions](OPERATE.md#permissions)). |
| Data at rest, and the boot | k3s's Secrets encrypted on a box; on EKS, AKS and GKE, every Secret encrypted at rest by the cloud's own key, the same on each. AWS: volumes and snapshots encrypted, instance metadata reachable only from the instance (IMDSv2, one hop). Azure and Google Cloud: disks encrypted by the platform, and the machine boots signed and measured (Trusted Launch on an amd64 size; a shielded instance). Google Cloud: the instance has no service account, and its pods are kept from the metadata server's API. |
| What is Lite's | k3s is marked (`/etc/rancher/k3s/installed-by-langsmith-lite`): the checks refuse a k3s server someone else installed, and `make down` removes only a marked one. |

Known limits, each a deliberate corner cut:

- **Charts by version, not digest.** k3s's installer checks the binary's sha256; charts are fetched by
  version. The upgrade path is digests in `pins.yaml`, checked at plan time.
- **A tenant's Traefik reads its own tenant's Secrets**, which its ingress provider watches; it reaches no
  other tenant's. The upgrade path is `rbac.secretResourceNames`, held to the Secrets its routes name, once
  that provider is shown to start with it.
- **Plaintext inside the install.** Traffic between pods is unencrypted (Postgres `sslmode=disable`), the
  exporters hold the stores' passwords, and one RustFS key serves both buckets; network policy keeps them
  in. The upgrade path is TLS between pods and read-only exporter roles. A store of your own (`stores`) is
  reached over TLS by default.
- **With `access = ip`** browsers meet a self-signed certificate; with `tunnel`, put Cloudflare Access in
  front of the hostname, since LangSmith's login is then on the internet.
- **Not built:** SSO (ready, not configured: [OPERATE.md, Reaching it](OPERATE.md#reaching-it)), your own
  certificate, and workload identity for a store of your own. LangChain's docs call one RustFS on one volume
  fit for proof and test ([Configure blob
  storage](https://docs.langchain.com/langsmith/self-host-blob-storage)), so a managed database and bucket a
  tenant (`stores`, [OPERATE.md, Stores of your own](OPERATE.md#stores-of-your-own)) is the first production
  step.

## Beside the other modules

The cloud modules build a production platform from managed services, and the bare-metal module runs
LangSmith on a cluster you have; both keep every tenant in one install. Lite gives each tenant its own.

| | Cloud modules | Bare-metal module | Lite |
|:--|:--|:--|:--|
| Postgres, Redis, object storage | managed (RDS, ElastiCache, S3 and their equivalents) | in-cluster | in-cluster, a set a tenant, sized from its load |
| Trace store | SmithDB as separate services | SmithDB as separate services | SmithDB as one pod |
| Scaling | HPA and KEDA, 2 to 10 replicas a service | the same | one replica a service, sized for a named load |
| Products | tracing and what each enables | the same | tracing only |
| Observability, Mission Control | not installed | not installed | installed on a box |

What Lite gives up: availability (a box is one failure domain), the managed stores' point-in-time recovery,
elasticity (a spike past the rating waits in Redis until the run expiry fills it), and every product beyond
tracing. A rate past `xl`'s, a retention the disk cannot hold, a need for availability or another product is
a cloud module's job, or the bare-metal module's on a cluster. A Lite's data does not move to one in place:
that is a new install, with an export of what must be kept.
