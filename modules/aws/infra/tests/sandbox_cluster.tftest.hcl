# sandbox_runtime_source = "external": the dedicated sandbox EKS
# cluster, its IAM role, network rules and Secrets, and the input checks that
# guard it, each asserted in both directions. mock_provider means no cloud
# credentials, state, or API calls.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

# The Secrets in the sandbox cluster go through the aliased provider.
mock_provider "kubernetes" {
  alias = "sandbox"
}

variables {
  name_prefix         = "plantest"
  postgres_password   = "fixture-not-a-real-secret-Aa1"
  redis_auth_token    = "fixture-not-a-real-token-0123456789"
  acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"

  enable_sandboxes                 = true
  sandbox_juicefs_redis_auth_token = "fixture-not-a-real-token-0123456789"
  sandbox_runtime_source           = "external"
  langsmith_helm_chart_version     = "0.18.0"
  langsmith_api_key_salt           = "fixture-not-a-real-salt"
  sandbox_callback_signing_jwk     = "fixture-not-a-real-jwk"
  sandbox_service_auth_secret      = "fixture-not-a-real-sandbox-service-auth-secret"
}

run "in_cluster_runtime_plans_no_sandbox_cluster" {
  command = plan

  # The in-cluster runtime keeps the chart's default service-auth key, api_key_salt, so it
  # needs no dedicated secret. Both empty would trip the external-runtime
  # secret checks if they were not gated on the mode.
  variables {
    sandbox_runtime_source       = "in-cluster"
    langsmith_helm_chart_version = ""
    sandbox_service_auth_secret  = ""
    langsmith_api_key_salt       = ""
  }

  assert {
    condition = (
      length(module.sandbox_eks) == 0 &&
      length(aws_iam_role.sandbox_host) == 0 &&
      length(aws_iam_role_policy.sandbox_host_s3) == 0 &&
      length(aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith) == 0 &&
      length(aws_vpc_security_group_ingress_rule.sandbox_host_from_sandbox_nodes) == 0 &&
      length(kubernetes_secret_v1.sandbox_runtime) == 0 &&
      length(kubernetes_secret_v1.sandbox_juicefs_config) == 0
    )
    error_message = "the in-cluster runtime planned external-runtime resources"
  }
  assert {
    condition     = contains(keys(module.eks.eks_managed_node_group_inputs), "sandbox_host")
    error_message = "the in-cluster runtime did not put the sandbox-host node group in the LangSmith cluster"
  }
  assert {
    condition     = length(kubernetes_secret_v1.sandbox_juicefs_csi_config) == 1
    error_message = "the in-cluster runtime did not plan the JuiceFS config Secret in the LangSmith namespace"
  }
  assert {
    condition = (
      jsonencode(local.data_store_ingress_cidrs) == jsonencode(concat([local.vpc_cidr_block], local.pod_cidr_blocks)) &&
      length(local.data_store_ingress_security_group_ids) == 0
    )
    error_message = "the in-cluster runtime changed who can reach the LangSmith Postgres and Redis"
  }
}

run "external_runtime_moves_sandbox_host_to_its_own_cluster" {
  command = plan

  assert {
    condition     = length(module.sandbox_eks) == 1
    error_message = "the external runtime did not plan the sandbox cluster"
  }
  assert {
    condition     = !contains(keys(module.eks.eks_managed_node_group_inputs), "sandbox_host")
    error_message = "the external runtime still put the sandbox-host node group in the LangSmith cluster"
  }
  assert {
    condition = (
      module.sandbox_eks[0].managed_node_group_input.metadata_options.http_tokens == "required" &&
      module.sandbox_eks[0].managed_node_group_input.metadata_options.http_put_response_hop_limit == 1
    )
    error_message = "the sandbox cluster's node group lost IMDSv2 or its hop limit of 1"
  }
  assert {
    condition     = module.sandbox_eks[0].managed_node_group_input.labels["sandbox.langsmith.com/host"] == "true"
    error_message = "the sandbox cluster's node group lost the sandbox-host label"
  }
  # The sandbox-host nodes are the only nodes in this cluster.
  assert {
    condition = contains(
      jsondecode(module.sandbox_eks[0].addons_input["coredns"].configuration_values).tolerations,
      { key = "sandbox.langsmith.com/host", operator = "Equal", value = "true", effect = "NoSchedule" },
    )
    error_message = "CoreDNS does not tolerate the sandbox-host taint, so it cannot schedule in the sandbox cluster"
  }
  assert {
    condition     = module.sandbox_eks[0].managed_node_group_input.iam_role_name == "plantest-dev-sandbox-eks-host"
    error_message = "the sandbox cluster's node role must not reuse the in-cluster group's name (plantest-dev-sandbox-host), or moving an install to an external runtime fails with EntityAlreadyExists"
  }
  assert {
    condition = (
      length(kubernetes_secret_v1.sandbox_runtime) == 1 &&
      length(kubernetes_secret_v1.sandbox_juicefs_config) == 1 &&
      length(kubernetes_secret_v1.sandbox_juicefs_csi_config) == 0
    )
    error_message = "the external runtime should plan its Secrets in the sandbox cluster only"
  }
}

# data_wo is never readable, so the runtime Secret's contents are checked
# through the local that feeds it.
run "external_runtime_runtime_secret_uses_the_dedicated_service_auth_secret" {
  command = plan

  assert {
    condition     = jsonencode(sort(keys(local.sandbox_runtime_secret_data))) == jsonencode(["sandbox_callback_signing_jwk", "sandbox_service_auth_secret"])
    error_message = "the runtime Secret must hold exactly the langsmith-sandbox chart's two default keys"
  }
  assert {
    condition     = nonsensitive(local.sandbox_runtime_secret_data.sandbox_service_auth_secret == "fixture-not-a-real-sandbox-service-auth-secret")
    error_message = "the runtime Secret's sandbox_service_auth_secret must be sandbox_service_auth_secret"
  }
  assert {
    condition     = nonsensitive(local.sandbox_runtime_secret_data.sandbox_service_auth_secret != var.langsmith_api_key_salt)
    error_message = "the runtime Secret must not carry the API key salt"
  }
  assert {
    condition     = nonsensitive(local.sandbox_runtime_secret_data.sandbox_callback_signing_jwk == "fixture-not-a-real-jwk")
    error_message = "the runtime Secret's sandbox_callback_signing_jwk must be sandbox_callback_signing_jwk"
  }
}

# Values that a mock provider leaves unknown at plan time are pinned here so
# the policies and rules below can be read.
run "external_runtime_iam_and_network_are_scoped" {
  command = plan

  override_module {
    target = module.eks
    outputs = {
      cluster_name                       = "plantest-dev-eks"
      cluster_endpoint                   = "https://0123456789ABCDEF.gr7.us-east-2.eks.amazonaws.com"
      cluster_certificate_authority_data = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
      oidc_provider                      = "oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      langsmith_irsa_role_arn            = "arn:aws:iam::123456789012:role/plantest-dev-eks-irsa-role"
      langsmith_irsa_role_name           = "plantest-dev-eks-irsa-role"
      node_security_group_id             = "sg-00000000000000001"
      eks_managed_node_group_inputs      = {}
    }
  }

  override_module {
    target = module.sandbox_eks
    outputs = {
      cluster_name                       = "plantest-dev-sandbox-eks"
      cluster_endpoint                   = "https://FEDCBA9876543210.gr7.us-east-2.eks.amazonaws.com"
      cluster_certificate_authority_data = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
      oidc_provider                      = "oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210"
      oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210"
      node_security_group_id             = "sg-00000000000000002"
      managed_node_group_input           = {}
    }
  }

  override_resource {
    target          = module.storage.aws_s3_bucket.bucket
    override_during = plan
    values = {
      arn = "arn:aws:s3:::plantest-dev-traces-0a1b2c3d"
    }
  }

  assert {
    condition = jsondecode(aws_iam_role.sandbox_host[0].assume_role_policy).Statement[0].Condition.StringEquals == {
      "oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210:aud" = "sts.amazonaws.com"
      "oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210:sub" = "system:serviceaccount:langsmith-sandbox:sandbox-host"
    }
    error_message = "the sandbox role must trust exactly the sandbox-host ServiceAccount in the sandbox cluster"
  }
  assert {
    condition = jsondecode(aws_iam_role_policy.sandbox_host_s3[0].policy).Statement == [
      {
        Sid    = "JuiceFSObjects"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:DeleteObject",
          "s3:AbortMultipartUpload",
        ]
        Resource = "arn:aws:s3:::plantest-dev-traces-0a1b2c3d/sandbox-juicefs/*"
      },
      {
        Sid      = "JuiceFSList"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = "arn:aws:s3:::plantest-dev-traces-0a1b2c3d"
        Condition = {
          StringLike = { "s3:prefix" = "sandbox-juicefs/*" }
        }
      },
    ]
    error_message = "the sandbox role's S3 access must be limited to the JuiceFS prefix"
  }
  assert {
    condition = (
      aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith[0].security_group_id == "sg-00000000000000002" &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith[0].referenced_security_group_id == "sg-00000000000000001" &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith[0].from_port == 19190 &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith[0].to_port == 19190 &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_langsmith[0].cidr_ipv4 == null
    )
    error_message = "TCP 19190 on the sandbox nodes must be open to the LangSmith node security group only"
  }
  assert {
    condition = (
      aws_vpc_security_group_ingress_rule.sandbox_host_from_sandbox_nodes[0].security_group_id == "sg-00000000000000002" &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_sandbox_nodes[0].referenced_security_group_id == "sg-00000000000000002" &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_sandbox_nodes[0].from_port == 19190 &&
      aws_vpc_security_group_ingress_rule.sandbox_host_from_sandbox_nodes[0].to_port == 19190
    )
    error_message = "TCP 19190 between sandbox nodes must be allowed by security group reference"
  }
  assert {
    condition     = length(local.alb_allowed_security_group_ids) == 0
    error_message = "an internet-facing ALB cannot match the sandbox security group, so none should be added"
  }
  # The sandbox nodes share the private subnets, so a VPC CIDR rule would admit
  # them to the LangSmith Postgres and Redis.
  assert {
    condition = (
      length(local.data_store_ingress_cidrs) == 0 &&
      jsonencode(local.data_store_ingress_security_group_ids) == jsonencode(["sg-00000000000000001"])
    )
    error_message = "the LangSmith Postgres and Redis must admit the LangSmith node security group only, not a CIDR the sandbox nodes are in"
  }
}

run "an_internal_alb_admits_the_sandbox_nodes" {
  command = plan

  variables {
    alb_scheme              = "internal"
    alb_allowed_cidr_blocks = ["10.10.0.0/16"]
  }

  override_module {
    target = module.sandbox_eks
    outputs = {
      cluster_name                       = "plantest-dev-sandbox-eks"
      cluster_endpoint                   = "https://FEDCBA9876543210.gr7.us-east-2.eks.amazonaws.com"
      cluster_certificate_authority_data = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
      oidc_provider                      = "oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210"
      oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/FEDCBA9876543210"
      node_security_group_id             = "sg-00000000000000002"
      managed_node_group_input           = {}
    }
  }

  assert {
    condition     = jsonencode(local.alb_allowed_security_group_ids) == jsonencode(["sg-00000000000000002"])
    error_message = "an internal ALB should admit the sandbox node security group"
  }
  assert {
    condition     = jsonencode(local.alb_ingress_cidr_blocks) == jsonencode(["10.10.0.0/16"])
    error_message = "the sandbox cluster widened the ALB CIDR allowlist"
  }
}

# ── Input checks ─────────────────────────────────────────────────────────────

run "a_prerelease_0_18_chart_is_accepted" {
  command = plan

  variables {
    langsmith_helm_chart_version = "0.18.0-rc.45"
  }

  assert {
    condition     = length(module.sandbox_eks) == 1
    error_message = "an exact 0.18 prerelease chart should be accepted for an external runtime"
  }
}

run "the_default_chart_line_is_rejected" {
  command = plan

  variables {
    langsmith_helm_chart_version = ""
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "a_0_17_chart_is_rejected" {
  command = plan

  variables {
    langsmith_helm_chart_version = "0.17.5"
  }

  # The variable's own validation refuses a 0.17 chart before this check runs.
  expect_failures = [var.langsmith_helm_chart_version]
}

run "a_chart_range_is_rejected" {
  command = plan

  variables {
    langsmith_helm_chart_version = "0.18.0 - 0.18.9"
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "a_missing_runtime_secret_value_is_rejected" {
  command = plan

  variables {
    sandbox_callback_signing_jwk = ""
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "a_missing_service_auth_secret_is_rejected" {
  command = plan

  variables {
    sandbox_service_auth_secret = ""
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "a_short_service_auth_secret_is_rejected" {
  command = plan

  variables {
    sandbox_service_auth_secret = "fixture-too-short"
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "reusing_the_api_key_salt_as_the_service_auth_secret_is_rejected" {
  command = plan

  variables {
    langsmith_api_key_salt      = "fixture-not-a-real-salt-reused-for-sandboxes"
    sandbox_service_auth_secret = "fixture-not-a-real-salt-reused-for-sandboxes"
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "a_narrowed_internet_facing_alb_is_rejected" {
  command = plan

  variables {
    alb_scheme              = "internet-facing"
    alb_allowed_cidr_blocks = ["203.0.113.0/24"]
  }

  expect_failures = [terraform_data.validate_inputs]
}

# Engine and the sandbox cluster leave through the same NAT gateway, so one ALB entry serves both.
run "engines_nat_entry_admits_the_sandbox_cluster_to_a_narrowed_alb" {
  command = plan

  variables {
    enable_engine           = true
    alb_allowed_cidr_blocks = ["198.51.100.0/24"]
  }

  override_resource {
    target          = module.vpc[0].module.vpc.aws_eip.nat[0]
    override_during = plan
    values          = { public_ip = "203.0.113.5" }
  }

  assert {
    condition     = local.alb_ingress_cidr_blocks == tolist(["198.51.100.0/24", "203.0.113.5/32"])
    error_message = "Engine did not admit the NAT address that the sandbox cluster also leaves from"
  }
}

run "a_narrowed_alb_is_rejected_when_engine_opts_out_of_the_nat_entry" {
  command = plan

  variables {
    enable_engine               = true
    engine_alb_allow_nat_egress = false
    alb_allowed_cidr_blocks     = ["198.51.100.0/24"]
  }

  expect_failures = [terraform_data.validate_inputs, check.engine_reaches_restricted_alb]
}

run "the_sandbox_opt_in_admits_the_nat_to_a_narrowed_alb" {
  command = plan

  variables {
    sandbox_alb_allow_nat_egress = true
    alb_allowed_cidr_blocks      = ["198.51.100.0/24"]
  }

  override_resource {
    target          = module.vpc[0].module.vpc.aws_eip.nat[0]
    override_during = plan
    values          = { public_ip = "203.0.113.5" }
  }

  assert {
    condition     = local.alb_ingress_cidr_blocks == tolist(["198.51.100.0/24", "203.0.113.5/32"])
    error_message = "sandbox_alb_allow_nat_egress did not admit the NAT address"
  }
}

run "a_customer_managed_bucket_key_is_granted_to_the_sandbox_role" {
  command = plan

  variables {
    s3_kms_key_arn = "arn:aws:kms:us-east-2:123456789012:key/00000000-0000-0000-0000-000000000000"
  }

  override_resource {
    target          = module.storage.aws_s3_bucket.bucket
    override_during = plan
    values = {
      arn = "arn:aws:s3:::plantest-dev-traces-0a1b2c3d"
    }
  }

  assert {
    condition = contains(jsondecode(aws_iam_role_policy.sandbox_host_s3[0].policy).Statement, {
      Sid      = "JuiceFSKms"
      Effect   = "Allow"
      Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
      Resource = "arn:aws:kms:us-east-2:123456789012:key/00000000-0000-0000-0000-000000000000"
    })
    error_message = "with s3_kms_key_arn set, the sandbox role must be able to use that key and no other"
  }
}

run "each_cluster_keeps_its_own_eni_tags_and_the_cni_settings" {
  command = plan

  variables {
    branch = "sandbox-test"
    eks_addons = {
      vpc-cni = {
        configuration_values = yamlencode({
          env = {
            WARM_ENI_TARGET     = "2"
            ADDITIONAL_ENI_TAGS = jsonencode({ network = "pods", branch = "stale" })
          }
        })
      }
    }
  }

  assert {
    condition = jsondecode(module.sandbox_eks[0].addons_input["vpc-cni"].configuration_values).env == {
      WARM_ENI_TARGET     = "2"
      ADDITIONAL_ENI_TAGS = jsonencode(merge(local.common_tags, { network = "pods", component = "sandbox" }))
    }
    error_message = "The dedicated cluster must keep CNI settings and ENI-only tags, adding the sandbox component and current branch."
  }
  assert {
    condition = jsondecode(module.eks.controller_tag_inputs.vpc_cni_configuration_values).env == {
      WARM_ENI_TARGET     = "2"
      ADDITIONAL_ENI_TAGS = jsonencode(merge(local.common_tags, { network = "pods" }))
    }
    error_message = "The main cluster must keep CNI settings without inheriting the sandbox component tag."
  }
}

run "coredns_keeps_its_eks_addons_configuration_in_the_sandbox_cluster" {
  command = plan

  variables {
    eks_addons = {
      coredns = {
        configuration_values = jsonencode({
          replicaCount = 3
          tolerations  = [{ key = "example.com/dedicated", operator = "Exists" }]
        })
      }
    }
  }

  assert {
    condition = jsondecode(module.sandbox_eks[0].addons_input["coredns"].configuration_values) == {
      replicaCount = 3
      tolerations = [
        { key = "example.com/dedicated", operator = "Exists" },
        { key = "sandbox.langsmith.com/host", operator = "Equal", value = "true", effect = "NoSchedule" },
      ]
    }
    error_message = "the sandbox cluster's CoreDNS must keep the eks_addons configuration and add the sandbox-host toleration"
  }
}

run "coredns_tolerates_an_override_taint_without_a_value" {
  command = plan

  variables {
    sandbox_host_node_group_overrides = {
      taints = {
        dedicated = { key = "example.com/dedicated", effect = "NO_SCHEDULE" }
      }
    }
  }

  assert {
    condition = contains(
      jsondecode(module.sandbox_eks[0].addons_input["coredns"].configuration_values).tolerations,
      { key = "example.com/dedicated", operator = "Exists", effect = "NoSchedule" },
    )
    error_message = "CoreDNS must tolerate a node-group taint that has no value, with operator Exists"
  }
}
