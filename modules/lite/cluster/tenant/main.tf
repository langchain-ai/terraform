#------------------------------------------------------------------------------
# Terraform makes the tenant's app namespace before Helm stores that tenant's objects release there.
# That release owns the other namespaces, policies, priority class and Secrets. The stores and LangSmith
# install after the objects and uninstall before them; the stores' volumes use a Retain storage class.
#------------------------------------------------------------------------------

terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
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
  name          = module.lite.lite.name
  ns            = module.lite.lite.namespaces
  releases      = module.lite.releases.each
  app_namespace = one([for obj in module.lite.objects : obj.metadata if obj.kind == "Namespace" && obj.metadata.name == local.ns.langsmith])
  objects       = [for obj in module.lite.objects : obj if obj.kind != "Namespace" || obj.metadata.name != local.ns.langsmith]
}

removed {
  from = helm_release.objects

  lifecycle {
    destroy = false
  }
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name   = local.app_namespace.name
    labels = local.app_namespace.labels
  }
}

resource "helm_release" "tenant_objects" {
  name        = "${local.name}-objects"
  namespace   = kubernetes_namespace_v1.app.metadata[0].name
  chart       = var.objects
  max_history = 5
  values      = [sensitive(yamlencode({ objects = concat(local.objects, module.lite.secrets.manifests) }))]
}

resource "helm_release" "datastores" {
  name        = "datastores"
  namespace   = local.ns.data
  chart       = var.datastores
  values      = [yamlencode(local.releases.datastores.values)]
  timeout     = 900
  max_history = 5

  depends_on = [helm_release.tenant_objects]
}

resource "helm_release" "langsmith" {
  name       = "langsmith"
  namespace  = local.ns.langsmith
  repository = local.releases.langsmith.chart.repo
  chart      = local.releases.langsmith.chart.chart
  version    = local.releases.langsmith.chart.version
  # A first install pulls every image, and LangSmith's migrations run inside it.
  timeout     = 1200
  max_history = 5
  values      = compact([yamlencode(local.releases.langsmith.values), local.releases.langsmith.layer])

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

output "setting_keys" {
  value       = module.lite.setting_keys
  description = "Settings accepted by the Lite install module."
}
