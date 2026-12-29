#------------------------------------------------------------------------------
# A box: one Lite (install/) on one machine running k3s. This root says what the box gives the Lite (its
# platform), renders the Lite into k3s's bundle (bundle.tf), sizes the disks (disks.tf), and says what
# machine it needs (hosts.tf); box/<cloud> makes that machine on AWS, Azure or Google Cloud.
#------------------------------------------------------------------------------

module "lite" {
  source = "../install"

  # The install's name is its workspace's (make use NAME=<name>); the default workspace, a plan with no
  # install named (the tests), keeps the settings' own.
  settings = merge(var.lite, terraform.workspace == "default" ? {} : { name = terraform.workspace })
  platform = {
    # k3s's local-path, with Retain for the stores' volumes, which bundle.tf makes; Traefik in kube-system.
    storage_class         = "local-path-retain"
    scratch_storage_class = "local-path"
    ingress               = { enabled = true, class = "traefik", annotations = local.ingress_annotations, namespaces = ["kube-system"] }
    fit                   = true
    machine               = var.machine
    k3s                   = true
    tunnel                = local.settings.access == "tunnel"
    data_mount            = local.data_mount
    address               = local.host
    observability_default = true
    flush_ms              = try(local.data_disk_spec.flush_ms, null)
  }
  resolved          = var.resolved
  license_key       = var.langsmith_license_key
  tunnel_token      = var.tunnel_token
  store_credentials = var.store_credentials
}

locals {
  # The Lite's settings with their defaults, as the unit reads them: what the box needs of them before
  # anything else (its access mode, its name).
  settings = module.lite.settings
  name     = local.settings.name
  ns       = module.lite.lite.namespaces
  label    = module.lite.lite.label

  named_access = contains(["dns", "tunnel"], local.settings.access)

  # Where every store's volume lives on the box: a provider's data disk is mounted at k3s's own storage
  # folder; a bare-metal data_path is given to k3s as that folder; otherwise the root filesystem holds them.
  data_mount = var.cloud != "baremetal" ? "/var/lib/rancher/k3s/storage" : var.data_path != "" ? var.data_path : "/"
}
