#------------------------------------------------------------------------------
# One EKS cluster for many single-tenant Lites: a VPC of its own, a system node group (the cluster's add-ons
# run there), a node group a node for tenants on shared nodes, and one node group per
# tenant that asked for its own node. The cluster root installs Lite onto it.
#
# Why not ../../aws's modules: they install their own ingress, gateway and add-ons (a load balancer
# controller, an autoscaler, Karpenter), none of which Lite runs; Lite installs a Traefik a tenant itself.
# This root takes the same two registry modules at the same pins and nothing above them.
#------------------------------------------------------------------------------

# The cluster's roles: made here by ./roles when the identity running make up may make roles, or made once by
# an administrator with that same module and used here by name (roles_made), so the operator makes none.
module "roles" {
  count  = var.request.roles_made ? 0 : 1
  source = "./roles"
  name   = var.request.name
}

data "aws_caller_identity" "this" {}
data "aws_partition" "this" {}

locals {
  tenant_pools = var.request.tenant_pools
  role_arns = var.request.roles_made ? {
    for role in ["cluster", "nodes", "ebs-csi", "backup", "flow-log"] :
    role => "arn:${data.aws_partition.this.partition}:iam::${data.aws_caller_identity.this.account_id}:role/${var.request.name}-${role}"
  } : module.roles[0].arns

  # EKS's API spells a taint effect in capitals; Kubernetes spells it NoSchedule.
  taint_effects = {
    NoSchedule       = "NO_SCHEDULE"
    PreferNoSchedule = "PREFER_NO_SCHEDULE"
    NoExecute        = "NO_EXECUTE"
  }

  # The node root disk is 100 GiB gp3: the images of every tenant's pods land on it, and the 20 GiB
  # default fills at the second tenant.
  root_disk = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = 100
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  # Each group's name is a prefix EKS completes: the eks module replaces a group create-before-destroy, so a
  # fixed name made every replace (a size's new instance type, the subnet a group is pinned to) fail with
  # ResourceInUseException while the old group still held it. A prefix is at most 37 characters with its
  # hyphen, so a tenant's is cut there; the labels, not the name, say whose node it is.
  # ponytail: x86_64 AL2023 only (the module's default ami_type), so Graviton types are refused at
  # apply; add an ami_type per pool in the request to lift it.
  node_group_specs = merge(
    {
      system = {
        name                  = "system"
        use_name_prefix       = true
        create_iam_role       = false
        iam_role_arn          = local.role_arns.nodes
        instance_types        = [var.request.system_pool.instance_type]
        min_size              = var.request.system_pool.min
        max_size              = var.request.system_pool.max
        desired_size          = var.request.system_pool.min
        block_device_mappings = local.root_disk
      }
    },
    # One group of one node for each node the shared tenants need. A managed node group never moves
    # between min and max without an autoscaler, and the eks module ignores a later desired_size, so one
    # group of 1 to n stayed at one node however many tenants were added.
    { for i in range(var.request.shared_pool.nodes) : "shared-${i}" => {
      name                  = "shared-${i}"
      use_name_prefix       = true
      create_iam_role       = false
      iam_role_arn          = local.role_arns.nodes
      instance_types        = [var.request.shared_pool.instance_type]
      min_size              = 1
      max_size              = 1
      desired_size          = 1
      labels                = { "langsmith-lite/pool" = "shared" }
      block_device_mappings = local.root_disk
    } },
    {
      for tenant, pool in local.tenant_pools : "tenant-${tenant}" => {
        name            = substr("tenant-${tenant}", 0, 36)
        use_name_prefix = true
        create_iam_role = false
        iam_role_arn    = local.role_arns.nodes
        instance_types  = [pool.instance_type]
        min_size        = 1
        max_size        = 1
        desired_size    = 1
        labels          = pool.labels
        taints = {
          tenant = {
            key    = pool.taint.key
            value  = pool.taint.value
            effect = local.taint_effects[pool.taint.effect]
          }
        }
        block_device_mappings = local.root_disk
      }
    },
  )
}

# A cluster over the quota plans clean and then fails at apply, node group by node group, leaving the
# tenants that came first running and the rest without a node. Beside the tenants' groups: the system group
# and a group a shared node, at least one counted so the quota is never one short. Not a depends_on of the
# cluster: that would defer every data source in the eks module to apply, and the plan fails earlier anyway.
resource "terraform_data" "quota" {
  lifecycle {
    precondition {
      condition     = length(local.tenant_pools) + 1 + max(1, var.request.shared_pool.nodes) <= var.max_node_groups
      error_message = "${length(local.tenant_pools)} tenant pools, the system group and ${max(1, var.request.shared_pool.nodes)} shared exceed ${var.max_node_groups} managed node groups. EKS allows 30 a cluster by default: raise 'Managed node groups per cluster' in Service Quotas and set max_node_groups to match, or split the tenants over more clusters."
    }
  }
}

data "aws_availability_zones" "available" {
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  azs = slice(sort(data.aws_availability_zones.available.names), 0, 3)

  # EBS volumes can only attach in their own AZ. Pin each one-node group to a private subnet by name,
  # independent of instance size and other groups. The system group still spans the cluster subnets.
  # Every shared group in one subnet, chosen from the cluster's name: a shared tenant's volumes bind in the zone
  # of the shared node its pod first ran on, and with a zone a group, removing a group stranded the volumes of a
  # tenant that stayed in a zone no shared node was left in.
  node_groups = { for name, group in local.node_group_specs : name => merge(group, name == "system" ? {} : {
    subnet_ids = [module.vpc.private_subnets[parseint(substr(sha1(startswith(name, "shared-") ? "${var.request.name}-shared" : name), 0, 8), 16) % length(local.azs)]]
  }) }
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "5.21.0"

  name = var.request.name
  cidr = "10.0.0.0/16"
  azs  = local.azs

  private_subnets = [for i in range(3) : cidrsubnet("10.0.0.0/16", 4, i + 1)]
  public_subnets  = [for i in range(3) : cidrsubnet("10.0.0.0/16", 8, i)]

  # One NAT gateway for the three AZs: about a third of the cost of one each, and the single point of
  # failure of every node's way out. A NAT AZ outage stops image pulls and updates, not the pods running.
  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = "1" }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = "1" }

  # Every flow in and out of the tenants' network, kept 30 days: the record a question about one tenant's
  # traffic reaching another's is answered from.
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = false
  flow_log_cloudwatch_iam_role_arn                = local.role_arns.flow-log
  flow_log_cloudwatch_log_group_retention_in_days = 30
}

# Nodes must pull images from external registries. The operator reaches the public API from admin_cidrs only.
# Secrets are envelope-encrypted by EKS itself from Kubernetes 1.28 (EKS API reference, EncryptionConfig); the
# check counts only a key of the operator's own.
#trivy:ignore:AWS-0104
#trivy:ignore:AWS-0040
#trivy:ignore:AWS-0039
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.24.0"

  name               = var.request.name
  kubernetes_version = var.request.kubernetes_version
  # The roles are ./roles' (local.role_arns): the module makes none, and no OIDC provider, since the EBS CSI
  # driver signs in through EKS Pod Identity.
  create_iam_role = false
  iam_role_arn    = local.role_arns.cluster
  enable_irsa     = false

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  endpoint_public_access       = true
  endpoint_private_access      = true
  endpoint_public_access_cidrs = var.request.admin_cidrs

  # EKS encrypts every Kubernetes object at rest by default from 1.28, as AKS and GKE do theirs; the module's
  # own KMS key added a second key the other clouds do not have, and five IAM statements to make and keep it.
  create_kms_key           = false
  encryption_config        = null
  attach_encryption_policy = false

  # The identity that runs Terraform is the one the cluster root installs with.
  enable_cluster_creator_admin_permissions = true

  # Every control-plane log, kept 30 days: who read or changed which tenant's objects, from the API
  # server's audit log above all.
  enabled_log_types                      = ["api", "audit", "authenticator", "controllerManager", "scheduler"]
  cloudwatch_log_group_retention_in_days = 30

  # v21 no longer installs vpc-cni, kube-proxy and coredns at creation, and the first two must exist
  # before the nodes join or no node reaches Ready.
  addons = {
    vpc-cni = {
      before_compute = true
      # The VPC CNI does not enforce NetworkPolicy unless asked. Without this every NetworkPolicy is
      # accepted and ignored, and any pod reaches every tenant's stores.
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
    kube-proxy = { before_compute = true }
    coredns    = {}
    # The agent the EBS CSI driver's role reaches its pods through.
    eks-pod-identity-agent = { before_compute = true }
  }

  eks_managed_node_groups = local.node_groups
}

# The driver's role reaches its controller through an association of its own, tagged when made like the
# cluster's other resources: made inside the add-on, the association was authorized on an ARN the policy could
# not hold to the install's tag. Made first, so the controller starts with its credentials.
resource "aws_eks_pod_identity_association" "ebs_csi" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = local.role_arns.ebs-csi
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name = module.eks.cluster_name
  addon_name   = "aws-ebs-csi-driver"

  depends_on = [module.eks, aws_eks_pod_identity_association.ebs_csi]
}

# Each tenant's daily backup: AWS Backup for EKS, the cloud's own, backs up the cluster's state and the EBS
# volume behind every claim at the hour a box's snapshot is taken, and restores a tenant's namespaces alone. A
# box on AWS was backed up and a tenant was not. The cluster's authentication mode admits the access entry AWS
# Backup makes (API_AND_CONFIG_MAP, the eks module's default). AWS Backup must be opted in to Amazon EKS once a
# Region, an account's setting this root leaves alone (OPERATE.md, A cluster).
locals {
  backup = var.request.backup.days > 0
}

resource "aws_backup_vault" "tenants" {
  count = local.backup ? 1 : 0
  name  = "${var.request.name}-tenants"
}

resource "aws_backup_plan" "tenants" {
  count = local.backup ? 1 : 0
  name  = "${var.request.name}-tenants"

  rule {
    rule_name         = "daily"
    target_vault_name = aws_backup_vault.tenants[0].name
    schedule          = "cron(0 3 * * ? *)"
    lifecycle {
      delete_after = var.request.backup.days
    }
  }
}

resource "aws_backup_selection" "cluster" {
  count        = local.backup ? 1 : 0
  name         = "${var.request.name}-cluster"
  plan_id      = aws_backup_plan.tenants[0].id
  iam_role_arn = local.role_arns.backup
  resources    = [module.eks.cluster_arn]
}

# Each tenant's record at its own load balancer (request.dns, from dns_zone). The address exists only once the
# tenant's Traefik Service does, after the cluster's own root has installed it, so make up applies this root a
# second time with tenant_addresses; a tenant without an address yet has no record, and one removed loses its
# own (a record left at a released address sent Let's Encrypt's challenge to whoever holds it next, 2026-12-03).
locals {
  tenant_records = var.request.dns == null ? {} : { for name, domain in var.request.dns.domains : name => {
    domain  = domain
    address = var.tenant_addresses[name]
  } if domain != "" && try(var.tenant_addresses[name], "") != "" }
}

# EKS gives a tenant's Service a Classic Load Balancer, reached by name: an alias A record follows its addresses
# and, unlike a CNAME, can sit at a zone's apex. allow_overwrite takes over a record made by hand before.
data "aws_elb_hosted_zone_id" "this" {}

resource "aws_route53_record" "tenant" {
  for_each        = local.tenant_records
  zone_id         = var.request.dns.zone
  name            = each.value.domain
  type            = "A"
  allow_overwrite = true

  alias {
    name                   = each.value.address
    zone_id                = data.aws_elb_hosted_zone_id.this.id
    evaluate_target_health = false
  }
}
