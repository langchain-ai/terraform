# Plan tests with a mocked provider: no credentials and no state. Run with
# terraform init -backend=false && terraform test in the module directory.

mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }
}

variables {
  regions = ["us-east-1", "us-west-2"]
}

run "default" {
  command = plan

  assert {
    condition     = !contains(keys(aws_iam_role.this), "image-mirror-role") && !contains(keys(aws_iam_role_policy.this), "image-mirror-role")
    error_message = "Without ecr_image_mirror_repository_prefix, there is no image mirror role."
  }
}

run "image_mirror" {
  command = plan

  variables {
    ecr_image_mirror_repository_prefix = "team/langsmith"
  }

  assert {
    condition     = aws_iam_role.this["image-mirror-role"].name == "byoc-smith-image-mirror-role" && aws_iam_role.this["image-mirror-role"].tags["langsmith-byoc-role"] == "true"
    error_message = "The image mirror role keeps the name LangSmith observes and the tag LangSmith's ECR admits for pulls."
  }

  assert {
    condition = jsondecode(aws_iam_role.this["image-mirror-role"].assume_role_policy).Statement == [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Condition = {
        StringEquals = { "aws:RequestTag/kubernetes-namespace" = "langsmith-image-mirror" }
        StringLike = {
          "aws:RequestTag/eks-cluster-arn"            = ["arn:aws:eks:us-east-1:123456789012:cluster/*-smith-eks", "arn:aws:eks:us-west-2:123456789012:cluster/*-smith-eks"]
          "aws:RequestTag/kubernetes-service-account" = ["langsmith-image-mirror"]
        }
      }
    }]
    error_message = "Only EKS Pod Identity for langsmith-image-mirror/langsmith-image-mirror may assume the image mirror role."
  }

  assert {
    condition = { for statement in jsondecode(aws_iam_role_policy.this["image-mirror-role"].policy).Statement : statement.Sid => statement.Resource } == {
      ECRAuthentication  = ["*"]
      PushMirroredImages = ["arn:aws:ecr:us-east-1:123456789012:repository/team/langsmith/*", "arn:aws:ecr:us-west-2:123456789012:repository/team/langsmith/*"]
      PullLangSmithImages = [
        "arn:aws:ecr:us-east-1:808407022534:repository/byoc-*",
        "arn:aws:ecr:us-west-2:808407022534:repository/byoc-*"
      ]
    }
    error_message = "The image mirror role may push to the prefix's repositories and pull LangSmith's images, in each region only."
  }
}

run "invalid_prefix" {
  command = plan

  variables {
    ecr_image_mirror_repository_prefix = "langsmith/"
  }

  expect_failures = [var.ecr_image_mirror_repository_prefix]
}
