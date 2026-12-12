variable "name" {
  description = "Name prefix for the endpoint address, forwarding rule, and DNS zone."
  type        = string
  default     = "langsmith-byoc-migration"

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,38}[a-z0-9])?$", var.name))
    error_message = "name must be 1-40 lowercase letters, digits, or hyphens, start with a letter, and not end with a hyphen."
  }
}

variable "project_id" {
  description = "Project of the self-hosted LangSmith VPC. The Private Service Connect endpoint and the DNS zone are created here."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "project_id must be a GCP project ID."
  }
}

variable "network" {
  description = "Self link or ID of the self-hosted LangSmith VPC network."
  type        = string
}

variable "subnetwork" {
  description = "Self link or ID of the subnet the endpoint takes its internal IP from. It must be in the data plane's region."
  type        = string

  validation {
    condition     = can(regex("projects/[^/]+/regions/[^/]+/subnetworks/[^/]+$", var.subnetwork))
    error_message = "subnetwork must be a subnet self link or ID (projects/<project>/regions/<region>/subnetworks/<name>)."
  }
}

variable "allow_global_access" {
  description = "Let clients in other regions of the self-hosted VPC reach the endpoint. Leave false when the self-hosted cluster runs in the data plane's region."
  type        = bool
  default     = false
}

variable "metastore_psc_service_attachment" {
  description = "Private Service Connect service attachment of the data plane SmithDB metastore, provided by LangChain team."
  type        = string

  validation {
    condition     = can(regex("^projects/[^/]+/regions/[a-z]+-[a-z]+[0-9]+/serviceAttachments/[^/]+$", var.metastore_psc_service_attachment))
    error_message = "metastore_psc_service_attachment must be projects/<project>/regions/<region>/serviceAttachments/<name>."
  }
}

variable "metastore_dns_name" {
  description = "DNS name of the data plane SmithDB metastore, provided by LangChain team. The Cloud SQL Auth Proxy connects to it."
  type        = string

  validation {
    condition     = can(regex("^([a-z0-9-]+\\.)+sql\\.goog\\.$", var.metastore_dns_name))
    error_message = "metastore_dns_name must be a fully qualified sql.goog name ending in a dot."
  }
}

variable "metastore_connection_name" {
  description = "Instance connection name (project:region:instance) of the data plane SmithDB metastore, provided by LangChain team. Required with writer_service_accounts."
  type        = string
  default     = null

  validation {
    condition     = var.metastore_connection_name == null || can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]:[a-z]+-[a-z]+[0-9]+:[a-z][a-z0-9-]*$", var.metastore_connection_name))
    error_message = "metastore_connection_name must be project:region:instance."
  }
}

variable "writer_service_accounts" {
  description = "BYOIAM data planes only. Self-hosted service accounts that write to the data plane during the migration. Each gets roles/cloudsql.client and roles/cloudsql.instanceUser on the metastore instance only. Without BYOIAM, LangSmith makes these grants; leave this empty."
  type        = set(string)
  default     = []

  validation {
    condition     = alltrue([for sa in var.writer_service_accounts : can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z][a-z0-9-]{4,28}[a-z0-9]\\.iam\\.gserviceaccount\\.com$", sa))])
    error_message = "Every writer_service_accounts entry must be a user-managed service account email."
  }

  validation {
    condition     = length(var.writer_service_accounts) <= 5
    error_message = "A data plane accepts at most 5 migration writers."
  }

  validation {
    condition     = length(var.writer_service_accounts) == 0 || var.metastore_connection_name != null
    error_message = "writer_service_accounts needs metastore_connection_name."
  }
}

variable "source_blob_bucket" {
  description = "Self-hosted blob bucket that holds run attachments. When set, data_plane_workload_service_account gets roles/storage.objectViewer on it so the data plane can copy the attachments."
  type        = string
  default     = null

  validation {
    condition     = var.source_blob_bucket == null || can(regex("^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$", var.source_blob_bucket))
    error_message = "source_blob_bucket must be a bucket name, without gs://."
  }

  validation {
    condition     = var.source_blob_bucket == null || var.data_plane_workload_service_account != null
    error_message = "source_blob_bucket needs data_plane_workload_service_account."
  }
}

variable "data_plane_workload_service_account" {
  description = "Workload service account of the data plane, provided by LangChain team. Required with source_blob_bucket."
  type        = string
  default     = null

  validation {
    condition     = var.data_plane_workload_service_account == null || can(regex("^[^@]+@[a-z][a-z0-9-]{4,28}[a-z0-9]\\.iam\\.gserviceaccount\\.com$", var.data_plane_workload_service_account))
    error_message = "data_plane_workload_service_account must be a service account email."
  }
}

variable "labels" {
  description = "Labels applied to every resource this module creates that supports them."
  type        = map(string)
  default     = {}
}
