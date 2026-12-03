variable "request" {
  type = object({
    cloud              = string
    name               = string
    region             = string
    kubernetes_version = string
    admin_cidrs        = list(string)
    tags               = optional(map(string), {})
    roles_made         = optional(bool, false)
    dns                = optional(object({ zone = string, domains = map(string) }))
    backup             = optional(object({ days = number, namespaces = map(list(string)), soft_delete = optional(string, "Off") }), { days = 0, namespaces = {} })
    system_pool        = object({ instance_type = string, min = number, max = number })
    shared_pool        = object({ instance_type = string, nodes = number, min = number, max = number })
    tenant_pools = map(object({
      instance_type = string
      labels        = map(string)
      taint         = object({ key = string, value = string, effect = string })
    }))
  })
  description = "The cluster the tenants need: the cluster root's request output, written by make up to request.auto.tfvars.json. Never set by hand."

  validation {
    condition     = var.request.cloud == "aws"
    error_message = "this is the AWS cluster: request.cloud must be aws."
  }

  # The API endpoint is public so the install can reach it from the operator's machine; open to the world
  # it would be an authentication-only wall in front of every tenant.
  validation {
    condition     = length(var.request.admin_cidrs) > 0 && !contains(var.request.admin_cidrs, "0.0.0.0/0")
    error_message = "request.admin_cidrs must list the operator's addresses and never 0.0.0.0/0: the public API endpoint is reachable from them alone."
  }

  validation {
    condition     = alltrue([for t in values(var.request.tenant_pools) : contains(["NoSchedule", "PreferNoSchedule", "NoExecute"], t.taint.effect)])
    error_message = "a tenant taint effect must be NoSchedule, PreferNoSchedule or NoExecute."
  }
}

variable "max_node_groups" {
  type        = number
  default     = 30
  description = "EKS's quota of managed node groups a cluster (Service Quotas, 'Managed node groups per cluster'); raise it here after raising the quota."
}

variable "tenant_addresses" {
  type        = map(string)
  default     = {}
  description = "Each tenant's load balancer address (an IP, or on EKS a hostname), read from its Traefik Service once the cloud gives one: written by make up to addresses.auto.tfvars.json after the tenants are installed. Never set by hand."
}
