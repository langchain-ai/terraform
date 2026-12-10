output "scc_name" {
  description = "Name of the SecurityContextConstraints resource"
  value       = kubernetes_manifest.langsmith_scc.manifest.metadata.name
}
