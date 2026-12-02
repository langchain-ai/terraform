# What the cluster root reads after make up: where the cluster is, and which pool is each tenant's.
output "cluster" {
  value = {
    name            = azurerm_kubernetes_cluster.this.name
    resource_group  = azurerm_resource_group.this.name
    endpoint        = "https://${azurerm_kubernetes_cluster.this.fqdn}:443"
    csi_provisioner = "disk.csi.azure.com"
    tenant_pools    = { for t, p in azurerm_kubernetes_cluster_node_pool.tenant : t => p.name }
  }
  description = "The cluster as the cluster root reaches it, and the node pool of each tenant that has one."
}

output "kubeconfig" {
  value       = azurerm_kubernetes_cluster.this.kube_config_raw
  sensitive   = true
  description = "The static local-account kubeconfig, written to a file for the cluster root's Kubernetes and Helm providers."
}
