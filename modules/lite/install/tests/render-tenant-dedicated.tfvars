# make render: size xs as a cluster's tenant on nodes of its own: every Deployment and Job pinned, the
# cluster's storage classes and ingress, no observability of its own.
license_key = "render-only"
settings    = { name = "acme", size = "xs", access = "dns", domain = "acme.langsmith.example.com" }
platform = {
  storage_class         = "lite-retain"
  scratch_storage_class = "lite-scratch"
  ingress = {
    enabled     = true
    class       = "lite"
    annotations = { "traefik.ingress.kubernetes.io/router.entrypoints" = "websecure" }
    namespaces  = ["lite-ingress"]
  }
  fit                   = true
  observability_default = false
  placement = {
    node_selector = { "langsmith-lite/tenant" = "acme" }
    tolerations   = [{ key = "langsmith-lite/tenant", operator = "Equal", value = "acme", effect = "NoSchedule" }]
  }
}
