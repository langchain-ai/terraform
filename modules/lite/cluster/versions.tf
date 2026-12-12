#------------------------------------------------------------------------------
# Terraform for a cluster. It reaches the cluster through a kubeconfig file and no cloud API: a cluster
# Lite makes is cluster/<cloud>'s own Terraform, applied first (main.tf says why), and one of your own is
# yours.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.37.1, < 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.16"
    }
  }

  # Holds every tenant's generated credentials: a secret, kept out of git, backed up beside .secrets.env.
  backend "local" {
    path = "terraform.tfstate"
  }
}

provider "kubernetes" {
  config_path    = var.kubeconfig
  config_context = var.kube_context
}

provider "helm" {
  kubernetes {
    config_path    = var.kubeconfig
    config_context = var.kube_context
  }
}
