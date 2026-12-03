# Operating Lite

> **Status:** current · **Last verified:** 2026-12-02

The runbook for every shape and cloud: what each needs, what it makes, what it costs and how it comes
down, then how to reach, prove, watch, change and keep an install, and what to do when one stops. Every
command is a `make` target run from your laptop: a box's in `box/`, a cluster's in `cluster/`, the module's
own (`check`, `render`, `pins`, `report`) in `modules/lite`. Each prints one line a step ending `ok` or
`FAILED` and then the next command; a step's output goes to `build/logs/` and is shown only when it fails.

## On your laptop

| Tool | Version | For |
|:--|:--|:--|
| `terraform` | 1.11 or later | every plan and apply |
| `helm` | 3.12 or later | resolving chart versions; a cluster's releases |
| `kubectl` | 1.28 or later | `status`, `access`, `verify` and `soak` |
| `python3`, `uv` | 3.9, 0.13.4 or later | the settings questions, the plan summary, the load test |
| `ssh`, `curl`, `tar`, `lsof` | any | reaching a box and sending it the bundle |
| `aws`, `az`, `gcloud` | any | a box on AWS, Azure or Google Cloud: its host key from the console; on Azure, its VM size's quota |

Each verb checks for what it uses. `make plan` also needs the network: it resolves each chart line to an
exact version against the live Helm repositories.

**Secrets stay on the laptop.** The license key from your LangChain account team is asked once and kept
beside the install's settings, mode 600: `box/installs/<name>/.secrets.env` or `cluster/.secrets.env`
(`make secrets` changes it). Terraform generates every other credential and keeps it in its state:
`box/terraform.tfstate.d/<name>/` or `cluster/terraform.tfstate`. Back that state up with the data: without
it the stores' passwords are gone.

## A box

```bash
cd modules/lite/box
make use NAME=acme   # select an install, making box/installs/acme/ the first time; alone, list them
make preflight       # can the machine be the box? read-only, no root
make up              # asks what is missing, shows the plan and the cost, asks once, installs
make access          # every login, and the tunnels to the UIs
make verify          # ten traces in and back out
```

Each install keeps its settings in `box/installs/<name>/` and its Terraform state in a workspace of the
same name, so boxes on bare metal, AWS, Azure and Google Cloud live side by side. `NAME=<name>` on any one command acts
on that install alone. Settings come from the install's `terraform.tfvars`, from `make up`'s questions,
or from the command line (`make up size=m`); every one is in `box/variables.tf` and
`install/variables.tf`, and `terraform.tfvars.example` explains each. `YES=1` skips ordinary prompts
and fails on missing settings; destructive changes still require name confirmation.

`make up` sends one bundle over ssh and runs it as root, with sudo asked once: the checks again, the data
disk, k3s at the pinned version, then each release in order through k3s's own helm-controller, the
stores first. A second `make up` changes only what differs.

| | Bare metal (`cloud = "baremetal"`) | AWS (`aws`) | Azure (`azure`) | Google Cloud (`gcp`) |
|:--|:--|:--|:--|:--|
| **Needs** | a Linux machine your laptop reaches by ssh key, as a user with sudo | credentials allowed `box/aws/iam-policy-*.json` ([PERMISSIONS.md](PERMISSIONS.md#aws)); AWS's default snapshot role in the account (below) | `az login` with Contributor; Owner or User Access Administrator for the snapshots (below) | `gcloud auth application-default login` with [`box/gcp/role.yaml`](box/gcp/role.yaml) ([PERMISSIONS.md](PERMISSIONS.md#google-cloud)) on `project` |
| **Makes** | nothing: k3s and the install on your machine | its own network (10.200.0.0/24, or `subnet_id`), an `r7i` instance with Ubuntu 24.04, a fixed address, a security group, a login key | one resource group: its own network (or `subnet_id`), an `Esv5` VM with Ubuntu 24.04, a fixed address, a security group, a login key | its own network (10.200.0.0/24, or `subnet_id`), an `n4-highmem` instance with Ubuntu 24.04 and no service account, a fixed address, firewall rules, a login key |
| **Data disk** | `data_path`, or the system disk | encrypted io2, XFS, sized by the plan | Premium SSD v2 at LUN 0, in `azure_zone` (1) with the VM, XFS, sized by the plan | Hyperdisk Balanced at the size's IOPS and MiB/s, in `gcp_zone` (the first that offers the machine) with the instance, XFS, sized by the plan |
| **Backups** | yours | a daily snapshot at 03:00 UTC, kept `backup_snapshot_days` (7) | Azure Backup, daily at 03:00 UTC, kept `backup_snapshot_days` (7) | a snapshot schedule, daily at 03:00 UTC, kept `backup_snapshot_days` (7) in the region |
| **ssh user** | `ssh_user` | `ubuntu` | `azureuser` | `ubuntu` |
| **Asked** | `ssh_host`, `ssh_user` | `region` (us-east-1), `admin_cidrs` | `region` (eastus), `admin_cidrs` | `project`, `region` (us-central1), `admin_cidrs` |
| **Costs** | what the machine costs you | [SIZING.md, The cost](SIZING.md#the-cost): $439 to $4,984 a month | the same: $208 to $3,560 a month | the same: $282 to $5,079 a month |
| **`make down`** | runs k3s's uninstaller if Lite installed it; removes every volume, the bundle and the kubeconfig | destroys the install, the instance, its disks, its network and its snapshot policy; keeps the snapshots taken and prints how to delete them | destroys the resource group unless backup soft delete blocks removal | destroys the install, the instance, its disks, its network and its snapshot schedule; keeps the snapshots taken and prints how to delete them |

On AWS, Azure and Google Cloud the machine is a Terraform of its own (`box/aws`, `box/azure`, `box/gcp`), planned and applied
before the install's, and its login key is written to `box/installs/<name>/login_key` (mode 600), so no
key is asked for. `admin_cidrs` are the addresses allowed ssh, never the whole internet; `access_cidrs`
those allowed on port 443 when LangSmith is served on the machine's address. With `access = "dns"`, port
80 is public for Let's Encrypt's HTTP-01 challenge; port 443 stays restricted to `access_cidrs`.

### A box on bare metal

`make preflight` checks the machine over ssh, read-only and without root, and `make up` runs the same
checks first:

| Check | Needed | Otherwise |
|:--|:--|:--|
| Linux, amd64 or arm64, systemd | k3s runs as a systemd service | FAIL |
| cgroup v2 with cpu and memory | pod limits are enforced | FAIL without the controllers; a warning on v1 |
| vCPUs, memory, disks | the size's machine, less a tenth of memory and disk | FAIL: set `machine` to what it is, or pick a size it holds |
| the data disk | with `data_path`, mounted, of `machine.data_disk_gi` | FAIL |
| k3s | none, or one Lite installed | FAIL on another cluster's agent, or a server Lite did not install |
| ports | 6443 and 10250 free; 80 and 443 for `ip` and `dns` | FAIL |
| firewalld or ufw | off, or allowing 10.42.0.0/16 and 10.43.0.0/16 | a warning; FAIL with ufw on and no such rule |
| Docker | not needed | a warning: its FORWARD DROP can block pod traffic |
| the internet | k3s's release, the Helm repositories, the image registries, GitHub | FAIL: a proxy or an air gap is not supported |

Ubuntu 22.04 and 24.04, Debian 12 and 13, and Arch; on RHEL, Rocky, Alma or Fedora with SELinux
enforcing, k3s also needs `k3s-selinux`. On a Mac or Windows
laptop the box is a Linux VM (Lima, OrbStack, UTM, Hyper-V). With `ssh_host_key` set, even the first ssh
checks the machine's key; otherwise it is trusted on first use and refused if it changes.

### A box on AWS

The identity's least privilege, the snapshot role an administrator makes once, and how to create them:
[PERMISSIONS.md, AWS](PERMISSIONS.md#aws).

The instance makes its own ssh host key at first boot; `make up` reads the public key from its console
output with the `aws` CLI (`ec2:GetConsoleOutput`, on its tagged instance only) and checks it from the first
ssh. No private host key is in Terraform's state or the user data, where `ec2:Describe*`, which read-only
roles hold, would reach it. A box made before this keeps the key it booted with, already pinned.

### A box on Azure

`az login`, or a service principal's `ARM_*` environment, with the custom role in
[`box/azure/role.json`](box/azure/role.json) assigned with its condition ([PERMISSIONS.md,
Azure](PERMISSIONS.md#azure)). `azure_backup_soft_delete` defaults to `Off`; use `On` or `AlwaysOn` if your
subscription's policies require it. Soft-deleted backups can block the resource group's removal until their
retention ends, and `AlwaysOn` cannot be reversed.

The data disk is Premium SSD v2, which attaches only to a VM in its zone, so the VM and the disk are made in
`azure_zone` (1). Before a plan makes the VM, `make up` reads with `az` whether the size is offered in that
zone and whether the subscription's quota for its family and the region holds its vCPUs, and stops with what
to change if not: a new subscription often has none of E-series v5's. With another `instance_type`, set
`hourly_usd`, or the plan says the machine is unpriced.

### A box on Google Cloud

`gcloud auth application-default login`, or `GOOGLE_APPLICATION_CREDENTIALS` naming a service account's
key, with [`box/gcp/role.yaml`](box/gcp/role.yaml) on `project` ([PERMISSIONS.md](PERMISSIONS.md#google-cloud)):
the instance, its disks, the network, the firewall rules, the address and the snapshot schedule, and the
instance's serial console. The Compute Engine API must be on in the project. The
provider reads no gcloud configuration, so `project` is always said, never taken from `gcloud config`.

The instance runs with no service account: nothing on the box calls a Google API. Its login key is the one
`make up` made, given in the instance's `ssh-keys` metadata with the project's own keys and OS Login turned
off for it; an organization policy that requires OS Login (`constraints/compute.requireOsLogin`) refuses the
instance. The instance makes its own ssh host key at first boot (cloud-init; Ubuntu's image keeps Google's
guest agent from replacing it), and its boot script writes the public half to the serial port: cloud-init's
own printout there was cut off by the login prompt on a new instance. `make up` reads it through Compute
Engine's API (`compute.instances.getSerialPortOutput`), with the application default credentials Terraform
uses and `gcloud` only to print their token, and checks it from the first ssh. No private host key is in
Terraform's state or the instance's metadata. The pods are also kept from the metadata server's API
(169.254.169.254, every TCP port but 53), dropped before k3s's own rules; its DNS stays open, since the same
address is the VM's resolver and CoreDNS forwards to it.

The machine is N4, whose high-memory types are Lite's sizes, and both its disks are Hyperdisk Balanced, the only
disk N4 takes: the data disk's IOPS and MiB/s are provisioned from the size's rating as io2's and Premium SSD
v2's are, and the system disk's are the free 3,000 and 140. Both are zonal, in `gcp_zone` with the instance:
unset, the region's first zone, by name, that offers the machine type, kept once the box is made, so a zone
that later stops offering it never moves the box and its disk. The plan's cost uses us-central1's list prices;
elsewhere, or with another `instance_type`, set `hourly_usd`.

The snapshot schedule keeps its snapshots when the disk is deleted, so `make down` leaves the last copy of
the data and prints the `gcloud` commands to list and delete it. `subnet_id` takes a subnetwork's id
(`projects/<project>/regions/<region>/subnetworks/<name>`) in the box's region; the firewall rules are made in
its network, reaching only the instance's network tag.

## A cluster

Many Lites on one Kubernetes cluster, each a tenant with its own namespaces, data, credentials and domain
([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)). The settings are `cluster/terraform.tfvars`,
written from `cluster/terraform.tfvars.example`: `cloud`, `admin_cidrs` (who may reach the API server),
`acme_email` (Let's Encrypt), and `tenants`, each a Lite's settings plus `domain` and `nodes`
(`dedicated` for a node of its size's machine, `shared` for the shared pool).

```bash
cd modules/lite/cluster
make up                    # the cluster first (15 to 25 minutes), then every tenant with its own ingress
make access                # each tenant's login and URL, and the address its domain must point at
make verify TENANT=acme    # traces into one tenant and back, through its own domain
make soak TENANT=acme      # its rated load, through its own domain
make status                # the node pools, and each tenant's pods
```

| | EKS (`cloud = "aws"`) | AKS (`azure`) | GKE (`gcp`) | Yours (`existing`) |
|:--|:--|:--|:--|:--|
| **Needs** | the EKS policy ([PERMISSIONS.md](PERMISSIONS.md#aws)); AWS Backup opted in to EKS in the Region; the `aws` CLI | `az login` with the AKS role ([PERMISSIONS.md](PERMISSIONS.md#azure)) | `gcloud auth application-default login` and `gcloud auth login`; Compute, Kubernetes Engine and Backup for GKE APIs on; `gke-gcloud-auth-plugin`; `project` | `kubeconfig`, `kube_context`, each dedicated tenant's `node`; `existing_cloud` for Lite's classes, or a Retain `storage_class` and a `scratch_storage_class` |
| **Makes** | a VPC across three zones, one NAT gateway, flow logs; EKS with the VPC CNI enforcing network policy, audit logs, the EBS CSI driver | one resource group; AKS with Azure CNI overlay, Cilium enforcing network policy, and Kubernetes audit logs | a VPC with Cloud NAT and private nodes; GKE on the Stable channel, Dataplane V2 enforcing network policy, every node in the region's first zone | each tenant with its own Traefik, or behind your controller with `ingress_class`; it labels and taints each dedicated node |
| **System pool** | 2 `m7i.xlarge` | 2 to 3 `Standard_D4s_v5` | 2 to 3 `n4-standard-4` | yours |
| **Dedicated tenant** | a node group of one, the size's `r7i` | a pool of one, the size's `Esv5` | a pool of one, the size's `n4-highmem` | the node you name |
| **Shared pool** | fixed one-node `r7i.4xlarge` groups, as many as the requests fill | `Standard_E16s_v5`, autoscaled from what the requests fill to one more | `n4-highmem-16`, the same | yours |
| **Storage** | io2 at each size's IOPS, XFS, Retain, a class a size | Premium SSD v2 at each size's IOPS and MB/s, no caching, XFS, Retain, a class a size, the tenants' pools in `azure_zone` (1) | Hyperdisk Balanced at each size's IOPS and MiB/s, XFS, Retain, a class a size, every pool N4 | your classes |
| **Point each domain at** | its own ingress's load balancer name (CNAME) | its own ingress's address (A) | its own ingress's address (A) | its own ingress's load balancer, or your controller's with `ingress_class` |
| **Backups** | AWS Backup for EKS: the cluster and every claim's volume daily at 03:00 UTC, kept `backup_snapshot_days` (7); a tenant restores alone | Azure Backup for AKS: a backup a tenant of its namespaces and their disks, daily at 03:00 UTC, kept the same | Backup for GKE: a plan a tenant of its namespaces and their volumes, the same | yours: the cluster's backup service, or Velero with `--include-namespaces` |
| **Limit checked at plan** | 30 node groups (a raisable quota) | 100 node pools | none | none |
| **Left after `make down`** | Retain volumes, tagged with the cluster's name: `aws ec2 describe-volumes --filters Name=tag:langsmith-lite,Values=<name> Name=status,Values=available`; the backup vault `<name>-tenants`, until its backups expire | Retain disks: `az disk list --query "[?tags.\"langsmith-lite\"=='<name>' && diskState=='Unattached']"`; the backups go with the resource group, as a box's | Retain disks: `gcloud compute disks list --filter="labels.langsmith-lite=<name> AND -users:*"`; each tenant's backup plan and its backups, until they expire | Retain volumes and nothing else |

Each cloud's cluster is a Terraform of its own (`cluster/aws`, `cluster/azure`, `cluster/gcp`) applied
before the tenants, and its kubeconfig goes to `build/<name>.kubeconfig` (mode 600). vCPU quotas are not checked.
Each cloud's least privilege for the identity that runs it: [PERMISSIONS.md](PERMISSIONS.md). A cluster costs each node at its
machine's price ([SIZING.md, The cost](SIZING.md#the-cost)), the system pool, the control plane, NAT, the
load balancer and the tenants' disks; `make plan` prints no total for it. `make down TENANT=acme` removes
one tenant (take it out of `tenants` and `make up` to drop its node pool); `make down` removes every
tenant, the ingress, then the cluster.

**A cluster made by an earlier layout** does not take this one in place: each tenant's objects release
moved out of the shared `lite-tenants` namespace, each size's storage class was renamed (`lite-retain-<size>`),
which a store's StatefulSet refuses to change, and each tenant has its own Traefik and load balancer, so every
domain moves to a new address and asks Let's Encrypt again. On GKE every pool moves from N2 to N4, which
attaches no Persistent Disk, so a tenant's existing volumes would be kept but could attach to no node. `make up` stops on a cluster that still has
`lite-tenants`. Do not delete that namespace or uninstall its old release to get past it: the release owns
tenant resources. Back up each tenant and restore it into a fresh cluster; there is no in-place migration.

Each EKS tenant and shared node group stays in one private subnet so its EBS volumes can reattach
to replacement nodes in the same zone. Moving an existing group to a different subnet can replace
the group and strand its volumes. Check existing PV zones before moving an EKS group or shrinking
the shared pool.

AKS sends `kube-audit` to the `AKSAudit` table in a 30-day, pay-as-you-go Log Analytics workspace. The generated AKS kubeconfig still holds a static
admin credential, also stored in Terraform state. Restrict access to both files.

**Each tenant's ingress is its own.** A Traefik in `<namespace>-ingress` routes only that tenant's namespace,
with RBAC held to its namespaces, behind a load balancer of its own and with its own Let's Encrypt account
and certificate, on the tenant's own node when it has one: one tenant's internet-facing pod, certificates and
routes share nothing with another's. Each costs a load balancer.

**On your own cluster** Lite installs only the tenants. Two settings bring what it would make on a cluster of
its own: `existing_cloud` (`aws`, `azure` or `gcp`) makes each size's storage classes, the box's disk, on that
cloud's CSI driver, with the account's tags; `ingress_class` with `ingress_namespace` (and
`ingress_annotations`, such as a cert-manager issuer) routes the tenants through your own ingress controller
instead of a Traefik each. Backups are your cluster's. Lite checks nothing the cluster must have: confirm nodes
that take the box's disk where `existing_cloud` is set (on Azure, tenant nodes in one zone for Premium SSD v2;
on Google Cloud, a machine series that takes Hyperdisk Balanced, such as N4), a CNI that enforces network policy (without it tenants are not kept apart on the network), a load balancer service
and port 80 open to the internet for each tenant's Traefik and its Let's Encrypt challenge, and the right to
make namespaces and node labels and taints. The operator also needs to list namespaces for the legacy-layout
check.

## Reaching it

A box's `access` says how LangSmith is reached. `make access` prints every login and holds one ssh
session open that forwards what is not public: it says the tunnels are open once each listens on the box, and
opens the session again if it drops after it was up.

| `access` | LangSmith at | Before `make up` |
|:--|:--|:--|
| `localhost` (default) | http://localhost:8080, while `make access` runs | nothing |
| `ip` | `https://<address>`, a self-signed certificate | `access_cidrs` on AWS, Azure and Google Cloud |
| `dns` | `https://<domain>`, Let's Encrypt | an A record for `domain` at the box's address (on AWS, Azure and Google Cloud, after the first apply prints it), and port 80 open to the internet |
| `tunnel` | `https://<domain>` through a Cloudflare Tunnel | a tunnel with `domain` as its public hostname and `http://traefik.kube-system.svc.cluster.local:80` as its service; its token, which `make up` asks for |

Grafana (http://localhost:3000) and Mission Control (http://localhost:3001) are reached only through
`make access`, with `admin` and a generated password; size `xs` runs neither. On the box's address
listen ssh (22), k3s's API (6443, client certificates), the kubelet (10250, authenticated), flannel's
overlay (8472/udp, which the AWS, Azure and Google Cloud rules close), and Traefik on 80 and 443 for `ip` and `dns`. A
cluster's tenant is always `https://<domain>`.

**Sending traces.** Set `LANGSMITH_ENDPOINT` to LangSmith's address with `/api/v1`, `LANGSMITH_API_KEY` to
a key made in LangSmith (Settings, API Keys), and `LANGSMITH_TRACING=true`. Reading traces back from
SmithDB needs the SDK's newer query methods: Python `langsmith` 0.10.15 or TypeScript 0.8.9 and later
([the SmithDB SDK migration](https://docs.langchain.com/langsmith/smithdb-sdk-migration)).

**Single sign-on** is ready but not configured: an install runs `authType: mixed` and sets its hostname.
Use `dns` or `tunnel`, since SSO needs HTTPS on a stable name; log in once as the first admin and give
that email an account in your identity provider; register
`https://<domain>/api/v1/oauth/custom-oidc/callback`; then turn on the chart's [OIDC
SSO](https://docs.langchain.com/langsmith/self-host-sso). It is one-way, so keep a [recovery admin
login](https://docs.langchain.com/langsmith/self-host-sso-recovery). With `tunnel`, put Cloudflare Access
in front of the hostname, because LangSmith's login is then on the internet.

## Proving it works

<img alt="Four questions, each a command. make verify, about 2 minutes: do traces flow; ten traces followed through four hops, accepted, drained from Redis, flushed by SmithDB, readable by a query. make soak, 17 minutes: does it hold its rated load; a 2-minute ramp, then the rating with its readers for 15 minutes, every target judged. make rated, about five hours a size: does each size hold its rating; the rating for 150 minutes, 1.5 times it for 30, then the rating for 90 with ingest stopped for 60. make ceiling, two to four hours a size: where each size stops; 10-minute steps of 1 to 4 times the rating until one does not hold, then the highest for 150 minutes, in an application's traffic." src="diagrams/proving.png">

| Command | Answers | Where |
|:--|:--|:--|
| `make verify` | Do traces flow? Ten traces followed hop by hop: accepted, Redis drained, SmithDB flushed, readable. Where they stop, that workload's last log lines | box; cluster with `TENANT=` |
| `make soak` | Does it hold its rated load, with readers? `RATE=` sets another rate in runs/s, `DURATION=` the seconds (900) | box; cluster with `TENANT=` |
| `STEP=1 make soak` | What does it hold? 0.5, 1, 1.5, 2, 3 and 4 times the rating, until a step does not | box |
| `make rated`, `make ceiling` | An experiment: does each size hold its rating for hours; where does each stop ([EVIDENCE.md, The experiments](EVIDENCE.md#the-experiments)) | box: on bare metal every size, each held to its machine; on AWS, Azure or Google Cloud the installed size |

A run holds when the load test's judge says so ([its
README](../../utils/langsmith-load-test/README.md#does-it-work-and-what-does-it-hold)). Each logs in as the
first admin, makes an API key and revokes it after, and on a box reaches Kubernetes and LangSmith through
ssh. An experiment deletes the box's data for each size, so it asks for the install's name (or takes
`CONFIRM=<name>`); stopped part way, it continues where it stopped, and `NEW=1` starts again.

## Watching it

A box runs its own Prometheus, Grafana and Mission Control (not at `xs`). Grafana's "LangSmith Lite"
folder holds two dashboards, with Node Exporter, Redis and PostgreSQL beside them:

| Dashboard | Read it for |
|:--|:--|
| LangSmith Lite health | whether anything is wrong: one tile a signal, green, orange (early) or red (an alert fires), across ingestion, writes and queries, compaction, stores and pods, capacity |
| LangSmith Self-Hosted, the chart's own ([observability bundle](https://docs.langchain.com/langsmith/self-host-observability-dashboards)) | why: every SmithDB and LangSmith metric in depth |

Every health signal is one Grafana alert rule from one list, [`install/health.yaml`](install/health.yaml):
LangSmith's [recommended SmithDB alerts](https://docs.langchain.com/langsmith/self-host-smithdb-alerts)
and the bounds the plan sized (each disk, each pod's memory). Alerts go nowhere until you add a contact
point in Grafana (email, Slack, a pager). SmithDB's panics are in its logs, which Lite does not collect.
`make status` is the shell's view; Mission Control gives a health view and a diagnostics bundle for a
support case.

A cluster runs no observability of its own. Watch it with the cluster's monitoring (Amazon Managed
Service for Prometheus, Azure Monitor's managed Prometheus, Google Cloud Managed Service for Prometheus,
or your own), which scrapes each tenant's pods by the chart's annotations; `install/health.yaml` is the
list of signals and levels to alert on.

## Changing and upgrading it

Change a setting in the install's `terraform.tfvars` or on the command line, then `make up`: it shows the
plan, asks, and reinstalls only the releases whose values changed. On AWS, Azure and Google Cloud the data disk grows
and never shrinks, and the plan refuses a size whose volumes it cannot hold.

An install keeps the exact chart versions it last applied, so changing a setting never upgrades a chart.
`make plan UPGRADE=1` previews the newest version inside each pinned line, and `make up UPGRADE=1` applies
it; a preview changes nothing. `make pins`, in `modules/lite`, shows what each line resolves to. To move to
another line, edit [`install/pins.yaml`](install/pins.yaml), read the chart's changelog, run `make render`
in `modules/lite`, then `make up UPGRADE=1`: until then, a plan stops and names the line the install does
not run.
Each changed release is upgraded, the stores first, and its migrations run as Jobs before the new pods.
Migrations do not reverse, so take a snapshot first and go one line at a time. With many installs,
upgrade one, watch its health dashboard, then the rest.

Every plan lists each deletion and replacement by Terraform address. If one removes or replaces what holds
data or its credentials (a VM, a data disk, an AWS subnet, a cluster, a node group or pool, a tenant's
namespace or Helm release, or a generated password), `make up` also requires the install or cluster name to
be typed, or `CONFIRM=<name>`. `YES=1` does not bypass that check. Taking a tenant out of `tenants` is such a
change.

`FRESH=1 make up` empties a box and installs it again on the same k3s: its releases, namespaces and
volumes go, k3s and its images stay. It asks for the install's name, or takes `CONFIRM=<name>`. It keeps
the data disk's filesystem; a disk formatted before Lite moved to XFS needs `make down` and `make up`.

## Keeping its data

| What | Where | Copy |
|:--|:--|:--|
| traces, payloads, SmithDB's segments; users, projects, the metastore | the box's data disk; a tenant's Retain volumes | a box on AWS, Azure or Google Cloud: its daily snapshots; a tenant on EKS, AKS or GKE: its daily backup (above); elsewhere a disk snapshot, or `pg_dumpall` in the Postgres pod and any S3 client through a port-forward |
| every credential | Terraform's state on the laptop | beside the backups |
| the license key | `.secrets.env` on the laptop | where licenses live |

A tenant restores through its cloud's backup service, into its own namespaces: AWS Backup's namespace restore
(up to five a job), Azure Backup for AKS's restore of the tenant's backup instance, or a Backup for GKE
restore plan naming its namespaces.

A snapshot is crash-consistent: it captures what a power cut would leave, which Postgres and SmithDB
can recover from. A cloud plan can replace both the VM and the data disk. Even if the disk survives,
a new k3s instance starts with empty stores until you restore the old volume folders. Review the plan
and back up data before replacing a box. Lite has no automated restore command.

## When it stops

An install stops at the first step that fails, prints the end of its log, and keeps every step's log in
`/var/lib/langsmith-lite/logs/` on the box (root only); `make up` again continues it. On the box, as the
ssh user:

```bash
export KUBECONFIG=~/.kube/langsmith-lite.yaml                     # written at the end of an install
k3s kubectl -n kube-system get helmcharts                         # each release
k3s kubectl -n <name> get pods                                    # the install's namespace
sudo k3s kubectl -n kube-system logs job/helm-install-langsmith   # one release's install log
sudo journalctl -u k3s --since -30min
```

| Symptom | Usual cause |
|:--|:--|
| a pod `Pending` on "Insufficient cpu" or "memory" | the machine is smaller than the plan's `machine`, or a `resources` override outgrew it; `make plan` says which |
| `helm-install-<release>` failing on a value | the chart refused it; `make render` shows which, without a box |
| a pod `OOMKilled` | raise its memory with `resources`, citing what Grafana showed it use |
| lag climbing on a cloud disk while CPU and the disk look idle | object writes queued behind the disk's sync latency ([EVIDENCE.md, On a cloud disk](EVIDENCE.md#on-a-cloud-disk)); on AWS the box's disk is io2 for this |
| `data`: "the data disk is ext4, not XFS" | the disk was formatted before Lite moved to XFS, and Lite will not reformat a disk holding data: `make down`, then `make up` |
| ingest-queue's backlog growing while it uses little CPU | its workers all waiting on SmithDB's flush; raise `ingest_workers_per_cpu` before its CPU |
| RustFS killed for memory and restarting, SmithDB's writes failing | an image older than `install/pins.yaml` names: 1.0.1 kept its writes' memory until killed |
| Redis's memory climbing toward maxmemory | ingest is behind, or the load is past the rating for longer than the run expiry. Full, Redis refuses writes and ingest stops while every backlog reads 0 ([SIZING.md, Two ceilings](SIZING.md#two-ceilings)) |
| opening a trace slows to seconds with cores to spare, then recovers | small segments waiting for their merge ([EVIDENCE.md, SmithDB's merges](EVIDENCE.md#smithdbs-merges)); "Segments waiting" on the health dashboard shows the pile |
| a read answers 429, "Too many concurrent partitions" | a query that would scan more than 10,000 partitions, such as stats across many projects at once; ask per project, over a bounded time |
| ingest-queue at 0 replicas, nothing ingesting | an experiment stopped during its stall step; `kubectl -n <name> scale deploy/langsmith-ingest-queue --replicas=1` |
| no certificate with `dns`, or on a cluster | the record does not point at the box or load balancer, or port 80 is closed; Traefik's log says which |
| pods that cannot reach each other, with Docker on the box | Docker's FORWARD policy: allow 10.42.0.0/16, or stop Docker |
| `make down` on AWS timing out on the volume | a volume still being changed (gp3 to io2) is deleted slowly; when AWS shows it gone, `TF_WORKSPACE=<name> terraform -chdir=aws state rm aws_ebs_volume.data` in `box/`, then `make down` again |

