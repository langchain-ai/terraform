# What the cluster root reads to install Lite: the cluster's name, endpoint and tenant node groups.
output "cluster" {
  value = {
    name            = module.eks.cluster_name
    endpoint        = module.eks.cluster_endpoint
    csi_provisioner = "ebs.csi.aws.com"
    tenant_pools    = { for tenant, _ in local.tenant_pools : tenant => local.node_groups["tenant-${tenant}"].name }
  }
  description = "The cluster as the install reaches it: its name and endpoint, the CSI provisioner its volumes come from, and each tenant's node group."
}

output "kubeconfig" {
  value = yamlencode({
    apiVersion      = "v1"
    kind            = "Config"
    current-context = module.eks.cluster_name
    clusters        = [{ name = module.eks.cluster_name, cluster = { server = module.eks.cluster_endpoint, "certificate-authority-data" = module.eks.cluster_certificate_authority_data } }]
    contexts        = [{ name = module.eks.cluster_name, context = { cluster = module.eks.cluster_name, user = module.eks.cluster_name } }]
    users = [{
      name = module.eks.cluster_name
      user = {
        exec = {
          apiVersion      = "client.authentication.k8s.io/v1beta1"
          command         = "aws"
          args            = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.request.region]
          interactiveMode = "Never"
        }
      }
    }]
  })
  sensitive   = true
  description = "A kubeconfig that signs in with aws eks get-token, for the cluster root's kubernetes and helm providers to read from a file."
}

output "node_groups" {
  value       = local.node_groups
  description = "Every managed node group as asked of the eks module, for the plan tests."
}
