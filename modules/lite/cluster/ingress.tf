#------------------------------------------------------------------------------
# The cluster's one ingress: Traefik, in a namespace of its own, behind one load balancer, routing each
# tenant's domain to that tenant's frontend with a Let's Encrypt certificate (HTTP-01: each domain's A
# record points at the load balancer's address, which make up prints). Every tenant's network policy admits
# this namespace and no other.
#------------------------------------------------------------------------------

locals {
  ingress_namespace = "lite-ingress"
  ingress_class     = "lite"
  tenant_ingress_annotations = {
    "traefik.ingress.kubernetes.io/router.entrypoints"      = "websecure"
    "traefik.ingress.kubernetes.io/router.tls"              = "true"
    "traefik.ingress.kubernetes.io/router.tls.certresolver" = "le"
  }
}

resource "helm_release" "ingress" {
  name             = "lite-ingress"
  namespace        = local.ingress_namespace
  create_namespace = true
  repository       = local.pins.charts.traefik.repo
  chart            = local.pins.charts.traefik.chart
  version          = try(var.resolved.charts.traefik, local.pins.charts.traefik.version)
  timeout          = 600

  values = [yamlencode({
    # Its own class, so it routes Lite's tenants and nothing else on a cluster of your own.
    ingressClass = { enabled = true, isDefaultClass = false, name = local.ingress_class }
    providers    = { kubernetesIngress = { ingressClass = local.ingress_class }, kubernetesCRD = { enabled = false } }
    ports        = { web = { http = { redirections = { entryPoint = { to = "websecure", scheme = "https", permanent = true } } } } }
    # One replica: Let's Encrypt's account and certificates live on its one volume, which a second replica
    # could not share.
    deployment = { replicas = 1 }
    # The volume is ReadWriteOnce: a surge pod beside the old one could not attach it, and every upgrade
    # hung until the helm timeout. Recreate stops the old pod first.
    updateStrategy = { type = "Recreate", rollingUpdate = null }
    # Traefik runs as 65532 and a fresh EBS or Azure disk's root is root's: without the group it could not
    # write acme.json, and no tenant got a certificate.
    podSecurityContext = { fsGroup = 65532, fsGroupChangePolicy = "OnRootMismatch", runAsGroup = 65532, runAsUser = 65532, runAsNonRoot = true, seccompProfile = { type = "RuntimeDefault" } }
    # The pod is replaced whole (Recreate: acme.json is on one volume) and asks for its certificates as it
    # starts, before it is a Service endpoint: Let's Encrypt's fetch of the challenge was refused (GKE,
    # 2026-12-02). The delay holds the validation until the pod is serving.
    certificatesResolvers = { le = { acme = { email = var.acme_email, storage = "/data/acme.json", httpChallenge = { entryPoint = "web", delay = "30s" } } } }
    persistence           = { enabled = true, size = "128Mi", storageClass = local.provider_made ? "lite-ingress" : var.storage_class }
    # Chart 43 moved the type under spec: service.type is refused by its schema.
    service   = { spec = { type = "LoadBalancer" } }
    resources = { requests = { cpu = "100m", memory = "128Mi" }, limits = { memory = "512Mi" } }
  })]

  depends_on = [kubernetes_storage_class_v1.ingress]
}

# Traefik's certificates, 128 MiB of acme.json: kept with Retain, on the cloud's general-purpose SSD, since
# it carries none of the stores' writes.
resource "kubernetes_storage_class_v1" "ingress" {
  count = local.provider_made ? 1 : 0
  metadata {
    name   = "lite-ingress"
    labels = { "langsmith-lite/cluster" = var.name }
  }
  storage_provisioner    = var.provider_cluster.csi_provisioner
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = merge({ "csi.storage.k8s.io/fstype" = "xfs" }, {
    aws   = { type = "gp3", encrypted = "true" }
    azure = { skuName = "Premium_LRS" }
    gcp   = { type = "pd-balanced" }
  }[var.cloud])
}
