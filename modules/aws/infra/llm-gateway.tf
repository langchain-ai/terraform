# LLM Gateway Bedrock IRSA role (enable_llm_gateway and enable_bedrock_access).
# The role is dedicated rather than the shared LangSmith role because the shared role trusts every service account in the namespace.
# Scoping the trust policy to the gateway's own service account keeps Bedrock Mantle and short-term API key permissions off unrelated pods.
# init-values.sh writes llm_gateway_irsa_role_arn onto agentGateway.serviceAccount when both flags are true.

locals {
  # The chart's fullname is the release name when it contains "langsmith", and "<release>-langsmith" otherwise.
  # agentGateway's service account is <fullname>-agent-gateway, cut to 63 characters with any trailing "-" removed.
  llm_gateway_release_fullname = trimsuffix(substr(strcontains(var.langsmith_release_name, "langsmith") ? var.langsmith_release_name : "${var.langsmith_release_name}-langsmith", 0, 63), "-")
  llm_gateway_service_account  = trimsuffix(substr("${local.llm_gateway_release_fullname}-agent-gateway", 0, 63), "-")

  # The LLM Gateway turns this role's credentials into short-term Bedrock API keys and calls Bedrock Runtime and Bedrock Mantle with them.
  # See https://docs.langchain.com/langsmith/llm-gateway-provider-authentication#use-an-iam-role
  llm_gateway_bedrock_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # Neither action supports a narrower resource.
      {
        Sid    = "BedrockApiKeys"
        Effect = "Allow"
        Action = [
          "bedrock:CallWithBearerToken",
          "bedrock-mantle:CallWithBearerToken",
        ]
        Resource = "*"
      },
      # The docs grant bedrock-mantle:*, which includes managing Mantle projects.
      # These are only the read, inference, and token-counting actions needed by the gateway.
      {
        Sid    = "BedrockMantleInference"
        Effect = "Allow"
        Action = [
          "bedrock-mantle:Get*",
          "bedrock-mantle:List*",
          "bedrock-mantle:CreateInference",
          "bedrock-mantle:CountTokens",
        ]
        Resource = "arn:aws:bedrock-mantle:*:${data.aws_caller_identity.current.account_id}:project/*"
      },
      # The Responses API on Bedrock Runtime also checks InvokeModel on the account's default project.
      {
        Sid    = "BedrockRuntimeResponses"
        Effect = "Allow"
        Action = [
          "bedrock:InvokeModel",
          "bedrock:InvokeModelWithResponseStream",
        ]
        Resource = "arn:aws:bedrock:*:${data.aws_caller_identity.current.account_id}:project/*"
      }
    ]
  })
}

resource "aws_iam_role" "llm_gateway" {
  count = var.enable_llm_gateway && var.enable_bedrock_access ? 1 : 0

  name = "${local.base_name}-llm-gateway-irsa"
  tags = local.common_tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = module.eks.oidc_provider_arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${module.eks.oidc_provider}:sub" = "system:serviceaccount:${var.langsmith_namespace}:${local.llm_gateway_service_account}"
          "${module.eks.oidc_provider}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "llm_gateway_bedrock_invoke" {
  count = var.enable_llm_gateway && var.enable_bedrock_access ? 1 : 0

  name   = "langsmith-bedrock-access"
  role   = aws_iam_role.llm_gateway[0].name
  policy = local.langsmith_bedrock_policy
}

resource "aws_iam_role_policy" "llm_gateway_bedrock" {
  count = var.enable_llm_gateway && var.enable_bedrock_access ? 1 : 0

  name   = "langsmith-llm-gateway-bedrock-access"
  role   = aws_iam_role.llm_gateway[0].name
  policy = local.llm_gateway_bedrock_policy
}

# The gateway opens PostgreSQL at startup, so it needs rds-db:connect when IAM database authentication is enabled.
resource "aws_iam_role_policy_attachment" "llm_gateway_rds_iam_auth" {
  count = var.enable_llm_gateway && var.enable_bedrock_access && var.postgres_source == "external" && var.postgres_iam_database_authentication_enabled && var.postgres_iam_database_user != null ? 1 : 0

  role       = aws_iam_role.llm_gateway[0].name
  policy_arn = module.postgres[0].rds_iam_auth_policy_arn
}
