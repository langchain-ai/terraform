# The AWS cluster from the cluster root's request: the version asked for, network policy enforced, one
# node group a tenant that asked for one. No AWS credentials: every call is mocked.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"] }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:iam::123456789012:user/test" }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:user/test" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com", id = "aws" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-1", region = "us-east-1" }
  }
  mock_data "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_service_principal" {
    defaults = { name = "eks.amazonaws.com", dns_name = "eks.amazonaws.com", suffix = "amazonaws.com" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lite-test" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/mock" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/MOCK" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:us-east-1:123456789012:cluster/lite-test"
      endpoint              = "https://MOCK.gr7.us-east-1.eks.amazonaws.com"
      certificate_authority = [{ data = "bW9jaw==" }]
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-1.amazonaws.com/id/MOCK" }] }]
      version               = "1.35"
    }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", arn = "arn:aws:ec2:us-east-1:123456789012:launch-template/lt-0123456789abcdef0" }
  }
  mock_data "aws_eks_addon_version" {
    defaults = { version = "v1.20.0-eksbuild.1" }
  }
  mock_resource "aws_vpc" {
    defaults = { arn = "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-0123456789abcdef0" }
  }
}

variables {
  request = {
    cloud       = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
    admin_cidrs = ["203.0.113.7/32"]
    system_pool = { instance_type = "m7i.large", min = 2, max = 3 }
    shared_pool = { instance_type = "m7i.xlarge", nodes = 2, min = 1, max = 3 }
    tenant_pools = {
      acme = { instance_type = "r7i.xlarge", labels = { "langsmith-lite/tenant" = "acme" }, taint = { key = "langsmith-lite/tenant", value = "acme", effect = "NoSchedule" } }
      beta = { instance_type = "r7i.2xlarge", labels = { "langsmith-lite/tenant" = "beta" }, taint = { key = "langsmith-lite/tenant", value = "beta", effect = "NoSchedule" } }
    }
  }
}

run "the_cluster_is_the_version_asked_for" {
  command = plan
  assert {
    condition     = module.eks.cluster_version == "1.35"
    error_message = "the cluster should be the Kubernetes version asked for."
  }
}

run "the_cni_enforces_network_policy" {
  command = plan
  assert {
    condition     = jsondecode(module.eks.cluster_addons["vpc-cni"].configuration_values).enableNetworkPolicy == "true"
    error_message = "vpc-cni must enable network policy: without it every NetworkPolicy is ignored."
  }
}

run "a_tenant_gets_a_node_group_of_its_own_tainted_and_one_node" {
  command = plan
  assert {
    condition = (
      output.cluster.tenant_pools == { acme = "tenant-acme", beta = "tenant-beta" }
      && output.node_groups["tenant-acme"].labels["langsmith-lite/tenant"] == "acme"
      && output.node_groups["tenant-acme"].taints.tenant.effect == "NO_SCHEDULE"
      && output.node_groups["tenant-acme"].taints.tenant.key == "langsmith-lite/tenant"
      && output.node_groups["tenant-acme"].min_size == 1 && output.node_groups["tenant-acme"].max_size == 1 && output.node_groups["tenant-acme"].desired_size == 1
      && output.node_groups["tenant-beta"].instance_types == ["r7i.2xlarge"]
    )
    error_message = "each tenant should get its own node group, labelled, tainted NO_SCHEDULE and sized 1."
  }
  # The eks module exposes the node group's labels and taints, not its scaling, so size is read from
  # output.node_groups above.
  assert {
    condition     = module.eks.eks_managed_node_groups["tenant-acme"].node_group_labels["langsmith-lite/tenant"] == "acme" && one(module.eks.eks_managed_node_groups["tenant-acme"].node_group_taints).effect == "NO_SCHEDULE"
    error_message = "the label and the NO_SCHEDULE taint should reach the node group resource."
  }
}

run "one_node_groups_use_one_private_subnet_by_name" {
  command = plan

  override_module {
    target          = module.vpc
    override_during = plan
    outputs = {
      vpc_id          = "vpc-0123456789abcdef0"
      private_subnets = ["subnet-0000000000000000a", "subnet-0000000000000000b", "subnet-0000000000000000c"]
    }
  }

  assert {
    condition = (
      tolist(output.node_groups["shared-0"].subnet_ids) == tolist(["subnet-0000000000000000b"])
      && tolist(output.node_groups["shared-1"].subnet_ids) == tolist(["subnet-0000000000000000b"])
      && tolist(output.node_groups["tenant-acme"].subnet_ids) == tolist(["subnet-0000000000000000c"])
      && tolist(output.node_groups["tenant-beta"].subnet_ids) == tolist(["subnet-0000000000000000c"])
      && !can(output.node_groups["system"].subnet_ids)
    )
    error_message = "Every one-node group must be pinned by name, every shared group to one subnet, so a shared tenant's volumes always have a node in their zone; the system group must inherit all cluster subnets."
  }
}

run "no_shared_group_when_the_shared_pool_is_zero" {
  command = plan
  variables {
    request = {
      cloud        = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "m7i.large", min = 2, max = 3 }
      shared_pool  = { instance_type = "m7i.xlarge", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  assert {
    condition     = toset(keys(output.node_groups)) == toset(["system"])
    error_message = "no shared nodes should leave the system group alone."
  }
}

run "every_group_can_be_replaced_under_its_prefix" {
  command = plan
  variables {
    request = {
      cloud       = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs = ["203.0.113.7/32"]
      system_pool = { instance_type = "m7i.large", min = 2, max = 3 }
      shared_pool = { instance_type = "m7i.xlarge", nodes = 1, min = 1, max = 3 }
      tenant_pools = {
        "a-tenant-name-of-forty-one-characters-xyz" = {
          instance_type = "r7i.xlarge", labels = { "langsmith-lite/tenant" = "a-tenant-name-of-forty-one-characters-xyz" }
          taint         = { key = "langsmith-lite/tenant", value = "a-tenant-name-of-forty-one-characters-xyz", effect = "NoSchedule" }
        }
      }
    }
  }
  assert {
    condition     = alltrue([for g in values(output.node_groups) : g.use_name_prefix && length(g.name) <= 36])
    error_message = "every node group is replaced create-before-destroy: a fixed name, or a prefix past 36 characters, fails the replace."
  }
}

run "the_system_group_is_not_tainted" {
  command = plan
  assert {
    condition     = !can(output.node_groups["system"].taints) && toset(keys(output.node_groups)) == toset(["system", "shared-0", "shared-1", "tenant-acme", "tenant-beta"])
    error_message = "the system group runs the shared ingress and observability, so it takes no taint."
  }
}

# apply, against the mock: the certificate authority is unknown until then.
run "the_kubeconfig_signs_in_with_get_token" {
  command = apply
  assert {
    condition     = yamldecode(output.kubeconfig).users[0].user.exec.args == ["eks", "get-token", "--cluster-name", "lite-test", "--region", "us-east-1"]
    error_message = "the kubeconfig should sign in with aws eks get-token for this cluster and region."
  }
  assert {
    condition     = yamldecode(output.kubeconfig).clusters[0].cluster.server == output.cluster.endpoint
    error_message = "the kubeconfig should point at the cluster's endpoint."
  }
}

run "tenants_over_the_node_group_quota_are_refused" {
  command = plan
  variables {
    request = {
      cloud       = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs = ["203.0.113.7/32"]
      system_pool = { instance_type = "m7i.large", min = 2, max = 3 }
      shared_pool = { instance_type = "m7i.xlarge", nodes = 2, min = 1, max = 3 }
      tenant_pools = { for i in range(29) : "t${i}" => {
        instance_type = "r7i.xlarge", labels = { "langsmith-lite/tenant" = "t${i}" }
        taint         = { key = "langsmith-lite/tenant", value = "t${i}", effect = "NoSchedule" }
      } }
    }
  }
  expect_failures = [terraform_data.quota]
}

run "an_azure_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud        = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "Standard_D2s_v5", min = 2, max = 3 }
      shared_pool  = { instance_type = "Standard_D4s_v5", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

run "an_api_open_to_the_world_is_refused" {
  command = plan
  variables {
    request = {
      cloud        = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32", "0.0.0.0/0"]
      system_pool  = { instance_type = "m7i.large", min = 2, max = 3 }
      shared_pool  = { instance_type = "m7i.xlarge", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

run "the_shared_tenants_get_every_node_they_need" {
  command = plan
  assert {
    condition = alltrue([for g in ["shared-0", "shared-1"] :
      output.node_groups[g].min_size == 1 && output.node_groups[g].max_size == 1 && output.node_groups[g].desired_size == 1
      && output.node_groups[g].labels["langsmith-lite/pool"] == "shared" && !can(output.node_groups[g].taints)
    ])
    error_message = "each shared node should be a group of exactly one, so the pool is as large as the tenants need with no autoscaler."
  }
}

# Each tenant's daily backup: AWS Backup for EKS, the cluster selected, kept the days asked; none at 0.
run "the_cluster_is_backed_up_daily_by_aws_backup" {
  command = plan
  variables {
    request = {
      cloud       = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs = ["203.0.113.7/32"]
      system_pool = { instance_type = "m7i.large", min = 2, max = 3 }
      shared_pool = { instance_type = "m7i.xlarge", nodes = 2, min = 1, max = 3 }
      tenant_pools = {
        acme = { instance_type = "r7i.xlarge", labels = { "langsmith-lite/tenant" = "acme" }, taint = { key = "langsmith-lite/tenant", value = "acme", effect = "NoSchedule" } }
        beta = { instance_type = "r7i.2xlarge", labels = { "langsmith-lite/tenant" = "beta" }, taint = { key = "langsmith-lite/tenant", value = "beta", effect = "NoSchedule" } }
      }
      backup = { days = 7, namespaces = { acme = ["acme", "acme-data"], beta = ["beta", "beta-data"] } }
    }
  }
  assert {
    condition = (
      aws_backup_plan.tenants[0].rule[*].schedule == tolist(["cron(0 3 * * ? *)"]) &&
      one(one(aws_backup_plan.tenants[0].rule[*].lifecycle)).delete_after == 7 &&
      aws_backup_selection.cluster[0].iam_role_arn == module.roles[0].arns.backup
    )
    error_message = "the cluster should be backed up daily at 03:00 UTC, kept 7 days, by the cluster's backup role."
  }
}

run "no_backup_at_zero_days" {
  command = plan
  assert {
    condition     = length(aws_backup_plan.tenants) == 0 && length(aws_backup_selection.cluster) == 0
    error_message = "backup.days = 0 should make no backup."
  }
}

# The cluster's roles come from ./roles: made here when the identity running make up may, or made by an
# administrator and used by name, with no role, policy or OIDC provider made by the operator.
run "the_cluster_makes_its_roles_when_it_may" {
  command = plan
  assert {
    condition = (
      length(module.roles) == 1 &&
      local.role_arns.nodes == module.roles[0].arns.nodes &&
      alltrue([for g in values(output.node_groups) : !g.create_iam_role && g.iam_role_arn == local.role_arns.nodes]) &&
      aws_eks_pod_identity_association.ebs_csi.role_arn == local.role_arns.ebs-csi &&
      aws_eks_pod_identity_association.ebs_csi.namespace == "kube-system" &&
      aws_eks_pod_identity_association.ebs_csi.service_account == "ebs-csi-controller-sa" &&
      jsondecode(module.roles[0].trusts["ebs-csi"]).Statement[0].Condition.StringEquals["aws:RequestTag/eks-cluster-arn"] == "arn:aws:eks:us-east-1:123456789012:cluster/lite-test"
    )
    error_message = "the cluster should make its roles with ./roles, give every node group the nodes role, and the EBS CSI driver its role through Pod Identity."
  }
}

run "an_administrators_roles_are_used_by_name_and_none_is_made" {
  command = plan
  variables {
    request = merge(var.request, { roles_made = true })
  }
  assert {
    condition = (
      length(module.roles) == 0 &&
      local.role_arns == {
        cluster    = "arn:aws:iam::123456789012:role/lite-test-cluster"
        nodes      = "arn:aws:iam::123456789012:role/lite-test-nodes"
        "ebs-csi"  = "arn:aws:iam::123456789012:role/lite-test-ebs-csi"
        backup     = "arn:aws:iam::123456789012:role/lite-test-backup"
        "flow-log" = "arn:aws:iam::123456789012:role/lite-test-flow-log"
      }
    )
    error_message = "with roles_made, the cluster should use <name>-cluster and the rest by name and make no role."
  }
}

# EKS encrypts every Kubernetes object at rest by default, as AKS and GKE do; the cluster makes no key of its own.
run "the_cluster_makes_no_kms_key_of_its_own" {
  command = plan
  assert {
    condition     = module.eks.kms_key_arn == null && module.eks.kms_key_id == null
    error_message = "the cluster should rely on EKS's default encryption and make no KMS key."
  }
}

run "a_tenant_with_an_address_gets_its_record_and_one_without_none_yet" {
  command = plan
  variables {
    request          = merge(var.request, { dns = { zone = "Z0123456789ABCDEFGHIJ", domains = { acme = "acme.lite.example.com", beta = "beta.lite.example.com" } } })
    tenant_addresses = { acme = "a1b2-123.us-east-1.elb.amazonaws.com" }
  }
  assert {
    condition     = length(aws_route53_record.tenant) == 1 && aws_route53_record.tenant["acme"].name == "acme.lite.example.com" && one(aws_route53_record.tenant["acme"].alias).name == "a1b2-123.us-east-1.elb.amazonaws.com"
    error_message = "a tenant whose load balancer has an address should get a record there; one without an address, none yet."
  }
}

run "no_records_without_a_dns_zone" {
  command = plan
  variables {
    tenant_addresses = { acme = "a1b2-123.us-east-1.elb.amazonaws.com" }
  }
  assert {
    condition     = length(aws_route53_record.tenant) == 0
    error_message = "without dns_zone the records are the operator's."
  }
}
