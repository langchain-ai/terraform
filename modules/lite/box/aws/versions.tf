#------------------------------------------------------------------------------
# Terraform and the AWS provider, for this root alone: the install's Terraform (infra/) has no provider
# that signs in anywhere.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.33.0, < 7.0.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # Holds the host key's private half: a secret, kept beside the install's own state (OPERATE.md,
  # Keeping its data).
  backend "local" {
    path = "terraform.tfstate"
  }
}

provider "aws" {
  region = var.request.region

  default_tags {
    tags = merge(var.request.tags, { "langsmith-lite" = var.request.name })
  }
}
