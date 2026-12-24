#------------------------------------------------------------------------------
# One Lite, as plain data the shape installs: a box renders it into k3s's bundle (box/bundle.tf), a cluster
# applies it with Helm, once a tenant (cluster/tenants.tf). The Secrets are sensitive; nothing else is.
#------------------------------------------------------------------------------

output "lite" {
  value = {
    name       = local.s.name
    size       = local.s.size
    namespaces = local.ns
    label      = local.instance_label
    url        = local.url
  }
  description = "Which Lite this is: its name, size, namespaces, the label on every object it makes, and where it answers."
}

output "plan" {
  value = {
    size            = local.s.size
    machine         = local.machine
    reserved        = local.preset.reserved
    runs_per_second = local.peak
    readers         = local.readers
    requested       = local.requested
    allocatable     = local.allocatable
    allowed         = local.allowed
    used_pct = {
      cpu    = floor(100 * local.requested.cpu_m / local.allowed.cpu_m)
      memory = floor(100 * local.requested.mem_mi / local.allowed.mem_mi)
    }
    fit_problems      = local.fit_problems
    unknown_overrides = local.unknown_overrides
    volumes_gi        = local.volumes
    volumes_total_gi  = local.volumes_gi
    # The merge timing and the ingest workers, so a run's plan.json says what it ran with.
    smithdb_merge          = local.smithdb_merge
    ingest_workers_per_cpu = local.s.ingest_workers_per_cpu
    # The size's rating: the peak rate of application traffic and the readers it stands behind.
    rated = local.rated
    data = {
      runs_a_day               = floor(local.runs_a_day)
      payload_kib_per_run      = local.s.payload_kib_per_run
      kb_a_run                 = local.kb
      redis_maxmemory_mi       = local.redis_maxmemory_mi
      redis_expiry_hours       = local.s.redis_runs_expiry_hours
      redis_stall_hours        = local.rd.stall_hours
      postgres_max_connections = local.postgres_max_connections
    }
    retention = {
      short_days    = local.short_ttl
      long_days     = local.long_ttl
      extended_pct  = local.s.extended_retention_pct
      metrics_days  = local.s.prometheus_retention_days
      set_by_person = local.retention_set
    }
    features = local.features
    # Which stores are the operator's (settings.stores) and which run in the cluster, by the StatefulSet the
    # datastores chart names for it: what a box waits for before LangSmith installs.
    stores = {
      own        = [for k, v in local.own : k if v]
      in_cluster = [for s in [["postgres", "postgres-langsmith"], ["redis", "redis-langsmith"], ["object_store", "rustfs"]] : s[1] if !local.own[s[0]]]
    }
    pods     = local.pods
    k8s      = local.k8s
    releases = local.release_order
    versions = merge(local.chart_version, { k3s = local.pins.k3s, mission_control_images = local.mission_control_tag })
  }
  description = "The sizing: every pod, the requests against what the machine allows, the volumes, the data it keeps, the retention, the features and the versions."
}

output "releases" {
  value = {
    order = local.release_order
    each = {
      for name, r in local.releases : name => { chart = r.source, namespace = r.namespace, values = r.values, layer = r.layer }
    }
    datastores_tgz = local.datastores_tgz
  }
  description = "Each release's chart, namespace and Helm values, in install order, with no credential (make values prints them)."
}

output "objects" {
  value       = local.cluster_objects
  description = "What goes on before any release: the Lite's namespaces, its network policies and its stores' priority class."
}

output "secrets" {
  value       = { manifests = values(local.secret_manifests), yaml = local.secrets_yaml }
  sensitive   = true
  description = "Every Secret the releases read, as Kubernetes objects and as one YAML document: generated credentials and the license key."
}

output "logins" {
  value = merge(
    { langsmith = { url = local.url, user = local.s.admin_email, password = local.secret.admin } },
    local.features.observability ? { grafana = { url = "http://localhost:3000", user = "admin", password = local.secret.grafana_admin } } : {},
    local.features.mission_control ? { mission_control = { url = "http://localhost:3001", user = "admin", password = local.secret.mission_control } } : {},
  )
  sensitive   = true
  description = "Every login it has. make access prints them."
}

output "pins" {
  value = {
    k3s        = local.pins.k3s
    images     = local.pins.images
    dashboards = local.pins.dashboards
  }
  description = "The versions pins.yaml holds beside the charts: k3s and the images a shape runs itself."
}

output "setting_keys" {
  value       = keys(var.settings)
  description = "The accepted top-level settings keys."
}

output "settings" {
  value       = var.settings
  description = "The settings with every default filled in: what a shape reads of them (its access mode, its name)."
}

output "missing_credentials" {
  value = concat(
    local.own.postgres && nonsensitive(local.cred.postgres_password == "") ? ["postgres_password"] : [],
    local.own.redis && nonsensitive(local.cred.redis_password == "") ? ["redis_password"] : [],
    local.own.object_store && nonsensitive(local.cred.object_store_access_key == "") ? ["object_store_access_key"] : [],
    local.own.object_store && local.object_store.type == "s3" && nonsensitive(local.cred.object_store_secret_key == "") ? ["object_store_secret_key"] : [],
  )
  description = "The store_credentials a store of the operator's own needs and was not given: the shapes refuse to plan with any."
}
