# Operating Lite

> **Status:** current · **Last verified:** 2026-12-03

The runbook for every shape and cloud: what each needs, what it makes and how it comes down; the least
privilege each cloud's identity needs; then how to reach, prove, watch, change and keep an install, and what
to do when one stops. Every command is a `make` target run from your laptop: a box's in `box/`, a cluster's in
`cluster/`, the module's own (`check`, `render`, `pins`, `report`) in `modules/lite`. `make values` prints
what an install hands each chart, `make tf ARGS=...` runs Terraform on its root and workspace, and `make report
ARGS=<folders>` draws the load test's report of result folders. Each prints one line a
step ending `ok` or `FAILED`, then the next command; a step's output goes to `build/logs/` and is shown only
when it fails.

## On your laptop

| Tool | Version | For |
|:--|:--|:--|
| `terraform` | 1.12 or later: the settings' checks need its short-circuit `or` | every plan and apply |
| `helm` | 3.12 or later | resolving chart versions; a cluster's releases |
| `kubectl` | 1.28 or later | `status`, `access`, `verify` and `soak` |
| `python3`, `uv` | 3.9, 0.13.4 or later | the settings questions, the plan summary, the load test |
| `ssh`, `curl`, `tar`, `lsof` | any | reaching a box and sending it the bundle |
| `aws`, `az`, `gcloud` | any | a box or cluster on that cloud: the host key from the console, Azure's quota check, GKE's sign-in plugin |

Each verb checks for what it uses. `make plan` also needs the network: it resolves each chart line against
the live Helm repositories.

**Secrets stay on the laptop.** The license key from your LangChain account team is asked once and kept
beside the install's settings, mode 600: `box/installs/<name>/.secrets.env` or `cluster/.secrets.env`
(`make secrets` changes it), with the credentials of any store of your own ([Stores of your
own](#stores-of-your-own)). Terraform generates every other credential into its state,
`box/terraform.tfstate.d/<name>/` or `cluster/terraform.tfstate`. Back the state up with the data: without it
the stores' passwords are gone.

## A box

```bash
cd modules/lite/box
make use NAME=acme   # select an install, making box/installs/acme/ the first time; alone, list them
make preflight       # can the machine be the box? read-only, no root
make up              # asks what is missing, shows the plan and the cost, asks once, installs
make access          # every login, and the tunnels to the UIs
make verify          # ten traces in and back out
```

Each install keeps its settings in `box/installs/<name>/terraform.tfvars` and its state in a Terraform
workspace of the same name, so boxes on every cloud live side by side; `NAME=<name>` on any command acts on
that one. Settings come from the tfvars file, from `make up`'s questions, or from the command line
(`make up size=m`); `terraform.tfvars.example` explains each, and `box/variables.tf` and
`install/variables.tf` hold them. `YES=1` skips ordinary prompts and fails on a missing setting.

| | Bare metal (`cloud = "baremetal"`) | AWS (`aws`) | Azure (`azure`) | Google Cloud (`gcp`) |
|:--|:--|:--|:--|:--|
| **Needs** | a Linux machine your laptop reaches by ssh key, as a user with sudo | the box policy ([Permissions](#aws)); AWS's default snapshot role in the account | the box role and its delegated assignment ([Permissions](#azure)) | `gcloud auth application-default login` with the box role on `project` ([Permissions](#google-cloud)) |
| **Makes** | nothing: k3s and the install on your machine | its own network (10.200.0.0/24, or `subnet_id`), an `r7i` instance with Ubuntu 24.04, a fixed address, a security group, a login key | a resource group: its own network (or `subnet_id`), an `Esv5` VM with Ubuntu 24.04, a fixed address, a security group, a login key | its own network (10.200.0.0/24, or `subnet_id`), an `n4-highmem` instance with Ubuntu 24.04 and no service account, a fixed address, firewall rules, a login key |
| **Data disk** | `data_path`, or the system disk | io2, encrypted, XFS | Premium SSD v2 at LUN 0, in `azure_zone` (1) with the VM, XFS | Hyperdisk Balanced, in `gcp_zone` with the instance, XFS |
| **Backups** | yours | a daily snapshot at 03:00 UTC, kept `backup_snapshot_days` (7) | Azure Backup, daily at 03:00 UTC, kept the same | a snapshot schedule, daily at 03:00 UTC, kept the same, in the region |
| **ssh user** | `ssh_user` | `ubuntu` | `azureuser` | `ubuntu` |
| **Asked** | `ssh_host`, `ssh_user` | `region` (us-east-1), `admin_cidrs` | `region` (eastus), `admin_cidrs` | `project`, `region` (us-central1), `admin_cidrs` |
| **Costs a month** | what the machine costs you | $439 to $4,984 ([SIZING.md, The cost](SIZING.md#the-cost)) | $208 to $3,560 | $196 to $3,464 |
| **`make down`** | runs k3s's uninstaller if Lite installed it; removes every volume (with `data_path`, its `langsmith-lite` folder alone), the bundle and the kubeconfig | destroys the instance, its disks, its network and its snapshot policy; keeps the snapshots taken and prints how to delete them | destroys the resource group with its backups, unless backup soft delete blocks it; in a group you gave (`azure_resource_group`), destroys what it made, keeps the snapshots taken and prints how to delete them | destroys the instance, its disks, its network and its snapshot schedule; keeps the snapshots taken and prints how to delete them |

On a cloud the machine is a Terraform of its own (`box/aws`, `box/azure`, `box/gcp`), applied before the
install's, and its login key is written to `box/installs/<name>/login_key` (mode 600). The machine makes
its own ssh host key at first boot, and `make up` reads the public key from its console (EC2's console
output, Azure's boot diagnostics, Compute Engine's serial port) and checks it from the first ssh.
`admin_cidrs` are the addresses allowed ssh, never the whole internet; `access_cidrs` those allowed on 443
when LangSmith is served on the machine's address. With `access = "dns"`, port 80 is public for Let's
Encrypt's HTTP-01 challenge, and 443 stays held to `access_cidrs`.

**On bare metal**, `make preflight` checks the machine over ssh, read-only and without root, and `make up`
runs the same checks first:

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

The preflight accepts the Ubuntu, Debian and Arch families and warns on any other: the RHEL family (RHEL,
Rocky, Alma, Fedora, Amazon Linux) usually works, and with SELinux enforcing k3s also needs `k3s-selinux`. On a Mac or Windows laptop the box is a Linux VM (Lima, OrbStack, UTM,
Hyper-V). Set `ssh_host_key` to check the machine's key from the first ssh; otherwise it is trusted on first
use and refused if it changes.

**On Azure**, the data disk is Premium SSD v2, which attaches only to a VM in its zone, so both are made in
`azure_zone` (1). Before a plan makes the VM, `make up` reads with `az` whether the size is offered in that
zone and whether the subscription's quota for its family and region holds its vCPUs, and stops with what to
change if not: a new subscription often has none of E-series v5's. `azure_backup_soft_delete` defaults to
`Off`; set `On` or `AlwaysOn` where a policy requires it, knowing soft-deleted backups can hold the resource
group until their retention ends and `AlwaysOn` cannot be reversed.

**On Google Cloud**, the machine is N4, whose high-memory types are Lite's sizes, and both disks are
Hyperdisk Balanced, the only disk N4 takes. Unset, `gcp_zone` is the region's first zone, by name, that offers
the machine type, and the box keeps it once made, so a zone that later stops offering it never moves the
box and its disk. The instance runs with no service account; only the login key `make up` made reaches it,
with the project's keys and OS Login off for it, so an organization policy requiring OS Login refuses it. Its
pods are kept from the metadata server's API, and its DNS stays open, since the same address is the VM's
resolver. The provider reads no gcloud configuration, so `project` is always said. `subnet_id` takes a
subnetwork's id (`projects/<project>/regions/<region>/subnetworks/<name>`) in the box's region.

A machine of another type than its size's (`instance_type`) needs `hourly_usd`, or the plan says it is unpriced.

## A cluster

Many Lites on one Kubernetes cluster, each a tenant ([ARCHITECTURE.md, Every tenant is held
apart](ARCHITECTURE.md#every-tenant-is-held-apart)). The settings are `cluster/terraform.tfvars`, from
`cluster/terraform.tfvars.example`: `cloud`, `admin_cidrs` (who may reach the API server), `acme_email`
(Let's Encrypt), and `tenants`, each a Lite's settings plus `domain` and `nodes` (`dedicated` for a node of
its size's machine, `shared` for the shared pool). On EKS, AKS or GKE, `dns_zone` names the zone holding every
tenant's domain, and `make up` keeps each tenant's record itself: once the tenants are installed it waits for
each load balancer's address, writes the records in a second pass of the cloud's Terraform that may change
nothing else, then restarts the Traefik of any tenant whose record it made or moved, so its certificate is
asked for again. `make down TENANT=<name>` deletes that tenant's record, and `make down` every one.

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
| **Needs** | the cluster policy ([Permissions](#aws)); AWS Backup opted in to EKS in the Region; the `aws` CLI | the cluster role and its delegated assignment ([Permissions](#azure)) | the cluster role and its conditional grant ([Permissions](#google-cloud)); `gcloud auth login` and `gke-gcloud-auth-plugin`; `project` | `kubeconfig`, `kube_context`, each dedicated tenant's `node`; `existing_cloud` for Lite's classes, or a Retain `storage_class` and a `scratch_storage_class` |
| **Makes** | a VPC across three zones, one NAT gateway, flow logs; EKS with the VPC CNI enforcing network policy, audit logs, the EBS CSI driver | a resource group; AKS with Azure CNI overlay, Cilium enforcing network policy, and Kubernetes audit logs | a VPC with Cloud NAT and private nodes; GKE on the Stable channel, Dataplane V2 enforcing network policy, every node in one zone | the tenants, each with its own Traefik or behind your controller with `ingress_class`; it labels and taints each dedicated node |
| **System pool** | 2 `m7i.xlarge` | 2 to 3 `Standard_D4s_v5` | 2 to 3 `n4-standard-4` | yours |
| **Dedicated tenant** | a node group of one, the size's `r7i` | a pool of one, the size's `Esv5` | a pool of one, the size's `n4-highmem` | the node you name |
| **Shared pool** | one-node `r7i.4xlarge` groups, as many as the requests fill | `Standard_E16s_v5`, autoscaled from what the requests fill to one more | `n4-highmem-16`, the same | yours |
| **Storage** | io2 at each size's IOPS, a class a size | Premium SSD v2 at each size's IOPS and MB/s, the tenants' pools in `azure_zone` (1) | Hyperdisk Balanced at each size's IOPS and MiB/s, every pool N4 | your classes |
| **Point each domain at** | its ingress's load balancer name (CNAME; with `dns_zone`, an alias A record Lite keeps) | its ingress's address (A; with `dns_zone`, Lite keeps it) | its ingress's address (A; with `dns_zone`, Lite keeps it) | its ingress's load balancer, or your controller's |
| **Backups** | AWS Backup for EKS, daily at 03:00 UTC, kept `backup_snapshot_days` (7); a tenant restores alone | Azure Backup for AKS, a backup instance a tenant, the same | Backup for GKE, a plan a tenant, the same | yours: the cluster's backup service, or Velero with `--include-namespaces` |
| **Checked at plan** | 30 node groups (a raisable quota) | 100 node pools | | |
| **Left after `make down`** | Retain volumes, tagged with the cluster's name; the backup vault `<name>-tenants`, until its backups expire | Retain disks; the backups go with the snapshots' resource group when the cluster made it, and stay in one you gave until deleted | Retain disks; each tenant's backup plan and backups, until they expire | Retain volumes |

Every storage class is Retain and XFS, and every volume carries the cluster's tags; a volume a removed tenant
left is found by them (`aws ec2 describe-volumes --filters Name=tag:langsmith-lite,Values=<name>
Name=status,Values=available`, `az disk list --query "[?tags.\"langsmith-lite\"=='<name>' &&
diskState=='Unattached']"`, `gcloud compute disks list --filter="labels.langsmith-lite=<name> AND -users:*"`).
Each cloud's cluster is a Terraform of its own (`cluster/aws`, `cluster/azure`, `cluster/gcp`), and its
kubeconfig goes to `build/<name>.kubeconfig` (mode 600). vCPU quotas are not checked, and `make plan` prints
no total cost for a cluster: each node costs its machine's price ([SIZING.md, A cluster's
sizes](SIZING.md#a-clusters-sizes)), plus the control plane, NAT, a load balancer a tenant and the volumes.
`make down TENANT=acme` removes one tenant (take it out of `tenants` and `make up` to drop its node pool);
`make down` removes every tenant, then the cluster.

**On EKS**, each tenant and shared node group stays in one private subnet, so its EBS volumes reattach to a
replacement node in the same zone; moving a group to another subnet replaces it and can strand its volumes.
**On AKS**, `kube-audit` goes to a 30-day Log Analytics workspace, and the generated kubeconfig holds a static
admin credential, also in Terraform's state: restrict both.

**On a cluster of your own** Lite installs only the tenants. `existing_cloud` (`aws`, `azure` or `gcp`) makes
each size's storage classes on that cloud's CSI driver, the box's disk, with the account's tags;
`ingress_class` with `ingress_namespace` (and `ingress_annotations`, such as a cert-manager issuer) routes the
tenants through your controller instead of a Traefik each. Lite checks nothing the cluster must have, so
confirm:

- nodes that take the box's disk where `existing_cloud` is set: on Azure, tenant nodes in one zone; on
  Google Cloud, a machine series that takes Hyperdisk Balanced, such as N4;
- a CNI that enforces network policy, without which tenants are not kept apart on the network;
- a load balancer service, and port 80 open to the internet for each tenant's Traefik and its certificate;
- the right to make namespaces, list them, and label and taint nodes.

**A cluster made by an earlier layout** does not take this one in place: each tenant's objects release moved
out of the shared `lite-tenants` namespace; each size's storage class was renamed (`lite-retain-<size>`),
which a store's StatefulSet refuses to change; each tenant has its own Traefik and load balancer, so every
domain moves to a new address; and on GKE every pool moves to N4, which attaches no Persistent Disk. `make up`
stops on a cluster that still has `lite-tenants`. Do not delete that namespace or uninstall its old release to
get past it, since the release owns tenant resources: back up each tenant and restore it into a fresh cluster.

## Permissions

The identity that runs `make up` and `make down` needs, for each cloud and shape, the least privilege in a
file beside its root. A box on bare metal needs only ssh and sudo on its machine, and a cluster of your own
only what its kubeconfig grants. No operator can raise its own access: an EKS cluster's roles are made by an
administrator, and where a root assigns a role (the backups' identities on Azure, the node account on GKE), a
built-in role does it, held by a condition to the roles named and, on Azure, to service principals in the
install's own resource groups other than the operator. Each cloud's boundary for one install is different:
on AWS the identity's tag, on Azure the resource groups an administrator made, on Google Cloud the project. A
denial during `make up` names the action and the resource it needs.

| | Files | Scoped by |
|:--|:--|:--|
| A box on AWS | `box/aws/iam-policy-1.json`, `-2.json` | the `langsmith-lite` tag the identity carries, equal to the install's name |
| A cluster on EKS | `cluster/aws/iam-policy-1.json` to `-4.json`, [`roles/`](cluster/aws/roles/main.tf) | the same tag, equal to the cluster's name; the cluster's five roles made by an administrator, each passed only to its own service |
| A box on Azure | [`box/azure/role.json`](box/azure/role.json), [`role-assignment-condition.txt`](box/azure/role-assignment-condition.txt) | the resource group an administrator made for it; its backup's assignments held to two roles and to service principals |
| A cluster on AKS | [`cluster/azure/role.json`](cluster/azure/role.json), [`role-assignment-condition.txt`](cluster/azure/role-assignment-condition.txt) | the cluster's and the snapshots' resource groups an administrator made; its backup's assignments held to six roles and to service principals |
| A box on Google Cloud | [`box/gcp/role.yaml`](box/gcp/role.yaml) | a project of the install's own; no role granted, no service account made |
| A cluster on GKE | [`cluster/gcp/role.yaml`](cluster/gcp/role.yaml), [`role-grant-condition.yaml`](cluster/gcp/role-grant-condition.yaml) | a project of the cluster's own; the node account's grant held to that one role |

### AWS

Every statement that creates requires the identity's tag in the request (`aws:RequestTag/langsmith-lite`),
and every statement that changes or deletes requires it on the resource (`aws:ResourceTag/langsmith-lite`),
each compared with `${aws:PrincipalTag/langsmith-lite}`. Give each install, or each cluster, an identity of its
own with that tag set to its name, and keep operators from overriding it with session tags. A managed policy
holds 6,144 characters, so each policy is parts, every statement as written: merging statements that share a
condition let `ec2:RunInstances` reach any subnet. `make check` fails when a part outgrows the limit, when the
box makes a resource its policy has no statement for, or when a statement that changes something lacks the tag
beyond the named few (the discovery reads; a launch's AMI; the snapshot
role read by name; AWS Backup's `backup-storage:MountCapsule`, which AWS documents only
on every resource).

```bash
cd modules/lite
for i in 1 2; do aws iam create-policy --policy-name langsmith-lite-box-$i --policy-document file://box/aws/iam-policy-$i.json; done
for i in 1 2; do aws iam attach-role-policy --role-name <role> --policy-arn arn:aws:iam::<account>:policy/langsmith-lite-box-$i; done
aws iam tag-role --role-name <role> --tags Key=langsmith-lite,Value=<install-name>
aws dlm create-default-role --resource-type snapshot   # once an account, by an administrator
```

**A box** makes its network, instance, data volume, address, key pair and daily snapshots, and never an IAM
role: a role it could make, it could make trust itself (David Cisneros, [@DavoCoder](https://github.com/DavoCoder),
terraform#609). Its snapshots run as AWS's default Data Lifecycle Manager role, which an administrator makes
once; in an account that refuses an untagged role, make `AWSDataLifecycleManagerDefaultRole` by hand with the
required tags, trusting `dlm.amazonaws.com`, with `AWSDataLifecycleManagerServiceRole` attached. That role
reaches every volume in the account: give each Lite an account of its own, or scope the role to the tag.
`backup_snapshot_days = 0` needs no role. The instance launches only with a network interface carrying the tag,
which the box makes in a subnet and security group carrying it, so a launch cannot reach another network; with
`subnet_id`, add a statement allowing `ec2:CreateNetworkInterface` on that subnet's ARN and
`ec2:CreateSecurityGroup` on its VPC's. With `dns_zone`, the box writes its domain's A record and no other:
tag the identity `langsmith-lite-domain=<domain>` as well, which the record statement compares with the name it
changes, since a hosted zone carries no tag a record write can be held to.

**A cluster** runs on five IAM roles, one for each AWS service it hands work to: the control plane, the nodes,
the EBS CSI driver (through EKS Pod Identity), AWS Backup and VPC Flow Logs, each named `<name>-<role>`,
trusting that service alone and carrying only AWS's managed policies for it
([`cluster/aws/roles`](cluster/aws/roles/main.tf)). An administrator applies that module once a cluster, and
the operator sets `aws_roles_made = true`: its policy then makes no role, writes no policy and makes no OIDC
provider, and passes each of the five only to its own service. An operator that could make roles and write
their policies could make one its own pods, or itself, could take on, and reach past the install; a
permissions boundary limited that only as far as its list of actions on every resource (Robin, terraform#591).
Left `false`, `make up` makes the roles itself with the same module, which the identity running it must be
allowed to do. With `dns_zone`, tag the identity `langsmith-lite-domain=<parent>` too, where every tenant's
domain is `<parent>` or a name under it: the record statement writes A records there and nowhere else.

```bash
cd modules/lite
terraform -chdir=cluster/aws/roles init && AWS_REGION=<region> terraform -chdir=cluster/aws/roles apply -var name=<cluster-name> -var 'tags={owner="<you>"}'   # once a cluster, by an administrator, in the cluster's region, with the tags the account requires
for i in 1 2 3 4; do aws iam create-policy --policy-name langsmith-lite-cluster-$i --policy-document file://cluster/aws/iam-policy-$i.json; done
for i in 1 2 3 4; do aws iam attach-role-policy --role-name <role> --policy-arn arn:aws:iam::<account>:policy/langsmith-lite-cluster-$i; done
aws iam tag-role --role-name <role> --tags Key=langsmith-lite,Value=<cluster-name>
```

AWS Backup must be opted in to Amazon EKS once in each Region (AWS Backup, Settings, Service opt-in).

### Azure

A custom role holds the resource types each root makes and grants no role. Each root assigns roles to its
backup's identities, so the operator also holds Role Based Access Control Administrator, assigned with the
condition beside the role, which holds it to the roles named and to service principals other than the
operator itself, never a user or a group, so it cannot widen its own access: Microsoft's way to delegate role assignments ([Delegate Azure role assignment management with
conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-portal)).
A condition cannot hold where a role is granted, so the scope does: an administrator makes the install's
resource groups, and both roles are assigned on those groups alone. Then the operator reaches nothing outside
them, and Contributor, which Azure Backup for AKS needs on the snapshots' group, can be granted nowhere else.
Inside those groups the operator can still grant the roles named to another service principal: the groups,
not the condition, are what holds one install apart from the rest of the subscription. Set the subscription in
`AssignableScopes`, make the groups, and name them in the settings (`azure_resource_group`,
and on a cluster with backups `azure_snapshot_resource_group`). The roots then register no resource provider:
register Microsoft.Compute, Microsoft.Network and Microsoft.DataProtection once, and for a cluster
Microsoft.ContainerService, Microsoft.KubernetesConfiguration, Microsoft.OperationalInsights, Microsoft.Insights and Microsoft.Storage.

```bash
cd modules/lite
az role definition create --role-definition @box/azure/role.json
az group create --name <group> --location <region>
operator_id="$(az ad sp show --id <operator> --query id -o tsv)"   # the operator's object id, which the condition excludes; az ad user show for a person
az role assignment create --assignee <operator> --role "LangSmith Lite box operator (Azure)" --scope /subscriptions/<id>/resourceGroups/<group>
az role assignment create --assignee <operator> --role "Role Based Access Control Administrator" --scope /subscriptions/<id>/resourceGroups/<group> \
  --condition "$(sed "s/<operator-object-id>/$operator_id/" box/azure/role-assignment-condition.txt)" --condition-version 2.0
```

Left empty, `azure_resource_group` has the root make a group of its own, which needs both roles on the whole
subscription: fine for a subscription of the install's own, and wider than one install anywhere else.

**A box** keeps everything in its group: its network, VM, data disk and backup vault. The vault takes Disk
Backup Reader on the disk and Disk Snapshot Contributor on the group, the two roles its condition allows;
`backup_snapshot_days = 0` needs neither, nor the second assignment. With `dns_zone`, assign the custom role on the DNS zone as well,
which reaches every A record in that zone: give Lite a zone of its own, delegated from yours. The role leaves out running commands on a
VM and downloading a disk or snapshot, which would read the box's data past its login.

**A cluster** makes the AKS cluster and its pools, the audit log's workspace, and the tenants' backup: a
backup vault, its storage account, the backup extension, Trusted Access, and the role assignments Microsoft
lists for Azure Backup for AKS (Reader and Contributor on the snapshots' group for the cluster's identity,
Storage Account Contributor for the extension, Disk Snapshot Contributor, Data Operator for Managed Disks and
Storage Blob Data Contributor for the vault), the six roles its condition allows. Assign both roles on the
cluster's group and on the snapshots' group, the commands above once for each, and with `dns_zone` the
custom role on the DNS zone as well, which reaches every A record in it. The cluster's nodes and disks
live in the node resource group AKS makes and manages itself; the operator reaches it only through AKS.
`backup_soft_delete` sets the tenants' vault's soft delete as `azure_backup_soft_delete` does a box's.

### Google Cloud

```bash
cd modules/lite
# A box
gcloud iam roles create langsmithLiteBoxOperator --project=<project> --file=box/gcp/role.yaml
gcloud projects add-iam-policy-binding <project> --member=<operator> --role=projects/<project>/roles/langsmithLiteBoxOperator
gcloud services enable compute.googleapis.com --project=<project>
# A cluster
gcloud iam roles create langsmithLiteClusterOperator --project=<project> --file=cluster/gcp/role.yaml
gcloud projects add-iam-policy-binding <project> --member=<operator> --role=projects/<project>/roles/langsmithLiteClusterOperator
gcloud projects add-iam-policy-binding <project> --member=<operator> --role=roles/resourcemanager.projectIamAdmin \
  --condition-from-file=cluster/gcp/role-grant-condition.yaml
gcloud services enable compute.googleapis.com container.googleapis.com gkebackup.googleapis.com --project=<project>
```

**A box** makes its network, subnetwork and firewall rules (or, with `subnet_id`, firewall rules in that
network), a fixed address, the instance, its data disk and a snapshot schedule, and reads the instance's
serial port for its host key (`compute.instances.getSerialPortOutput`). Every permission in the role is one
Google allows in a custom role; `compute.addresses.setLabels` is marked testing. The snapshots kept after
`make down` are deleted by hand (`compute.snapshots.delete`, not in the role). With `dns_zone`, the managed
zone is in the same project, and `dns.googleapis.com` is enabled there too.

**A cluster** makes its network, router, Cloud NAT, the GKE cluster and pools, a node service account, a
Backup for GKE plan a tenant, and with `dns_zone` each tenant's record in the project's managed zone
(`dns.googleapis.com` enabled). Binding the node account's one role (`roles/container.defaultNodeServiceAccount`)
takes `resourcemanager.projects.setIamPolicy`, which the custom role leaves out: holding it, the operator could
grant itself Owner. Project IAM Admin, bound with the condition beside the role, makes that grant and no other
([Set limits on granting roles](https://cloud.google.com/iam/docs/setting-limits-on-granting-roles)), and no
other role the operator holds may carry `setIamPolicy`, which no condition limits.

**The project is the boundary.** Compute and GKE permissions in a custom role reach every resource of their kind
in the project: the role that lets the operator set its instance's ssh keys or use the node account lets it do
the same to any instance or service account there, and an IAM condition on resource names cannot hold every
call those resources take. Give each install, or each cluster, a project of its own, which is Google's own
advice for separating workloads ([Resource hierarchy](https://cloud.google.com/resource-manager/docs/cloud-platform-resource-hierarchy)),
and grant the roles there alone.

## Reaching it

A box's `access` says how LangSmith is reached. `make access` prints every login and holds one ssh session
open that forwards what is not public; it says the tunnels are open once each listens, and opens the session
again if it drops after it was up.

| `access` | LangSmith at | Before `make up` |
|:--|:--|:--|
| `localhost` (default) | http://localhost:8080, while `make access` runs | nothing |
| `ip` | `https://<address>`, a self-signed certificate | `access_cidrs`, on a cloud |
| `dns` | `https://<domain>`, Let's Encrypt | port 80 open to the internet, and an A record for `domain` at the box's address. On a cloud, `dns_zone` names the zone that holds it and the box keeps the record itself, moving it when a rebuild changes the address and deleting it with `make down` (Permissions says what that needs); unset, `make up` makes the machine, prints its address, and installs once the domain resolves there |
| `tunnel` | `https://<domain>` through a Cloudflare Tunnel | a tunnel with `domain` as its public hostname and `http://traefik.kube-system.svc.cluster.local:80` as its service; its token, which `make up` asks for |

Grafana (http://localhost:3000) and Mission Control (http://localhost:3001) are reached only through `make
access`, with `admin` and a generated password. On the box's address listen ssh (22), k3s's API (6443, client
certificates), the kubelet (10250, authenticated), flannel's overlay (8472/udp, which the cloud rules close),
and Traefik on 80 and 443 for `ip` and `dns`. A cluster's tenant is always `https://<domain>`, through its
own Traefik behind a public load balancer: Let's Encrypt's HTTP challenge must reach port 80, and one Service
cannot hold 443 to a few addresses and leave 80 open, so `access_cidrs` is a box's alone. To hold a tenant to
your network, route it through your own controller on a cluster of your own (`ingress_class`), or put the
cloud's firewall in front of the load balancer.

**Sending traces.** Set `LANGSMITH_ENDPOINT` to LangSmith's address with `/api/v1`, `LANGSMITH_API_KEY` to a
key made in LangSmith (Settings, API Keys), and `LANGSMITH_TRACING=true`. Reading traces back from SmithDB
needs the SDK's newer query methods: Python `langsmith` 0.10.15 or TypeScript 0.8.9 and later ([the SmithDB SDK
migration](https://docs.langchain.com/langsmith/smithdb-sdk-migration)).

**Single sign-on** is ready but not configured: an install runs `authType: mixed` and sets its hostname. Use
`dns` or `tunnel`, since SSO needs HTTPS on a stable name; log in once as the first admin and give that email
an account in your identity provider; register `https://<domain>/api/v1/oauth/custom-oidc/callback`; then turn
on the chart's [OIDC SSO](https://docs.langchain.com/langsmith/self-host-sso). It is one-way, so keep a
[recovery admin login](https://docs.langchain.com/langsmith/self-host-sso-recovery).

## Proving it works

| Command | Answers | Where |
|:--|:--|:--|
| `make verify` | Do traces flow? Ten traces followed hop by hop: accepted, Redis drained, SmithDB flushed, readable, each opened as the UI opens it. Where they stop, that workload's last log lines | box; cluster with `TENANT=` |
| `make soak` | Does it hold its rated load, with readers, for 15 minutes after a 2-minute ramp? `RATE=` sets another rate in runs/s, `DURATION=` the seconds; from the sender when there is one ([Sending from a sender](#sending-from-a-sender)) | box; cluster with `TENANT=` |
| `STEP=1 make soak` | What does it hold? 0.5, 1, 1.5, 2, 3 and 4 times the rating, until a step does not | box |
| `make rated` | Does each size hold its rating past one run expiry, a burst of 1.5 times it and an hour's stalled ingest? About five hours a size | box: on bare metal every size, each held to its machine; on a cloud the installed size |
| `make ceiling` | Where does each size stop above its rating? Steps of 1 to 4 times it until one does not hold, then the highest for 150 minutes; two to four hours a size | the same |

A run holds when the load test's judge says so ([its
README](../../utils/langsmith-load-test/README.md#does-it-work-and-what-does-it-hold)): every run stored,
readable within 30 s, a trace opened within 5 s, ingestion keeping up. Each logs in as the first admin, makes
an API key for the run and revokes it after. An experiment deletes the box's data for each size, so it asks
for the install's name (or takes `CONFIRM=<name>`); stopped part way it continues, and `NEW=1` starts again. Each experiment is a file in [`experiments/`](experiments) and a `make` target of its name in `box/`; its report is written under `results/`, which stays on your machine.

### Sending from a sender

From a laptop the load test's traffic crosses your upload and an ssh tunnel to the install's region: enough for
`make verify`, and for `make soak` at the smaller sizes, but not for a large size's rating and its steps (`xs` to
`xl` at its rating of 500 runs/s sends about 164 Mbit/s at 40 KiB a run, and about 250 through the rating's
burst). `sender = true` gives the install a throwaway machine to send from,
inside its own network, and `make soak` and the experiments then run the load test there; the commands, the
judge and the report are the same, and the results come back to `build/` or `results/` on the laptop.

| | A box (`box/`, on AWS, Azure or Google Cloud) | A cluster (`cluster/`) |
|:--|:--|:--|
| **The sender** | a VM beside the box, in its network: `c7i.xlarge`, `Standard_F4s_v2` or `n4-standard-4` | a pool of one such node, labelled and tainted for the load test alone; on a cluster of your own, any node |
| **Reaches the install** | over ssh to the box's private address, the box admitting the sender's ssh alone, carrying its API and LangSmith's frontend | LangSmith through the tenant's own domain and ingress; the API from inside the cluster, as the `lite-sender` ServiceAccount |
| **Holds** | for the run only: the load test, the operator's kubeconfig and the first admin's login, removed after; the login key never, since your ssh agent is forwarded | the same, in a pod deleted after the run; the ServiceAccount's Roles reach each tenant's two namespaces (read, logs, exec, ingest-queue's replicas) and nothing else |
| **Reached** | by ssh from `admin_cidrs` alone, its host key read from its console as the box's is | through `kubectl`, as the cluster's operator |

Turn it on for the runs that need it, and off after: set `sender = true` in the install's `terraform.tfvars` (or
the cluster's) and `make up`; `sender = false` and `make up`, or `make down`, removes it. It costs its machine's
price while it exists. On bare metal there is no sender to make: send from a machine on the same network as the box.

## Watching it

A box runs Prometheus, Grafana and Mission Control (not at `xs`); where every dashboard and alert comes from is
[ARCHITECTURE.md, Observability](ARCHITECTURE.md#observability-comes-from-upstream-at-the-installed-release).
Grafana's "LangSmith Lite" folder:

| Dashboard | Read it for |
|:--|:--|
| LangSmith Lite health | whether anything is wrong: one tile a signal, green, orange (early) or red (an alert fires) |
| LangSmith Self-Hosted, the chart's own | why: every SmithDB and LangSmith metric in depth |
| Node Exporter Full, Redis, PostgreSQL | the machine and the two stores |

Every health signal is one alert rule from [`install/health.yaml`](install/health.yaml). SmithDB's write latency
(its alert 7) waits for the flush, so its levels move with the install's (3 s on a cloud disk), and the object
writes' own signal says when the disk is the reason ingest falls behind (SIZING.md, The disk). Alerts go nowhere
until you add a contact point in Grafana (email, Slack, a pager). `make status` is the shell's view; Mission
Control gives a health view and a diagnostics bundle for a support case. On a cluster, the cluster's own
monitoring scrapes each tenant by the chart's annotations; alert on the signals and levels in `health.yaml`.

## Changing and upgrading it

Change a setting in the install's `terraform.tfvars` or on the command line, then `make up`: it shows the plan,
asks, and reinstalls only the releases whose values changed. On a cloud the data disk grows and never shrinks,
and the plan refuses a size whose volumes it cannot hold.

An install keeps the exact chart versions it last applied, so changing a setting never upgrades a chart. `make
plan UPGRADE=1` previews the newest version inside each pinned line, and `make up UPGRADE=1` applies it; `make
pins`, in `modules/lite`, shows what each line resolves to. To move to another line, edit
[`install/pins.yaml`](install/pins.yaml), read the chart's changelog, run `make render` in `modules/lite`, then
`make up UPGRADE=1`. Each changed release is upgraded, the stores first, and its migrations run as Jobs before
the new pods. Migrations do not reverse, so take a snapshot first and go one line at a time; with many installs,
upgrade one, watch its health dashboard, then the rest.

Every plan lists each deletion and replacement by Terraform address. If one removes or replaces what holds data
or its credentials (a machine, a data disk, an AWS subnet, a cluster, a node group or pool, a tenant's namespace
or release, a backup vault or instance, a generated password), `make up` also requires the install's or
cluster's name to be typed, or `CONFIRM=<name>`; `YES=1` does not bypass it. Taking a tenant out of `tenants` is
such a change.

`FRESH=1 make up` empties a box and installs it again on the same k3s: its releases, namespaces and volumes go,
k3s and its images stay. It asks for the install's name, or takes `CONFIRM=<name>`.

## Stores of your own

Postgres, Redis and the object store each run beside LangSmith unless `stores` names one of yours: a box's
`lite.stores`, or a tenant's `stores` in `tenants`. Each is chosen on its own, so a tenant on AKS can keep Redis
in its namespace and move Postgres and the object store to Azure.

```hcl
stores = {
  postgres     = { host = "acme.postgres.database.azure.com", user = "langsmith" }
  redis        = { host = "acme.westus2.redis.azure.net", port = 10000, mode = "cluster" }   # Azure Managed Redis, OSS cluster policy
  object_store = { type = "azure", account = "acmelite" }   # or { type = "s3", region = "us-east-1" }, endpoint for not AWS
}
```

Their credentials never go in a tfvars: add one line to the install's `.secrets.env` (a box's as one object,
a cluster's, keyed by tenant), which `bin/lite` passes to Terraform as `TF_VAR_store_credentials`.

```
STORE_CREDENTIALS={"postgres_password":"...","redis_password":"...","object_store_access_key":"..."}
STORE_CREDENTIALS={"customer-a":{"postgres_password":"...","object_store_access_key":"..."}}
```

`object_store_access_key` is the storage account key on Azure, the access key id on S3, which also needs
`object_store_secret_key`. The plan refuses a store named without its credentials, and on a cluster a key that
names no tenant. Terraform reads the line as HCL, so a `${` or `%{` inside a password is written `$${` or `%%{`.

What has to exist before `make up`, made by you:

- **Postgres:** PostgreSQL 18 or later, as SmithDB asks ([SmithDB's metastore](https://docs.langchain.com/langsmith/self-host-smithdb-infrastructure#postgresql-metastore)); the user, the `langsmith` database it owns, and SmithDB's metastore as a second database,
  `smithdb_metastore`, owned by the same user (`database` and `metastore_database` rename them). The user creates
  LangSmith's extensions on first install: `btree_gin`, `btree_gist`, `pgcrypto`, `citext`, `ltree` and `pg_trgm`
  ([External Postgres](https://docs.langchain.com/langsmith/self-host-external-postgres#requirements)); on Azure
  Database for PostgreSQL, allow them in the server's `azure.extensions` first, or the migrations fail. TLS is
  asked (`sslmode=require`) unless `tls = false`, against the certificate roots in the images: Azure's and
  Google Cloud's are there, a private CA is not, and Lite does not wire the chart's `config.customCa` yet. Size
  `max_connections` to the plan's `postgres_max_connections`. Every pod waits up to 5 minutes for Postgres at
  start and then restarts, its log naming the address it could not reach.
- **Redis:** `maxmemory-policy noeviction`: a Redis that evicts drops queued runs. At least the plan's
  `redis_maxmemory_mi`. TLS (`rediss://`) unless `tls = false`. `mode` matches the endpoint: `standalone`;
  `cluster` for a Redis Cluster endpoint (Azure Managed Redis with the OSS cluster policy, an ElastiCache
  configuration endpoint); `cluster_safe` for Azure Managed Redis with the Enterprise cluster policy.
- **The object store:** two buckets (containers on Azure), `smithdb` and `langsmith-blobs`
  (`smithdb_bucket`, `blobs_bucket`). Lite's RustFS expires blobs on their TTL; on your store add the same
  lifecycle rules: objects under `ttl_s/` after `short_ttl_days`, under `ttl_l/` after `long_ttl_days`
  ([Configure blob storage](https://docs.langchain.com/langsmith/self-host-blob-storage)); `make plan` prints
  them with their days. Without them blobs are never deleted. SmithDB deletes its own objects.

A store of yours leaves the install: no pod, no volume, no exporter and no health signal of its own here, and the
fit no longer counts it. Its backups, monitoring, patching and size are then the provider's, and so is its
part of a restore: Postgres's point-in-time restore and SmithDB's bucket have to be brought back to the same
moment, and SmithDB keeps superseded objects for an hour only unless the chart's `smithdb.recoveryStrategy` is
on ([Disaster recovery](https://docs.langchain.com/langsmith/self-host-disaster-recovery)).

Workload identity (an Azure managed identity or IRSA in place of a key) is not built: the chart supports it,
and the upgrade path is a ServiceAccount annotation a tenant.

## Keeping its data

| What | Where | Copy |
|:--|:--|:--|
| traces, payloads, SmithDB's segments; users, projects, the metastore | the box's data disk; a tenant's Retain volumes | a box on a cloud: its daily snapshots; a tenant on EKS, AKS or GKE: its daily backup; elsewhere a disk snapshot, or `pg_dumpall` in the Postgres pod and any S3 client through a port-forward |
| every credential, and a cloud box's login key | Terraform's state on the laptop | beside the backups, every time it changes |
| the license key, a store of your own's credentials | `.secrets.env` on the laptop | where licenses live |
| a store of your own: its data | the provider | the provider's backups ([Stores of your own](#stores-of-your-own)) |

A snapshot is crash-consistent: it captures what a power cut would leave, which Postgres and SmithDB recover
from. A tenant restores through its cloud's backup service into its own namespaces: AWS Backup's namespace
restore, Azure Backup for AKS's restore of the tenant's backup instance, or a Backup for GKE restore plan naming
its namespaces. A backup holds the disk, not the credentials: Postgres's and RustFS's passwords and the JWT
secret are in Terraform's state alone, so a restored disk without the state that made it opens to nobody, and
a cloud box planned from a lost state is a new machine. On GKE a tenant's backup holds its Secrets too, the
credentials it needs to come back, in the backup's Kubernetes configuration, which Backup for GKE encrypts with a key of yours only when the plan names one. A plan
that replaces a box's machine and disk starts with empty stores even if the old disk
survives, until you restore its volume folders; Lite has no restore command, so review a replacing plan and back
up first.

## When it stops

An install stops at the first step that fails, prints the end of its log, and keeps every step's log in
`/var/lib/langsmith-lite/logs/` on the box (root only); `make up` again continues it. On the box, as the ssh user:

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
| `helm-install-<release>` failing on a value | the chart refused it; `make render` shows which, without a machine |
| a pod `OOMKilled` | raise its memory with `resources`, citing what Grafana showed it use |
| lag climbing on a cloud disk while CPU and the disk look idle | object writes queued behind the disk's sync latency ([SIZING.md, The disk](SIZING.md#the-disk)); the box's disk is a provisioned one on every cloud for this |
| `data`: "the data disk is ext4, not XFS" | the disk was formatted before Lite moved to XFS, and Lite will not reformat a disk holding data: `make down`, then `make up` |
| ingest-queue's backlog growing while it uses little CPU | its workers all waiting on SmithDB's flush. On a cloud disk read the object writes' time first (the row above): more workers only lengthen that queue. On a disk of your own with fast writes, raise `ingest_workers_per_cpu` before its CPU |
| Redis's memory climbing toward maxmemory | ingest is behind, or the load is past the rating for longer than the run expiry. Full, Redis refuses writes and ingest stops while every backlog reads 0 ([SIZING.md, Two ceilings](SIZING.md#two-ceilings)) |
| opening a trace slows to seconds with cores to spare, then recovers | small segments waiting for their merge ([SIZING.md, SmithDB's merges](SIZING.md#smithdbs-merges)); "Segments waiting" on the health dashboard shows the pile |
| a read answers 429, "Too many concurrent partitions" | a query that would scan more than 10,000 partitions, such as stats across many projects at once; ask per project, over a bounded time |
| ingest-queue at 0 replicas, nothing ingesting | an experiment stopped during its stall step; `kubectl -n <name> scale deploy/langsmith-ingest-queue --replicas=1` |
| no certificate with `dns`, or on a cluster | the record does not point at the box or load balancer, or port 80 is closed; Traefik's log says which |
| pods that cannot reach each other, with Docker on the box | Docker's FORWARD policy: allow 10.42.0.0/16, or stop Docker |
