#------------------------------------------------------------------------------
# Terraform and the Google provider, for this root alone: the install's Terraform (../) has no provider
# that signs in anywhere.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.11.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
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

# The project is the request's: the google provider reads no gcloud configuration, so it is said, never
# guessed from whichever project is current. tags become labels, which Google allows lowercase only.
provider "google" {
  project = var.request.project
  region  = var.request.region

  default_labels = merge(var.request.tags, { "langsmith-lite" = var.request.name })
}
