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
    condition     = var.request.cloud == "aws" && contains(["amd64", "arm64"], var.request.arch)
    error_message = "this is the AWS host: request.cloud must be aws and request.arch amd64 or arm64."
  }
}
