#------------------------------------------------------------------------------
# One tenant: a Lite (install/) applied with Helm, in order: its objects (namespaces, network policies, its
# stores' priority class, its Secrets), its stores, then LangSmith, whose migrations need the stores. The
# objects are one release of a chart that renders what it is given (charts/objects), so removing a tenant
# removes its namespaces with it; the stores' volumes are kept by their storage class (Retain).
#------------------------------------------------------------------------------

terraform {
  required_providers {
    helm = {
      source = "hashicorp/helm"
    }
  }
}

variable "settings" {
  type        = any
  description = "The tenant's Lite settings, its name among them (install/variables.tf)."
}

variable "platform" {
  type        = any
  description = "What the cluster gives the tenant (install/variables.tf, platform)."
}

variable "resolved" {
  type        = any
  description = "The resolved chart versions (cluster/variables.tf)."
}

variable "license_key" {
  type        = string
  sensitive   = true
  description = "The LangSmith license key."
}

variable "datastores" {
  type        = string
  description = "The datastores chart's folder (the bare-metal module's)."
}

variable "objects" {
  type        = string
  description = "The objects chart's folder (cluster/charts/objects)."
}

module "lite" {
  source = "../../install"

  settings    = var.settings
  platform    = var.platform
  resolved    = var.resolved
  license_key = var.license_key
}

locals {
  name     = module.lite.lite.name
  ns       = module.lite.lite.namespaces
  releases = module.lite.releases.each
}

resource "helm_release" "objects" {
  name             = "${local.name}-objects"
  namespace        = "lite-tenants"
  create_namespace = true
  chart            = var.objects
  values           = [sensitive(yamlencode({ objects = concat(module.lite.objects, module.lite.secrets.manifests) }))]
}

resource "helm_release" "datastores" {
  name      = "datastores"
  namespace = local.ns.data
  chart     = var.datastores
  values    = [yamlencode(local.releases.datastores.values)]
  timeout   = 900

  depends_on = [helm_release.objects]
}

resource "helm_release" "langsmith" {
  name       = "langsmith"
  namespace  = local.ns.langsmith
  repository = local.releases.langsmith.chart.repo
  chart      = local.releases.langsmith.chart.chart
  version    = local.releases.langsmith.chart.version
  # A first install pulls every image, and LangSmith's migrations run inside it.
  timeout = 1200
  values  = compact([yamlencode(local.releases.langsmith.values), local.releases.langsmith.layer])

  depends_on = [helm_release.datastores]
}

output "plan" {
  value       = module.lite.plan
  description = "The tenant's sizing (install/outputs.tf, plan)."
}

output "lite" {
  value       = module.lite.lite
  description = "The tenant: its name, size, namespaces, label and URL."
}

output "values" {
  value       = local.releases
  description = "The tenant's releases and their values, with no credential."
}

output "logins" {
  value       = module.lite.logins
  sensitive   = true
  description = "The tenant's logins."
}
