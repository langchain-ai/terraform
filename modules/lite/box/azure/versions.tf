#------------------------------------------------------------------------------
# Terraform and azurerm, for this root alone. azurerm signs in when it is configured, even with nothing
# to make (checked 2026-11-30), which is why the machine is a Terraform of its own: the install's
# (infra/) plans with no cloud login.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.40"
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

# The subscription is az login's, or ARM_SUBSCRIPTION_ID's.
provider "azurerm" {
  # The administrator registers the resource providers once (OPERATE.md, Permissions): registering them here
  # took rights at the subscription that an operator held to one resource group does not have.
  resource_provider_registrations = "none"
  features {
    # Azure Backup writes the data disk's snapshots into the install's resource group, outside this
    # state: make down, after the install's name is typed, removes them with it.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}
