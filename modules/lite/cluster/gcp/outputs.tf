# What the cluster root reads after make up: where the cluster is, and which pool is each tenant's.
output "cluster" {
  value = {
    name            = google_container_cluster.this.name
    endpoint        = "https://${google_container_cluster.this.endpoint}"
    csi_provisioner = "pd.csi.storage.gke.io"
    tenant_pools    = { for t, p in google_container_node_pool.tenant : t => p.name }
  }
  description = "The cluster as the cluster root reaches it, the CSI provisioner its volumes come from, and the node pool of each tenant that has one."
}

# master_auth is filled by GKE when the cluster is made: empty only in a plan before it exists.
output "kubeconfig" {
  value = yamlencode({
    apiVersion      = "v1"
    kind            = "Config"
    current-context = google_container_cluster.this.name
    clusters = [{
      name    = google_container_cluster.this.name
      cluster = { server = "https://${google_container_cluster.this.endpoint}", "certificate-authority-data" = try(google_container_cluster.this.master_auth[0].cluster_ca_certificate, "") }
    }]
    contexts = [{ name = google_container_cluster.this.name, context = { cluster = google_container_cluster.this.name, user = google_container_cluster.this.name } }]
    users = [{
      name = google_container_cluster.this.name
      user = {
        exec = {
          apiVersion         = "client.authentication.k8s.io/v1beta1"
          command            = "gke-gcloud-auth-plugin"
          provideClusterInfo = true
          interactiveMode    = "Never"
        }
      }
    }]
  })
  sensitive   = true
  description = "A kubeconfig that signs in with gke-gcloud-auth-plugin (gcloud's credentials), for the cluster root's kubernetes and helm providers to read from a file."
}

output "zone" {
  value       = local.zone
  description = "The zone every node, and so every tenant's disk, is in."
}
