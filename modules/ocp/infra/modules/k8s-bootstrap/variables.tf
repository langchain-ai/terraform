# OCP k8s-bootstrap — same role as azure/infra/modules/k8s-bootstrap (namespaces,
# quotas, network policies, secrets, cert-manager on top of an already-running
# cluster), adapted to a kubeconfig file instead of AKS's live kube_config attributes,
# and to per-datastore namespaces (clickhouse/postgres/redis/minio) instead of Azure PaaS.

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
  description = "One namespace per externalized datastore, each its own Helm release lifecycle (see ../../../ARCHITECTURE.md)."
  default     = ["clickhouse", "postgres", "redis", "minio"]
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
  description = "ResourceQuota applied to every namespace in datastore_namespaces. ClickHouse (3 CHI + 3 Keeper pods) is the tightest fit of the four, so this is sized for it — postgres/redis/minio just get slack headroom."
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

variable "altinity_operator_version" {
  type        = string
  description = "Altinity ClickHouse Operator Helm chart version (from https://helm.altinity.com)."
  default     = "0.26.3"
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
