#------------------------------------------------------------------------------
# The box's machine: one named by ssh_host, or one box/<cloud> makes. A provider's machine is its own
# Terraform, applied by make up before this one: azurerm signs in when it is configured, even with nothing
# to make, so a bare-metal plan here would have needed an Azure login (checked 2026-11-30). This side says
# what machine it needs (host_request); that side makes it and make up writes what it made into var.host.
#------------------------------------------------------------------------------

locals {
  # ip serves HTTPS only; dns also needs 80 for Let's Encrypt's HTTP challenge and the redirect.
  web_ports = { localhost = [], tunnel = [], ip = [443], dns = [80, 443] }[local.settings.access]

  host_request = var.cloud == "baremetal" ? null : {
    cloud                = var.cloud
    name                 = local.name
    region               = coalesce(var.region, { aws = "us-east-1", azure = "eastus" }[var.cloud])
    instance_type        = local.instance_type
    arch                 = can(regex("^[a-z][0-9]+g", local.instance_type)) || can(regex("^Standard_[A-Z][0-9]+p", local.instance_type)) ? "arm64" : "amd64"
    system_disk_gi       = local.system_disk_gi
    data_disk_gi         = local.data_disk_gi
    backup_snapshot_days = var.backup_snapshot_days
    subnet_id            = var.subnet_id
    ssh_public_key       = var.ssh_public_key
    admin_cidrs          = var.admin_cidrs
    web_ports            = local.web_ports
    access_cidrs         = var.access_cidrs
    tags                 = var.tags
  }

  host = var.cloud == "baremetal" ? var.ssh_host : try(var.host.address, "")
}

resource "terraform_data" "host" {
  input = local.host

  lifecycle {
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
    precondition {
      condition     = local.host_request == null || length(var.admin_cidrs) > 0
      error_message = "cloud = ${var.cloud} needs admin_cidrs: without ssh from somewhere nothing can install the box."
    }
    precondition {
      condition     = local.host_request == null || can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+) ", var.ssh_public_key))
      error_message = "cloud = ${var.cloud} needs ssh_public_key, an OpenSSH public key (ssh-ed25519 ...)."
    }
  }
}
