#------------------------------------------------------------------------------
# Terraform and azurerm, for this root alone. azurerm signs in when it is configured, even with nothing
# to make (checked 2026-11-30), so the cluster is a Terraform of its own, like box/azure.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.40"
    }
  }

  # The kubeconfig output is a credential held in state, kept beside the install's own.
  backend "local" {
    path = "terraform.tfstate"
  }
}

# The subscription is az login's, or ARM_SUBSCRIPTION_ID's.
provider "azurerm" {
  # The administrator registers the resource providers once (OPERATE.md, Permissions): registering them here
  # took rights at the subscription that an operator held to one resource group does not have.
  resource_provider_registrations = "none"
  features {
    # The cluster's node resource group is made by AKS, outside this state; removing the cluster removes
    # it, and make down removes this group after the name is typed.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}
