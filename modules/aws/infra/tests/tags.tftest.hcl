# The provider's default_tags don't reach the resources that EKS and its
# controllers create. Check their inputs against the same map as the provider.
mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  name_prefix         = "plantest"
  postgres_password   = "fixture-not-a-real-secret-Aa1"
  redis_auth_token    = "fixture-not-a-real-token-0123456789"
  acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}

run "no_git_ref_uses_the_deployment_name" {
  command = plan

  variables {
    branch = ""
  }

  assert {
    condition = output.common_tags == tomap({
      app         = "langsmith"
      branch      = "plantest-dev"
      environment = "dev"
      managed-by  = "terraform"
      name-prefix = "plantest"
      owner       = ""
    })
    error_message = "An archive or direct Terraform run must still have a branch tag and omit unset optional tags."
  }
}

run "common_tags_reach_the_controllers" {
  command = plan

  variables {
    branch         = "feature/volume-tags"
    owner          = "platform@example.com"
    cost_center    = "cc-1234"
    product        = "langsmith"
    tags           = { team = "data platform" }
    enable_smithdb = true
  }

  assert {
    condition = (
      local.common_tags.branch == var.branch && local.base_name == "plantest-dev" &&
      local.common_tags.owner == var.owner && local.common_tags["cost-center"] == var.cost_center &&
      local.common_tags.product == var.product && local.common_tags.team == var.tags.team
    )
    error_message = "The branch and optional tags must reach the common map without changing resource names."
  }
  assert {
    condition     = tomap(jsondecode(module.eks.controller_tag_inputs.ebs_csi_configuration_values).controller.extraVolumeTags) == local.common_tags
    error_message = "The EBS CSI driver must tag volumes and snapshots across StorageClasses."
  }
  assert {
    condition     = tomap(yamldecode(module.eks.controller_tag_inputs.load_balancer_controller_values[0]).defaultTags) == local.common_tags
    error_message = "The load balancer controller must tag the ALB, target groups and security groups."
  }
  assert {
    condition     = tomap(jsondecode(jsondecode(module.eks.controller_tag_inputs.vpc_cni_configuration_values).env.ADDITIONAL_ENI_TAGS)) == local.common_tags
    error_message = "The VPC CNI must tag pod ENIs even without an eks_addons override."
  }
  assert {
    condition = alltrue([
      for g in values(module.eks.eks_managed_node_group_inputs) :
      try(g.use_custom_launch_template, true) && try(g.create_launch_template, true)
    ])
    error_message = "A managed node group skipped the upstream launch template that tags instances, root volumes and ENIs."
  }
}

run "explicit_tags_override_the_ref_and_other_builtins" {
  command = plan

  variables {
    branch = "main"
    owner  = "platform"
    tags   = { branch = "stable-deployment", owner = "operators" }
  }

  assert {
    condition     = output.common_tags.branch == "stable-deployment" && output.common_tags.owner == "operators"
    error_message = "The tags map must take precedence over the branch and owner inputs."
  }
}

run "reject_reserved_controller_keys" {
  command = plan

  variables {
    tags = { "elbv2.k8s.aws/cluster" = "other" }
  }

  expect_failures = [var.tags]
}

run "reject_unsafe_builtin_values" {
  command = plan

  variables {
    owner = "ops,team=other"
  }

  expect_failures = [terraform_data.validate_inputs]
}

run "reject_an_empty_branch_override" {
  command = plan

  variables {
    tags = { branch = "" }
  }

  expect_failures = [terraform_data.validate_inputs]
}
