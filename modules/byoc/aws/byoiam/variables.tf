variable "regions" {
  description = "AWS regions in this account in which the shared roles may operate LangSmith data planes."
  type        = set(string)

  validation {
    condition     = length(var.regions) > 0 && alltrue([for region in var.regions : can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", region))])
    error_message = "Provide at least one explicit AWS region; wildcards are not allowed."
  }
}

variable "role_names" {
  description = "Optional role name overrides, keyed by role purpose (see the role_names output for the keys). Unset keys keep their default byoc-smith-* names."
  type        = map(string)
  default     = {}

  validation {
    condition = alltrue([for key in keys(var.role_names) : contains([
      "eks-cluster-role", "eks-node-role", "ebs-csi-role", "karpenter-node-role", "karpenter-controller-role",
      "postgres-monitoring-role", "smithdb-metastore-monitoring-role", "workload-iam-role", "postgres-setup-iam-role",
      "smithdb-iam-role", "smithdb-setup-iam-role", "external-secrets-iam-role", "lbc-role", "clickhouse-backup-iam-role",
      "privatelink-lambda-role", "juicefs-csi-iam-role", "playground-iam-role"
    ], key)])
    error_message = "role_names keys must be BYOIAM role purposes, such as eks-cluster-role or workload-iam-role."
  }

  validation {
    condition     = alltrue([for name in values(var.role_names) : can(regex("^[\\w+=,.@-]{1,64}$", name))])
    error_message = "Each role name must be 1-64 characters of letters, digits, and +=,.@_-."
  }
}

variable "karpenter_instance_profile_name" {
  description = "Name of the Karpenter node instance profile."
  type        = string
  default     = "byoc-smith-karpenter-node-profile"

  validation {
    condition     = can(regex("^[\\w+=,.@-]{1,128}$", var.karpenter_instance_profile_name))
    error_message = "The instance profile name must be 1-128 characters of letters, digits, and +=,.@_-."
  }
}

variable "karpenter_controller_policy_name" {
  description = "Name of the customer-managed Karpenter controller policy."
  type        = string
  default     = "byoc-smith-karpenter-controller-policy"

  validation {
    condition     = can(regex("^[\\w+=,.@-]{1,128}$", var.karpenter_controller_policy_name))
    error_message = "The policy name must be 1-128 characters of letters, digits, and +=,.@_-."
  }
}

variable "ebs_kms_key_arns" {
  description = "Optional. Customer-managed KMS key ARNs for EBS volumes: keys of encrypted custom AMI snapshots, including cross-account keys, and the EBS default encryption key. The Karpenter controller and EBS CSI roles may use them through EC2. The key owner must also allow those roles on each key."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.ebs_kms_key_arns) <= 5 && alltrue([for arn in var.ebs_kms_key_arns : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/([0-9a-f-]{36}|mrk-[0-9a-f]{32})$", arn))])
    error_message = "Provide at most five KMS key ARNs."
  }
}

variable "cmk_service_key_arns" {
  description = "Optional. Customer-managed KMS key ARN per data plane service: s3, ebs, eks, rds, elasticache, or secretsmanager."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for service, arn in var.cmk_service_key_arns : contains(["s3", "ebs", "eks", "rds", "elasticache", "secretsmanager"], service) && can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/([0-9a-f-]{36}|mrk-[0-9a-f]{32})$", arn))])
    error_message = "Keys must be s3, ebs, eks, rds, elasticache, or secretsmanager, and values must be KMS key ARNs."
  }
}

variable "permissions_boundary_arn" {
  description = "Optional customer IAM permissions boundary applied to all 16 application/infrastructure roles (not AWS service-linked roles)."
  type        = string
  default     = null

  validation {
    condition     = var.permissions_boundary_arn == null ? true : can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/[a-zA-Z0-9/+=,.@_-]+$", var.permissions_boundary_arn))
    error_message = "Supply an IAM policy ARN without wildcards."
  }
}

variable "service_linked_roles_to_create" {
  description = "AWS service names whose account-level service-linked roles Terraform should create. Leave existing roles out or import them first; see README."
  type        = set(string)
  default     = []

  validation {
    condition = alltrue([for service in var.service_linked_roles_to_create : contains([
      "eks.amazonaws.com", "eks-nodegroup.amazonaws.com", "elasticloadbalancing.amazonaws.com",
      "rds.amazonaws.com", "elasticache.amazonaws.com", "autoscaling.amazonaws.com", "spot.amazonaws.com"
    ], service)])
    error_message = "Select only the documented EKS, ELB, RDS, ElastiCache, Auto Scaling, or Spot service-linked roles."
  }
}

variable "tags" {
  description = "Customer tags for IAM resources. Required IAM ownership tags cannot be overridden."
  type        = map(string)
  default     = {}

  validation {
    condition     = !contains(keys(var.tags), "managed_by")
    error_message = "Do not label customer-owned IAM resources managed_by=langsmith; that tag authorizes provisioning-role mutations."
  }
}

variable "smithdb_migration_writer_principal_arns" {
  description = "Self-hosted to BYOC migration only. IAM role ARNs of self-hosted LangSmith installations that may assume the SmithDB role to write data into the BYOC data plane. Set to [] after the migration."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.smithdb_migration_writer_principal_arns) <= 5 && alltrue([for arn in var.smithdb_migration_writer_principal_arns : can(regex("^arn:aws:iam::[0-9]{12}:(role|user)/[A-Za-z0-9+=,.@_/-]{1,512}$", arn))])
    error_message = "Provide at most five IAM role or user ARNs."
  }
}

variable "workload_migration_source_blob_bucket_arns" {
  description = "Self-hosted to BYOC migration only. S3 bucket ARNs of self-hosted LangSmith installations that will migrate into this data plane. The BYOC role may read these attachments to copy into the data plane. Set to [] after the migration."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.workload_migration_source_blob_bucket_arns) <= 5 && alltrue([for arn in var.workload_migration_source_blob_bucket_arns : can(regex("^arn:aws[a-z-]*:s3:::[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", arn))])
    error_message = "Provide at most five S3 bucket ARNs."
  }
}

variable "workload_migration_source_blob_kms_key_arns" {
  description = "Self-hosted to BYOC migration only. KMS key ARNs that encrypt objects in workload_migration_source_blob_bucket_arns. The workload role may decrypt with them for objects in those buckets; the key owner must also authorize the role on each key. Set to [] after the migration."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.workload_migration_source_blob_kms_key_arns) <= 5 && alltrue([for arn in var.workload_migration_source_blob_kms_key_arns : can(regex("^arn:aws[a-z-]*:kms:[a-z0-9-]+:[0-9]{12}:key/([0-9a-f-]{36}|mrk-[0-9a-f]{32})$", arn))])
    error_message = "Provide at most five KMS key ARNs."
  }
}

variable "dedicated_deployments" {
  description = "Let LangSmith run dedicated deployments. Grants the workload role RDS access to lg- instances."
  type        = bool
  default     = false
}

variable "deployment_builds" {
  description = "Let LangSmith build GitHub deployments and langgraph deploy images in the cluster. Creates the byoc-build-smith-workload-iam-role build role and the byoc-push-smith-workload-iam-role push role, and grants the workload role ECR repository management on lsd/* and access to the deployment source buckets."
  type        = bool
  default     = false
}

variable "ecr_image_mirror_repositories" {
  description = "ECR repositories that LangSmith copies its images into: their prefix, such as langsmith for langsmith/langsmith-backend, and the account_id that owns them if not this account. Creates the byoc-smith-image-mirror-role that copies them. Create the repositories first; see the README."
  type = object({
    prefix     = string
    account_id = optional(string)
  })
  default = null

  validation {
    condition     = var.ecr_image_mirror_repositories == null || can(regex("^[a-z0-9]+(?:[._-][a-z0-9]+)*(?:/[a-z0-9]+(?:[._-][a-z0-9]+)*)*$", var.ecr_image_mirror_repositories.prefix))
    error_message = "The prefix must be an ECR repository name without a trailing slash, such as langsmith or team/langsmith."
  }

  validation {
    condition     = try(var.ecr_image_mirror_repositories.account_id, null) == null || can(regex("^[0-9]{12}$", var.ecr_image_mirror_repositories.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}
