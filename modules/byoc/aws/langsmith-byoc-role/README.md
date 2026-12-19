# LangSmith BYOC - AWS Customer Role

Provisions the IAM roles in **your AWS account** that let the LangSmith control plane stand up and manage BYOC data planes in your account.

This module creates two roles:

| Role | Purpose | Trust |
|------|---------|-------|
| `var.role_name` (you choose) | Assumed by the LangSmith control-plane Crossplane controller to provision and manage resources. | Allow `var.control_plane_reconcile_role_arn`, gated on `sts:ExternalId` |
| `var.break_glass_role_name` (default `LangSmithBYOCBreakGlass`) | Customer-side break-glass role for approved LangChain support engineers during incidents. | Deny by default. Optionally allow the LangSmith BYOCBreakGlass Identity Center permission set, gated on approved user IDs |

## Prerequisites

1. An AWS account where the LangSmith data plane will live, and AWS credentials with permission to create IAM roles and policies in it.
2. Terraform `>= 1.11.0` and the AWS provider `~> 6.0`.
3. The `control_plane_reconcile_role_arn` provided by LangChain.
4. The external ID provided in the LangSmith UI under **Settings > Data Planes**. Copy this value and pass it as `external_id`; do not generate your own value. It is used in the trust policy `sts:ExternalId` condition and must exactly match the value provided by LangSmith.
5. For break-glass access, the LangChain engineer Identity Store user IDs and LangChain email addresses provided by LangChain.

Current LangSmith control-plane role values:

| Control-plane region | `control_plane_reconcile_role_arn` |
|----------------------|------------------------------------|
| `us-east-2` | `arn:aws:iam::808407022534:role/LangSmithCrossPlaneRole` |

## Usage

### As a root module

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "us-west-2"
}

variable "external_id" {
  description = "External ID copied from Settings > Data Planes in the LangSmith UI."
  type        = string
}

module "langsmith_byoc_role" {
  source = "github.com/langchain-ai/terraform//modules/byoc/aws/langsmith-byoc-role?ref=main"

  role_name                        = "langsmith-byoc"
  control_plane_reconcile_role_arn = "arn:aws:iam::<langsmith-account-id>:role/<crossplane-irsa-role>"
  external_id                      = var.external_id

  break_glass_identitystore_user_ids = [
    "<langchain-identity-store-user-id>",
  ]
  break_glass_source_identities = [
    "<langchain-engineer-email>",
  ]

  tags = {
    Environment = "prod"
    ManagedBy   = "terraform"
  }
}

output "role_arns" {
  value = {
    crossplane  = module.langsmith_byoc_role.crossplane_role_arn
    break_glass = module.langsmith_byoc_role.break_glass_role_arn
  }
}
```

Before applying, set the input in your root module's `terraform.tfvars`, replacing the placeholder with the value copied from **Settings > Data Planes**:

```hcl
external_id = "<external-id-copied-from-langsmith>"
```

After `terraform apply`, share the `crossplane_role_arn` and `break_glass_role_arn` outputs with the LangChain team.

We recommend keeping Terraform state in remote storage when possible, rather than storing it only on a local workstation.

By default, the Crossplane role does not include permissions to delete LangSmith-managed resources. Set `allow_delete_permissions = true` before teardown to grant those resource deletion permissions.

### Customer-supplied VPC (BYOVPC)

Set the following inputs when the customer manages the base network, using the VPC IDs supplied to LangSmith:

```hcl
allow_vpc_creation_permissions = false
vpc_ids                        = [module.langsmith_byovpc.vpc_id]
```

Here `module.langsmith_byovpc` is an instance of the [`BYOVPC reference module`](../byovpc/README.md). For an existing VPC, supply its ID directly. At least one VPC ID is required.

This removes permissions to create or manage VPCs, subnets, Internet and NAT gateways, Elastic IPs, route tables and routes, network ACLs, customer-side VPC endpoints, VPC flow logs, and Network Firewall. It retains EC2 discovery, tagged workload security groups, PrivateLink endpoint services, and workload ENI detachment. Security-group creation is limited to the supplied VPC IDs in your account.

With `allow_delete_permissions = true`, BYOVPC mode permits deletion of tagged workload security groups and endpoint services, plus termination of matching Karpenter instances. It does not restore base-network deletion permissions. `allow_vpc_creation_permissions` defaults to `true` for compatibility with LangSmith-managed VPCs.

### Customer-managed IAM (BYOIAM)

Set `allow_iam_management_permissions = false` when supplying your own IAM
resources, for example with the [BYOIAM module](../byoiam/README.md). The default
is `true`, preserving LangChain-managed IAM provisioning.

The data plane management role then no longer has IAM
creation, tagging, policy attachment, inline-policy, policy-version,
instance-profile mutation, or deletion permissions, including service-linked
role creation. `allow_delete_permissions = true` still allows non-IAM teardown.

When using this configuration, you will need to pre-create the required roles, policies, instance profiles, and service-linked roles before deploying a data plane.

When you use the BYOIAM module, always pass its outputs to this module. With
default names the grants are redundant; with custom names they are required, so
this role can still read and pass them:

```hcl
byoiam_role_arns                       = values(module.byoiam.role_arns)
byoiam_instance_profile_name           = module.byoiam.karpenter_instance_profile_name
byoiam_karpenter_controller_policy_arn = module.byoiam.karpenter_controller_policy_arn
```

### Customer-managed KMS keys

To encrypt a new data plane with your own KMS keys, set `cmk_service_key_arns`
to a key ARN for each service: `s3`, `ebs`, `eks`, `rds`, `elasticache`, or `secretsmanager`.
Several services may share one key. The keys apply only to data planes created
after you set them. Existing data planes keep their current encryption.

```hcl
cmk_service_key_arns = {
  s3             = "arn:aws:kms:us-east-1:111122223333:key/<data-key-id>"
  rds            = "arn:aws:kms:us-east-1:111122223333:key/<data-key-id>"
  elasticache    = "arn:aws:kms:us-east-1:111122223333:key/<data-key-id>"
  secretsmanager = "arn:aws:kms:us-east-1:111122223333:key/<data-key-id>"
  ebs            = "arn:aws:kms:us-east-1:111122223333:key/<data-key-id>"
  eks            = "arn:aws:kms:us-east-1:111122223333:key/<infra-key-id>"
}
```

The role may use each key only through its own service: EC2 for `ebs`, EKS for
`eks`, RDS and Secrets Manager for `rds`, ElastiCache for `elasticache`, and
Secrets Manager for `secretsmanager`. The `secretsmanager` key encrypts the
LangSmith application secrets in Secrets Manager. It may create grants only for
AWS resources, and only through the key's service, except on the `elasticache`
key: ElastiCache's grant request carries no matching `kms:ViaService`, so that
grant is limited to AWS resources only. It may also read each key's policy,
so LangSmith can check the policy before it creates the data plane. The `s3` key
needs no grant on this role. If you use the [BYOIAM module](../byoiam/README.md), set the same
`cmk_service_key_arns` there.

Keep the keys in the data plane region. For a key in the data plane account, with
the default key policy statement that enables IAM permissions, the IAM grants
above are enough for the roles. The `ebs` key policy must also allow the Auto Scaling service-linked role,
and the `s3` key policy must allow VPC flow log delivery:

```json
[
  {
    "Sid": "AllowAutoScalingEBS",
    "Effect": "Allow",
    "Principal": { "AWS": "arn:aws:iam::<account-id>:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling" },
    "Action": ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"],
    "Resource": "*"
  },
  {
    "Sid": "AllowAutoScalingEBSGrants",
    "Effect": "Allow",
    "Principal": { "AWS": "arn:aws:iam::<account-id>:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling" },
    "Action": "kms:CreateGrant",
    "Resource": "*",
    "Condition": { "Bool": { "kms:GrantIsForAWSResource": "true" } }
  },
  {
    "Sid": "AllowVPCFlowLogDelivery",
    "Effect": "Allow",
    "Principal": { "Service": "delivery.logs.amazonaws.com" },
    "Action": ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:DescribeKey"],
    "Resource": "*",
    "Condition": { "StringEquals": { "aws:SourceAccount": "<account-id>" } }
  }
]
```

`AllowVPCFlowLogDelivery` is needed only when LangSmith manages the VPC.

A key in another AWS account also needs key policy statements that allow this
role and each BYOIAM role. LangSmith cannot read the policy of a key in another
account, so it checks only that the key exists and is enabled.

For an `ebs` key in another account, the key policy statements for the Auto
Scaling service-linked role are not enough. Allow the data plane account to call
`kms:CreateGrant` in the key policy, then create a grant for the role from the
data plane account:

```sh
aws kms create-grant \
  --region <region> \
  --key-id <ebs-key-arn> \
  --grantee-principal arn:aws:iam::<data-plane-account-id>:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling \
  --operations Encrypt Decrypt ReEncryptFrom ReEncryptTo GenerateDataKey GenerateDataKeyWithoutPlaintext DescribeKey CreateGrant
```

If you disable a key or remove these statements, every service that uses it
stops working. For example, without the `ebs` key new nodes cannot start, and
without the `rds` key the databases cannot read their data.

### Naming and permissions boundaries

Set `break_glass_role_name` when your naming convention does not allow
`LangSmithBYOCBreakGlass`, and share the resulting `break_glass_role_arn` output
with LangChain. Set `permissions_boundary_arn` to attach your permissions
boundary to both roles when Terraform creates them. The boundary limits what the
provisioning role can do, so confirm it allows the actions in this module's
policies.

### Self-hosted to BYOC migration

When migrating a self-hosted LangSmith installation into a BYOC data plane, set
`allow_self_hosted_migration_permissions = true` for the duration of the
migration.

The data plane can then accept a VPC peering connection from the SH instance.

Set the flag back to `false` once LangChain
confirms the migration is complete.

### Enabling break-glass assume-role access

`LangSmithBYOCBreakGlass` defaults to `Deny`. To allow an approved LangChain engineer to assume the role, set `allow_break_glass_access = true` and include that engineer's Identity Store user ID and SourceIdentity email (the engineer will provide it to you):

```hcl
allow_break_glass_access = true

break_glass_identitystore_user_ids = [
  "<langchain-identity-store-user-id>",
]

break_glass_source_identities = [
  "<langchain-engineer-email>",
]
```

The Identity Store user ID is the strict authorization boundary. The SourceIdentity value is the service identity used for CloudTrail readability and should match the engineer's LangChain email.

Set `allow_break_glass_access` back to `false`, and remove the allowed identities when the break glass access is complete.

### Public-internet ingress

If your deployment exposes the LangSmith data plane on the public internet (Route 53 public hosted zones + ACM public certs), set:

```hcl
allow_public_ingress = true
```

This grants the additional Route 53 public-zone permissions needed for ACM DNS-01 validation. Leave it off (the default) for private/VPC-only deployments.

## Inputs

| Variable | Type | Required | Default | Description |
|----------|------|----------|---------|-------------|
| `role_name` | `string` | yes | - | Name of the Crossplane-assumed IAM role created in your account. |
| `control_plane_reconcile_role_arn` | `string` | yes | - | ARN of the LangSmith control-plane principal trusted to assume the role. |
| `external_id` | `string` | yes | - | External ID copied from **Settings > Data Planes** in LangSmith. Must match exactly; used for the `sts:ExternalId` trust condition. |
| `break_glass_identitystore_user_ids` | `list(string)` | no | `[]` | IAM Identity Center user IDs allowed to assume the customer-side break-glass role. Empty lists are replaced with a non-matching dummy value in the trust policy. |
| `break_glass_source_identities` | `list(string)` | no | `[]` | SourceIdentity values allowed when assuming the customer-side break-glass role. Empty lists are replaced with a non-matching dummy value in the trust policy. |
| `allow_break_glass_access` | `bool` | no | `false` | Allows approved LangSmith Identity Center users to assume the customer-side break-glass role. |
| `langsmith_control_plane_account_id` | `string` | no | `808407022534` | AWS account ID of the LangSmith control plane. |
| `langsmith_byoc_break_glass_principal_arn_patterns` | `list(string)` | no | BYOCBreakGlass SSO role patterns | IAM principal ARN patterns for LangSmith Identity Center BYOC break-glass sessions. |
| `tags` | `map(string)` | no | `{}` | Tags applied to all roles and policies. |
| `allow_public_ingress` | `bool` | no | `false` | Grants the Route 53 public-zone permissions needed when exposing the data plane on the public internet. |
| `allow_delete_permissions` | `bool` | no | `false` | Grants permissions needed to delete LangSmith-managed resources during teardown. |
| `allow_vpc_creation_permissions` | `bool` | no | `true` | Grants base-network management permissions. Set to `false` for a customer-supplied VPC. |
| `allow_iam_management_permissions` | `bool` | no | `true` | Grants IAM creation, mutation, and deletion permissions. Set to `false` for customer-managed IAM. |
| `cmk_service_key_arns` | `map(string)` | no | `{}` | Customer-managed KMS key per data plane service (`s3`, `ebs`, `eks`, `rds`, `elasticache`, `secretsmanager`) for new data planes. |
| `allow_self_hosted_migration_permissions` | `bool` | no | `false` | Grants VPC peering acceptance and SmithDB role trust updates for a self-hosted to BYOC migration. |
| `vpc_ids` | `set(string)` | no | `[]` | Customer VPC IDs allowed for tagged workload security-group creation; required when `allow_vpc_creation_permissions = false`. |

## Outputs

| Output | Description |
|--------|-------------|
| `crossplane_role_arn` | ARN of the Crossplane-assumed control role. |
| `break_glass_role_arn` | ARN of the customer-side LangSmith BYOC break-glass role. |

## Security model

### Crossplane control role

The role's trust policy allows exactly one principal (`var.control_plane_reconcile_role_arn`) and requires the matching `sts:ExternalId`.

The attached permissions are split into managed policies, scoped to the AWS surface Crossplane needs to operate a LangSmith data plane:

| Policy suffix | Surface |
|---------------|---------|
| `-vpc` | Base networking by default; reduced workload security-group and endpoint-service permissions in BYOVPC mode |
| `-ec2-eni` | Workload ENI detachment, Network Firewall in managed-network mode, and optional network/Karpenter deletion permissions |
| `-iam` | IAM role lifecycle for the data plane (EKS, IRSA, Karpenter, etc.) |
| `-iam-karpenter-eks-profiles` | EC2 instance profiles for Karpenter and EKS, plus the Karpenter controller customer-managed policy |
| `-eks` | EKS cluster, node groups, add-ons |
| `-elbv2` | Application Load Balancers for ingress |
| `-data` | RDS (Postgres), Secrets Manager, KMS |
| `-storage` | S3 (trace blobs, `langgraph deploy` sources), ElastiCache (Redis) |
| `-lambda` | Lambda + EventBridge for periodic jobs, ECR repositories for deployment builds, and reading which ECR repositories exist for a customer image registry |
| `-dns` | Route 53, ACM (private by default; public when `allow_public_ingress = true`) |

The exact statements are in `policies/*.json`. An inline `-observability` policy covers the CloudWatch log group and Amazon Managed Prometheus workspace for deployment observability; LangSmith keeps both, and the roles and Pod Identity associations that ship to them, when observability is turned off. The same policy lets LangSmith tag and set retention on the EKS control plane log group `/aws/eks/<name>-smith-eks/cluster` that EKS creates; it never creates or deletes that group. With CLI builds, LangSmith creates the `<name>-smith-deployment-sources` bucket for `langgraph deploy` sources, the `<name>-push-smith-workload-iam-role` push role, and an ECR repository `lsd/<deployment>/local` for each deployment. It deletes a deployment's repository with the deployment, and keeps the bucket when CLI builds are turned off. With a customer image registry, LangSmith checks that its ECR repositories exist, in this or another account, before it creates a data plane, and without BYOIAM creates the `<name>-smith-image-mirror-role` that copies images into them. When BYOIAM custom names are set, an inline `-byoiam` policy adds read and pass grants on those exact ARNs. When `cmk_service_key_arns` is set, an inline `-cmk` policy adds use of each exact key ARN through its own AWS service.

### Break-glass role

The `LangSmithBYOCBreakGlass` role exists so that, during an incident, approved LangChain support engineers can assume into your account with a documented, auditable scope.

The trust policy defaults to `Effect = "Deny"`. When `allow_break_glass_access = true`, it allows the LangSmith control plane account root, but only when all of these conditions match:

- the caller is an `AWSReservedSSO_BYOCBreakGlass_*` IAM Identity Center role in the LangSmith control plane account
- `identitystore:UserId` is in `break_glass_identitystore_user_ids`
- `sts:SourceIdentity` is in `break_glass_source_identities`

The Identity Store user ID will be provided to you by a langchain user, and ensures that only their credentials can be used to assume the role.
The source identity email will be added for better auditing in CloudTrail.

The break-glass role only carries an inline `eks:DescribeCluster` permission on `*-smith-eks` clusters at the module layer. Kubernetes access is controlled separately with EKS access entries in each target cluster and region.

## Operational notes

- The Crossplane role's permissions are intentionally broad within the listed surfaces. Tightening them further breaks the control plane's ability to reconcile the data plane on upgrades. If you need tighter scope, discuss with LangChain first.
- Delete permissions are disabled by default. Enable `allow_delete_permissions` only when tearing down LangSmith-managed resources, then disable it again after teardown.
- `data.aws_caller_identity.current` is used at plan time to template account IDs into the policies. Run `terraform apply` from credentials in the **target** account, not the LangSmith control-plane account.
- Removing this module will delete both roles and all attached policies. The LangSmith data plane will lose all control-plane reconciliation; do not apply destroys without coordinating with LangChain.

## License

Apache 2.0 - see the repository [LICENSE](../../../../LICENSE).
