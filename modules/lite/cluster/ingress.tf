#------------------------------------------------------------------------------
# Each tenant's ingress is its own (cluster/tenant): a Traefik in <namespace>-ingress behind a load balancer of
# its own, with its own certificate. On a cluster of your own the tenants can use its ingress controller
# instead (ingress_class). What every tenant's own Traefik needs is here: its routes' annotations and the class
# its certificates are kept on.
#------------------------------------------------------------------------------

locals {
  own_ingress = var.ingress_class == ""
  tenant_ingress_annotations = {
    "traefik.ingress.kubernetes.io/router.entrypoints"      = "websecure"
    "traefik.ingress.kubernetes.io/router.tls"              = "true"
    "traefik.ingress.kubernetes.io/router.tls.certresolver" = "le"
  }
  tenant_ingress = { for name, t in local.tenants : name => local.own_ingress ? {
    enabled     = true
    class       = ""
    annotations = merge(local.tenant_ingress_annotations, { "kubernetes.io/ingress.class" = "lite-${name}" })
    namespaces  = []
    own         = true
    } : {
    enabled     = true
    class       = var.ingress_class
    annotations = var.ingress_annotations
    namespaces  = [var.ingress_namespace]
    own         = false
  } }
}

# Traefik's certificates, 128 MiB of acme.json: kept with Retain, on the cloud's general-purpose SSD, since
# it carries none of the stores' writes.
resource "kubernetes_storage_class_v1" "ingress" {
  count = local.makes_classes ? 1 : 0
  metadata {
    name   = "lite-ingress"
    labels = { "langsmith-lite/cluster" = var.name }
  }
  storage_provisioner    = local.csi_provisioner
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = merge({ "csi.storage.k8s.io/fstype" = "xfs" }, {
    aws   = { type = "gp3", encrypted = "true" }
    azure = { skuName = "Premium_LRS" }
    gcp   = { type = "hyperdisk-balanced" }
  }[local.disk_cloud])
}
