#------------------------------------------------------------------------------
# The IAM roles an EKS cluster for Lite runs on, each trusting one AWS service and carrying only AWS's own
# managed policies for it, named for the cluster. An administrator applies this once a cluster, as a root of
# its own, and the operator who runs make up then makes no role and writes no policy (OPERATE.md,
# Permissions). With an operator allowed to make roles and write their policies, a role it made could trust
# the cluster's pods, or the operator itself, and reach past the install: a permissions boundary held that
# only as far as its own list of actions on every resource (Robin, @robin-agent, terraform#591). The cluster
# root (../) applies this same module itself when the identity running it may make roles.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.33.0, < 7.0.0"
    }
  }
}

variable "name" {
  type        = string
  description = "The cluster's name, as the cluster root's name: every role is <name>-<role>."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,40}[a-z0-9]$", var.name))
    error_message = "name must be the cluster's name: lowercase letters, digits and hyphens, at most 42 characters."
  }
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "Tags on every role, as the account requires. The cluster root's provider adds its own."
}

data "aws_partition" "this" {}
data "aws_region" "this" {}
data "aws_caller_identity" "this" {}

locals {
  policy = "arn:${data.aws_partition.this.partition}:iam::aws:policy"
  roles = {
    # The control plane, as the eks module makes it for a standard cluster.
    cluster = { service = "eks.amazonaws.com", actions = ["sts:AssumeRole", "sts:TagSession"], policies = ["AmazonEKSClusterPolicy"] }
    # Every node group's nodes: kubelet, the VPC CNI and image pulls, as the eks module's node groups take.
    nodes = { service = "ec2.amazonaws.com", actions = ["sts:AssumeRole"], policies = ["AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryReadOnly"] }
    # The EBS CSI driver's controller, through EKS Pod Identity: its trust names no cluster, so the role can
    # exist before the cluster does, which an OIDC trust could not.
    # Held to this cluster's driver: Pod Identity tags each session with the cluster, namespace and service
    # account it is for, and a trust naming only the service let any association anywhere in the account take
    # the role on. The cluster by its ARN, not its name, which another region's cluster could share; so the
    # roles are made in the cluster's region.
    ebs-csi = {
      service = "pods.eks.amazonaws.com", actions = ["sts:AssumeRole", "sts:TagSession"], policies = ["service-role/AmazonEBSCSIDriverPolicy"]
      condition = { StringEquals = {
        "aws:RequestTag/eks-cluster-arn"            = "arn:${data.aws_partition.this.partition}:eks:${data.aws_region.this.region}:${data.aws_caller_identity.this.account_id}:cluster/${var.name}"
        "aws:RequestTag/kubernetes-namespace"       = "kube-system"
        "aws:RequestTag/kubernetes-service-account" = "ebs-csi-controller-sa"
      } }
    }
    # AWS Backup for EKS: the tenants' daily backup and its restore.
    backup = { service = "backup.amazonaws.com", actions = ["sts:AssumeRole"], policies = ["service-role/AWSBackupServiceRolePolicyForBackup", "service-role/AWSBackupServiceRolePolicyForRestores"] }
    # VPC Flow Logs into the cluster's log group; its policy is below, AWS having no managed one for it.
    flow-log = { service = "vpc-flow-logs.amazonaws.com", actions = ["sts:AssumeRole"], policies = [] }
  }
  attachments = merge([for role, r in local.roles : { for p in r.policies : "${role}/${p}" => { role = role, arn = "${local.policy}/${p}" } }]...)
}

resource "aws_iam_role" "this" {
  for_each = local.roles
  name     = "${var.name}-${each.key}"
  tags     = var.tags
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [merge(
      { Effect = "Allow", Principal = { Service = each.value.service }, Action = each.value.actions },
      try({ Condition = each.value.condition }, {}),
    )]
  })
}

resource "aws_iam_role_policy_attachment" "this" {
  for_each   = local.attachments
  role       = aws_iam_role.this[each.value.role].name
  policy_arn = each.value.arn
}

# What the VPC module's own flow-log role is given, on the VPC's flow-log groups alone.
resource "aws_iam_role_policy" "flow_log" {
  name = "flow-log"
  role = aws_iam_role.this["flow-log"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogGroups", "logs:DescribeLogStreams"]
      Resource = "arn:${data.aws_partition.this.partition}:logs:*:*:log-group:/aws/vpc-flow-log/*"
    }]
  })
}

output "trusts" {
  value       = { for role, r in aws_iam_role.this : role => r.assume_role_policy }
  description = "Each role's trust policy, as JSON, for the plan tests."
}

output "arns" {
  value       = { for role, r in aws_iam_role.this : role => r.arn }
  description = "Each role's ARN, by its name past the cluster's: cluster, nodes, ebs-csi, backup, flow-log."
}
