#------------------------------------------------------------------------------
# The shared pool: enough nodes of its machine for the shared tenants' requests. It was one size-l machine
# for every four tenants, where one l tenant asks most of a node (David Cisneros, @DavoCoder, terraform#610). None on a
# cluster of your own, whose nodes are yours to size.
#------------------------------------------------------------------------------

locals {
  # A size's machine, so its CPU, memory and reservation are known (the variable refuses any other).
  shared_size = !local.provider_made ? null : one([
    for s in values(local.sizes.sizes) : s if s[var.cloud] == coalesce(var.shared_instance_type, local.sizes.sizes.l[var.cloud])
  ])
  shared_allowed = local.shared_size == null ? null : {
    cpu_m  = floor((local.shared_size.machine.cpu * 1000 - local.shared_size.reserved.cpu_m) * local.sizes.max_request_ratio)
    mem_mi = floor((local.shared_size.machine.memory_gi * 1024 - local.shared_size.reserved.mem_mi) * local.sizes.max_request_ratio)
  }
  shared_requested = {
    cpu_m  = sum(concat([0], [for name in keys(local.shared) : module.tenant[name].plan.requested.cpu_m]))
    mem_mi = sum(concat([0], [for name in keys(local.shared) : module.tenant[name].plan.requested.mem_mi]))
  }
  # ponytail: the requests' sum over one node's allowance, not a packing of pods onto nodes; a pool this
  # size can still leave a pod unscheduled. The upgrade path is first-fit decreasing over the pods.
  shared_nodes = local.shared_allowed == null || length(local.shared) == 0 ? 0 : max(1,
    ceil(local.shared_requested.cpu_m / local.shared_allowed.cpu_m),
    ceil(local.shared_requested.mem_mi / local.shared_allowed.mem_mi),
  )
  # More nodes cannot hold a pod larger than one node.
  shared_too_big = local.shared_allowed == null ? [] : flatten([
    for name in keys(local.shared) : [
      for pod, p in module.tenant[name].plan.pods : "${name}/${pod} asks ${p.cpu_m}m and ${p.mem_mi}Mi; a shared node allows ${local.shared_allowed.cpu_m}m and ${local.shared_allowed.mem_mi}Mi"
      if p.cpu_m > local.shared_allowed.cpu_m || p.mem_mi > local.shared_allowed.mem_mi
    ]
  ])
}
