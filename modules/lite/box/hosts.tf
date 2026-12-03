#------------------------------------------------------------------------------
# The box's machine: one named by ssh_host, or one box/<cloud> makes (AWS, Azure, Google Cloud). A
# provider's machine is its own Terraform, applied by make up before this one: azurerm signs in when it is
# configured, even with nothing to make, so a bare-metal plan here would have needed an Azure login (checked
# 2026-11-30). This side says what machine it needs (host_request); that side makes it and make up writes
# what it made into var.host.
#------------------------------------------------------------------------------

locals {
  # ip serves HTTPS only; dns also needs 80 for Let's Encrypt's HTTP challenge and the redirect.
  web_ports = { localhost = [], tunnel = [], ip = [443], dns = [80, 443] }[local.settings.access]

  # Arm: Graviton (r7g), Azure's Ampere and Cobalt sizes (E4ps_v5), Google's Tau T2A, Axion C4A and N4A.
  host_request = var.cloud == "baremetal" ? null : {
    cloud                = var.cloud
    name                 = local.name
    region               = coalesce(var.region, { aws = "us-east-1", azure = "eastus", gcp = "us-central1" }[var.cloud])
    project              = var.cloud == "gcp" ? var.project : null
    instance_type        = local.instance_type
    arch                 = can(regex("^[a-z][0-9]+g", local.instance_type)) || can(regex("^Standard_[A-Z][0-9]+p", local.instance_type)) || can(regex("^(t2a|c4a|n4a)-", local.instance_type)) ? "arm64" : "amd64"
    system_disk_gi       = local.system_disk_gi
    data_disk_gi         = local.data_disk_gi
    data_disk_iops       = local.data_disk_iops
    data_disk_mbps       = contains(["azure", "gcp"], var.cloud) ? local.data_disk_mbps : null
    zone                 = var.cloud == "azure" ? var.azure_zone : var.cloud == "gcp" ? var.gcp_zone : null
    backup_snapshot_days = var.backup_snapshot_days
    backup_soft_delete   = var.cloud == "azure" ? var.azure_backup_soft_delete : null
    resource_group       = var.cloud == "azure" ? var.azure_resource_group : null
    subnet_id            = var.subnet_id
    admin_cidrs          = var.admin_cidrs
    web_ports            = local.web_ports
    access_cidrs         = var.access_cidrs
    tags                 = var.tags
    sender_instance_type = var.sender ? try(local.sizes.sender[var.cloud], "") : ""
    # The domain's A record, made at the machine's address with the machine (dns_zone).
    dns = var.dns_zone == "" ? null : { zone = var.dns_zone, name = try(local.settings.domain, "") }
  }

  host = var.cloud == "baremetal" ? var.ssh_host : try(var.host.address, "")
}

resource "terraform_data" "host" {
  input = local.host

  lifecycle {
    # A sender is a cloud machine beside the box; on bare metal the laptop, or a machine of your own, sends.
    precondition {
      condition     = !var.sender || var.cloud != "baremetal"
      error_message = "sender = true makes a machine beside the box on aws, azure or gcp; on bare metal the load comes from the laptop."
    }
    # The install's name is its folder's (make use); a name in its settings that differs would be ignored.
    precondition {
      condition     = terraform.workspace == "default" || try(var.lite.name, null) == null || try(var.lite.name, null) == terraform.workspace
      error_message = "the settings name this Lite ${try(var.lite.name, "")}, but it is the install ${terraform.workspace}: its name is its folder's. Take name out of its terraform.tfvars."
    }
    precondition {
      condition     = var.cloud != "baremetal" || var.ssh_host != ""
      error_message = "cloud = baremetal needs ssh_host: the box's address or ssh alias."
    }
    # A machine larger than the preset needs an instance as large; the preset's type would be refused
    # by the install after the machine was already running.
    precondition {
      condition     = local.host_request == null || var.machine == null || var.instance_type != ""
      error_message = "cloud = ${var.cloud} with machine set needs instance_type: an instance or VM size with at least that machine's vCPUs and memory."
    }
    precondition {
      condition     = local.host_request == null || var.data_disk_gi == null || var.data_disk_gi >= local.data_disk_now_gi
      error_message = "data_disk_gi = ${coalesce(var.data_disk_gi, 0)} is smaller than the data disk the box has (${local.data_disk_now_gi} GiB), and a disk cannot shrink: set it to ${local.data_disk_now_gi} or more, or remove it."
    }
    # The google provider reads no gcloud configuration: the project is said, never guessed.
    precondition {
      condition     = var.cloud != "gcp" || (var.project == null ? false : var.project != "")
      error_message = "cloud = gcp needs project: the Google Cloud project the box is made in."
    }
    precondition {
      condition     = local.host_request == null || length(var.admin_cidrs) > 0
      error_message = "cloud = ${var.cloud} needs admin_cidrs: without ssh from somewhere nothing can install the box."
    }
  }
}
