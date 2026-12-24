# Conditional wiring in the AWS root: every optional module, asserted in both
# directions. mock_provider means no cloud credentials, no state, and no API
# calls, so these run in the PR path.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  name_prefix       = "plantest"
  postgres_password = "fixture-not-a-real-secret-Aa1"
  redis_auth_token  = "fixture-not-a-real-token-0123456789"

  # tls_certificate_source defaults to acm, which requires either a certificate
  # ARN or a domain. The ARN keeps the dns module off by default, so it gets its
  # own run below.
  acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}

run "optional_modules_absent_when_flags_are_false" {
  command = plan

  variables {
    create_firewall          = false
    create_cloudtrail        = false
    create_monitoring        = false
    create_waf               = false
    create_bastion           = false
    create_cert_manager_irsa = false
    enable_sandboxes         = false
    enable_smithdb           = false
  }

  assert {
    condition     = length(module.firewall) == 0
    error_message = "create_firewall = false still planned the firewall"
  }
  assert {
    condition     = length(module.cloudtrail) == 0
    error_message = "create_cloudtrail = false still planned CloudTrail"
  }
  assert {
    condition     = length(module.monitoring) == 0
    error_message = "create_monitoring = false still planned the CloudWatch alarms"
  }
  assert {
    condition     = length(module.waf) == 0
    error_message = "create_waf = false still planned the WAF"
  }
  assert {
    condition     = length(module.bastion) == 0
    error_message = "create_bastion = false still planned the bastion"
  }
  assert {
    condition     = length(module.cert_manager) == 0
    error_message = "create_cert_manager_irsa = false still planned the cert-manager IRSA role"
  }
  assert {
    condition     = length(module.sandbox_juicefs_redis) == 0
    error_message = "enable_sandboxes = false still planned the JuiceFS Redis"
  }
  assert {
    condition     = length(module.smithdb) == 0
    error_message = "enable_smithdb = false still planned SmithDB"
  }
  assert {
    condition     = output.cluster_name == "plantest-dev-eks"
    error_message = "turning off optional modules must still leave a managed EKS cluster"
  }
  assert {
    condition     = output.enable_envoy_gateway && length(kubectl_manifest.fleet_stream_httproute) == 0
    error_message = "Envoy must not plan the hostname-specific streams route without a domain"
  }
}

# ── Core components ──────────────────────────────────────────────────────────
# The chart's queue ScaledObjects need KEDA on every install, so no feature
# flag may gate it.

run "keda_is_planned_with_every_feature_flag_off" {
  command = plan

  variables {
    enable_deployments = false
    enable_engine      = false
    enable_fleet       = false
    enable_insights    = false
    enable_polly       = false
    enable_sandboxes   = false
    enable_smithdb     = false
  }

  assert {
    condition     = module.k8s_bootstrap.keda_release_name == "keda"
    error_message = "KEDA was not planned with every feature flag off; the chart's queue ScaledObjects need it on every install"
  }
}

run "keda_is_planned_with_deployments_on" {
  command = plan

  variables {
    enable_deployments = true
  }

  assert {
    condition     = module.k8s_bootstrap.keda_release_name == "keda"
    error_message = "Deployments must use the same core KEDA release as the queue services"
  }
}

# Plan the child to inspect the release and namespace behind its outputs.
run "bootstrap_installs_keda_outside_the_labeled_app_namespace" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    namespace               = "other-team"
    postgres_connection_url = "postgresql://fixture:fixture@db.example.internal:5432/langsmith"
    redis_connection_url    = "redis://fixture@cache.example.internal:6379"
    eso_irsa_role_arn       = "arn:aws:iam::123456789012:role/fixture-eso"
  }

  assert {
    condition = (
      helm_release.keda.chart == "keda" && helm_release.keda.version == "2.19.0" &&
      helm_release.keda.namespace == "keda" && helm_release.keda.create_namespace
    )
    error_message = "bootstrap must install the pinned KEDA chart in its own namespace"
  }
  assert {
    condition = {
      for s in helm_release.keda.set : s.name => s.value if startswith(s.name, "resources.operator.requests.")
    } == { "resources.operator.requests.cpu" = "100m", "resources.operator.requests.memory" = "100Mi" }
    error_message = "the KEDA operator must request 100m CPU and 100Mi memory"
  }
  assert {
    condition = (
      kubernetes_namespace.langsmith.metadata[0].name == var.namespace &&
      kubernetes_namespace.langsmith.metadata[0].labels == tomap({ app = "langsmith", managed-by = "terraform" })
    )
    error_message = "the selected app namespace must carry the app and managed-by labels"
  }
}

# ── Optional modules, one flag at a time ─────────────────────────────────────
# Every run flips exactly one flag, so a run that also plans a sibling module
# means two gates read the same variable.

# The firewall module is overridden for the same reason as the dns module below,
# but here the cause is worth a second look: it does
# for_each = toset(var.private_route_table_ids) over route table IDs that the VPC
# module creates in the same run, and no provider reports a created resource's ID
# at plan time. A greenfield plan with create_firewall = true therefore looks
# like it cannot succeed in one pass.
run "create_firewall_adds_only_the_firewall" {
  command = plan

  variables {
    create_firewall = true
  }

  override_module {
    target = module.firewall
    outputs = {
      firewall_arn         = "arn:aws:network-firewall:us-east-2:123456789012:firewall/plan-tests"
      firewall_endpoint_id = "vpce-00000000000000001"
      firewall_subnet_id   = "subnet-00000000000000005"
      firewall_policy_arn  = "arn:aws:network-firewall:us-east-2:123456789012:firewall-policy/plan-tests"
      rule_group_arn       = "arn:aws:network-firewall:us-east-2:123456789012:stateful-rulegroup/plan-tests"
    }
  }

  assert {
    condition     = length(module.firewall) == 1
    error_message = "create_firewall = true did not plan the firewall"
  }
  assert {
    condition     = length(module.waf) == 0
    error_message = "create_firewall = true also planned the WAF"
  }
}

run "create_cloudtrail_adds_only_cloudtrail" {
  command = plan

  variables {
    create_cloudtrail = true
  }

  assert {
    condition     = length(module.cloudtrail) == 1
    error_message = "create_cloudtrail = true did not plan CloudTrail"
  }
  assert {
    condition     = length(module.waf) == 0
    error_message = "create_cloudtrail = true also planned the WAF"
  }
}

run "create_waf_adds_only_the_waf" {
  command = plan

  variables {
    create_waf = true
  }

  assert {
    condition     = length(module.waf) == 1
    error_message = "create_waf = true did not plan the WAF"
  }
  assert {
    condition     = length(module.cloudtrail) == 0
    error_message = "create_waf = true also planned CloudTrail"
  }
}

run "create_bastion_adds_only_the_bastion" {
  command = plan

  variables {
    create_bastion = true
  }

  assert {
    condition     = length(module.bastion) == 1
    error_message = "create_bastion = true did not plan the bastion"
  }
  assert {
    condition     = length(module.waf) == 0
    error_message = "create_bastion = true also planned the WAF"
  }
}

# The DNS-01 Let's Encrypt path. The hosted zone and the contact address are
# required alongside the flag, so all three move together.
run "cert_manager_irsa_adds_only_cert_manager" {
  command = plan

  variables {
    create_cert_manager_irsa    = true
    cert_manager_hosted_zone_id = "Z00000000000000000001"
    letsencrypt_email           = "plan-tests@example.com"
  }

  assert {
    condition     = length(module.cert_manager) == 1
    error_message = "create_cert_manager_irsa = true did not plan the cert-manager IRSA role"
  }
  assert {
    condition     = length(module.dns) == 0
    error_message = "create_cert_manager_irsa = true also planned the dns module"
  }
}

run "enable_sandboxes_adds_the_juicefs_redis" {
  command = plan

  variables {
    enable_sandboxes                 = true
    sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
  }

  assert {
    condition     = length(module.sandbox_juicefs_redis) == 1
    error_message = "enable_sandboxes = true did not plan the JuiceFS Redis"
  }
  assert {
    condition     = length(module.redis) == 1
    error_message = "the shared Redis is separate from the JuiceFS Redis and must still be planned"
  }
  assert {
    condition = (
      toset(keys(module.eks.eks_managed_node_group_inputs)) == toset(["default", "smithdb", "sandbox_host"]) &&
      module.eks.eks_managed_node_group_inputs["sandbox_host"].labels["sandbox.langsmith.com/host"] == "true" &&
      module.eks.eks_managed_node_group_inputs["sandbox_host"].taints.sandbox_host == {
        key = "sandbox.langsmith.com/host", value = "true", effect = "NO_SCHEDULE"
      }
    )
    error_message = "in-cluster Sandboxes must add an isolated host pool alongside the app and SmithDB pools"
  }
}

# The sandbox-host group carries attributes outside the eks_managed_node_groups
# object type. A typed path drops them silently, and the upstream module then
# falls back to its own metadata_options default of hop limit 2, which lets pods
# reach the node's IMDS credentials.
run "sandbox_host_node_group_keeps_metadata_options_and_overrides" {
  command = plan

  variables {
    enable_sandboxes                 = true
    sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
    sandbox_host_node_group_overrides = {
      capacity_type = "SPOT"
      ami_type      = "AL2023_x86_64_NVIDIA"
      cpu_options   = { core_count = 24 }
    }
  }

  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].metadata_options.http_tokens == "required"
    error_message = "the sandbox-host node group lost http_tokens = required on the way to the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].metadata_options.http_put_response_hop_limit == 1
    error_message = "the sandbox-host node group lost its IMDS hop limit of 1 on the way to the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].capacity_type == "SPOT"
    error_message = "sandbox_host_node_group_overrides.capacity_type did not reach the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].ami_type == "AL2023_x86_64_NVIDIA"
    error_message = "sandbox_host_node_group_overrides.ami_type did not reach the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].cpu_options.core_count == 24
    error_message = "sandbox_host_node_group_overrides.cpu_options did not reach the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["default"].desired_size == 3
    error_message = "the default node group no longer gets desired_size from min_size"
  }
}

# capacity_type is optional and null by default. The validation must not call
# contains(..., null): HCL evaluates both sides of "||" eagerly, so a
# short-circuit guard like "group.capacity_type == null || contains(...)"
# still errors on a null capacity_type. Every default apply hits this, since
# the eks_managed_node_groups default omits capacity_type entirely.
run "default_node_group_with_null_capacity_type_plans" {
  command = plan

  assert {
    condition     = toset(keys(module.eks.eks_managed_node_group_inputs)) == toset(["default", "smithdb"])
    error_message = "without Sandboxes a default install must have just the app and SmithDB node groups"
  }
  assert {
    condition = (
      module.eks.eks_managed_node_group_inputs["default"].instance_types == tolist(["m6a.2xlarge"]) &&
      module.eks.eks_managed_node_group_inputs["default"].min_size == 3 &&
      module.eks.eks_managed_node_group_inputs["default"].desired_size == 3 &&
      module.eks.eks_managed_node_group_inputs["default"].max_size == 10
    )
    error_message = "the default app pool must start at its minimum of three m6a.2xlarge nodes and scale to ten"
  }
  assert {
    condition     = !contains(keys(module.eks.eks_managed_node_group_inputs["default"]), "capacity_type")
    error_message = "a null capacity_type must be omitted so EKS keeps the on-demand default"
  }
}

run "sandbox_host_node_group_null_overrides_fall_back" {
  command = plan

  variables {
    enable_sandboxes                 = true
    sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
    sandbox_host_node_count          = 2
    sandbox_host_node_group_overrides = {
      desired_size             = null
      iam_role_use_name_prefix = null
    }
  }

  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].desired_size == 2
    error_message = "a null desired_size override no longer falls back to min_size"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].iam_role_use_name_prefix == true
    error_message = "a null iam_role_use_name_prefix override no longer falls back to true"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].metadata_options.http_put_response_hop_limit == 1
    error_message = "the sandbox-host node group lost its IMDS hop limit of 1 on the way to the EKS module"
  }
  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].instance_types[0] == "m5d.metal"
    error_message = "the sandbox-host node group no longer defaults to m5d.metal"
  }
  assert {
    condition     = can(module.eks.eks_managed_node_group_inputs["sandbox_host"].cpu_options.nested_virtualization) == false
    error_message = "the default bare-metal sandbox host enabled nested virtualization"
  }
}

# A stack that only overrides sandbox_host_instance_types to a bare-metal type
# (the pre-m7i.2xlarge default, and the terraform.tfvars.example pattern) must
# keep its pre-existing behavior: no nested virtualization (AWS rejects it on
# bare metal) and local NVMe bootstrap still on, both derived without the
# caller setting either variable.
run "sandbox_host_bare_metal_instance_type_keeps_local_nvme_and_skips_nested_virt" {
  command = plan

  variables {
    enable_sandboxes                 = true
    sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
    sandbox_host_instance_types      = ["m5d.metal"]
  }

  assert {
    condition     = can(module.eks.eks_managed_node_group_inputs["sandbox_host"].cpu_options.nested_virtualization) == false
    error_message = "a bare-metal sandbox_host_instance_types still enabled nested virtualization"
  }
  assert {
    condition     = length(module.eks.eks_managed_node_group_inputs["sandbox_host"].cloudinit_pre_nodeadm) > 0
    error_message = "a bare-metal sandbox_host_instance_types no longer bootstraps local NVMe for swap/JuiceFS cache"
  }
}

# Opting into a virtual type derives nested virtualization and skips local NVMe
# bootstrap. The module default stays bare metal.
run "sandbox_host_virtual_instance_type_enables_nested_virt_and_skips_local_nvme" {
  command = plan

  variables {
    enable_sandboxes                 = true
    sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
    sandbox_host_instance_types      = ["m7i.2xlarge"]
  }

  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].cpu_options.nested_virtualization == "enabled"
    error_message = "a virtual sandbox_host_instance_types did not enable nested virtualization"
  }
  assert {
    condition     = length(module.eks.eks_managed_node_group_inputs["sandbox_host"].cloudinit_pre_nodeadm) == 0
    error_message = "a virtual sandbox_host_instance_types unexpectedly bootstrapped local NVMe"
  }
}

# A virtual d type can still opt into local NVMe bootstrap. The derived default
# skips it, and an explicit true must not be rejected.
run "sandbox_host_virtual_instance_store_can_enable_local_nvme" {
  command = plan

  variables {
    enable_sandboxes                          = true
    sandbox_juicefs_redis_auth_token          = "fixture-not-a-real-token-0123456789"
    sandbox_host_instance_types               = ["m8id.2xlarge"]
    sandbox_host_local_nvme_bootstrap_enabled = true
  }

  assert {
    condition     = module.eks.eks_managed_node_group_inputs["sandbox_host"].cpu_options.nested_virtualization == "enabled"
    error_message = "a virtual instance-store type lost nested virtualization"
  }
  assert {
    condition     = length(module.eks.eks_managed_node_group_inputs["sandbox_host"].cloudinit_pre_nodeadm) > 0
    error_message = "an explicit local NVMe bootstrap on a virtual type was ignored"
  }
}

run "sandbox_host_nested_virt_true_rejects_bare_metal" {
  command = plan

  variables {
    enable_sandboxes                   = true
    sandbox_juicefs_redis_auth_token   = "fixture-not-a-real-token-0123456789"
    sandbox_host_instance_types        = ["m5d.metal"]
    sandbox_host_nested_virtualization = true
  }

  expect_failures = [
    var.sandbox_host_nested_virtualization,
  ]
}

# SmithDB is part of every install from 0.18.
# A default install plans it on its own node group with its EBS cache class, writing and serving reads, with no historical migration.
run "default_install_smithdb_state" {
  command = plan

  assert {
    condition     = length(module.smithdb) == 1 && output.enable_smithdb
    error_message = "a default install did not plan SmithDB"
  }
  assert {
    condition     = length(module.bastion) == 0
    error_message = "a default install with SmithDB also planned the bastion"
  }
  assert {
    condition     = length(kubernetes_storage_class_v1.smithdb_cache) == 1 && module.eks.eks_managed_node_group_inputs["smithdb"].min_size == 2
    error_message = "SmithDB must have managed capacity and its own EBS cache class"
  }
  assert {
    condition     = output.smithdb_ingestion_enabled && output.smithdb_query_enabled
    error_message = "a default install must have SmithDB ingestion and query on and migration off"
  }
}

# An install without SmithDB opts out with one variable.
run "enable_smithdb_false_opts_out" {
  command = plan

  variables {
    enable_smithdb = false
  }

  assert {
    condition     = length(module.smithdb) == 0 && !contains(keys(module.eks.eks_managed_node_group_inputs), "smithdb") && length(kubernetes_storage_class_v1.smithdb_cache) == 0
    error_message = "enable_smithdb = false still planned SmithDB, its node group or its cache class"
  }
  assert {
    condition     = !output.smithdb_ingestion_enabled && !output.smithdb_query_enabled
    error_message = "enable_smithdb = false must report every SmithDB gate off"
  }
}

run "smithdb_node_group_defaults_fit_the_small_tier" {
  command = plan

  variables {
    enable_smithdb = true
  }

  assert {
    condition = (
      module.eks.eks_managed_node_group_inputs["smithdb"].instance_types[0] == "m6a.4xlarge" &&
      module.eks.eks_managed_node_group_inputs["smithdb"].min_size == 2 &&
      module.eks.eks_managed_node_group_inputs["smithdb"].desired_size == 2 &&
      module.eks.eks_managed_node_group_inputs["smithdb"].max_size == 5
    )
    error_message = "the SmithDB node group should default to m6a.4xlarge, minimum 2, maximum 5"
  }
  assert {
    condition = (
      module.eks.eks_managed_node_group_inputs["smithdb"].labels["langsmith-nodepool/smithdb"] == "true" &&
      module.eks.eks_managed_node_group_inputs["smithdb"].taints.smithdb == {
        key = "langsmith-nodepool/smithdb", value = "true", effect = "NO_SCHEDULE"
      } &&
      !contains(keys(module.eks.eks_managed_node_group_inputs["default"].labels), "langsmith-nodepool/smithdb")
    )
    error_message = "only the dedicated SmithDB nodes should match the chart's node selector and toleration"
  }
}

run "smithdb_node_type_and_counts_are_plain_inputs" {
  command = plan

  variables {
    enable_smithdb             = true
    smithdb_node_instance_type = "m6a.16xlarge"
    smithdb_node_min_count     = 3
    smithdb_node_max_count     = 12
  }

  assert {
    condition = (
      module.eks.eks_managed_node_group_inputs["smithdb"].instance_types[0] == "m6a.16xlarge" &&
      module.eks.eks_managed_node_group_inputs["smithdb"].min_size == 3 &&
      module.eks.eks_managed_node_group_inputs["smithdb"].max_size == 12
    )
    error_message = "the SmithDB node type and counts should reach the node group as set"
  }
}

# The cache mode changes only the SmithDB node group and the cache values. The
# network-disk default adds no node user data and reads no instance type.
run "smithdb_cache_defaults_to_network_disk" {
  command = plan

  variables {
    enable_smithdb = true
  }

  assert {
    condition = (
      output.smithdb_cache_storage == "network-disk" &&
      length(data.aws_ec2_instance_type.smithdb) == 0 &&
      length(try(module.eks.eks_managed_node_group_inputs["smithdb"].cloudinit_pre_nodeadm, [])) == 0 &&
      output.smithdb_cache_storage_class_name == "smithdb-cache" &&
      kubernetes_storage_class_v1.smithdb_cache[0].storage_provisioner == "ebs.csi.aws.com" &&
      kubernetes_storage_class_v1.smithdb_cache[0].parameters.type == "gp3"
    )
    error_message = "the network-disk default must add no SmithDB node user data, read no instance type, and keep the gp3 StorageClass"
  }
}

run "smithdb_local_ssd_joins_the_instance_store_as_raid0" {
  command = plan

  variables {
    enable_smithdb             = true
    smithdb_cache_storage      = "local-ssd"
    smithdb_node_instance_type = "m6id.4xlarge"
  }

  override_data {
    target = data.aws_ec2_instance_type.smithdb
    values = { instance_storage_supported = true, total_instance_storage = 950 }
  }

  assert {
    condition = (
      output.smithdb_cache_storage == "local-ssd" &&
      data.aws_ec2_instance_type.smithdb[0].instance_type == var.smithdb_node_instance_type &&
      module.eks.eks_managed_node_group_inputs["smithdb"].instance_types[0] == var.smithdb_node_instance_type &&
      module.eks.eks_managed_node_group_inputs["smithdb"].cloudinit_pre_nodeadm[0].content_type == "application/node.eks.aws" &&
      yamldecode(module.eks.eks_managed_node_group_inputs["smithdb"].cloudinit_pre_nodeadm[0].content).spec.instance.localStorage.strategy == "RAID0"
    )
    error_message = "local-ssd must give the SmithDB node group a nodeadm NodeConfig that joins the instance store as RAID0"
  }
  assert {
    condition     = length(kubernetes_storage_class_v1.smithdb_cache) == 1 && length(try(module.eks.eks_managed_node_group_inputs["default"].cloudinit_pre_nodeadm, [])) == 0
    error_message = "local-ssd must change only the SmithDB node group: the StorageClass stays and the LangSmith group gets no user data"
  }
}

run "smithdb_local_ssd_rejects_a_type_without_instance_store" {
  command = plan

  variables {
    enable_smithdb        = true
    smithdb_cache_storage = "local-ssd"
  }

  override_data {
    target = data.aws_ec2_instance_type.smithdb
    values = { instance_storage_supported = false }
  }

  expect_failures = [data.aws_ec2_instance_type.smithdb]
}

run "smithdb_local_ssd_without_smithdb_reads_nothing" {
  command = plan

  variables {
    enable_smithdb        = false
    smithdb_cache_storage = "local-ssd"
  }

  assert {
    condition     = length(data.aws_ec2_instance_type.smithdb) == 0 && output.smithdb_cache_storage == null
    error_message = "with SmithDB off, local-ssd must not read an instance type or report a cache mode"
  }
}

# ── DNS, which is gated on two variables rather than a flag ──────────────────
# A domain with no certificate ARN means Terraform provisions the Route 53 zone
# and the ACM certificate. Supplying the ARN means the customer already has one.

# The dns module itself is overridden. It builds its ACM validation records with
# a for_each over the certificate's domain_validation_options, which no provider
# reports until apply, so planning the module body fails before any assertion
# runs. Overriding it still exercises the gate, which is what this run is for.
run "a_domain_without_a_certificate_arn_plans_dns" {
  command = plan

  variables {
    langsmith_domain    = "plan-tests.example.com"
    acm_certificate_arn = ""
  }

  override_module {
    target = module.dns
    outputs = {
      zone_id         = "Z00000000000000000001"
      name_servers    = ["ns-1.awsdns-00.com", "ns-2.awsdns-00.net"]
      certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    }
  }

  assert {
    condition     = length(module.dns) == 1
    error_message = "a domain with no certificate ARN did not plan the dns module"
  }
}

run "a_certificate_arn_plans_no_dns" {
  command = plan

  variables {
    langsmith_domain = "plan-tests.example.com"
  }

  assert {
    condition     = length(module.dns) == 0
    error_message = "an existing certificate ARN still planned the dns module"
  }
}

# ── Gateway API and LLM Gateway ─────────────────────────────────────────────
# With Envoy Gateway, /gateway joins the langsmith-fleet-streams HTTPRoute only
# when the gateway is on, so model calls are not cut at Envoy's 15 s default.

run "llm_gateway_adds_its_path_to_the_streams_route" {
  command = plan

  variables {
    langsmith_domain   = "plan-tests.example.com"
    enable_llm_gateway = true
  }

  assert {
    condition     = contains([for m in yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.rules[0].matches : m.path.value], "/gateway")
    error_message = "enable_llm_gateway did not add /gateway to the langsmith-fleet-streams HTTPRoute"
  }
}

# PII redaction gives node groups a larger disk for the Presidio analyzer.
# A disk the customer sets on a node group wins.

# Without the disk the kubelet evicts Presidio, and an unencrypted disk would hold PII on accounts without default EBS encryption.
# tonumber and tobool also accept the strings the merge can turn these values into.
run "gateway_pii_redaction_gives_the_default_group_an_encrypted_100_gib_disk" {
  command = plan

  variables {
    enable_llm_gateway           = true
    enable_gateway_pii_redaction = true
  }

  assert {
    condition     = tonumber(module.eks.eks_managed_node_group_inputs["default"].block_device_mappings.xvda.ebs.volume_size) == 100
    error_message = "enable_gateway_pii_redaction did not give the default node group a 100 GiB disk"
  }
  assert {
    condition     = tobool(module.eks.eks_managed_node_group_inputs["default"].block_device_mappings.xvda.ebs.encrypted)
    error_message = "the disk enable_gateway_pii_redaction adds is not encrypted"
  }
}

# A disk change replaces the nodes, so installs without redaction must plan no disk.
run "no_pii_redaction_adds_no_disk" {
  command = plan

  assert {
    condition     = length(module.eks.eks_managed_node_group_inputs["default"].block_device_mappings) == 0
    error_message = "the default node group got a disk without enable_gateway_pii_redaction, which would replace every install's nodes"
  }
}

run "gateway_pii_redaction_keeps_a_disk_the_group_sets" {
  command = plan

  variables {
    enable_llm_gateway           = true
    enable_gateway_pii_redaction = true
    eks_managed_node_groups = {
      default = {
        name           = "node-group-default"
        instance_types = ["m6a.2xlarge"]
        block_device_mappings = {
          xvda = {
            device_name = "/dev/xvda"
            ebs         = { volume_size = 300, volume_type = "gp3" }
          }
        }
      }
    }
  }

  assert {
    condition     = module.eks.eks_managed_node_group_inputs["default"].block_device_mappings.xvda.ebs.volume_size == 300
    error_message = "enable_gateway_pii_redaction replaced the disk the node group sets"
  }
}

run "streams_route_has_no_gateway_path_by_default" {
  command = plan

  variables {
    langsmith_domain               = "plan-tests.example.com"
    langsmith_namespace            = "other-team"
    alb_existing_security_group_id = "sg-00000000000000001"
  }

  assert {
    condition = (
      output.enable_envoy_gateway && length(aws_vpc_security_group_ingress_rule.alb_to_istio) == 0 &&
      aws_vpc_security_group_ingress_rule.alb_to_envoy[0].referenced_security_group_id == var.alb_existing_security_group_id &&
      aws_vpc_security_group_ingress_rule.alb_to_envoy[0].ip_protocol == "tcp" &&
      aws_vpc_security_group_ingress_rule.alb_to_envoy[0].from_port == 10080 &&
      aws_vpc_security_group_ingress_rule.alb_to_envoy[0].to_port == 10080
    )
    error_message = "the default gateway must admit the ALB security group on Envoy's TCP port 10080"
  }
  assert {
    condition = (
      yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).metadata.namespace == var.langsmith_namespace &&
      yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.hostnames == [var.langsmith_domain] &&
      yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.parentRefs == [{ name = "langsmith-gateway" }]
    )
    error_message = "the streams HTTPRoute must attach to the app Gateway for the selected hostname and namespace"
  }
  assert {
    condition = (
      yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.rules[0].backendRefs == [{ name = "langsmith-frontend", port = 80 }] &&
      yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.rules[0].timeouts.request == "0s"
    )
    error_message = "the streams route must reach the frontend without a request timeout"
  }
  assert {
    condition = {
      for m in yamldecode(kubectl_manifest.fleet_stream_httproute[0].yaml_body).spec.rules[0].matches : m.path.value => m.path.type
      } == {
      "/api/v1/fleet/threads" = "PathPrefix"
      "/api/v1/fleet/lg"      = "PathPrefix"
      "/api-host/v2"          = "PathPrefix"
    }
    error_message = "only the Fleet and Deployments prefixes should match the streams route when LLM Gateway is off"
  }
}

run "envoy_disabled_skips_gateway_routing_even_with_a_domain" {
  command = plan

  variables {
    enable_envoy_gateway = false
    langsmith_domain     = "plan-tests.example.com"
  }

  assert {
    condition = (
      !output.enable_envoy_gateway && output.gateway_target_group_arn == null &&
      length(aws_vpc_security_group_ingress_rule.alb_to_envoy) == 0 && length(kubectl_manifest.fleet_stream_httproute) == 0
    )
    error_message = "plain ALB ingress must not create a gateway target group, proxy port rule or streams HTTPRoute"
  }
}

# ── Resource tags ────────────────────────────────────────────────────────────
# The mock does not merge provider default_tags into tags_all. Check the
# common tags on resources that take them explicitly.

run "default_tags_omit_unset_billing_labels" {
  command = plan

  assert {
    condition = aws_iam_role.eso.tags == tomap({
      app         = "langsmith"
      environment = "dev"
      managed-by  = "terraform"
      name-prefix = "plantest"
      owner       = ""
    })
    error_message = "the default tags must identify the installation and omit unset cost-center and product keys"
  }
}

run "custom_tags_reach_iam_and_networking_and_override_built_ins" {
  command = plan

  variables {
    environment = "test"
    owner       = "platform"
    cost_center = "cc-42"
    product     = "observability"
    tags        = { environment = "preview", team = "infra" }
  }

  assert {
    condition = aws_iam_role.eso.tags == tomap({
      app         = "langsmith"
      environment = "preview"
      managed-by  = "terraform"
      name-prefix = "plantest"
      owner       = "platform"
      cost-center = "cc-42"
      product     = "observability"
      team        = "infra"
    })
    error_message = "the ESO role must carry the owner and billing labels with caller tags taking precedence"
  }
  assert {
    condition     = aws_vpc_security_group_ingress_rule.alb_to_envoy[0].tags == aws_iam_role.eso.tags
    error_message = "the ALB ingress rule and the ESO role must receive the same tags"
  }
}

# ── Created and supplied VPCs ────────────────────────────────────────────────

run "created_vpc_pairs_subnets_per_az_behind_one_nat_gateway" {
  command = plan

  # Three AZs are available, but only two private CIDRs. The public side
  # must shrink with the private side rather than reuse an AZ.
  variables {
    region              = "us-east-2"
    create_vpc          = true
    vpc_private_subnets = ["10.0.0.0/20", "10.0.16.0/20"]
  }

  assert {
    condition = (
      output.vpc_cidr_block == "10.0.0.0/16" &&
      module.vpc[0].azs == tolist(["us-east-2a", "us-east-2b"]) &&
      length(local.private_subnets) == 2 && length(local.public_subnets) == 2
    )
    error_message = "the created VPC must have a public and a private subnet in each selected AZ"
  }
  assert {
    condition = (
      length(module.vpc[0].nat_public_ips) == 1 && module.vpc[0].nat_gateway_az == "us-east-2a" &&
      length(module.vpc[0].private_route_table_ids) == 1
    )
    error_message = "the private subnets must share one route table and a NAT gateway in the first AZ"
  }
}

run "create_vpc_false_plans_no_vpc" {
  command = plan

  variables {
    create_vpc      = false
    vpc_id          = "vpc-00000000000000001"
    vpc_cidr_block  = "10.24.0.0/16"
    private_subnets = ["subnet-00000000000000001", "subnet-00000000000000002"]
    public_subnets  = ["subnet-00000000000000003", "subnet-00000000000000004"]
  }

  assert {
    condition     = length(module.vpc) == 0
    error_message = "create_vpc = false still planned a VPC"
  }
  assert {
    condition = (
      output.vpc_id == var.vpc_id && output.vpc_cidr_block == var.vpc_cidr_block &&
      local.private_subnets == var.private_subnets && local.public_subnets == var.public_subnets
    )
    error_message = "a supplied VPC must use the caller's ID, CIDR and subnet lists"
  }
}

# ── EKS network mode ─────────────────────────────────────────────────────────
# custom-networking moves pods to their own subnets.
# Everything downstream (the vpc-cni add-on and the pod CIDRs in the security group rules) keys off pod_subnet_ids_by_az and pod_cidr_blocks, so the runs assert those two and the subnets behind them.

run "node_subnet_mode_plans_no_pod_subnets" {
  command = plan

  variables {
    # Add-ons of different shapes, one of them vpc-cni, must plan in either
    # mode. Both modes route them through the vpc-cni filter in the eks module.
    eks_addons = {
      coredns    = { most_recent = true, timeouts = { create = "25m" } }
      kube-proxy = { addon_version = "v1.34.0-eksbuild.1" }
      vpc-cni    = { most_recent = true, configuration_values = "{\"env\":{\"ENABLE_PREFIX_DELEGATION\":\"true\"}}" }
    }
  }

  assert {
    condition     = length(module.vpc[0].pod_subnets) == 0
    error_message = "eks_network_mode = node-subnet still planned pod subnets"
  }
  assert {
    condition     = length(local.pod_subnet_ids_by_az) == 0 && length(local.pod_cidr_blocks) == 0
    error_message = "eks_network_mode = node-subnet still turned on custom networking"
  }
  assert {
    condition     = local.alb_ingress_cidr_blocks == tolist(["0.0.0.0/0"])
    error_message = "eks_network_mode = node-subnet changed the ALB ingress CIDRs"
  }
}

run "custom_networking_plans_a_pod_subnet_per_az" {
  command = plan

  variables {
    eks_network_mode = "custom-networking"
    # Add-ons of different shapes, one of them vpc-cni, must plan in either
    # mode. Both modes route them through the vpc-cni filter in the eks module.
    eks_addons = {
      coredns    = { most_recent = true, timeouts = { create = "25m" } }
      kube-proxy = { addon_version = "v1.34.0-eksbuild.1" }
      vpc-cni    = { most_recent = true, configuration_values = "{\"env\":{\"ENABLE_PREFIX_DELEGATION\":\"true\"}}" }
    }
  }

  assert {
    condition     = length(module.vpc[0].pod_subnets) == 3
    error_message = "custom networking did not plan one pod subnet per AZ"
  }
  assert {
    condition     = keys(local.pod_subnet_ids_by_az) == tolist(["us-east-2a", "us-east-2b", "us-east-2c"])
    error_message = "custom networking did not key the pod subnets by AZ"
  }
  assert {
    condition     = local.pod_cidr_blocks == tolist(["100.64.0.0/16"])
    error_message = "custom networking did not add eks_pod_cidr to the security group rules"
  }
}

run "custom_networking_admits_pods_to_a_restricted_alb" {
  command = plan

  variables {
    eks_network_mode        = "custom-networking"
    alb_scheme              = "internal"
    alb_allowed_cidr_blocks = ["10.0.0.0/16"]
  }

  assert {
    condition     = local.alb_ingress_cidr_blocks == tolist(["10.0.0.0/16", "100.64.0.0/16"])
    error_message = "custom networking did not add eks_pod_cidr to the ALB ingress rules"
  }
}

run "byo_custom_networking_uses_the_supplied_pod_subnets" {
  command = plan

  variables {
    eks_network_mode   = "custom-networking"
    create_vpc         = false
    vpc_id             = "vpc-00000000000000001"
    vpc_cidr_block     = "10.0.0.0/16"
    private_subnets    = ["subnet-00000000000000001", "subnet-00000000000000002"]
    public_subnets     = ["subnet-00000000000000003", "subnet-00000000000000004"]
    eks_pod_subnet_ids = ["subnet-00000000000000005"]
  }

  # One AZ for every subnet: a mock would invent a different one per subnet.
  override_data {
    target = data.aws_subnet.pod
    values = { availability_zone = "us-east-2a", cidr_block = "100.64.0.0/18", vpc_id = "vpc-00000000000000001" }
  }
  override_data {
    target = data.aws_subnet.cluster
    values = { availability_zone = "us-east-2a" }
  }

  assert {
    condition     = local.pod_subnet_ids_by_az == tomap({ "us-east-2a" = "subnet-00000000000000005" })
    error_message = "a BYO VPC did not key the supplied pod subnet by its AZ"
  }
  assert {
    condition     = local.pod_cidr_blocks == tolist(["100.64.0.0/18"])
    error_message = "a BYO VPC did not add the pod subnet CIDR to the security group rules"
  }
}

# ── Data plane source switches ───────────────────────────────────────────────
# PostgreSQL and Redis are always external from 0.18 (validation.tftest.hcl
# rejects in-cluster), so each one is always planned.

run "external_postgres_is_planned" {
  command = plan

  variables {
    postgres_source = "external"
  }

  assert {
    condition     = length(module.postgres) == 1
    error_message = "postgres_source = external did not plan RDS"
  }
}

run "external_redis_is_planned" {
  command = plan

  variables {
    redis_source = "external"
  }

  assert {
    condition     = length(module.redis) == 1
    error_message = "redis_source = external did not plan ElastiCache"
  }
}

# ── Add-on storage ───────────────────────────────────────────────────────────
# Fleet, Chat and Insights each get a database on the shared RDS and a DB index
# on the shared ElastiCache, through these Secrets. Engine alone is covered in
# engine.tftest.hcl.

run "each_addon_plans_its_shared_credentials" {
  command = plan

  variables {
    enable_fleet    = true
    enable_polly    = true
    enable_insights = true
  }

  assert {
    condition     = length(kubernetes_secret.fleet_postgres) == 1 && length(kubernetes_secret.fleet_redis) == 1
    error_message = "enable_fleet did not plan the Fleet Postgres and Redis Secrets"
  }
  assert {
    condition     = length(kubernetes_secret.standalone_polly_postgres) == 1 && length(kubernetes_secret.standalone_polly_redis) == 1
    error_message = "enable_polly did not plan the Chat Postgres and Redis Secrets"
  }
  # Terraform validates the source. helm/scripts/test-values.sh checks the
  # StatefulSet or external Secret that Helm selects from the same input.
  assert {
    condition     = var.clickhouse_source == "in-cluster"
    error_message = "the ClickHouse default must match the in-cluster fallback in init-values.sh"
  }
  assert {
    condition     = length(kubernetes_secret.standalone_insights_postgres) == 1 && length(kubernetes_secret.standalone_insights_redis) == 1
    error_message = "enable_insights did not plan the Insights Postgres and Redis Secrets"
  }
  assert {
    condition     = toset(keys(terraform_data.standalone_db)) == toset(["fleet", "polly", "insights"])
    error_message = "the three add-ons did not each plan their database on the shared RDS"
  }
}

run "insights_with_external_clickhouse_keeps_its_shared_stores" {
  command = plan

  variables {
    enable_insights     = true
    clickhouse_source   = "external"
    langsmith_namespace = "other-team"
  }

  assert {
    condition = (
      toset(keys(terraform_data.standalone_db)) == toset(["insights"]) &&
      jsondecode(terraform_data.standalone_db["insights"].triggers_replace).metadata.namespace == var.langsmith_namespace
    )
    error_message = "external ClickHouse must not suppress the Insights database bootstrap Job"
  }
  assert {
    condition = (
      kubernetes_secret.standalone_insights_postgres[0].metadata[0].name == "langsmith-insights-postgres" &&
      kubernetes_secret.standalone_insights_redis[0].metadata[0].name == "langsmith-insights-redis" &&
      kubernetes_secret.standalone_insights_postgres[0].metadata[0].namespace == var.langsmith_namespace &&
      kubernetes_secret.standalone_insights_redis[0].metadata[0].namespace == var.langsmith_namespace
    )
    error_message = "Insights still needs its Postgres and Redis Secrets in the app namespace with external ClickHouse"
  }
}

run "addons_off_plan_no_shared_credentials" {
  command = plan

  variables {
    enable_fleet    = false
    enable_polly    = false
    enable_insights = false
    enable_engine   = false
  }

  assert {
    condition = (
      length(terraform_data.standalone_db) == 0 && length(kubernetes_secret.standalone_polly_redis) == 0 &&
      length(kubernetes_secret.standalone_insights_postgres) == 0 && length(kubernetes_secret.standalone_insights_redis) == 0 &&
      length(kubernetes_secret.fleet_redis) == 0
    )
    error_message = "an add-on that is off still planned a database or Secret"
  }
}

run "no_lifecycle_rules_when_ttl_disabled" {
  command = plan

  variables {
    s3_ttl_enabled = false
  }

  assert {
    condition     = length(module.storage.lifecycle_rule_ids) == 0
    error_message = "s3_ttl_enabled = false still created a lifecycle configuration"
  }
}

run "all_lifecycle_rules_present_when_ttl_enabled" {
  command = plan

  variables {
    s3_ttl_enabled = true
  }

  assert {
    condition     = toset(module.storage.lifecycle_rule_ids) == toset(["base", "extended", "redaction-raw"])
    error_message = "s3_ttl_enabled = true did not produce the base, extended and redaction-raw rules"
  }
}
