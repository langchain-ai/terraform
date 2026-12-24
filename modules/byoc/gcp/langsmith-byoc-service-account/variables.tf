variable "project_id" {
  description = "The GCP project that hosts the LangSmith data planes."
  type        = string
}

variable "service_account_id" {
  description = "Account ID of the provisioner service account to create in the project."
  type        = string
  default     = "langsmith-byoc-provisioner"
}

variable "crossplane_service_account" {
  description = "Email of the LangSmith control plane Crossplane service account that impersonates the provisioner. Provided by LangChain."
  type        = string
}

variable "external_id" {
  description = "External ID copied from Settings > Data Planes in the LangSmith UI. The module writes it as the description of the provisioner service account. LangSmith reads it to verify that you own the provisioner."
  type        = string

  validation {
    condition     = length(trimspace(var.external_id)) > 0
    error_message = "external_id must not be empty. Copy it from Settings > Data Planes in the LangSmith UI."
  }

  validation {
    condition     = length(var.external_id) <= 256
    error_message = "external_id must be at most 256 characters, the limit of a service account description."
  }
}

variable "enable_apis" {
  description = "Enable the GCP APIs that data planes use. Disable when the project's APIs are managed elsewhere."
  type        = bool
  default     = true
}

variable "custom_role_id_prefix" {
  description = "Prefix of the custom role IDs the module creates in the project (Provisioner, ProjectIamGranter, ServiceAccountUser, ServiceAccountIamManager, ClusterConnect, Named<kind> roles such as NamedCloudSql and NamedNetworks, and with byo_iam PostgresSetup)."
  type        = string
  default     = "langsmithByoc"

  validation {
    condition     = can(regex("^[a-zA-Z0-9_.]{3,40}$", var.custom_role_id_prefix))
    error_message = "custom_role_id_prefix must be 3 to 40 letters, digits, underscores or periods."
  }
}

variable "byo_iam" {
  description = "Bring your own IAM. The module then creates the data plane service accounts and their project role grants, and the provisioner gets no service account admin and no project IAM writes. Recommended when the project also holds resources that are not LangSmith's: without it, the provisioner can grant itself project-wide Cloud SQL and Secret Manager roles, which get around the name limits. Set it before you create data planes in the project."
  type        = bool
  default     = false
}

variable "deployment_observability" {
  description = "Let LangSmith turn on deployment observability: Monitoring charts and searchable log history for LangGraph deployments, kept in this project. Adds the Cloud Logging API, the provisioner's log bucket and sink permissions, and roles/logging.viewAccessor for the LangSmith app. Set it before LangSmith turns the feature on for a data plane, and keep it until LangSmith turns it off or deletes every such data plane. Not supported with byo_iam."
  type        = bool
  default     = false

  validation {
    condition     = !(var.deployment_observability && var.byo_iam)
    error_message = "deployment_observability is not supported with byo_iam."
  }
}

variable "regional_container_logs" {
  description = "Let LangSmith keep each data plane's container logs in the data plane's region: it routes them to a regional log bucket and excludes them from the project's _Default bucket, which is global. Adds the provisioner's logging.exclusions permissions. Requires deployment_observability. Set it before LangSmith turns the setting on for a data plane, and keep it until LangSmith turns it off or deletes every such data plane."
  type        = bool
  default     = false

  validation {
    condition     = !var.regional_container_logs || var.deployment_observability
    error_message = "regional_container_logs requires deployment_observability."
  }
}

variable "dedicated_deployments" {
  description = "Let LangSmith run dedicated deployments, each with a Cloud SQL instance named lg-<id> that the LangSmith app creates, resizes and deletes in this project. With byo_iam, grants langsmith-workload roles/cloudsql.admin on lg- instances only; without byo_iam, LangSmith makes that grant and this changes nothing. Set it before LangSmith turns the feature on for a data plane."
  type        = bool
  default     = false
}

variable "deployment_builds" {
  description = "Let LangSmith run in-cluster deployment builds. With byo_iam, creates the langsmith-deployment-builds service account. See the README."
  type        = bool
  default     = false
}

variable "scale_to_zero" {
  description = "Let LangSmith run scale-to-zero deployments. With byo_iam, creates the langsmith-cell-operator service account. See the README."
  type        = bool
  default     = false
}

variable "gar_image_mirror_repository" {
  description = "A Google Artifact Registry (GAR) Docker repository that LangSmith copies its images into, so the data plane pulls them from it. GAR only: other registries are not set up through this module. The repository is in project_id unless its own project_id names another project, which requires byo_iam. With byo_iam, creates the langsmith-image-mirror service account with roles/artifactregistry.writer on this repository. See the README."
  type = object({
    project_id    = optional(string)
    location      = string
    repository_id = string
  })
  default = null

  validation {
    condition     = var.gar_image_mirror_repository == null || coalesce(try(var.gar_image_mirror_repository.project_id, null), var.project_id) == var.project_id || var.byo_iam
    error_message = "A repository in another project requires byo_iam."
  }

  validation {
    condition     = var.gar_image_mirror_repository == null || can(regex("^[a-z][a-z0-9-]*[a-z0-9]$", var.gar_image_mirror_repository.location))
    error_message = "location must be an Artifact Registry location, such as us-central1 or us."
  }

  validation {
    condition     = var.gar_image_mirror_repository == null || can(regex("^[a-z][a-z0-9-]{0,61}[a-z0-9]$", var.gar_image_mirror_repository.repository_id))
    error_message = "repository_id must be 2 to 63 lowercase letters, digits and hyphens, starting with a letter and not ending with a hyphen."
  }
}
