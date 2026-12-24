# Plan the child modules directly to check the resources behind the root inputs.
mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  name            = "plantest-dev"
  region          = "us-east-2"
  cluster_name    = "plantest-dev-eks"
  cluster_version = "1.34"
  vpc_id          = "vpc-00000000000000001"
  subnet_ids      = ["subnet-00000000000000001", "subnet-00000000000000002"]
  tags            = { branch = "feature/nodes", owner = "platform" }
}

run "tag_only_the_enabled_node_groups" {
  command = plan

  module {
    source = "./modules/eks"
  }

  variables {
    node_subnet_ids = var.subnet_ids
    extra_eks_managed_node_groups = {
      smithdb  = { min_size = 2 }
      disabled = { min_size = 1, create = false }
    }
  }

  override_resource {
    target          = module.eks.module.eks_managed_node_group["default"].aws_eks_node_group.this[0]
    override_during = plan
    values          = { resources = [{ autoscaling_groups = [{ name = "default-asg" }] }] }
  }
  override_resource {
    target          = module.eks.module.eks_managed_node_group["smithdb"].aws_eks_node_group.this[0]
    override_during = plan
    values          = { resources = [{ autoscaling_groups = [{ name = "smithdb-asg" }] }] }
  }

  assert {
    condition = length(aws_autoscaling_group_tag.node_group) == 4 && alltrue([
      for address, entry in aws_autoscaling_group_tag.node_group :
      entry.autoscaling_group_name == "${jsondecode(address)[0]}-asg" &&
      entry.tag[0].key == jsondecode(address)[1] &&
      entry.tag[0].value == var.tags[entry.tag[0].key] && !entry.tag[0].propagate_at_launch
    ])
    error_message = "Each enabled group must get both tags on its own ASG, leaving instance tags to the launch template."
  }
  assert {
    condition     = kubernetes_storage_class.gp3_default[0].parameters == tomap({ type = "gp3" })
    error_message = "Tagging should not replace the immutable gp3 StorageClass."
  }
}

run "tag_the_sandbox_auto_scaling_group" {
  command = plan

  module {
    source = "./modules/sandbox-eks"
  }

  variables {
    managed_node_group = { min_size = 1 }
  }

  assert {
    condition = length(aws_autoscaling_group_tag.sandbox_host) == 2 && alltrue([
      for k, entry in aws_autoscaling_group_tag.sandbox_host :
      entry.tag[0].key == k && entry.tag[0].value == var.tags[k] && !entry.tag[0].propagate_at_launch
    ])
    error_message = "The dedicated cluster's ASG must get the cluster tags without overriding instance tags."
  }
}

run "skip_a_disabled_sandbox_group" {
  command = plan

  module {
    source = "./modules/sandbox-eks"
  }

  variables {
    managed_node_group = { min_size = 1, create = false }
  }

  assert {
    condition     = length(aws_autoscaling_group_tag.sandbox_host) == 0
    error_message = "A disabled group has no ASG to tag."
  }
}

run "copy_postgres_tags_to_snapshots" {
  command = plan

  module {
    source = "./modules/postgres"
  }

  variables {
    identifier     = "plantest-dev-pg"
    vpc_cidr_block = "10.0.0.0/16"
    ingress_cidrs  = ["10.0.0.0/24"]
    username       = "langsmith"
    password       = "fixture-not-a-real-secret-Aa1"
  }

  assert {
    condition     = aws_db_instance.this.copy_tags_to_snapshot
    error_message = "PostgreSQL snapshots must inherit the instance tags."
  }
}

run "copy_smithdb_metastore_tags_to_snapshots" {
  command = plan

  module {
    source = "./modules/smithdb"
  }

  variables {
    private_subnet_ids         = ["subnet-00000000000000001", "subnet-00000000000000002"]
    eks_node_security_group_id = "sg-00000000000000001"
    eks_oidc_provider_arn      = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
    eks_oidc_provider_url      = "oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
    namespace                  = "langsmith"
    bucket_name                = "plantest-dev-smithdb"
  }

  assert {
    condition = (
      aws_db_instance.metastore.copy_tags_to_snapshot &&
      aws_db_instance.metastore.tags == tomap(merge(var.tags, { langsmith-component = "smithdb" }))
    )
    error_message = "SmithDB snapshots must inherit both common and component tags."
  }
}
