# Architecture

> **Status:** current · **Last verified:** 2026-12-02

How Lite goes from `make up` to a running box, how a trace moves through it, why each piece is the
one it is, and how it differs from the other modules.

## From make up to a running box

<img alt="Two lanes. On the laptop, bin/lite: 1 ask what the settings lack; 2 resolve each chart line against the live Helm repos to an exact version; 3 terraform plan sizes every pod and volume, checks the fit and renders the bundle; 4 show the plan and ask once, where make plan stops; 5 terraform apply makes the credentials and, on AWS, the instance, its volume and its snapshots. One ssh session, with sudo asked once, carries the bundle, the datastores chart and box/ to the box, where box/install.sh runs as root: checks.sh again; on AWS only, the data volume mounted at k3s's storage folder; k3s at the pinned version; the node Ready; with emulate_machine, every pod held to the size's machine; with FRESH=1, this install's releases, namespaces and volumes removed; namespaces, their policies, the storage class and Traefik; every credential applied server-side; the ssh user's kubeconfig, the operator's and not admin; each release's HelmChart in order (datastores, langsmith, prometheus, grafana, redis-exporter, postgres-exporter, mission-control), the stores first, k3s's helm-controller running each install Job; every LangSmith deployment available; and what an earlier install had and this one lacks removed. Nothing on the laptop talks to Kubernetes. A cluster has no machine of its own and no ssh: cluster/ applies the same Lite with Helm, once a tenant." src="diagrams/install.png">

During an install nothing on the laptop talks to the box's Kubernetes API (later, `status`, `access`,
`verify` and `soak` reach it through ssh). Terraform has no Kubernetes or Helm
provider: it sizes the box, renders the bundle and generates the credentials. With `cloud = aws`,
`azure` or `gcp`, `box/<cloud>`, a Terraform of its own applied first, makes the machine ([OPERATE.md, A box](OPERATE.md#a-box)). `install/releases.tf` says what each release is (chart, namespace, values, order);
`box/bundle.tf` how they reach a k3s box; a cluster (`cluster/tenant`) applies the same releases with Helm, once a tenant. The
box installs itself with k3s's own controllers: k3s applies whatever is in
`/var/lib/rancher/k3s/server/manifests`, and its helm-controller installs each `HelmChart` there. The
plan therefore runs before any machine exists, a second `make up` changes only what differs, and the
box keeps running if the laptop goes away.

## How a trace moves

<img alt="A run written, in order: 1 and 2, an SDK sends it through Traefik to frontend, the nginx in front of every request; 3, on /runs, platform-backend accepts it and answers 202; 4, it keeps the run and a task in Redis, and a payload of 20 KiB or more in RustFS's blob bucket; 5 and 6, ingest-queue takes the task, writes the run to SmithDB, one pod, and deletes its payload from Redis, keeping a small record for late feedback; 7 and 8, SmithDB writes small segments, merges them into one every minute, records each in its metastore in Postgres, and stores its file in RustFS. A read: a reader reaches backend through Traefik and frontend on /api, which asks SmithDB for runs, recent segments from its query cache on local disk, and Postgres for orgs, projects and keys. queue, LangSmith's background worker, reads Redis and Postgres beside the path." src="diagrams/trace-path.png">

`queue`, LangSmith's background worker, reads Redis and Postgres beside this path. Each store holds one
kind of data with one bound on it: [SIZING.md, Each store](SIZING.md#each-store) has the numbers. Redis,
Postgres and SmithDB reserve their memory (request equals limit): Redis and Postgres hold the runs
waiting to be ingested and every install's metadata, SmithDB divides its limit among its parts and grows
to it, and a node short of memory reclaims first from pods using more than they asked. The stores
(Postgres, Redis, RustFS and SmithDB) also run at a priority above the app's, so under memory pressure an
app pod, which restarts with no loss, is evicted before a store.

Two things on this path set how an install behaves under load. From chart 0.18, ingest deletes a run's
payload from Redis once SmithDB has it, so Redis holds payloads only while ingest is behind, and a
small record of each run for the run expiry. And SmithDB writes small segments and merges them on a
timer, so a read's cost follows how many wait for their merge: Lite merges every minute, not
SmithDB's 10 ([EVIDENCE.md, SmithDB's merges](EVIDENCE.md#smithdbs-merges)).

Each piece on this path is bounded by its own unit: ingest-queue's workers and Redis by runs a second, the
CPU, SmithDB and the disk by bytes a second, ingest-queue's memory by the largest payloads in flight
([EVIDENCE.md, What each resource follows](EVIDENCE.md#what-each-resource-follows)).

## What runs, and why each piece

| Piece | Why this one |
|:--|:--|
| k3s | One binary with an ingress (Traefik), a load balancer (servicelb), storage (local-path), metrics-server, and a controller that installs Helm charts from files. On one machine, these replace the MetalLB, Envoy Gateway, local-path and metrics-server the bare-metal module installs |
| LangSmith chart, tracing only | The supported chart at 0.18, with SmithDB as one unified pod and every other product off; playground never runs, and ace-backend only with `code_evaluators` |
| The bare-metal module's `charts/datastores` | Postgres, Redis and RustFS as StatefulSets on their official images, already proven under load with that module: NetworkPolicies, PodDisruptionBudgets, Redis at `noeviction`, Postgres's buffers from its limit, the buckets and their expiry rules made by Jobs. Shared, not copied; Lite sets one value over it, RustFS's image (`install/pins.yaml`: 1.0.1 kept its memory until killed) |
| One Postgres | LangSmith's database and SmithDB's metastore as two databases on one instance |
| RustFS | S3 on the box's disk: SmithDB's segments and the payload blobs (blob storage is required from chart 0.18) |
| Prometheus, Grafana | The chart's own scrape annotations and dashboard, the kubelet's per-container use, node, Redis and Postgres dashboards |
| Mission Control | The chart's operator UI: health and diagnostics, strictly read-only (no write verb in its RBAC) |

| Namespace (`<ns>` is `namespace`, by default the install's `name`) | Holds | Admits traffic from |
|:--|:--|:--|
| `<ns>` | LangSmith's pods, SmithDB, Mission Control | itself, `<ns>-observe`, `<ns>-tunnel`, the ingress controller's (k3s's Traefik on a box, the cluster's Traefik for a tenant) |
| `<ns>-data` | Postgres, Redis, RustFS | `<ns>` and `<ns>-observe` (the datastores chart's policies) |
| `<ns>-observe` | Prometheus, Grafana, kube-state-metrics, node-exporter, the Redis and Postgres exporters | itself |
| `<ns>-tunnel` | cloudflared, with `access = tunnel`. It takes requests from the internet, so it runs in a namespace of its own, which the stores do not admit | nothing |
| `kube-system` | k3s's own, each release's `HelmChart`, the operator's ServiceAccount | |

On a box the stores' volumes use `local-path-retain`, so a deleted claim never deletes data;
SmithDB's cache and Prometheus use k3s's `local-path`, since both rebuild.
Every volume is a folder on one data disk, with no cloud disk per volume and no CSI driver. On AWS,
Azure and Google Cloud that disk is the machine's own, formatted XFS; on bare metal it is `data_path` or the system disk
([SIZING.md, The disk](SIZING.md#the-disk) says why the disk's latency matters as much as its size). The plan keeps every disk at most 80% full once
the stores hold their retention: on a one-disk box that disk also holds the images, and k3s's kubelet
evicts pods under 15% free.

## What Lite decides, and what it reads

A fact the platform owns is read from it, so a new chart release brings its own; Lite writes down only
what it decides.

| Read at the installed release, never copied | Decided here, as data |
|:--|:--|
| Each chart's exact version, resolved from its pinned line (`install/pins.yaml`) before every plan; a plan without it is refused | The chart lines, and k3s's exact version |
| Mission Control's image tag: the chart's `appVersion` | Which products run: tracing only (`install/values.tf`) |
| LangSmith's metrics ports: the chart's `prometheus-values.yaml`, applied as a second values layer | Every pod's and volume's size ([`install/sizes.yaml`](install/sizes.yaml), [SIZING.md](SIZING.md)) |
| The official dashboard, from the chart's repo at the release tag | The stores' layout: one Postgres, one Redis, one RustFS |
| k3s's installer, from its release's own tag | Retention, payload and access settings (`install/variables.tf`) |

What stays a contract with the chart: the names of the values Lite sets, and the Secret keys it reads.
`make render` renders every release at the resolved versions with the plan's values, so a chart that
renamed a value fails there, before it reaches a box.

## Security

<img alt="Left, the network: kube-system's Traefik and, with access = tunnel, cloudflared in its own namespace are admitted to the install's namespace, which holds LangSmith's pods, SmithDB and Mission Control; that namespace and the observe namespace (Prometheus, Grafana, the exporters) are admitted to the data namespace (Postgres, Redis, RustFS); the observe namespace also scrapes the install's. Refused: the tunnel never reaches a store, and another install on the same cluster reaches neither namespace. Right, access as three rings: the laptop holds Terraform and its local state, with every generated credential, and the license key at mode 600; the ssh user on the box has the operator's kubeconfig, which reads the install, its logs and tunnels and execs in its own namespaces, and is not cluster-admin and not nodes/proxy; root, by sudo asked once a command, covers k3s and its config, the data disk's mount and k3s's manifests folder, and make down and FRESH=1 remove volumes. Every other verb reads through the operator's kubeconfig." src="diagrams/isolation.png">

| Concern | What Lite does |
|:--|:--|
| Credentials | Terraform generates every one (`install/secrets.tf`) and keeps it in its state, local and gitignored; the license key and a tunnel token are typed once into the install's `.secrets.env` (`box/installs/<name>/` or `cluster/`, mode 600) and reach Terraform as environment variables, never as arguments. The plan file holds them too: mode 600, removed once applied or declined. No credential is in any Helm value (`make values` shows them) or any log. |
| On the box | The bundle travels inside ssh and is deleted after the install; Secrets are applied server-side (a client-side apply copies them into an annotation), their file deleted, and k3s encrypts Secrets at rest. On a cluster the Secrets are a tenant's objects release, in Helm's release record, which Kubernetes keeps as a Secret. |
| ssh | An instance or VM Lite makes generates its own host key at first boot, and `make up` reads the public key from its console (EC2's console output, Azure's boot diagnostics) and checks it strictly from the first ssh: no private key leaves the machine; a machine of your own is checked strictly against `ssh_host_key` when it is set, and otherwise trusted on first use and refused if its key changes. `admin_cidrs` refuses the whole internet. |
| Root | sudo runs the install and the removal, and nothing after: k3s and its config, the data disk's mount (formatting a blank disk XFS, its fstab line, the rule that k3s waits for it), k3s's manifests; `make down` removes them and the volume folders, and `FRESH=1 make up` this install's volumes in the same step as its install. Asked once a command. |
| The cluster | The ssh user's kubeconfig is the operator ServiceAccount's: read the install, its logs, tunnels and exec in its own namespaces, a tunnel to Traefik, and ingest-queue's replica count (`make rated`'s stall step stops and starts it); not cluster-admin and not `nodes/proxy` (whose GET opens a kubelet exec). k3s's admin kubeconfig stays root-only. |
| The network | Every namespace refuses traffic but from where it is needed (the namespace table in [What runs](#what-runs-and-why-each-piece)); Grafana, Prometheus, Mission Control and the stores have no port on the box; Prometheus runs without its unauthenticated lifecycle API. |
| Logins | LangSmith's first admin, Grafana's admin and Mission Control's are generated passwords; Grafana has no anonymous access; Mission Control is strictly read-only. `make verify` and `make soak` make an API key for the run and revoke it, pass or fail. |
| Data at rest | k3s's Secrets encrypted; on AWS both volumes and their snapshots encrypted, instance metadata reachable only from the instance (IMDSv2, one hop); on Azure, managed disks encrypted at rest by the platform; on Google Cloud, persistent disks and snapshots encrypted at rest by the platform, the instance with no service account and its metadata server's API dropped for the pods (its DNS kept). |
| What is Lite's | k3s is marked (`/etc/rancher/k3s/installed-by-langsmith-lite`): the checks refuse a k3s server someone else installed, `make down` removes only a marked one, and k3s will not start without the data disk mounted. |

Known limits, each a deliberate corner cut:

- Limit: charts are fetched by version and k3s's installer by release tag, not by digest; k3s's installer
  checks the binary's sha256. The upgrade path is digests in `pins.yaml`, checked at plan time.
- Limit: a tenant's Traefik reads the Secrets in its tenant's namespace, which its ingress provider watches; it
  reaches no other tenant's. The upgrade path is `rbac.secretResourceNames`, held to the Secrets its routes
  name, once that provider is shown to start with it.
- Limit: traffic inside the box is plaintext (Postgres `sslmode=disable`), the exporters hold the stores'
  own passwords, and one RustFS key serves both buckets; the network policies are what keep them in.
  The upgrade path is TLS between pods and read-only exporter roles.
- With `access = ip`, browsers meet a self-signed certificate; with `tunnel`, put Cloudflare Access in
  front of the hostname, since LangSmith's login is then on the internet.
- Not built: SSO (the chart's OIDC values beside the `authType: mixed` and hostname Lite already sets), your
  own certificate, an internal CA, and Postgres and the object store outside the box. LangChain's docs call
  a single RustFS on one volume fit for proof and test, not production ([Configure blob
  storage](https://docs.langchain.com/langsmith/self-host-blob-storage)); LangSmith already reaches an
  external Postgres and S3 endpoint, so on a cluster a managed database and bucket a tenant is the first
  production step.

## A cluster

<img alt="One Lite, two shapes. Left, a box: one Lite, one machine, cloud = baremetal, aws or azure, make up in box/: three machines (your server, a VM on a laptop, an EC2 or Azure VM with a data disk of its own), each with k3s on one node, the Lite's namespace (LangSmith, SmithDB), its data namespace (Postgres, Redis, RustFS), its observe namespace (Prometheus, Grafana) and its own data disk; the laptop keeps a folder of settings and state a box, and ssh carries the bundle. Nothing is shared. Right, a cluster: many Lites, each a tenant, cloud = aws, azure, gcp or existing, make up in cluster/: EKS, AKS, GKE or a cluster you run, each tenant behind a Traefik of its own, with its own load balancer, domain and certificate; each tenant has its namespace and its data namespace on a Retain class, and each tenant's namespaces refuse every other tenant; tenant a and tenant b each on a node of its own, the rest on shared nodes, a node pool a tenant labelled and tainted for it alone. Not built: one Prometheus and Grafana for every tenant. Shared: the API server, etcd, the network and the administrators." src="diagrams/two-shapes.png">

A box is one Lite on one machine. A cluster is many Lites on one Kubernetes cluster, each a **tenant**:
its own namespaces, data, credentials and domain, managed together. Both are the same Lite (`install/`),
which knows nothing of the shape it runs in: the shape gives it a platform (its storage classes, its
ingress, the machine its pods are fitted to, the nodes they are held to), and installs what it returns.

| | Box (`box/`) | Cluster (`cluster/`) |
|:--|:--|:--|
| Kubernetes | k3s, installed on the machine over ssh | the cluster's own: EKS (`cloud = aws`), AKS (`azure`), GKE (`gcp`), or one you run (`existing`); the minor k3s runs on a box (`cluster_kubernetes`), GKE on its Stable channel |
| Where it comes from | your machine; `box/aws`, `box/azure` or `box/gcp`, each a Terraform of its own, applied first | `cluster/aws`, `cluster/azure` or `cluster/gcp`, each a Terraform of its own, applied first; or your kubeconfig |
| How releases go on | k3s's helm-controller, from a bundle sent over ssh | Helm, from the laptop through the cluster's API: per tenant its objects (namespaces, network policies, Secrets), its stores, LangSmith (`cluster/tenant`) |
| Ingress | k3s's Traefik on the box | a Traefik a tenant, in its own `<namespace>-ingress`, behind its own load balancer, with its own Let's Encrypt certificate (`cluster/tenant`); on `existing`, the cluster's own controller if `ingress_class` names it |
| Storage | k3s's local-path on the data disk, with Retain for the stores | the box's disk on its cloud, a Retain class a size Lite makes from the cluster's CSI driver (`lite-retain-<size>`, XFS), or yours on `existing` |
| Isolation | a machine of its own | namespaces, network policies and credentials; and with `nodes = "dedicated"` nodes of its own |
| Backups | the data disk's daily snapshots (AWS DLM, Azure Backup) | each cloud's own: AWS Backup for EKS, Azure Backup for AKS, Backup for GKE, daily, a tenant restored alone; on `existing`, the cluster's |
| Observability | Prometheus, Grafana and the health dashboard on the box | none: the cluster's own monitoring (below) |

<img alt="A cluster. Left, make up in cluster/, five steps: 1 say what the cluster needs, a node pool a dedicated tenant, read before the cluster exists; 2 make the cluster, EKS, AKS or GKE, each a Terraform of its own (cluster/aws, azure, gcp), or yours; 3 storage, Retain classes a size from its CSI driver, the box's disk at the size's IOPS; 4 each tenant with Helm, its objects (namespaces, policies, Secrets), its stores, LangSmith, its Traefik; 5 point each domain at its ingress, an A record a tenant to its own load balancer, Let's Encrypt issues its certificate. On aws, azure and gcp the first make up asks once, makes the cluster in 15 to 25 minutes, then plans and installs every tenant. Right, a tenant on nodes of its own: separated, its node of its size's machine, labelled and tainted for it alone, every Deployment, Job and store pinned there from the first install, its namespaces, Secrets, volumes, its ingress and load balancer, its domain and certificate; shared, the API server and etcd, the network where the network policies are the wall, the administrators and the upgrades. AKS allows 100 node pools a cluster and EKS 30 node groups by default; past them, another cluster." src="diagrams/cluster.png">

**What a tenant on nodes of its own separates, and what it shares.** With `nodes = "dedicated"` a tenant
gets a node pool of one node of its size's machine (on `existing`, the node you name), labelled and tainted
`langsmith-lite/tenant=<name>`; every Deployment and Job of LangSmith and SmithDB, and every store,
carries that selector and toleration from the first install, since a local volume binds to the node its pod
first lands on. No other tenant's pod can schedule there. Separated: CPU, memory, the kernel and local
disk; and on every tenant, dedicated or shared, its ingress: a Traefik of its own in `<namespace>-ingress`,
which watches only its namespace, behind its own load balancer, with its own certificate. Shared: the API server and etcd (every tenant's Secrets, encrypted at rest), the cluster network
(network policies are the wall: each tenant's namespaces admit its own ingress namespace and their own, and
nothing else; EKS's VPC CNI, AKS's Cilium and GKE's Dataplane V2 enforce them, set in each `cluster/<cloud>`), the
cluster's administrators, license key, upgrades, and one Terraform state file
that holds all tenants' generated credentials. Helm keeps each tenant's objects release history in
that tenant's application namespace. Kubernetes administrators can read the release Secrets, and
anyone with state access can read the credentials. Tenants on shared nodes are held apart by the
same policies and credentials, not by the machine.

**The limits a cluster meets.** AKS allows 100 node pools a cluster (1,000 nodes a pool), so at most 98
dedicated tenants beside the system and shared pools; EKS allows 30 managed node groups by default, a quota
that can be raised, and there each shared node is a group of its own. Both are checked at plan time (`cluster/azure`, `cluster/aws`); GKE has no such limit at this scale. Past them, more
clusters: each cluster is one folder of settings and state, so a provider running hundreds of tenants runs
several, all from the same pins. A dedicated tenant costs about what a box of its size does (one node of the
same machine, the same disk type; on AWS more, since io2 bills each of its volumes' IOPS where a box has one
disk), so what a cluster buys over boxes is operating them together, not a lower price.

**What a system driving many needs, Lite gives.** Every object carries its Lite's name
(`langsmith-lite/instance=<name>`), for any Prometheus to label its series by, and every output is data keyed
the same for every tenant (`tenants`, `plans`, `values`); a box or a cluster is one folder whose state is a
local file beside its settings (`box/backend.tf`, `cluster/versions.tf`). `YES=1 make up` skips
ordinary prompts, not the name a change that would lose data asks for. Each install keeps its exact
resolved chart versions until you opt in to an upgrade, so you can upgrade
one install before the rest ([OPERATE.md, Changing and upgrading it](OPERATE.md#changing-and-upgrading-it)).

**Not built.** Observability on a cluster: no Prometheus or Grafana, per tenant or shared; the cluster's
own monitoring scrapes the tenants' pods ([OPERATE.md, Watching it](OPERATE.md#watching-it)).

## Beside the other modules

The cloud modules build a production platform from managed services; the bare-metal module runs
LangSmith on a cluster you have; Lite puts LangSmith's tracing on one machine.

| | Cloud modules (AWS, GCP, Azure) | Bare-metal module | Lite |
|:--|:--|:--|:--|
| Kubernetes | EKS, GKE, AKS, made by the module | an existing cluster | k3s, installed by Lite |
| Nodes | node groups that scale; Karpenter pools for SmithDB on AWS | the cluster's | one: the machine |
| Postgres | RDS, Cloud SQL, Azure Database | two in-cluster (LangSmith's, the metastore) | one in-cluster, both databases |
| Redis | ElastiCache, Memorystore, Azure Managed Redis | in-cluster | in-cluster, limit from the rate |
| Object storage | S3, GCS, Azure Blob | in-cluster RustFS | in-cluster RustFS, volume from the traffic kept |
| Trace store | ClickHouse during the move to SmithDB; SmithDB as separate pods | SmithDB's separate pods | SmithDB as one pod, no ClickHouse |
| Chart line (2026-11-25) | `~0.17.0` | `~0.17.0` | `~0.18.0` |
| Products | tracing plus what each enables | the same, by input | tracing only |
| Ingress | ALB with ACM (AWS); Envoy Gateway (GCP) | Envoy Gateway, MetalLB | Traefik: ssh, self-signed, Let's Encrypt or a tunnel |
| Secrets | SSM with External Secrets, Secret Manager, Key Vault | Kubernetes Secrets from Terraform | the same, encrypted in k3s's datastore |
| Install | `make apply`, then `make deploy` (Helm from the laptop) | the same | `make up`; the box installs itself |
| Observability, Mission Control | not installed | not installed | installed |

Every cloud module's `production` sizing runs autoscalers that Lite replaces with one pod sized for a
named load:

| Pod | `production` | Lite |
|:--|:--|:--|
| platform-backend, frontend | HPA, 2 to 10 | one, sized for the rate or the readers |
| backend | HPA, 3 to 10 | one, sized for the readers |
| ingest-queue, queue | KEDA, 3 to 10 | one, sized for the rate |
| playground, ace-backend | HPA, 1 to 5 | playground none; ace-backend one with `code_evaluators` |
| SmithDB | query, ingestion and compaction pods at a chart tier, each with an HPA | one pod, below the chart's smallest tier |

There is no second node to scale onto, and an autoscaler on one box only takes memory from the stores.

What Lite gives up: availability (one machine is one failure domain), the managed stores' backups and
point-in-time recovery, elasticity (a spike past the rating waits in Redis, until the run expiry fills
it), and every product beyond tracing. A rate past `xl`'s rating, a retention the disk cannot hold, a need
for availability, or any product beyond tracing is a cloud module's job, or the bare-metal module's
on a cluster. A Lite box's data does not move to them in place: that is a new install, with an export
of what must be kept.
