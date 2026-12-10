output "langsmith_namespace" {
  value       = kubernetes_namespace_v1.langsmith.metadata[0].name
  description = "Namespace LangSmith's Helm release should install into."
}

output "datastore_namespaces" {
  value       = { for ns, res in kubernetes_namespace_v1.datastore : ns => res.metadata[0].name }
  description = "Map of datastore name -> namespace, for the Helm releases that come next (ClickHouse/Postgres/Redis/MinIO)."
}
