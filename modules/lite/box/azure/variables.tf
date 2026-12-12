variable "request" {
  type = object({
    cloud                = string
    name                 = string
    region               = string
    instance_type        = string
    arch                 = string
    system_disk_gi       = number
    data_disk_gi         = number
    data_disk_iops       = optional(number, 3000)
    data_disk_mbps       = optional(number, 125)
    zone                 = optional(string, "1")
    backup_snapshot_days = number
    backup_soft_delete   = optional(string, "Off")
    subnet_id            = string
    admin_cidrs          = list(string)
    web_ports            = list(number)
    access_cidrs         = list(string)
    tags                 = optional(map(string), {})
    resource_group       = optional(string, "")
    sender_instance_type = optional(string, "")
    dns                  = optional(object({ zone = string, name = string }))
  })
  description = "The machine the install needs: its host_request output, written by make up to request.auto.tfvars.json. Never set by hand."

  validation {
    condition     = var.request.cloud == "azure" && contains(["amd64", "arm64"], var.request.arch)
    error_message = "this is the Azure host: request.cloud must be azure and request.arch amd64 or arm64."
  }

  validation {
    condition     = contains(["Off", "On", "AlwaysOn"], var.request.backup_soft_delete)
    error_message = "request.backup_soft_delete must be Off, On, or AlwaysOn."
  }
}
