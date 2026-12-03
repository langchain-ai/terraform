# Lite permissions

> **Status:** current · **Last verified:** 2026-12-03

What the identity that runs `make up` and `make down` needs, for each shape and cloud: the least privilege in
a file, how to create and assign it, what is broad and why, and the account settings an administrator makes
once. A bare-metal box needs no cloud identity, only ssh and sudo on its machine ([OPERATE.md, A box on bare
metal](OPERATE.md#a-box-on-bare-metal)); a cluster of your own (`existing`) needs only what its kubeconfig
grants. Each file is written from the resources its root and the modules it calls make. A denial during
`make up` names the action and the resource it needs.

| | Files | Scoped by |
|:--|:--|:--|
| A box on AWS | `box/aws/iam-policy-1.json`, `-2.json` | the `langsmith-lite` tag the identity carries, which must equal the install's name |
| A box on Azure | [`box/azure/role.json`](box/azure/role.json), [`role-assignment-condition.txt`](box/azure/role-assignment-condition.txt) | the resource types the box makes; the backup's role assignments, under a second role held to two roles |
| A box on Google Cloud | [`box/gcp/role.yaml`](box/gcp/role.yaml) | the permissions the box's resources take, in its project; no role granted, no service account made |
| A cluster on EKS | `cluster/aws/iam-policy-1.json` to `-4.json` | the `langsmith-lite` tag, which must equal the cluster's name; IAM by the cluster's name |
| A cluster on AKS | [`cluster/azure/role.json`](cluster/azure/role.json), [`role-assignment-condition.txt`](cluster/azure/role-assignment-condition.txt) | the resource types the cluster makes; the backup's role assignments, under a second role held to six roles |
| A cluster on GKE | [`cluster/gcp/role.yaml`](cluster/gcp/role.yaml), [`role-grant-condition.yaml`](cluster/gcp/role-grant-condition.yaml) | the permissions the cluster's resources take; the node account's grant, under a second role held to that one role |

## AWS

A managed policy holds 6,144 characters without spaces, so each AWS policy is parts: every statement as
written, none merged, since merging statements that share a condition let `ec2:RunInstances` reach any
subnet. `make check` fails when a part outgrows the limit, when the box makes a resource its policy has no
statement for, or when a statement that changes something lacks the tag beyond the named few (the discovery
reads; a launch's AMI and the network interface it creates; the snapshot role read by name; the cluster's KMS
alias by name; AWS Backup's `backup-storage:MountCapsule`, which AWS documents only on every resource).

Every statement that creates requires the identity's tag in the request (`aws:RequestTag/langsmith-lite`), and
every statement that changes or deletes requires it on the resource (`aws:ResourceTag/langsmith-lite`), each
compared with `${aws:PrincipalTag/langsmith-lite}`. Give each install, or each cluster, an identity of its own
with that tag set to its name, and prevent operators from overriding it with session tags.

```bash
cd modules/lite
for i in 1 2; do aws iam create-policy --policy-name langsmith-lite-box-$i --policy-document file://box/aws/iam-policy-$i.json; done
for i in 1 2; do aws iam attach-role-policy --role-name <role> --policy-arn arn:aws:iam::<account>:policy/langsmith-lite-box-$i; done
aws iam tag-role --role-name <role> --tags Key=langsmith-lite,Value=<install-name>
aws dlm create-default-role --resource-type snapshot   # once an account, by an administrator
```

**A box** makes its network, instance, data volume, address, key pair and daily snapshots, and never an IAM
role: a role it could make, it could make trust itself (David Cisneros, terraform#609). Its snapshots run as
AWS's default Data Lifecycle Manager role, which an administrator makes once; in an account that refuses an
untagged role, make `AWSDataLifecycleManagerDefaultRole` by hand with the required tags, trusting
`dlm.amazonaws.com`, with `arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole` attached.
That role reaches every volume in the account: give each Lite an account of its own, or scope the role to the
tag. `backup_snapshot_days = 0` needs no role. The instance launches, and its security group is made, only in a
subnet and VPC carrying the tag, the network the box makes; with `subnet_id`, add a statement allowing
`ec2:RunInstances` on that subnet's ARN and `ec2:CreateSecurityGroup` on its VPC's. `make up` reads the
instance's host key from its console (`ec2:GetConsoleOutput`, on its own instance).

**A cluster** runs the `terraform-aws-modules` EKS and VPC modules, which make IAM roles and an OIDC provider:
creating a role is inherent. The policy holds it to roles named for the cluster (`<name>-*`, the EBS CSI
driver's `AmazonEKSTFEBSCSIRole-<name>`, the VPC module's flow-log role), attaches only the managed policies
EKS, its nodes, the CNI, the EBS CSI driver and AWS Backup take, and passes the roles only to EKS and EC2, the
flow-log role only to VPC Flow Logs and the backup role only to AWS Backup. Create its four parts as the box's
two, with `langsmith-lite-cluster-$i`, and tag the identity with the cluster's name. AWS Backup must be opted in
to Amazon EKS once in each Region, an account setting (AWS Backup, Settings, Service opt-in) the cluster leaves
alone.

## Azure

A custom role holds the resource types each root makes and nothing outside them, and grants no role. Each root
makes role assignments for the backup's identities, so the operator also holds Role Based Access Control
Administrator, assigned with the condition beside the role, which holds it to the roles named: Microsoft's way
to delegate role assignments ([Delegate Azure role assignment management with
conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-portal)).
Without the condition that second assignment could grant any role in the subscription, so make it only with the
condition, and audit it as you would any role that assigns roles. Set the subscription in `AssignableScopes`
first.

```bash
cd modules/lite
az role definition create --role-definition @box/azure/role.json
az role assignment create --assignee <operator> --role "LangSmith Lite box operator (Azure)" --scope /subscriptions/<id>
az role assignment create --assignee <operator> --role "Role Based Access Control Administrator" --scope /subscriptions/<id> \
  --condition "$(cat box/azure/role-assignment-condition.txt)" --condition-version 2.0
```

**A box** makes one resource group: its network, VM, data disk and backup vault. The vault takes Disk Backup
Reader on the data disk and Disk Snapshot Contributor on the group, the two roles its condition allows;
`backup_snapshot_days = 0` needs neither, nor the second assignment. Microsoft.DataProtection and
Microsoft.Compute must be registered in the subscription, which an administrator does once.

**A cluster** makes the AKS cluster and its node pools, the audit log's workspace and diagnostic setting, and
the tenants' backup: a backup vault, its storage account, the backup extension, Trusted Access, and the role
assignments Microsoft lists for Azure Backup for AKS (Reader, Contributor on the snapshots' group for the
cluster's identity, Storage Account Contributor for the extension, Disk Snapshot Contributor, Data Operator for
Managed Disks and Storage Blob Data Contributor for the vault), the six roles its condition allows. The
condition holds the role, not the scope: Contributor is among them, for the snapshots' group, and the condition
cannot hold it there. AKS makes its `MC_` group under its own identity. Register Microsoft.ContainerService,
Microsoft.DataProtection and Microsoft.KubernetesConfiguration once.

## Google Cloud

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
subnetwork's network), a fixed address, the instance, its data disk and a snapshot schedule, and reads the
instance's serial console, where `make up` finds the ssh host key the instance made. It grants no role and makes
no service account: the instance runs with none. Every permission in the role exists and is allowed in custom
roles (checked against the project's testable permissions, 2026-12-03); Google marks
`compute.addresses.setLabels`'s support as testing. The snapshots the schedule keeps after `make down` are
deleted by hand (`compute.snapshots.delete`, not in the role). The role is written from the resources `box/gcp`
makes and not yet run as the only identity of an install.

**A cluster** makes its network, router, Cloud NAT, the GKE cluster and node pools, a node service account, and
a Backup for GKE plan for each tenant. Binding the node account's one role
(`roles/container.defaultNodeServiceAccount`) takes `resourcemanager.projects.setIamPolicy`, which the custom
role leaves out: holding it, the operator could grant itself Owner. Project IAM Admin, bound with the condition
beside the role, makes that grant and no other ([Set limits on granting
roles](https://cloud.google.com/iam/docs/setting-limits-on-granting-roles)); no other role the operator holds
may carry `setIamPolicy`, which no condition limits. Google marks `compute.networks.update`'s support in custom
roles as testing, so it can change.
