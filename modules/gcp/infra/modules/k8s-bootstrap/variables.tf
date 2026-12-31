# Variables for K8s Bootstrap Module

variable "project_id" {
  description = "GCP Project ID"
  type        = string
}

# Needed so the kubectl provisioners can fetch credentials for this specific
# cluster rather than relying on the ambient kubeconfig context.
variable "region" {
  description = "Region of the GKE cluster. Used to fetch cluster credentials for the kubectl provisioners."
  type        = string
}

variable "cluster_name" {
  description = "Name of the GKE cluster being bootstrapped. Used to fetch cluster credentials for the kubectl provisioners."
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

#------------------------------------------------------------------------------
# Namespace Configuration
#------------------------------------------------------------------------------
variable "langsmith_namespace" {
  description = "Kubernetes namespace for LangSmith"
  type        = string
  default     = "langsmith"
}

variable "workload_identity_gsa_email" {
  description = "Optional GCP service account email to annotate on the LangSmith Kubernetes service account for Workload Identity."
  type        = string
  default     = ""
}

variable "create_smithdb_cache_storage_class" {
  description = "Create the SmithDB cache StorageClass (Hyperdisk Balanced) for SmithDB network-disk mode."
  type        = bool
  default     = false
}

variable "smithdb_cache_storage_class_name" {
  description = "Name of the SmithDB cache StorageClass. StorageClass is cluster-scoped, so the root adds the resource suffix."
  type        = string
  default     = "smithdb-cache"
}

variable "allow_critical_priority_pods" {
  description = "Create a PriorityClass-scoped ResourceQuota admitting system-node-critical and system-cluster-critical pods into the LangSmith namespace. Required for the chart 0.16 JuiceFS CSI driver used by sandboxes: GKE limits those priority classes to namespaces holding a matching scoped quota, and without one the CSI DaemonSet and controller are rejected at admission. Chart 0.17 has no CSI driver; keep it through the upgrade from chart 0.16. Leave false when sandboxes are disabled."
  type        = bool
  default     = false
}

variable "default_container_requests" {
  description = "Default CPU and memory requests injected by a LimitRange into containers that omit them. An empty map disables the LimitRange. No default limits are imposed."
  type        = map(string)
  default     = {}

  validation {
    condition = (
      length(var.default_container_requests) == 0 ||
      (
        length(var.default_container_requests) == 2 &&
        contains(keys(var.default_container_requests), "cpu") &&
        contains(keys(var.default_container_requests), "memory") &&
        alltrue([for value in values(var.default_container_requests) : trimspace(value) != ""])
      )
    )
    error_message = "default_container_requests must be empty or contain exactly non-empty cpu and memory values."
  }
}

variable "sandbox_host_ingress_cidrs" {
  description = "Node-network CIDRs admitted to LangSmith pods for the host-networked sandbox-host. Used on CALICO, where an ipBlock matches node IPs. On GKE Dataplane V2 an ipBlock does not match node-sourced traffic, so the root leaves this empty and scopes the default-deny (default_deny_excluded_component) instead. Empty disables the policy."
  type        = list(string)
  default     = []
}

variable "default_deny_excluded_component" {
  description = "app.kubernetes.io/component label value to EXCLUDE from the langsmith-default default-deny ingress policy, leaving that one pod reachable while every other pod stays denied. Used on GKE Dataplane V2 to let the host-networked sandbox-host reach platform-backend without dropping namespace isolation (an ipBlock cannot match node-sourced traffic on Cilium). Empty selects all pods (full default-deny)."
  type        = string
  default     = ""
}

#------------------------------------------------------------------------------
# Database Credentials
#------------------------------------------------------------------------------
variable "use_external_postgres" {
  description = "Whether using external PostgreSQL (Cloud SQL). When false, skips PostgreSQL secret creation."
  type        = bool
  default     = true
}

variable "postgres_connection_url" {
  description = "PostgreSQL connection URL (format: postgresql://user:password@host:port/database) - only used when use_external_postgres = true"
  type        = string
  default     = ""
  sensitive   = true
}

#------------------------------------------------------------------------------
# Redis Credentials
#------------------------------------------------------------------------------
variable "use_managed_redis" {
  description = "Whether using managed Redis (Memorystore). When false, skips Redis secret creation."
  type        = bool
  default     = true
}

variable "redis_connection_url" {
  description = "Redis connection URL (format: redis://host:port) - only used when use_managed_redis = true"
  type        = string
  default     = ""
  sensitive   = true
}

#------------------------------------------------------------------------------
# License
#------------------------------------------------------------------------------
variable "langsmith_license_key" {
  description = "LangSmith license key"
  type        = string
  default     = ""
  sensitive   = true
}

#------------------------------------------------------------------------------
# KEDA Configuration
#------------------------------------------------------------------------------
variable "install_keda" {
  description = "Install KEDA for LangSmith Deployment feature (autoscaling agent deployments)"
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# TLS / Certificate Configuration
#------------------------------------------------------------------------------
variable "tls_certificate_source" {
  description = "Source of TLS certificates: 'none' (no TLS), 'letsencrypt' (auto via cert-manager), 'existing' (provide your own)"
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "letsencrypt", "existing"], var.tls_certificate_source)
    error_message = "tls_certificate_source must be one of: none, letsencrypt, existing"
  }
}

variable "install_cert_manager" {
  description = "Install cert-manager for automatic TLS certificate management with Let's Encrypt"
  type        = bool
  default     = false
}

variable "letsencrypt_email" {
  description = "Email for Let's Encrypt certificate notifications (required if tls_certificate_source is 'letsencrypt')"
  type        = string
  default     = ""
}

variable "gateway_name" {
  description = "Name of the Gateway resource for cert-manager HTTP01 challenges (Envoy Gateway)"
  type        = string
  default     = "langsmith-gateway"
}

#------------------------------------------------------------------------------
# Existing TLS Certificate (when tls_certificate_source = "existing")
#------------------------------------------------------------------------------
variable "tls_certificate_crt" {
  description = "TLS certificate (PEM format). Can be base64 encoded or raw PEM content."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_certificate_key" {
  description = "TLS private key (PEM format). Can be base64 encoded or raw PEM content."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_secret_name" {
  description = "Name for the TLS secret in Kubernetes"
  type        = string
  default     = "langsmith-tls"
}

variable "langsmith_domain" {
  description = "Domain name for LangSmith (used for TLS secret annotations)"
  type        = string
  default     = ""
}

#------------------------------------------------------------------------------
# ClickHouse Configuration
#------------------------------------------------------------------------------
variable "clickhouse_source" {
  description = "ClickHouse deployment type: 'in-cluster', 'langsmith-managed', or 'external'"
  type        = string
  default     = "in-cluster"
}

variable "clickhouse_host" {
  description = "ClickHouse host (for external/managed)"
  type        = string
  default     = ""
}

variable "clickhouse_port" {
  description = "ClickHouse native port"
  type        = number
  default     = 9440
}

variable "clickhouse_http_port" {
  description = "ClickHouse HTTP port"
  type        = number
  default     = 8443
}

variable "clickhouse_user" {
  description = "ClickHouse username"
  type        = string
  default     = "default"
}

variable "clickhouse_password" {
  description = "ClickHouse password"
  type        = string
  default     = ""
  sensitive   = true
}

variable "clickhouse_database" {
  description = "ClickHouse database name"
  type        = string
  default     = "default"
}

variable "clickhouse_tls" {
  description = "Enable TLS for ClickHouse"
  type        = bool
  default     = true
}

variable "clickhouse_ca_cert" {
  description = "ClickHouse CA certificate (PEM)"
  type        = string
  default     = ""
  sensitive   = true
}

#------------------------------------------------------------------------------
# Labels
#------------------------------------------------------------------------------
variable "labels" {
  description = "Labels to apply to resources"
  type        = map(string)
  default     = {}
}

#------------------------------------------------------------------------------
# Add-on Mirrors
#------------------------------------------------------------------------------
variable "keda_mirror" {
  description = "Registry and chart repository that KEDA is pulled from. An empty image_registry pulls from the project's own."
  type = object({
    image_registry            = optional(string, "")
    image_pull_secret_name    = optional(string, "")
    chart_repository          = optional(string, "https://kedacore.github.io/charts")
    chart_repository_username = optional(string, "")
  })
  default = {}
}

variable "keda_chart_repository_password" {
  description = "Password for keda_mirror.chart_repository_username"
  type        = string
  default     = ""
  sensitive   = true
}

variable "cert_manager_mirror" {
  description = "Registry and chart repository that cert-manager is pulled from. An empty image_registry pulls from the project's own."
  type = object({
    image_registry            = optional(string, "")
    image_pull_secret_name    = optional(string, "")
    chart_repository          = optional(string, "https://charts.jetstack.io")
    chart_repository_username = optional(string, "")
  })
  default = {}
}

variable "cert_manager_chart_repository_password" {
  description = "Password for cert_manager_mirror.chart_repository_username"
  type        = string
  default     = ""
  sensitive   = true
}
