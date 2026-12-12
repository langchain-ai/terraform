#------------------------------------------------------------------------------
# Terraform and the Google provider, for this root alone: the cluster root (../) installs Lite onto the
# cluster this one makes and holds no cloud provider of its own.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 7.0"
    }
  }

  # Holds the cluster's identity and its state: a secret, kept beside the install's own state.
  backend "local" {
    path = "terraform.tfstate"
  }
}

# The project is the request's: the google provider reads no gcloud configuration, so it is said, never
# guessed from whichever project is current.
provider "google" {
  project = var.request.project
  region  = var.request.region

  default_labels = { "langsmith-lite" = var.request.name }
}
