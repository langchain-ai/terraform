#------------------------------------------------------------------------------
# What the commands and the person read about a box: every output plain data. The bundle and the logins
# are sensitive.
#------------------------------------------------------------------------------

output "instance" {
  value = {
    name      = local.name
    cloud     = var.cloud
    size      = local.plan.size
    namespace = local.ns.langsmith
    label     = local.label
  }
  description = "Which Lite this box holds: its name, where the box comes from, its size, and the label on every object it makes."
}

output "ssh" {
  value       = { host = local.host, user = var.ssh_user != "" ? var.ssh_user : try(var.host.user, null), port = var.ssh_port, host_key = var.ssh_host_key != "" ? trimspace(var.ssh_host_key) : try(var.host.host_key, null) }
  description = "Where the commands reach the box."
}

output "url" {
  value       = module.lite.lite.url
  description = "Where LangSmith answers. localhost: while make access runs."
}

output "namespaces" {
  value       = local.ns
  description = "The Lite's namespaces."
}

output "plan" {
  value = merge(local.plan, {
    disks = {
      system_gi     = local.system_disk_gi
      data_gi       = local.data_disk_gi
      data_separate = local.data_disk_separate
      data_mount    = local.data_mount
      volumes_gi    = local.volumes
      used_pct      = local.data_disk_separate ? floor(100 * local.volumes / max(local.data_disk_gi, 1)) : floor(100 * (local.volumes + local.sizes.system_disk_gi) / local.machine.disk_gi)
      snapshot_days = local.provider_machine ? var.backup_snapshot_days : 0
    }
    fit_problems = local.fit_problems
    cost_usd_a_month = local.cost_usd_a_month == null ? null : merge(local.cost_usd_a_month, {
      total         = ceil(sum([for usd in values(local.cost_usd_a_month) : coalesce(usd, 0)]))
      instance_type = local.instance_type
    })
  })
  description = "The sizing: every pod, the requests against what the machine allows, the disks and volumes, the data it keeps, the retention, the features, the cost on AWS, Azure or Google Cloud and the versions."
}

output "values" {
  value       = module.lite.releases.each
  description = "Each release's chart and Helm values, in install order, with no credential: what the box installs (make values)."
}

output "bundle" {
  value       = local.bundle
  sensitive   = true
  description = "Every file a k3s box installs, by name (bundle.tf). Read by make up."
}

output "logins" {
  value       = module.lite.logins
  sensitive   = true
  description = "Every login on the box. make access prints them and opens the tunnels to the UIs that run."
}

output "host_request" {
  value       = local.host_request
  description = "cloud = aws, azure or gcp: the machine this box needs, which make up hands to box/<cloud>: its type, its disks, who may reach it. Known at plan time, before any machine exists."
}

output "box" {
  value = {
    k3s_version    = module.lite.pins.k3s
    k3s_config     = local.k3s_config
    traefik_values = local.traefik_values
    releases       = module.lite.releases.order
    # The objects made before any release, by kind, namespace and name: what to look for on a box.
    objects = [for o in local.box_objects : "${o.kind}/${try(o.metadata.namespace, "-")}/${o.metadata.name}"]
  }
  description = "What a k3s box gets beside the releases: k3s's version and config, Traefik's settings (make render checks them against k3s's bundled Traefik chart), and the objects made before any release."
}
