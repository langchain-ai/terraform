# OCP k8s-bootstrap — same role as azure/infra/modules/k8s-bootstrap (namespaces,
# quotas, network policies, secrets, cert-manager on top of an already-running
# cluster), adapted to a kubeconfig file instead of AKS's live kube_config attributes,
# and to per-datastore namespaces (postgres/redis/minio) instead of Azure PaaS.
# The `clickhouse` namespace and its Altinity operator install were removed
# outright 2026-12-10 — ClickHouse is permanently off in favor of SmithDB, see
# ARCHITECTURE.md §4/§5c and SESSION_LOG.md.

variable "kubeconfig_path" {
  type        = string
  description = "Path to the SNO cluster's kubeconfig (module.k8s_cluster.kubeconfig_path)."
}

variable "kube_context" {
  type        = string
  description = "Context name within the kubeconfig. Empty string uses the current-context."
  default     = ""
}

variable "langsmith_namespace" {
  type        = string
  description = "Namespace for LangSmith application workloads."
  default     = "langsmith"
}

variable "datastore_namespaces" {
  type        = list(string)
  description = "One namespace per externalized datastore, each its own Helm release lifecycle (see ../../../ARCHITECTURE.md). `clickhouse` removed 2026-12-10 — see this file's header comment."
  default     = ["postgres", "redis", "minio"]
}

# Scaled for a single nested-virt guest, not production — see langsmith-node-and-service-breakdown
# pattern in the PS knowledge base for how these numbers would grow on real hardware.
variable "datastore_quota" {
  type = object({
    requests_cpu    = string
    requests_memory = string
    limits_cpu      = string
    limits_memory   = string
    pods            = string
  })
  description = "ResourceQuota applied to every namespace in datastore_namespaces. Originally sized for ClickHouse's 3 CHI + 3 Keeper pods as the tightest fit of the four; ClickHouse itself is gone (2026-12-10) but these numbers are left as-is — postgres/redis/minio just get slack headroom, and there's no cost to leaving the quota generous on an idle namespace."
  default = {
    requests_cpu    = "6"
    requests_memory = "12Gi"
    limits_cpu      = "12"
    limits_memory   = "24Gi"
    pods            = "20"
  }
}

variable "langsmith_quota" {
  type = object({
    requests_cpu    = string
    requests_memory = string
    limits_cpu      = string
    limits_memory   = string
    pods            = string
  })
  description = "ResourceQuota applied to the langsmith namespace."
  default = {
    requests_cpu    = "8"
    requests_memory = "16Gi"
    limits_cpu      = "16"
    limits_memory   = "32Gi"
    pods            = "40"
  }
}

variable "cert_manager_version" {
  type        = string
  description = "cert-manager Helm chart version."
  default     = "v1.14.4"
}

variable "tls_certificate_source" {
  type        = string
  description = "'letsencrypt' installs cert-manager and expects helm/scripts to apply the HTTP-01 ClusterIssuer post-apply (same reason azure's k8s-bootstrap does this via script, not Terraform — kubernetes_manifest needs the cert-manager CRDs to already exist at plan time). 'none' skips cert-manager entirely."
  default     = "letsencrypt"

  validation {
    condition     = contains(["letsencrypt", "none"], var.tls_certificate_source)
    error_message = "tls_certificate_source must be 'letsencrypt' or 'none'."
  }
}
