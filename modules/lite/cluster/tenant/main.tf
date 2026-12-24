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

variable "store_credentials" {
  type        = any
  default     = {}
  sensitive   = true
  description = "The credentials of the tenant's stores of its own (install/variables.tf, store_credentials)."
}

variable "datastores" {
  type        = string
  description = "The datastores chart's folder (the bare-metal module's)."
}

variable "ingress" {
  type = object({
    chart         = object({ repo = string, chart = string, version = string })
    acme_email    = string
    storage_class = string
  })
  default     = null
  description = "The tenant's own Traefik: its chart, Let's Encrypt's account email and its certificates' storage class. Null on a cluster whose own ingress controller serves the tenants."
}

variable "objects" {
  type        = string
  description = "The objects chart's folder (cluster/charts/objects)."
}

module "lite" {
  source = "../../install"

  settings          = var.settings
  platform          = var.platform
  resolved          = var.resolved
  license_key       = var.license_key
  store_credentials = var.store_credentials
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

# The tenant's own ingress: Traefik in <namespace>-ingress, behind a load balancer of its own, with its own
# Let's Encrypt account and certificates (HTTP-01: the domain's record points at this load balancer). One
# Traefik for every tenant shared the internet-facing pod, its certificates and its routing table across
# tenants. Its RBAC is namespaced and it watches only the tenant's namespace, so it can route nothing else;
# namespaced RBAC cannot read IngressClasses, so it takes the tenant's Ingress by its class annotation.
resource "helm_release" "ingress" {
  count      = var.ingress == null ? 0 : 1
  name       = "traefik"
  namespace  = local.ns.ingress
  repository = var.ingress.chart.repo
  chart      = var.ingress.chart.chart
  version    = var.ingress.chart.version
  timeout    = 600

  values = [yamlencode({
    ingressClass = { enabled = false }
    rbac         = { namespaced = true }
    providers = {
      kubernetesIngress = { ingressClass = "lite-${local.name}", namespaces = [local.ns.langsmith] }
      kubernetesCRD     = { enabled = false }
    }
    ports = { web = { http = { redirections = { entryPoint = { to = "websecure", scheme = "https", permanent = true } } } } }
    # One replica: Let's Encrypt's account and certificates live on its one volume, which a second replica
    # could not share.
    deployment = { replicas = 1 }
    # The volume is ReadWriteOnce: a surge pod beside the old one could not attach it, and every upgrade
    # hung until the helm timeout. Recreate stops the old pod first.
    updateStrategy = { type = "Recreate", rollingUpdate = null }
    # Traefik runs as 65532 and a fresh EBS or Azure disk's root is root's: without the group it could not
    # write acme.json, and no tenant got a certificate.
    podSecurityContext = { fsGroup = 65532, fsGroupChangePolicy = "OnRootMismatch", runAsGroup = 65532, runAsUser = 65532, runAsNonRoot = true, seccompProfile = { type = "RuntimeDefault" } }
    # The pod is replaced whole (Recreate: acme.json is on one volume) and asks for its certificate as it
    # starts, before it is a Service endpoint: Let's Encrypt's fetch of the challenge was refused (GKE,
    # 2026-12-02). The delay holds the validation until the pod is serving.
    certificatesResolvers = { le = { acme = { email = var.ingress.acme_email, storage = "/data/acme.json", httpChallenge = { entryPoint = "web", delay = "30s" } } } }
    persistence           = { enabled = true, size = local.ingress_volume, storageClass = var.ingress.storage_class }
    # Chart 43 moved the type under spec: service.type is refused by its schema.
    service   = { spec = { type = "LoadBalancer" } }
    resources = { requests = { cpu = "100m", memory = "128Mi" }, limits = { memory = "512Mi" } }
    # On a tenant's own node when it has one, as every other pod of the tenant.
    nodeSelector = try(var.platform.placement.node_selector, {})
    tolerations  = try(var.platform.placement.tolerations, [])
  })]

  depends_on = [helm_release.tenant_objects]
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

# Traefik's volume holds one acme.json, but 4 GiB, Hyperdisk Balanced's smallest: GKE's driver rounds a claim
# up only to 1 GiB, so 128Mi was refused on Hyperdisk, the claim stayed Pending and no tenant on GKE got its
# ingress (Robin, @robin-agent, terraform#591). One size on every cloud, where each disk's smallest is at most 4 GiB.
locals {
  ingress_volume = "4Gi"
}

output "ingress" {
  value       = var.ingress == null ? null : { namespace = local.ns.ingress, service = "traefik", volume = local.ingress_volume }
  description = "The tenant's own ingress: where its domain must point (the Service's load balancer address); null on a cluster's own controller."
}

output "missing_credentials" {
  value       = module.lite.missing_credentials
  description = "The store_credentials the tenant's stores of its own need and were not given."
}

output "setting_keys" {
  value       = module.lite.setting_keys
  description = "Settings accepted by the Lite install module."
}
