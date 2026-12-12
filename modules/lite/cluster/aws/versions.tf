#------------------------------------------------------------------------------
# Terraform and the AWS provider, for this root alone: the cluster root (../) installs Lite onto the
# cluster this one makes and holds no cloud provider of its own.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # box/aws's floor. terraform-aws-modules/eks 21.24.0 asks for >= 6.28, so the stricter one holds.
      version = ">= 6.33.0, < 7.0.0"
    }
  }

  # Holds the cluster's identity and its state: a secret, kept beside the install's own state.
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
