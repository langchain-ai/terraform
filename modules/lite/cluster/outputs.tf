#------------------------------------------------------------------------------
# What the commands and the person read about a cluster: every output plain data. The logins are sensitive.
#------------------------------------------------------------------------------

output "instance" {
  value = {
    name    = var.name
    cloud   = var.cloud
    tenants = keys(local.tenants)
  }
  description = "Which cluster this is, where it comes from, and its tenants."
}

output "cluster_request" {
  value       = local.cluster_request
  description = "cloud = aws, azure or gcp: the cluster this needs, which make up hands to cluster/<cloud>: its version, its pools (one for each dedicated tenant), who may reach its API. Known at plan time, before the cluster exists."
}

output "tenants" {
  value = { for name, t in module.tenant : name => {
    size       = t.plan.size
    nodes      = local.tenants[name].nodes
    url        = t.lite.url
    namespaces = t.lite.namespaces
    requested  = t.plan.requested
    volumes_gi = t.plan.volumes_total_gi
    retention  = t.plan.retention
    pool       = try(var.provider_cluster.tenant_pools[name], local.tenants[name].node)
  } }
  description = "Each tenant: its size, where its pods run, where it answers, its namespaces, what it requests and keeps."
}

output "plans" {
  value       = { for name, t in module.tenant : name => t.plan }
  description = "Each tenant's whole sizing (install/outputs.tf, plan)."
}

output "values" {
  value       = { for name, t in module.tenant : name => t.values }
  description = "Each tenant's releases and their Helm values, with no credential (make values)."
}

output "ingress" {
  value       = { namespace = local.ingress_namespace, service = "lite-ingress-traefik", class = local.ingress_class }
  description = "The cluster's one ingress: where each tenant's domain must point (the Service's load balancer address)."
}

output "logins" {
  value       = { for name, t in module.tenant : name => t.logins.langsmith }
  sensitive   = true
  description = "Each tenant's first admin login and URL. make access prints them."
}
