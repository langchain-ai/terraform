#------------------------------------------------------------------------------
# Terraform and providers. Lite talks to no cloud and no cluster: a provider's machine is hosts/<cloud>'s
# own Terraform, and the box installs itself from the bundle, so there is no aws, azurerm, kubernetes or
# helm provider here, and modules/lite-cluster can call this module once a tenant.

terraform {
  required_version = ">= 1.11.0"

  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}
