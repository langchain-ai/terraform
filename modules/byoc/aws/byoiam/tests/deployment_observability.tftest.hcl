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
    condition = alltrue([
      !contains(keys(aws_iam_role.this), "deployment-logs-shipper-iam-role"),
      !contains(keys(aws_iam_role.this), "deployment-metrics-collector-iam-role"),
      !strcontains(aws_iam_role_policy.this["workload-iam-role"].policy, "smith-deployment-logs"),
      !strcontains(aws_iam_role_policy.this["workload-iam-role"].policy, "aps:"),
    ])
    error_message = "Without deployment_observability, there are no shipper roles and no read grant."
  }
}

run "deployment_observability" {
  command = plan

  variables {
    deployment_observability = true
  }

  assert {
    condition     = aws_iam_role.this["deployment-logs-shipper-iam-role"].name == "byoc-logs-smith-workload-iam-role" && aws_iam_role.this["deployment-metrics-collector-iam-role"].name == "byoc-metrics-smith-workload-iam-role"
    error_message = "The shipper roles keep the names LangSmith observes."
  }

  assert {
    condition = [for key in ["deployment-logs-shipper-iam-role", "deployment-metrics-collector-iam-role"] : jsondecode(aws_iam_role.this[key].assume_role_policy).Statement[0].Condition] == [for service_account in ["fluent-bit", "otel-collector"] : {
      StringEquals = { "aws:RequestTag/kubernetes-namespace" = "observability" }
      StringLike = {
        "aws:RequestTag/eks-cluster-arn"            = ["arn:aws:eks:us-east-1:123456789012:cluster/*-smith-eks", "arn:aws:eks:us-west-2:123456789012:cluster/*-smith-eks"]
        "aws:RequestTag/kubernetes-service-account" = [service_account]
      }
    }]
    error_message = "Only EKS Pod Identity for observability/fluent-bit and observability/otel-collector may assume the shipper roles."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.this["deployment-logs-shipper-iam-role"].policy).Statement[0].Resource == [
      "arn:aws:logs:us-east-1:123456789012:log-group:*-smith-deployment-logs",
      "arn:aws:logs:us-east-1:123456789012:log-group:*-smith-deployment-logs:*",
      "arn:aws:logs:us-west-2:123456789012:log-group:*-smith-deployment-logs",
      "arn:aws:logs:us-west-2:123456789012:log-group:*-smith-deployment-logs:*",
    ]
    error_message = "Fluent Bit writes to the deployment log groups only."
  }

  assert {
    condition = alltrue([for statement in concat(
      jsondecode(aws_iam_role_policy.this["deployment-metrics-collector-iam-role"].policy).Statement,
      [for statement in jsondecode(aws_iam_role_policy.this["workload-iam-role"].policy).Statement : statement if statement.Sid == "QueryDeploymentMetrics"],
    ) : statement.Condition == { StringEquals = { "aws:ResourceTag/managed_by" = "langsmith" } }])
    error_message = "Metrics writes and queries are limited to workspaces tagged managed_by=langsmith."
  }

  assert {
    condition     = length([for statement in jsondecode(aws_iam_role_policy.this["workload-iam-role"].policy).Statement : statement if contains(["ReadDeploymentLogs", "QueryDeploymentMetrics"], statement.Sid)]) == 2
    error_message = "The workload role reads the deployment logs and metrics."
  }
}
