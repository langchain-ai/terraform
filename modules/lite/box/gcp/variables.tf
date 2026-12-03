variable "request" {
  type = object({
    cloud                = string
    name                 = string
    project              = string
    region               = string
    zone                 = optional(string)
    instance_type        = string
    arch                 = string
    system_disk_gi       = number
    data_disk_gi         = number
    data_disk_iops       = number
    data_disk_mbps       = number
    backup_snapshot_days = number
    subnet_id            = string
    admin_cidrs          = list(string)
    web_ports            = list(number)
    access_cidrs         = list(string)
    tags                 = optional(map(string), {})
    sender_instance_type = optional(string, "")
    dns                  = optional(object({ zone = string, name = string }))
  })
  description = "The machine the install needs: its host_request output, written by make up to request.auto.tfvars.json. Never set by hand."

  validation {
    condition     = var.request.cloud == "gcp" && contains(["amd64", "arm64"], var.request.arch)
    error_message = "this is the Google Cloud host: request.cloud must be gcp and request.arch amd64 or arm64."
  }

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.request.project))
    error_message = "request.project must be a Google Cloud project ID, such as my-project-123."
  }

  # A subnetwork's self link or id: the instance is made in its region, and its network's firewall rules are
  # this root's.
  validation {
    condition     = var.request.subnet_id == "" || can(regex("(^|/)projects/[^/]+/regions/[^/]+/subnetworks/[^/]+$", var.request.subnet_id))
    error_message = "request.subnet_id must be a subnetwork's id: projects/<project>/regions/<region>/subnetworks/<name>."
  }
}
