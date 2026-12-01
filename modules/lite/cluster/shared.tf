locals {
  shared_machines = {
    for size in values(local.sizes.sizes) : size[local.provider_made ? var.cloud : "aws"] => size
  }
  default_shared_instance_type = local.sizes.sizes.l[local.provider_made ? var.cloud : "aws"]
  shared_instance_type         = coalesce(var.shared_instance_type, local.default_shared_instance_type)
  max_request_ratio            = 0.85
  shared_capacity = {
    for type, size in local.shared_machines : type => {
      cpu_m  = floor((size.machine.cpu * 1000 - size.reserved.cpu_m) * local.max_request_ratio)
      mem_mi = floor((size.machine.memory_gi * 1024 - size.reserved.mem_mi) * local.max_request_ratio)
    }
  }
  shared_allowed = lookup(local.shared_capacity, local.shared_instance_type, local.shared_capacity[local.default_shared_instance_type])
  shared_requested = {
    cpu_m  = sum(concat([0], [for name in keys(local.shared) : module.tenant[name].plan.requested.cpu_m]))
    mem_mi = sum(concat([0], [for name in keys(local.shared) : module.tenant[name].plan.requested.mem_mi]))
  }
  shared_nodes = max(
    ceil(local.shared_requested.cpu_m / local.shared_allowed.cpu_m),
    ceil(local.shared_requested.mem_mi / local.shared_allowed.mem_mi),
    length(local.shared) > 0 ? 1 : 0,
  )
  shared_fit_problems = {
    for type, capacity in local.shared_capacity : type => flatten([
      for name in keys(local.shared) : [
        for pod, p in module.tenant[name].plan.pods : "${name}/${pod} requests ${p.cpu_m}m CPU and ${p.mem_mi}Mi memory; ${type} allows ${capacity.cpu_m}m and ${capacity.mem_mi}Mi per node"
        if p.cpu_m > capacity.cpu_m || p.mem_mi > capacity.mem_mi
      ]
    ])
  }
}
