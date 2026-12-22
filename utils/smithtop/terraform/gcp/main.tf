# A read-only service account for langsmith-dash, with the minimum roles, that
# the listed identities may impersonate.

terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0"
    }
  }
}

variable "project" {
  description = "Project that holds the GKE cluster (and its Cloud SQL / Memorystore, if any)."
  type        = string
}

variable "name" {
  description = "Service account ID."
  type        = string
  default     = "langsmith-dash-reader"
}

variable "impersonators" {
  description = "Members allowed to act as the account, e.g. [\"user:me@example.com\"]."
  type        = list(string)
}

variable "match_managed_datastores" {
  description = "Also grant cloudsql.viewer and redis.viewer, used only to match a datastore host IP to its instance."
  type        = bool
  default     = false
}

variable "read_logs" {
  description = "Also grant logging.viewer, so the dashboard can show what each pod is doing. It reads every log in the project, not just the cluster's."
  type        = bool
  default     = true
}

provider "google" {
  project = var.project
}

resource "google_service_account" "reader" {
  account_id   = var.name
  display_name = "langsmith-dash read-only"
}

locals {
  roles = concat(
    ["roles/container.viewer", "roles/monitoring.viewer"],
    var.match_managed_datastores ? ["roles/cloudsql.viewer", "roles/redis.viewer"] : [],
    var.read_logs ? ["roles/logging.viewer"] : [],
  )
}

resource "google_project_iam_member" "reader" {
  for_each = toset(local.roles)
  project  = var.project
  role     = each.value
  member   = google_service_account.reader.member
}

resource "google_service_account_iam_member" "impersonate" {
  for_each           = toset(var.impersonators)
  service_account_id = google_service_account.reader.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = each.value
}

output "service_account" {
  description = "Pass this as --sa."
  value       = google_service_account.reader.email
}
