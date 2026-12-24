# Plan the EKS wrapper directly: the upstream module exposes the cluster's
# version, add-ons and log group here, but not through the AWS root.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  cluster_name = "plantest-dev-eks"
  vpc_id       = "vpc-00000000000000001"
  subnet_ids   = ["subnet-00000000000000001", "subnet-00000000000000002"]
}

run "managed_eks_cluster_installs_the_core_addons" {
  command = plan

  module {
    source = "./modules/eks"
  }

  assert {
    condition     = output.cluster_name == var.cluster_name && module.eks.cluster_version == "1.34"
    error_message = "the managed cluster must use the supplied name and default Kubernetes version"
  }
  # The nodes cannot become Ready if the CNI and proxy wait for compute.
  assert {
    condition = (
      toset(keys(module.eks.cluster_addons)) == toset(["vpc-cni", "kube-proxy", "coredns"]) &&
      local.addons["vpc-cni"].before_compute && local.addons["kube-proxy"].before_compute
    )
    error_message = "EKS must install CoreDNS and bring up the VPC CNI and kube-proxy before the nodes"
  }
  assert {
    condition     = module.eks.cloudwatch_log_group_name == "/aws/eks/${var.cluster_name}/cluster"
    error_message = "the EKS control plane must have its own CloudWatch log group"
  }
  assert {
    condition = (
      aws_eks_addon.ebs-csi.cluster_name == var.cluster_name && aws_eks_addon.ebs-csi.addon_name == "aws-ebs-csi-driver" &&
      kubernetes_storage_class.gp3_default[0].storage_provisioner == "ebs.csi.aws.com" &&
      kubernetes_storage_class.gp3_default[0].parameters.type == "gp3" &&
      kubernetes_storage_class.gp3_default[0].metadata[0].annotations["storageclass.kubernetes.io/is-default-class"] == "true"
    )
    error_message = "the managed cluster must provision the default gp3 class through the EBS CSI driver"
  }
}

run "eks_cluster_version_override_without_a_default_storage_class" {
  command = plan

  module {
    source = "./modules/eks"
  }

  variables {
    cluster_version            = "1.35"
    create_gp3_storage_class   = false
    create_langsmith_irsa_role = false
  }

  assert {
    condition     = length(aws_iam_role.langsmith) == 0
    error_message = "the EKS module must not create a pod role when the caller opts out"
  }
  assert {
    condition     = module.eks.cluster_version == "1.35"
    error_message = "the selected Kubernetes version did not reach the EKS cluster"
  }
  assert {
    condition     = length(kubernetes_storage_class.gp3_default) == 0 && aws_eks_addon.ebs-csi.cluster_name == var.cluster_name
    error_message = "opting out of the default StorageClass must not remove the EBS CSI driver"
  }
}

run "langsmith_irsa_trust_follows_the_app_namespace" {
  command = plan

  module {
    source = "./modules/eks"
  }

  variables {
    create_langsmith_irsa_role = true
    langsmith_namespace        = "other-team"
  }

  # The issuer and its ARN are otherwise unknown until apply.
  override_module {
    target = module.eks
    outputs = {
      cluster_name            = "plantest-dev-eks"
      cluster_version         = "1.34"
      cluster_endpoint        = "https://0123456789ABCDEF.gr7.us-east-2.eks.amazonaws.com"
      oidc_provider           = "oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      oidc_provider_arn       = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      eks_managed_node_groups = {}
    }
  }

  assert {
    condition = one(jsondecode(aws_iam_role.langsmith[0].assume_role_policy).Statement) == {
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Condition = {
        StringEquals = { "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com" }
        StringLike   = { "${module.eks.oidc_provider}:sub" = "system:serviceaccount:other-team:*" }
      }
    }
    error_message = "the app role must trust only service accounts in the configured LangSmith namespace on this cluster"
  }
}
