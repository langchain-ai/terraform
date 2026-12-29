#------------------------------------------------------------------------------
# Every pod, every volume, what the box costs, and whether it fits. Each block
# is a block of SIZING.md's computation, in its order and under its names. No
# cluster is read: the plan sizes the box before it exists. Data: sizes.yaml.
#------------------------------------------------------------------------------

locals {
  sizes   = yamldecode(file("${path.module}/sizes.yaml"))
  preset  = local.sizes.sizes[local.s.size]
  machine = var.platform.machine != null ? var.platform.machine : local.preset.machine

  rated   = local.preset.rated
  peak    = coalesce(local.s.runs_per_second, local.rated.runs_per_second)
  readers = coalesce(local.s.readers, local.rated.readers)

  # Retention has defaults, but every plan says when they are in use (summary.py, retention).
  short_ttl     = coalesce(local.s.short_ttl_days, 7)
  long_ttl      = coalesce(local.s.long_ttl_days, 30)
  retention_set = local.s.short_ttl_days != null && local.s.long_ttl_days != null

  features = {
    code_evaluators = local.s.code_evaluators
    llm_evaluators  = local.s.llm_evaluators
    # On a cluster neither, unless asked: tenants would collide on their cluster-wide roles, and the
    # cluster watches every tenant from one stack.
    observability   = coalesce(local.s.observability, var.platform.observability_default && local.preset.features.observability)
    mission_control = coalesce(local.s.mission_control, var.platform.observability_default && local.preset.features.mission_control)
    tunnel          = var.platform.tunnel
    k3s             = var.platform.k3s
  }
  # A store's exporter only beside its own observability, and only for a store in the cluster: a provider's
  # store is watched by the provider.
  exporters = {
    redis    = local.features.observability && !local.own.redis
    postgres = local.features.observability && !local.own.postgres
  }
}

# SIZING.md's computation, pods: LangSmith's services from the measured model.
locals {
  model = local.sizes.model
  work  = { offered = local.peak, processed = local.peak, readers = local.readers, fixed = 0 }
  service_pods = {
    for name, w in local.model.workloads : name => {
      cpu_m  = max(local.model.min_cpu_m, ceil((w.base + w.per_unit * local.work[w.work]) * local.model.headroom * 1000))
      mem_mi = ceil(w.mem_mi * local.model.mem_headroom)
      # Past the measured rates a request can exceed the usual limit, which Kubernetes refuses, so the
      # limit rises with it.
      lim_cpu_m  = max(w.lim_cpu_m, ceil((w.base + w.per_unit * local.work[w.work]) * local.model.headroom * 1000))
      lim_mem_mi = max(ceil(w.mem_mi * local.model.mem_headroom) * local.model.mem_limit_factor, ceil(w.mem_mi * local.model.mem_headroom) + local.model.mem_limit_floor_mi)
    } if lookup(w, "feature", null) == null || local.features[lookup(w, "feature", "")]
  }
  go_services = [for name, w in local.model.workloads : name if try(w.go, false)]
  # A store's exporter by name, so a new row in sizes.yaml's fixed is never taken for one.
  exporter_of = { "redis-exporter" = "redis", "postgres-exporter" = "postgres" }
  fixed_pods  = { for name, p in local.sizes.fixed : name => p if local.features[p.feature] && (!contains(keys(local.exporter_of), name) || local.exporters[lookup(local.exporter_of, name, "")]) }
}

# SIZING.md's computation, what a run costs: decimal KB in each store, in proportion to the KB a run sends.
# Attachments go to the blob bucket.
locals {
  st      = local.sizes.storage
  kb_sent = local.s.payload_kib_per_run * 1.024
  kb = {
    for store, share in local.st.per_kb_sent : store => local.kb_sent * share + (store == "blob" ? local.s.attachment_kib_per_run * 1.024 : 0)
  }
}

# SIZING.md's computation, volumes: storage fills at the average rate and keeps each run for its TTL.
locals {
  runs_a_day   = local.peak / local.st.peak_factor * 86400
  extended     = local.s.extended_retention_pct / 100
  smithdb_days = (1 - local.extended) * (local.short_ttl + local.st.smithdb_delete_lag_days) + local.extended * (local.long_ttl + local.st.smithdb_delete_lag_days)
  blob_days    = (1 - local.extended) * local.short_ttl + local.extended * local.long_ttl
  gib          = pow(1024, 3)

  object_store_gi  = ceil(local.runs_a_day * 1000 * (local.kb.smithdb * local.smithdb_days + local.kb.blob * local.blob_days) * local.st.headroom / local.gib)
  smithdb_cache_gi = max(local.st.cache_min_gi, ceil(local.runs_a_day * 1000 * local.kb.smithdb * local.s.query_hot_days * local.st.headroom / local.gib))

  # sizes.yaml, redis: a record a run for the expiry, and a stalled ingest's payloads for stall_hours.
  rd                 = local.sizes.redis
  redis_maxmemory_mi = max(local.rd.min_maxmemory_mi, ceil(local.peak * 1000 * (local.rd.record_kb * local.s.redis_runs_expiry_hours + local.kb.redis * local.rd.stall_hours) * 3600 * local.rd.headroom / pow(1024, 2)))
  redis_limit_mi     = ceil(local.redis_maxmemory_mi / local.rd.maxmemory_share)

  # A store of the operator's own has no volume here (settings.stores); the plan still says what it will hold.
  volumes_asked = {
    object_store  = local.own.object_store ? 0 : coalesce(local.s.volumes.object_store_gi, local.object_store_gi)
    smithdb_cache = coalesce(local.s.volumes.smithdb_cache_gi, local.smithdb_cache_gi)
    redis         = local.own.redis ? 0 : coalesce(local.s.volumes.redis_gi, ceil(local.redis_maxmemory_mi / 1024))
    postgres      = local.own.postgres ? 0 : coalesce(local.s.volumes.postgres_gi, local.preset.postgres.volume_gi)
    prometheus    = local.features.observability ? coalesce(local.s.volumes.prometheus_gi, local.preset.prometheus.volume_gi) : 0
  }
  # Each at least what the platform's disk can make (platform.min_volume_gi); a volume not made stays 0.
  volumes    = { for k, gi in local.volumes_asked : k => gi == 0 ? 0 : max(gi, var.platform.min_volume_gi) }
  volumes_gi = sum(values(local.volumes))
}

# SIZING.md's computation, the stores: Redis and Postgres reserve their memory (request equals limit);
# SmithDB and RustFS ask what they use and may burst. All four run at the stores' priority.
locals {
  pg                       = local.sizes.postgres
  postgres_connections     = 2 * local.pg.pool_api_pod + 2 * local.pg.pool_worker_pod + local.pg.others
  postgres_max_connections = coalesce(local.s.postgres_max_connections, max(local.pg.min_connections, ceil(local.postgres_connections / local.pg.budget / local.pg.round_to) * local.pg.round_to))

  # SmithDB's and RustFS's CPU from the model at the peak (sizes.yaml, model.stores); the rest the size's.
  store_cpu_m = { for name, w in local.model.stores : name => max(local.model.min_cpu_m, ceil((w.base + w.per_unit * local.peak) * local.model.headroom * 1000)) }
  # A store of the operator's own runs no pod here, so it leaves the fit.
  store_pods = { for name, p in {
    smithdb  = merge(local.preset.smithdb, { cpu_m = local.store_cpu_m.smithdb, lim_cpu_m = max(local.preset.smithdb.lim_cpu_m, 2 * local.store_cpu_m.smithdb) })
    rustfs   = merge(local.preset.rustfs, { cpu_m = local.store_cpu_m.rustfs, lim_cpu_m = max(local.preset.rustfs.lim_cpu_m, 2 * local.store_cpu_m.rustfs) })
    postgres = merge(local.preset.postgres, { lim_mem_mi = local.preset.postgres.mem_mi })
    redis    = { cpu_m = local.rd.cpu_m, mem_mi = local.redis_limit_mi, lim_cpu_m = local.rd.lim_cpu_m, lim_mem_mi = local.redis_limit_mi }
  } : name => p if !lookup({ smithdb = false, rustfs = local.own.object_store, postgres = local.own.postgres, redis = local.own.redis }, name) }

  # A measured size replaces a pod's whole size, so a measured request never mixes with a modelled limit.
  pods_sized = merge(local.service_pods, { for k, v in local.store_pods : k => { cpu_m = v.cpu_m, mem_mi = v.mem_mi, lim_cpu_m = v.lim_cpu_m, lim_mem_mi = v.lim_mem_mi } }, { for k, v in local.fixed_pods : k => { cpu_m = v.cpu_m, mem_mi = v.mem_mi, lim_cpu_m = v.lim_cpu_m, lim_mem_mi = v.lim_mem_mi } })
  pods       = { for name, p in local.pods_sized : name => lookup(local.s.resources, name, p) }
}

# SIZING.md's computation, the fit. Requests within the share of the machine pods may ask; the volumes on the data disk
# (or with the system on one disk); a peak no higher than the size is rated for.
locals {
  allocatable = {
    cpu_m  = local.machine.cpu * 1000 - local.preset.reserved.cpu_m
    mem_mi = local.machine.memory_gi * 1024 - local.preset.reserved.mem_mi
  }
  allowed = {
    cpu_m  = floor(local.allocatable.cpu_m * local.sizes.max_request_ratio)
    mem_mi = floor(local.allocatable.mem_mi * local.sizes.max_request_ratio)
  }
  requested = {
    cpu_m  = sum([for p in values(local.pods) : p.cpu_m])
    mem_mi = sum([for p in values(local.pods) : p.mem_mi])
  }

  rated_most = max([for size in values(local.sizes.sizes) : size.rated.runs_per_second]...)
  fit_problems = compact([
    !var.platform.fit || local.requested.cpu_m <= local.allowed.cpu_m ? "" : "the pods request ${local.requested.cpu_m}m CPU; the machine allows ${local.allowed.cpu_m}m ((${local.machine.cpu} vCPU - ${local.preset.reserved.cpu_m}m reserved) x ${local.sizes.max_request_ratio})",
    !var.platform.fit || local.requested.mem_mi <= local.allowed.mem_mi ? "" : "the pods request ${local.requested.mem_mi}Mi memory; the machine allows ${local.allowed.mem_mi}Mi ((${local.machine.memory_gi} GiB - ${local.preset.reserved.mem_mi}Mi reserved) x ${local.sizes.max_request_ratio})",
    local.peak <= local.rated.runs_per_second ? "" : local.peak <= local.rated_most
    ? "${local.peak} runs/s is past size ${local.s.size}'s rated ${local.rated.runs_per_second} runs/s of application traffic: a larger size carries it"
    : "${local.peak} runs/s is past every size's rating (xl's ${local.rated_most} runs/s): that is a full deployment, a cloud module (../aws, ../gcp, ../azure)",
  ])
  unknown_overrides = [for name in keys(local.s.resources) : name if !contains(keys(local.pods_sized), name)]

  k8s = {
    for name, p in local.pods : name => {
      requests = { cpu = "${p.cpu_m}m", memory = "${p.mem_mi}Mi" }
      limits   = merge({ memory = "${p.lim_mem_mi}Mi" }, p.lim_cpu_m > 0 ? { cpu = "${p.lim_cpu_m}m" } : {})
    }
  }
}

