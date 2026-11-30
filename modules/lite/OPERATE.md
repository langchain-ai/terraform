# Operating Lite

> **Status:** current · **Last verified:** 2026-11-27 (installed, verified and soaked on an Arch-family server, every size twice; dashboards and alerts on Grafana 13.3.1 locally)

Choosing and checking a machine, reaching it, proving it works, watching it, changing it, keeping its
data, running a cluster, and what to do when a Lite stops. Every command is a `make` target run from your
laptop: a box's in `box/`, a cluster's in `cluster/`, and the module's own (`check`, `render`, `pins`,
`report`, `compare`) in `modules/lite`.

## The machine

Any Linux machine with systemd, amd64 or arm64, that your laptop can ssh to: a server, a VM in any
cloud, a VM on a laptop. Nothing is copied to it by hand: `make up` sends what it needs over ssh.

| `cloud` | The machine | Its data |
|:--|:--|:--|
| `baremetal` | `ssh_host` (an address, or an alias in `~/.ssh/config`) and `ssh_user` (one with sudo); `ssh_host_key`, its host public key, so even the first ssh checks it (unset, the first ssh trusts the key it is shown) | on the system disk, or `data_path`: a mounted disk of its own, with `machine.data_disk_gi` its size |
| `aws` | an EC2 instance of the size's type (`box/aws`), reached as `ubuntu` | a gp3 volume of its own, mounted at k3s's storage folder, kept when the instance is replaced, snapshotted daily |
| `azure` | a VM of the size's type (`box/azure`), reached as `azureuser`, in a resource group named for the install | a Premium SSD of its own at LUN 0, mounted at k3s's storage folder, kept when the VM is replaced, backed up daily by Azure Backup |

On `aws` and `azure` the machine is a Terraform of its own, `box/<cloud>`, which `make up` plans and
applies before the install's: Azure's provider signs in as soon as it is configured, so a machine in the
install's own Terraform would have made every plan, bare metal's too, need a cloud login. The install says
what it needs (its `host_request` output: the type, the disks, who may reach it); the machine's Terraform
makes it and hands back its address, ssh user, host key and the paths its data disk appears at. Both
states are kept beside each other (`box/terraform.tfstate`, `box/<cloud>/terraform.tfstate`), and both
hold secrets. The settings are the same for both: `region`, `subnet_id`, `instance_type`, `data_disk_gi`,
`backup_snapshot_days`, `hourly_usd`, `ssh_public_key` and `admin_cidrs`. Everything after the machine is
the same on all three. Many Lites on one Kubernetes cluster are a cluster's ([A cluster](#a-cluster)).

### AWS permissions

With `cloud = "aws"`, the credentials `make up` and `make down` run with need what
[`box/aws/iam-policy.json`](box/aws/iam-policy.json) grants, and no more:

| For | Allowed |
|:--|:--|
| the instance, its data volume, address, security group and key pair | creating each only with the `langsmith-lite` tag, and changing or deleting only what carries it; every `ec2:Describe*` |
| the daily snapshots | Data Lifecycle Manager's policy actions, and `ec2:DeleteSnapshot` on snapshots carrying the tag (each copies its volume's) for removing them after `make down` |
| the snapshot policy's role | IAM actions on roles named `*-snapshots` only, attaching only AWS's `AWSDataLifecycleManagerServiceRole` policy, passed to `dlm.amazonaws.com` only |

Attach it to the user or role that runs Lite:

```bash
aws iam create-policy --policy-name langsmith-lite --policy-document file://box/aws/iam-policy.json
aws iam attach-user-policy --user-name <user> --policy-arn arn:aws:iam::<account>:policy/langsmith-lite
```

Or in your own Terraform: `resource "aws_iam_policy" "langsmith_lite" { policy =
file("<path>/iam-policy.json") }`. To hold it to one region, add `"Condition": { "StringEquals": {
"aws:RequestedRegion": "us-east-1" } }` to each EC2 and DLM statement. The instance goes in the region's
default VPC, or the subnet `subnet_id` names, which must give it a public address. `make check` fails
when the AWS host makes a resource the policy has no statement for; the policy itself is first exercised
by the first AWS install.

Lite's Terraform tags everything it makes `langsmith-lite = <name>`, and the policy turns on that tag: these
credentials can stop, change or delete only what some Lite made, never another workload in the account, and
can tag only what they are creating (Corridor's review, PR 591). Any Lite's credentials can still reach any
other Lite's resources in the same account; give each its own account, or a policy with the tag's value.

### Azure permissions

With `cloud = "azure"`, `make up` and `make down` run as `az login`'s account (or `ARM_SUBSCRIPTION_ID`
and a service principal's environment), on the subscription it selects. It needs Contributor on that
subscription, or on a resource group the install's is not, to make the resource group, network, VM and
disks; and, with `backup_snapshot_days` above 0, the right to assign two roles to the backup vault
(Owner or User Access Administrator): Disk Backup Reader on the data disk and Disk Snapshot Contributor on
the resource group. Without that right, set `backup_snapshot_days = 0`. The VM goes in a network of its own
(10.200.0.0/24, outside k3s's ranges), or the subnet `subnet_id` names, which needs a route out.

On GCP, make a VM of the size's shape and use `baremetal` until its host lands. k3s needs
Linux, so on a Mac or Windows machine the box is a Linux VM (Lima, OrbStack, UTM, Hyper-V), for example
`limactl start --cpus 8 --memory 64 --disk 640 template://ubuntu-lts`.

`make preflight` checks the machine over ssh, read-only and without root; `make up` runs the same checks
on the box before it changes anything:

| Check | Needed | Otherwise |
|:--|:--|:--|
| Linux, amd64 or arm64, systemd | k3s runs as a systemd service | FAIL |
| cgroup v2 with cpu and memory | pod limits are enforced | FAIL without the controllers; warn on v1 |
| vCPUs, memory, disks | the plan's `machine`: every vCPU, and the memory and disks less a tenth for what the kernel and filesystem keep | FAIL: set `machine` to what it is, or a larger box |
| the data disk | on AWS the volume attached; with `data_path`, mounted and of `data_disk_gi` | FAIL |
| k3s | none, or one Lite installed | FAIL on an agent of another cluster, or a server Lite did not install |
| ports 6443, 10250; 80 and 443 for `ip` and `dns` | free | FAIL |
| firewalld or ufw | off, or allowing k3s's pod and service ranges (`ufw allow from 10.42.0.0/16 to any`, and `10.43.0.0/16`) | warn; with ufw on, the install reads its rules as root and FAILs without them |
| Docker | not needed; may run beside k3s | warn: its FORWARD DROP can block pod traffic |
| internet | k3s's release, the Helm repos, the image registries, GitHub | FAIL: a proxy or an air gap is not supported yet |
| sudo for the ssh user | to install and remove k3s only | asked once a command, so a password or a security key's touch works |

| System | Status |
|:--|:--|
| Ubuntu 22.04, 24.04 | written for; the AWS host's image is 24.04 |
| Debian 12, 13 | written for |
| Arch and Arch-based (Omarchy) | tested: `make up`, `make verify` and `make soak` passed (2026-11-25) |
| RHEL, Rocky, Alma, Fedora, Amazon Linux | untested; with SELinux enforcing, k3s needs `k3s-selinux` |
| Alpine, or anything without systemd | not supported |

A system counts as tested once `make up`, `make verify` and `make soak` have passed on it; its row then
carries the date.

## Reaching it

`make access` prints every login and holds one ssh session open that forwards:

| Local address | What | Login |
|:--|:--|:--|
| http://localhost:8080 | LangSmith, with `access = localhost` | `admin_email`, generated password |
| http://localhost:3000 | Grafana | `admin`, generated password |
| http://localhost:3001 | Mission Control | `admin`, generated password |

| `access` | LangSmith at | Before `make up` |
|:--|:--|:--|
| `localhost` (default) | http://localhost:8080, while `make access` runs | nothing |
| `ip` | `https://<box address>`, a self-signed certificate | on AWS, `access_cidrs`: who may reach 443 |
| `dns` | `https://<domain>`, Let's Encrypt | an A record for `domain` (on AWS, after the first apply, then `make up` again); port 80 reachable for the certificate |
| `tunnel` | `https://<domain>` through a Cloudflare Tunnel | a tunnel whose public hostname is `domain`, service `http://traefik.kube-system.svc.cluster.local:80`; `make up` asks for its token |

What listens on the box's addresses: ssh (22); k3s's API (6443, client certificates), kubelet (10250,
authenticated) and flannel's overlay (8472/udp), which a host firewall should close as the AWS security
group does; Traefik on 80 (a redirect) and 443 for `ip` and `dns`. Nothing else: Grafana, Mission
Control, Prometheus and the stores have no port there.

### Sending traces

An application traces to LangSmith with the SDK's usual settings: `LANGSMITH_ENDPOINT` is LangSmith's
address from the `access` table with `/api/v1` (for `localhost`, `http://localhost:8080/api/v1`,
reachable only while `make access` runs on the same machine), `LANGSMITH_API_KEY` a key made in LangSmith
(Settings, API Keys), and `LANGSMITH_TRACING=true`. A trace then shows in its project within seconds;
`make verify` checks the same path end to end. Reading traces back from SmithDB takes the SDK's newer
query methods (Python `langsmith` 0.10.15 or later, TypeScript 0.8.9): they call LangSmith's `/v2`
endpoints from the same `/api/v1` address ([the SmithDB SDK
migration](https://docs.langchain.com/langsmith/smithdb-sdk-migration)).

### A real endpoint: DNS, certificates, SSO

What a team-wide LangSmith on a web address needs, what Lite does today, and what it leaves to you. Lite's
scope is the box and its four access modes; the rest are noted here so an install can grow into them.

| Need | Lite today | Otherwise |
|:--|:--|:--|
| A name | `dns`: you make the A record for `domain`; `tunnel`: Cloudflare makes it | private DNS, or a load balancer in front: point it at the box's 80 and 443 |
| A trusted certificate | `dns`: Let's Encrypt through Traefik (HTTP-01, so port 80 must reach the box); `tunnel`: Cloudflare's | your own certificate or an internal CA's: not yet; with `ip`, clients must trust Traefik's self-signed one ([self-signed certificates](https://docs.langchain.com/langsmith/self-host-usage#self-signed-certificates)) |
| Reachable only inside a network | `localhost` (ssh only), or `ip` with `access_cidrs` on AWS; `tunnel` with [Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/applications/) in front | a VPN or private subnet the box sits in |
| Single sign-on | not yet: logins are LangSmith's own (email and password, the first admin's generated) | [SSO with OAuth 2.0 and OIDC](https://docs.langchain.com/langsmith/self-host-sso), in the steps after this table |
| Outbound through a proxy, or to services an internal CA signed | not supported: the box needs the internet ([The machine](#the-machine)) | [custom TLS certificates](https://docs.langchain.com/langsmith/self-host-custom-tls-certificates) |

SSO, when it lands, follows the chart's own path, and an install made today is ready for it: Lite already
runs LangSmith with `authType: mixed` (which SSO needs) and sets its hostname. The order matters and is
one-way:

1. Use `access = dns` or `tunnel`: SSO works only over HTTPS on a stable name.
2. Log in once as the first admin with the generated password, and give that same email an account in
   your identity provider.
3. Register the redirect URI `https://<domain>/api/v1/oauth/custom-oidc/callback` with any OIDC provider
   (Entra ID, Okta, Auth0, Google Workspace), then turn SSO on with its issuer URL, client id and client
   secret. Basic auth goes off; LangSmith does not move an install back from SSO to passwords.
4. Keep a [recovery admin login](https://docs.langchain.com/langsmith/self-host-sso-recovery) for when the
   identity provider is down.

Every LangSmith sign-in option is on [Authentication
methods](https://docs.langchain.com/langsmith/authentication-methods#self-hosted).

## Proving it works

<img alt="Four questions, each a command. make verify, about 2 minutes: do traces flow; ten traces followed through four hops, accepted, drained from Redis, flushed by SmithDB, readable by a query. make soak, 17 minutes: does it hold its design load; a 2-minute ramp, then the design rate with its readers for 15 minutes, every target judged. STEP=1 make soak, until a step does not hold: what does it hold; the design rate times 0.5, 1, 1.5, 2, 3 and 4 in turn. make experiment EXPERIMENT=application, about an hour and ten minutes a size: what each size holds; for xs, s, m and l, a fresh install, verify, then the design rate twice, then 2 and 3 times it, in an application's traffic." src="diagrams/proving.png">

Every command sends one of the load test's three traffics ([`utils/langsmith-load-test`](../../utils/langsmith-load-test), its README, Traffic), each a measured description of what a customer sends:

| Traffic | What it is | Who sends it |
|:--|:--|:--|
| `simple` | ten runs in a flat tree, each a size from the measured mix, one project, no metadata: the same run to run | `make verify`: does every hop work |
| `application` | an application's agent traces (about 10 runs a trace and 35 KB a run, the conversation resent each model call) over 20 projects with 23 metadata keys a run | `make soak` and the `application` experiment: what customers send |
| `coding` | a coding agent's, as LangChain's own sends in production: about 1,300 runs a trace, nearly all tiny middleware runs, model calls of hundreds of KB | `TRAFFIC=coding make soak` and the `coding` experiment |

A box is sized in runs a second, the work it does; the load test starts traces, so each command turns the
box's rate into traces a second through the traffic's runs a trace (`load-test-traffic` prints each one's).
A contract counted in traces maps onto a box the same way: a coding agent's trace is about 130 of an
application's runs.

| Command | Answers | Takes |
|:--|:--|:--|
| `make verify` | Do traces flow? Ten simple traces followed hop by hop: accepted by the API, Redis's ingestion queue drained, SmithDB flushed, readable by a query. Where they stop, that workload's last log lines. | about 2 minutes |
| `make soak` | Does the box hold its design load, with reads? An application's traffic (`TRAFFIC=coding` for a coding agent's) at the design rate: every target (nothing lost, readable in time), whether ingestion kept up, and each watch item against its alarm level. | `DURATION` (900 s) plus a 120 s ramp |
| `STEP=1 make soak` | What does it hold? The design rate x 0.5, 1, 1.5, 2, 3 and 4 in turn, until a step does not hold, and what crossed its level there. | up to six soaks |
| `make experiment EXPERIMENT=<name>` | What does each size hold? Several run in turn as one command: `EXPERIMENT="application coding durability"` asks for the install's name once, and stopped part way continues where it was, keeping the experiments it finished. An experiment is a file in [`experiments/`](experiments): its label, its traffic, its sizes and its steps, each step a multiple of the design rate (`rate`), its `minutes`, and optionally `stall_minutes`, ingest-queue stopped part way. For each size: `FRESH=1 make up` at that size, held to its machine (`emulate_machine`), `make verify`, then each step, run whether or not the last held. A definition with a key, size, traffic or step it cannot run is refused before anything is deleted. Deletes the install's data for each size, one root step a size: it asks for the install's name, or takes `CONFIRM=<name>`. Stopped part way, the next `make experiment` continues it: the sizes that finished are kept, and the one it was on is measured again from no data. `NEW=1` starts afresh. | the definition's steps, plus about 15 minutes a size to install |
| `make report` | The runs in `build/soak/`, or the folders given, as figures, their numbers and the runs' own files. | a minute |
| `make compare` | Every finished experiment, or the folders given, on one scale: whether each step held and what failed it; the newest experiment against the one before it with the same traffic, step by step; each workload's request in the plan against what it used, and each machine's reserve, requests and use; lag and reads against the rate, every pod's cores, SmithDB's memory through the run, what a run keeps and writes, SmithDB's merges against reads, and each service's cores a run a second. A row a step in `steps.csv`, with its runs, traces and payload MiB a second. `make experiment` ends with it. | a minute |

The experiments:

| `EXPERIMENT=` | Traffic | Sizes | Steps | Takes |
|:--|:--|:--|:--|:--|
| `application` | application | xs, s, m, l | 1x (warms the fresh install, not read), 1x, 2x, 3x, 10 minutes each | about 4.5 hours |
| `coding` | coding | s, m, l | the same, 20 minutes each: a trace starts every four minutes at `s`. Not `xs`: a step there would send one trace | about 6 hours |
| `durability` | application | l | 1x, then 1x for 30 minutes with ingest-queue stopped for 10 (it misses its targets by design), then 1x for 2 hours | about 3 hours |

They log in as the first admin, make an API key for the run and revoke it after; they reach the box's
Kubernetes API and LangSmith through ssh, with no port opened. They are the load test's own commands,
which run the same way against a cloud or bare-metal install.

Each run keeps, in `build/verify/`, `build/soak/` or the experiment's folder under `results/`, its results
and every sample of the install taken every 15 s: each workload's cores and memory, the stores' included
(through the install's Prometheus, or the cluster's metrics API where there is none, as at `xs`); every pod
together against the machine and each disk's throughput (Prometheus only); the bytes each store's volume
gained a run, SmithDB's own included (read with `du` in its pod each minute); the runs, traces and payload
bytes sent; Redis's memory, Postgres's connections, the queues, and SmithDB's segments, compactions,
refused queries and failed index builds. An experiment's folder also holds its definition as it ran, the
commit, the LangSmith versions every size installs, each size's plan beside its steps, each step's own
definition, and a report a size and one for all. A report's figures are in the LangChain brand where its
faces and logos are found: in the ps-ops-center and content-studio checkouts beside this repository (or
where `PS_OPS_CENTER` and `CONTENT_STUDIO` point; `FONTS` and `LOGOS` name other folders), read in place
and never copied in. Without them each figure is drawn as a labelled draft.

## Watching it

Grafana's "LangSmith Lite" folder holds the two dashboards that matter most:

| Dashboard | Tabs | Read it for |
|:--|:--|:--|
| LangSmith Lite health | Red flags; Ingestion; Writes and queries; Compaction; Stores and pods; Capacity | is anything wrong: one tile a signal, green, orange (the early signal) or red (an alert fires); each tab graphs its signals with their levels as lines, one line an install |
| LangSmith Self-Hosted (the chart's own, from its [observability bundle](https://docs.langchain.com/langsmith/self-host-observability-dashboards)) | SmithDB; Sandboxes, empty on Lite, which runs none | why: every SmithDB and LangSmith metric in depth |

Node Exporter, Redis and PostgreSQL dashboards are there too. Every signal on the health dashboard is one
alert rule in Grafana (Alerting, Alert rules), from one list, [`install/health.yaml`](install/health.yaml):
LangSmith's [recommended SmithDB alerts](https://docs.langchain.com/langsmith/self-host-smithdb-alerts)
(runs lost, an old backlog, Redis nearly full, failed or slow writes and queries, a saturated metastore,
compaction behind or stopped, a component with no pods, restarts) and the bounds the plan sized (the
disks, each pod's memory). A rule shows in Grafana's alert list; where it is sent (email, Slack, a pager)
is a contact point you add in Grafana. SmithDB's panics are read from logs, which Lite does not collect.

The LangSmith and SmithDB signals are grouped by namespace and the dashboard has an install picker, so
the same dashboard serves a Grafana that scrapes many installs ([ARCHITECTURE.md, Many
installs](ARCHITECTURE.md#many-installs)); Redis, Postgres and the disks come from the box's own
exporters and stay one a box.

`make status` gives the shell's view: each release's install, every pod, what the node and the pods use,
and the volumes. Mission Control adds LangSmith's health view and a diagnostics bundle for a support
case.

## Changing and upgrading it

Change a setting in `box/terraform.tfvars`, or on the command line (`make up size=m`), then `make up`:
it shows the plan, asks, applies what changed and reinstalls only the releases whose manifests changed.
`make plan` shows the same without changing anything. Volumes are folders on the data disk, not
resizable claims, so a larger size needs a disk that holds it, which the plan checks.

`FRESH=1 make up` starts from no data on the same k3s: one root step removes the install's releases,
its namespaces and its volumes (the stores' too, which a plain uninstall keeps), then installs. k3s and
the images it pulled stay, so it is minutes, not a reinstall. It asks for the install's name, or takes
`CONFIRM=<name>`.

```bash
make pins    # what each chart line resolves to now, and what is newer
make up      # resolves the lines again: a new LangSmith patch shows as a changed HelmChart
```

A patch inside a pinned line arrives with any `make up`. A new line (LangSmith 0.19, k3s 1.37) is an edit
to `install/pins.yaml`, made on purpose: read the chart's changelog, then `make render` before any box gets
it.

An upgrade is the chart's own: k3s's helm-controller runs `helm upgrade` for each changed release, the
stores first, and the chart's migrations (LangSmith's database, SmithDB's metastore) run as Jobs before
the new pods start. Go one line at a time and never back: the migrations are not reversible, so a
snapshot first (Keeping its data) is the way back. Many installs upgrade the same way, each from its own
folder with the same `pins.yaml`, so every install a `make up` reaches runs the same versions; a fleet
upgrades one install, watches its health dashboard, then the rest.

Limit: every box measured so far started from no data; an upgrade across a line with data on the box
has not been run here. Before a fleet takes one, a plain `make up` (no `FRESH=1`) on a copy of a real
install is the test.

## Keeping its data

| What | Where | Copy |
|:--|:--|:--|
| Traces, payloads, SmithDB's segments; users, projects, the metastore | the data disk: on AWS and Azure its own disk, else `data_path` or the system disk, under k3s's storage folder | on AWS and Azure, the daily snapshots (`backup_snapshot_days`, 7 by default); elsewhere a disk snapshot, or `pg_dumpall` in the Postgres pod and any S3 client through a port-forward |
| Every credential | `box/terraform.tfstate` (a cluster's: `cluster/terraform.tfstate`) on the laptop | beside the box's backups: without it the stores' passwords are lost |
| The license key | `box/.secrets.env` (`cluster/.secrets.env`) on the laptop | where licenses live |

On AWS the data volume outlives the instance: replacing the instance (a new type, a new image) keeps the
data on it. A new k3s on the new instance makes new volume folders beside the old ones (local-path names
each after its claim's id), so its stores start empty until the old folders are moved into place. A
snapshot is crash-consistent: what a power cut would leave, which Postgres and SmithDB recover from.
Limit: no restore or reattach command yet; one box is one failure domain, and the upgrade path is a
cloud module with managed stores.

`make down` asks for the install's name, then on AWS destroys the instance, its volume and its
snapshot policy, on Azure the install's resource group whole (the VM, its disks, its backups), and on a
bare-metal box runs k3s's uninstaller (k3s, every volume, the bundle, the
kubeconfig, and the volumes under `data_path`), only if that k3s is Lite's, and forgets the credentials.
On AWS the snapshots already taken are kept, as the last copy of the data, and billed until deleted:
`make down` prints the commands that list and delete them. A script confirms with
`CONFIRM=<name> make down`.

## A cluster

A cluster runs many Lites on one Kubernetes cluster, each a tenant with its own namespaces, data,
credentials and domain ([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)). Its settings are
`cluster/terraform.tfvars` (start from `cluster/terraform.tfvars.example`; every setting in
`cluster/variables.tf`): where the cluster comes from, who may reach its API, the email Let's Encrypt
registers to, and the tenants, each a Lite's settings plus where its pods run.

| `cloud` | The cluster | A tenant on nodes of its own | Storage |
|:--|:--|:--|:--|
| `aws` | EKS, made by `cluster/aws` (a Terraform of its own, applied first) in a VPC of its own; network policies enforced through the VPC CNI | a managed node group of one node of its size's machine (r7i, m7i), labelled and tainted for it | `lite-retain` (gp3, Retain) and `lite-scratch`, made by Lite |
| `azure` | AKS, made by `cluster/azure` in a resource group of its own; Cilium enforces network policies | a node pool of one node of its size's VM (E-series v5, D16s v5), labelled and tainted for it | `lite-retain` (Premium SSD, Retain) and `lite-scratch`, made by Lite |
| `existing` | yours, through `kubeconfig` and `kube_context`; its CNI must enforce network policies | the node you name in `node`, which Lite labels and taints | yours: `storage_class` (Retain) and `scratch_storage_class` |

```bash
make up                    # on aws or azure the first time: makes the cluster (15 to 25 minutes), then every tenant
make access                # each tenant's login and URL, and the load balancer each domain must point at
make verify TENANT=acme    # traces into one tenant and back out, through its own domain
make soak TENANT=acme      # its design load, through its own domain
make down TENANT=acme      # one tenant: its releases, namespaces and credentials (its volumes are Retain)
make down                  # every tenant, and on aws or azure the cluster itself
```

Each tenant is reached on its own domain through the cluster's one Traefik, with a Let's Encrypt
certificate: point the domain's A record (or a CNAME, for an AWS load balancer's name) at the address
`make up` and `make access` print. Adding a tenant is a new entry in `tenants` and `make up`; on aws and
azure a dedicated one gets its node pool first. AKS allows 100 node pools a cluster and EKS 30 managed node
groups by default; the plan refuses more, and past them a provider runs several clusters, each its own
folder. A cluster runs no observability of its own yet ([ARCHITECTURE.md, A cluster](ARCHITECTURE.md#a-cluster)):
watch its tenants with the cluster's monitoring until the shared stack lands.

On `aws` the credentials need what EKS, its VPC, its node groups and the EBS CSI driver's IAM role need; on
`azure` Contributor on the subscription. The cluster's kubeconfig is written to `build/<name>.kubeconfig`
(mode 600) from its own Terraform's output, and both states are kept beside each other
(`cluster/terraform.tfstate`, `cluster/<cloud>/terraform.tfstate`).

## When a Lite stops

The install stops at the first step that fails, prints the end of its log, and keeps every step's log
under `/var/lib/langsmith-lite/logs/` on the box (root only). `make up` again resumes it. On the box, as
the ssh user:

```bash
export KUBECONFIG=~/.kube/langsmith-lite.yaml       # written at the end of an install; before it, sudo k3s kubectl
k3s kubectl -n kube-system get helmcharts           # each release
k3s kubectl -n <name> get pods                      # the install's namespace: its name, unless namespace is set
sudo k3s kubectl -n kube-system logs job/helm-install-langsmith   # a release's install log: kube-system's logs need root
sudo journalctl -u k3s --since -30min
```

| Symptom | Usual cause |
|:--|:--|
| A pod `Pending`, "Insufficient cpu" or "memory" | the machine is smaller than the plan's `machine`, or a `resources` override outgrew it: `make plan` says |
| `helm-install-<release>` failing on a value | the chart refused it: `make render` shows which, without a box |
| A pod `OOMKilled` | raise its memory with `resources`, citing what Grafana showed it use |
| RustFS `OOMKilled`, then restarting every few minutes, SmithDB's writes failing | a RustFS that keeps the memory of its writes and deletes; more memory only delays the next kill. Check it runs the image `install/pins.yaml` names (1.0.6 or later): 1.0.1 climbed to 8 GiB in 40 minutes at `l`, 1x |
| ingest-queue's backlog growing while it uses a fraction of its CPU | its workers are all waiting on SmithDB's flush, about a second a task: raise `ingest_workers_per_cpu` before its CPU. 16 workers fell behind from 78 runs/s of application traffic |
| Pods that cannot reach each other, with Docker on the box | Docker's FORWARD policy: allow the pod range (10.42.0.0/16), or stop Docker |
| No certificate with `access = dns` | the A record does not resolve to the box, or port 80 is closed: Traefik's log says which |
| `make verify` stops at a hop | that hop's workload printed its last log lines; the health dashboard's tab for it shows since when |
| ingest-queue at 0 replicas, nothing ingesting | a `durability` experiment stopped during its stall, with its tunnel gone before it could start ingest-queue again (the step's `stall.log` ends at "stopped"): `kubectl -n <name> scale deploy/langsmith-ingest-queue --replicas=1` |
| Opening a trace or the trace list slows past seconds while every core has room, and recovers on its own | SmithDB's small segments waiting for their merge: every read scans each one. The health dashboard's "Segments waiting for their L1 merge" (Compaction) shows the pile, which falls at the next merge. Lite merges every minute. The pile's size follows the projects written at once and is not a health level; its low point rising is ("Segments waiting, rise of the low point"): merges are behind, most often because RustFS is failing ([SIZING.md, SmithDB's merges](SIZING.md#smithdbs-merges)) |
| A read answers 429, "Too many concurrent partitions" | SmithDB refused a query that would scan more than 10,000 partitions, a limit on one query (not on concurrency) that protects its memory. A query counts a partition for each segment it reads, of every project it names, so two things push it over: many segments waiting for their merge (it answers again after the merge), and a stats query across many projects at once, such as `get_run_stats` with a list of projects and a feedback filter, which the UI never sends. Ask per project, over a bounded time range. "Reads refused for scan fanout" (Compaction) counts them. Seen at `l`, 2x, under SmithDB's own 10-minute timer, and at `m` for a feedback query across 20 projects |
| Redis's memory climbing toward its maxmemory | ingest is behind: payloads wait in Redis until ingest-queue stores them. Find why on the Ingestion tab (an old backlog, failed writes) before adding memory; a run older than `redis_runs_expiry_hours` is dropped, and full, Redis refuses new runs, which the SDK retries |

## What the first install confirms

What only a running box can show, each read on the first install of each size:

1. SmithDB as one pod at each size: its use at the design load (`make soak`), and whether it is killed.
   At `m` on magus (2026-11-25): 1.5 to 1.6 cores from 50 to 75 runs/s, never killed; every run stored up
   to 75 runs/s, three times the design rate. Every size in simple and in agent traces (2026-11-26):
   never killed, every run stored at 1 to 3 times its design rate; its memory climbs toward the limit it
   divides among its parts, which the plan now reserves ([SIZING.md, What the experiments
   measured](SIZING.md#what-the-experiments-measured)).
2. Traefik's HTTPS redirect and Let's Encrypt resolver, as k3s's bundled Traefik chart takes them.
3. The health dashboard's signals reading data. Three LangSmith metric names
   (`langsmith_ingest_task_failures_total`, `langsmith_asynq_queue_latency_seconds`,
   `langsmith_asynq_ingestion_queue_retry`) come from the alerts page, not yet read from a 0.18 install;
   SmithDB's are checked against its source. Grafana 13.3.1 provisioning both dashboards and every rule
   was checked locally (2026-11-24).
4. Postgres connections in use, and the metastore's growth. At `m`: about 40 connections of 200, from
   12.5 to 75 runs/s; the metastore's growth is in each run's disk readings.
5. Mission Control taking the pre-created login rather than its first-run setup token.
6. Ubuntu (the AWS host's image) and Debian. magus, Arch-family with Docker beside k3s, passed
   (2026-11-25).
