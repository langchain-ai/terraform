# AWS BYOIAM

Use this module to create the LangSmith BYOC IAM roles, their
policies, and a Karpenter instance profile. 

Apply **once per AWS account** for all
configured regions and data planes.

## Usage

Use Terraform >= 1.7 and AWS provider 6.x, authenticated to your AWS account
with permission to provision IAM resources.

Example:
```hcl
module "byoiam" {
  source = "github.com/langchain-ai/terraform//modules/byoc/aws/byoiam?ref=main"

  regions = ["us-east-1", "us-west-1"]
}
```

| Input | Purpose |
| --- | --- |
| `regions` | AWS regions where data planes are to be deployed. |
| `permissions_boundary_arn` | Optional boundary for all roles. |
| `role_names` | Optional. Custom names for some or all roles, keyed by role purpose (the keys of the `role_names` output). Unset keys keep the default `byoc-smith-*` names. |
| `karpenter_instance_profile_name` | Optional. Custom name for the Karpenter instance profile. |
| `karpenter_controller_policy_name` | Optional. Custom name for the Karpenter controller policy. |
| `ebs_kms_key_arns` | Optional. Customer-managed KMS keys for EBS volumes: keys of encrypted custom AMI snapshots and the EBS default encryption key. The Karpenter controller and EBS CSI roles may use them through EC2. The key owner must also allow those roles. |
| `cmk_service_key_arns` | Optional. Customer-managed KMS key per data plane service (`s3`, `ebs`, `eks`, `rds`, `elasticache`, `secretsmanager`) for new data planes. Set the same map as in the BYOC role module. |
| `service_linked_roles_to_create` | Missing service-linked roles to create. Defaults to none. Import existing roles or leave them out. |
| `smithdb_migration_writer_principal_arns` | Optional. Self-hosted LangSmith roles or users that may assume the SmithDB role during a self-hosted to BYOC migration. Set to `[]` after the migration. |
| `workload_migration_source_blob_bucket_arns` | Optional. Self-hosted blob buckets the workload role may read to copy run attachments during a migration. Set to `[]` after the migration. |
| `workload_migration_source_blob_kms_key_arns` | Optional. KMS keys of those buckets. The workload role may decrypt objects of those buckets only. |
| `dedicated_deployments` | Optional. Let LangSmith run dedicated deployments. See [Dedicated deployments](#dedicated-deployments). |
| `deployment_builds` | Optional. Let LangSmith build GitHub deployments and `langgraph deploy` images in the cluster. See [Deployment builds](#deployment-builds). |
| `deployment_observability` | Optional. Let LangSmith turn on deployment observability. See [Deployment observability](#deployment-observability). |
| `tags` | Customer tags. `managed_by` is reserved and enforced as `customer`. |

## Provisioning requirements
Prepare service-linked roles for EKS, node groups, ELB, RDS, ElastiCache,
  Auto Scaling, and Spot where needed.

Create these resources, then set `allow_iam_management_permissions = false`
in the [customer provisioning-role module](../langsmith-byoc-role/README.md).
At time of data plane creation, toggle off IAM role creation.

Engine: the shared workload role includes native Bedrock inference and Mantle
access, and trusts Engine service accounts. Engine remains opt-in per data plane.

Bulk export: the shared workload role may assume roles tagged
`LangSmithBulkExport=true` that require `sts:ExternalId`. LangSmith sends the
workspace ID as the external ID.

The outputs expose the shared role names and ARNs, Karpenter instance profile
name, and Karpenter controller policy ARN.

### Dedicated deployments

Each dedicated LangGraph deployment gets its own RDS Postgres instance,
`lg-<id>`, which LangSmith creates, resizes and deletes in the data plane's
subnet group. Set `dedicated_deployments = true` and run `terraform apply`
before LangSmith turns dedicated deployments on for a data plane.

The workload role then gets RDS access to `lg-*` instances in every data plane
of the account. It can tag any `lg-*` instance and then modify or delete it, so
don't name your own RDS instances `lg-*`. It can't change instances tagged
`managed_by=langsmith`.

Before you set it back to `false`, delete the dedicated deployments and have
LangSmith turn the feature off. Instances LangSmith can't delete keep running
and billing in your account.

### Deployment builds

`deployment_builds = true` lets LangSmith build GitHub deployments and
`langgraph deploy` images in the cluster. It creates the build role
`byoc-build-smith-workload-iam-role` and the push role
`byoc-push-smith-workload-iam-role`, which `role_names` can't rename, and
grants the workload role access to `lsd/*` ECR repositories and the deployment
source buckets. Run `terraform apply` before LangSmith turns builds on, and
have LangSmith turn them off before you set it back to `false`. Don't name your
own ECR repositories `lsd/*`.

### Deployment observability

`deployment_observability = true` lets LangSmith show Monitoring charts and
searchable runtime and build log history for each LangGraph deployment. It
creates the Fluent Bit role `byoc-logs-smith-workload-iam-role` and the metrics
collector role `byoc-metrics-smith-workload-iam-role`, which `role_names` can't
rename. Fluent Bit writes to the `*-smith-deployment-logs` CloudWatch log
groups, and the collector writes to Amazon Managed Prometheus workspaces tagged
`managed_by: langsmith`. The workload role gets read access to both. LangSmith
creates the log group, the workspace and the Pod Identity associations. Also
set `deployment_observability` in the BYOC role module. Run `terraform apply`
before LangSmith turns observability on, and have LangSmith turn it off before
you set it back to `false`.

### Custom names

Use `role_names`, `karpenter_instance_profile_name`, and
`karpenter_controller_policy_name` when your organization requires its own IAM
naming convention, for example a mandatory prefix:

```hcl
module "byoiam" {
  source = "github.com/langchain-ai/terraform//modules/byoc/aws/byoiam?ref=main"

  regions                  = ["us-east-1"]
  permissions_boundary_arn = "arn:aws:iam::<account-id>:policy/<boundary>"
  role_names = {
    eks-cluster-role        = "ACME-langsmith-eks-cluster"
    postgres-setup-iam-role = "ACME-langsmith-postgres-setup"
  }
  karpenter_instance_profile_name  = "ACME-langsmith-karpenter-node"
  karpenter_controller_policy_name = "ACME-langsmith-karpenter-controller"
}
```

IAM role names are limited to 64 characters. Custom names do not match the
provisioning role's default `*-smith-*` allowlists. Always pass these outputs
to the [customer provisioning-role module](../langsmith-byoc-role/README.md);
with default names the grants are redundant, with custom names they are required:

```hcl
byoiam_role_arns                       = values(module.byoiam.role_arns)
byoiam_instance_profile_name           = module.byoiam.karpenter_instance_profile_name
byoiam_karpenter_controller_policy_arn = module.byoiam.karpenter_controller_policy_arn
```

Keep the `role_names` and `karpenter_instance_profile_name` outputs until you
create the data plane; you paste them into the data plane setup in LangSmith.
You do not paste the Karpenter controller policy name into LangSmith. The
provisioning role still reads that policy, so pass its ARN as shown above.
