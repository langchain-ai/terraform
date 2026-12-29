# The optional LangSmith pod role and the always-on External Secrets role
# have different service accounts and access different AWS resources.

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
  region              = "us-east-2"
  postgres_password   = "fixture-not-a-real-secret-Aa1"
  redis_auth_token    = "fixture-not-a-real-token-0123456789"
  acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}

run "langsmith_irsa_gets_the_trace_bucket_but_not_bedrock_by_default" {
  command = plan

  # Make the computed bucket ARN known so the policy JSON can be inspected.
  override_resource {
    target          = module.storage.aws_s3_bucket.bucket
    override_during = plan
    values          = { arn = "arn:aws:s3:::plantest-dev-traces-0a1b2c3d" }
  }

  assert {
    condition = (
      aws_iam_role_policy.langsmith_s3[0].role == "${output.cluster_name}-irsa-role" &&
      one(jsondecode(aws_iam_role_policy.langsmith_s3[0].policy).Statement).Effect == "Allow" &&
      toset(one(jsondecode(aws_iam_role_policy.langsmith_s3[0].policy).Statement).Action) == toset([
        "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"
      ]) &&
      toset(one(jsondecode(aws_iam_role_policy.langsmith_s3[0].policy).Statement).Resource) == toset([
        "arn:aws:s3:::plantest-dev-traces-0a1b2c3d", "arn:aws:s3:::plantest-dev-traces-0a1b2c3d/*"
      ])
    )
    error_message = "the pod role must get S3 access scoped to the trace bucket and its objects"
  }
  assert {
    condition     = length(aws_iam_role_policy.langsmith_bedrock) == 0
    error_message = "the pod role must not get Bedrock access by default"
  }
}

run "bedrock_access_attaches_to_the_langsmith_pod_role" {
  command = plan

  variables {
    create_langsmith_irsa_role = true
    enable_bedrock_access      = true
  }

  assert {
    condition = (
      aws_iam_role_policy.langsmith_bedrock[0].role == module.eks.langsmith_irsa_role_name &&
      aws_iam_role_policy.langsmith_s3[0].role == module.eks.langsmith_irsa_role_name &&
      contains(jsondecode(aws_iam_role_policy.langsmith_bedrock[0].policy).Statement[0].Action, "bedrock:InvokeModel")
    )
    error_message = "enabling Bedrock must add model invocation to the same role that reads the trace bucket"
  }
}

run "external_secrets_keeps_ssm_access_without_langsmith_irsa" {
  command = plan

  variables {
    create_langsmith_irsa_role = false
    enable_bedrock_access      = true
    environment                = "test"
  }

  # Only the upstream cluster is stubbed. The EKS wrapper still decides
  # whether to create the app role, and the root builds the ESO trust policy.
  override_module {
    target = module.eks.module.eks
    outputs = {
      cluster_name                       = "plantest-test-eks"
      cluster_version                    = "1.34"
      cluster_endpoint                   = "https://0123456789ABCDEF.gr7.us-east-2.eks.amazonaws.com"
      cluster_certificate_authority_data = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
      oidc_provider                      = "oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
      eks_managed_node_groups            = {}
      node_security_group_id             = "sg-00000000000000001"
    }
  }

  assert {
    condition = (
      output.langsmith_irsa_role_arn == null && module.eks.langsmith_irsa_role_name == null &&
      length(aws_iam_role_policy.langsmith_s3) == 0 && length(aws_iam_role_policy.langsmith_bedrock) == 0
    )
    error_message = "opting out of the LangSmith role must suppress both policies, even with Bedrock enabled"
  }
  assert {
    condition = one(jsondecode(aws_iam_role.eso.assume_role_policy).Statement) == {
      Effect    = "Allow"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Principal = { Federated = module.eks.oidc_provider_arn }
      Condition = {
        StringEquals = {
          "${module.eks.oidc_provider}:sub" = "system:serviceaccount:external-secrets:external-secrets"
          "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com"
        }
      }
    }
    error_message = "only the External Secrets service account should be able to assume the ESO role"
  }
  assert {
    condition = (
      aws_iam_role_policy.eso_ssm.role == "plantest-test-eso" &&
      one(jsondecode(aws_iam_role_policy.eso_ssm.policy).Statement) == {
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
        Resource = "arn:aws:ssm:us-east-2:*:parameter/langsmith/plantest-test/*"
      }
    )
    error_message = "ESO must have read-only Parameter Store access under this installation's regional path"
  }
}
