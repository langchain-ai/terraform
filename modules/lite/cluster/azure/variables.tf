variable "request" {
  type = object({
    cloud                   = string
    name                    = string
    region                  = string
    kubernetes_version      = string
    admin_cidrs             = list(string)
    tags                    = optional(map(string), {})
    resource_group          = optional(string, "")
    snapshot_resource_group = optional(string, "")
    backup                  = optional(object({ days = number, namespaces = map(list(string)), soft_delete = optional(string, "Off") }), { days = 0, namespaces = {} })
    system_pool             = object({ instance_type = string, min = number, max = number })
    shared_pool             = object({ instance_type = string, nodes = number, min = number, max = number })
    tenant_pools            = map(object({ instance_type = string, labels = map(string), taint = object({ key = string, value = string, effect = string }) }))
    zone                    = optional(string, "1")
    dns                     = optional(object({ zone = string, domains = map(string) }))
  })
  description = "The cluster Lite needs: written by the cluster root to request.auto.tfvars.json. Never set by hand."

  validation {
    condition     = var.request.cloud == "azure"
    error_message = "this is the Azure cluster: request.cloud must be azure."
  }

  # An open API server is reachable by anyone who finds the endpoint, and the admin kubeconfig is a
  # credential in state.
  validation {
    condition     = !contains(var.request.admin_cidrs, "0.0.0.0/0") && length(var.request.admin_cidrs) > 0
    error_message = "request.admin_cidrs must name who may reach the API server and never 0.0.0.0/0."
  }
}

variable "tenant_addresses" {
  type        = map(string)
  default     = {}
  description = "Each tenant's load balancer address (an IP, or on EKS a hostname), read from its Traefik Service once the cloud gives one: written by make up to addresses.auto.tfvars.json after the tenants are installed. Never set by hand."
}
