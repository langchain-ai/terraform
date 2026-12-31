# Outputs for K8s Bootstrap Module

output "namespace" {
  description = "LangSmith namespace"
  value       = kubernetes_namespace.langsmith.metadata[0].name
}

output "service_account_name" {
  description = "Kubernetes service account name"
  value       = kubernetes_service_account.langsmith.metadata[0].name
}

output "postgres_secret_name" {
  description = "PostgreSQL credentials secret name (null if using in-cluster PostgreSQL)"
  value       = var.use_external_postgres ? kubernetes_secret.postgres_credentials[0].metadata[0].name : null
}

output "redis_secret_name" {
  description = "Redis credentials secret name (null if using in-cluster Redis)"
  value       = var.use_managed_redis ? kubernetes_secret.redis_credentials[0].metadata[0].name : null
}

output "use_managed_redis" {
  description = "Whether using managed Redis (Memorystore)"
  value       = var.use_managed_redis
}

output "keda_installed" {
  description = "Whether KEDA is installed (required for LangSmith Deployment)"
  value       = var.install_keda
}

output "keda_namespace" {
  description = "Namespace where KEDA is installed"
  value       = var.install_keda ? "keda" : null
}

output "keda_postgres_ingress" {
  description = "Target namespace, components left unselected and every ingress rule of the NetworkPolicy that admits KEDA to the PostgreSQL pods, or null when KEDA is not installed"
  value = one([
    for p in kubernetes_network_policy.langsmith_allow_keda_postgres : {
      target   = p.metadata[0].namespace
      excludes = flatten([for e in p.spec[0].pod_selector[0].match_expressions : [for v in e.values : "${e.key} ${e.operator} ${v}"]])
      rules = [
        for r in p.spec[0].ingress : {
          from  = [for f in r.from : try(f.namespace_selector[0].match_labels["kubernetes.io/metadata.name"], "any")]
          ports = [for port in r.ports : "${port.protocol}/${port.port}"]
        }
      ]
    }
  ])
}

output "cert_manager_installed" {
  description = "Whether cert-manager is installed for TLS"
  value       = var.install_cert_manager
}

output "cert_manager_namespace" {
  description = "Namespace where cert-manager is installed"
  value       = var.install_cert_manager ? "cert-manager" : null
}

output "letsencrypt_issuer_name" {
  description = "Name of the Let's Encrypt ClusterIssuer"
  value       = var.install_cert_manager && var.letsencrypt_email != "" ? "letsencrypt-prod" : null
}

output "tls_certificate_source" {
  description = "TLS certificate source: none, letsencrypt, or existing"
  value       = var.tls_certificate_source
}

output "tls_secret_name" {
  description = "Name of the TLS secret in Kubernetes"
  value       = var.tls_certificate_source == "existing" ? var.tls_secret_name : (var.tls_certificate_source == "letsencrypt" ? var.tls_secret_name : null)
}

output "tls_configured" {
  description = "Whether TLS is configured"
  value       = var.tls_certificate_source != "none"
}

#------------------------------------------------------------------------------
# ClickHouse Outputs
#------------------------------------------------------------------------------
output "clickhouse_source" {
  description = "ClickHouse deployment type"
  value       = var.clickhouse_source
}

output "clickhouse_secret_name" {
  description = "ClickHouse credentials secret name (null if in-cluster)"
  value       = var.clickhouse_source != "in-cluster" && var.clickhouse_host != "" ? "langsmith-clickhouse-credentials" : null
}

output "clickhouse_ca_secret_name" {
  description = "ClickHouse CA certificate secret name (null if not configured)"
  value       = var.clickhouse_source != "in-cluster" && nonsensitive(var.clickhouse_ca_cert != "") ? "langsmith-clickhouse-ca" : null
}

output "uses_external_clickhouse" {
  description = "Whether using external ClickHouse (managed or self-hosted)"
  value       = var.clickhouse_source != "in-cluster"
}

output "smithdb_cache_storage_class_name" {
  description = "Name of the SmithDB cache StorageClass, or null when it is not created"
  value       = var.create_smithdb_cache_storage_class ? kubernetes_storage_class_v1.smithdb_cache[0].metadata[0].name : null
}

output "resource_quota_names" {
  description = "Names of the ResourceQuotas in the LangSmith namespace"
  value       = kubernetes_resource_quota_v1.langsmith_critical_pods[*].metadata[0].name
}

output "addon_images" {
  description = "Images that KEDA and cert-manager pull, by add-on. Empty for an add-on that is not installed."
  value = {
    keda = [for image in var.install_keda ? values(local.keda_images) : [] :
      "${coalesce(var.keda_mirror.image_registry, "ghcr.io")}/${image}:${local.keda_version}"
    ]
    cert_manager = [for image in var.install_cert_manager ? values(local.cert_manager_images) : [] :
      "${coalesce(var.cert_manager_mirror.image_registry, "quay.io")}/${image}:${local.cert_manager_version}"
    ]
  }
}
