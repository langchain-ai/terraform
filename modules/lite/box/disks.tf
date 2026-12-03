#------------------------------------------------------------------------------
# A box's disks and what the box costs: SIZING.md's computation, the disks and the cost. The pods' fit is
# the Lite's (install/sizing.tf); whether its volumes fit is the box's, which holds them.
#------------------------------------------------------------------------------

locals {
  sizes   = yamldecode(file("${path.module}/../install/sizes.yaml"))
  plan    = module.lite.plan
  machine = local.plan.machine
  volumes = local.plan.volumes_total_gi

  # Where the volumes live: on a provider's machine a data disk of their own; on bare metal data_path if
  # set; else the system's disk.
  provider_machine   = var.cloud != "baremetal"
  data_disk_separate = local.provider_machine || var.data_path != ""
  fill               = local.sizes.disk_fill_max
  # A provider's data disk only grows: EBS refuses a smaller size, so every later make up failed once a
  # setting lowered the plan's, and Azure plans a smaller managed disk as a new one, without the stores on
  # it. The disk as it is comes back from box/<cloud> in var.host.
  data_disk_now_gi = try(coalesce(var.host.data_disk_gi, 0), 0)
  data_disk_gi = (
    local.provider_machine ? max(coalesce(var.data_disk_gi, ceil(local.volumes / local.fill / 10) * 10), local.data_disk_now_gi) :
    var.data_path != "" ? try(local.machine.data_disk_gi, 0) : 0
  )
  system_disk_gi = local.provider_machine ? local.sizes.system_disk_gi : local.machine.disk_gi

  disk_problem = local.data_disk_separate ? (
    local.volumes <= local.data_disk_gi * local.fill ? "" : "the volumes need ${local.volumes} GiB, which may fill the data disk to ${local.fill * 100}%: it needs ${ceil(local.volumes / local.fill)} GiB, and has ${local.data_disk_gi}${var.data_path != "" ? " (machine.data_disk_gi)" : ""}"
    ) : (
    local.volumes + local.sizes.system_disk_gi <= local.machine.disk_gi * local.fill ? "" : "the volumes and the system need ${local.volumes + local.sizes.system_disk_gi} GiB, which may fill the disk to ${local.fill * 100}%: it needs ${ceil((local.volumes + local.sizes.system_disk_gi) / local.fill)} GiB, and has ${local.machine.disk_gi} (the object store alone ${local.plan.volumes_gi.object_store} GiB for ${local.plan.data.runs_a_day} runs a day kept ${local.plan.retention.short_days} days)"
  )
  # The data disk's provisioned IOPS (io2, Premium SSD v2, Hyperdisk Balanced) and MB/s (the latter two), from
  # the size's rating (sizes.yaml, data_disk).
  data_disk_spec = try(local.sizes.data_disk[var.cloud], null)
  data_disk_iops = try(max(local.data_disk_spec.iops_min, ceil(local.plan.rated.runs_per_second * local.data_disk_spec.iops_per_run)), 0)
  data_disk_mbps = try(max(local.data_disk_spec.mbps_min, ceil(local.plan.rated.runs_per_second * local.data_disk_spec.mbps_per_run)), 0)
  # The largest single disk each provider makes: io2, Premium SSD v2 and Hyperdisk Balanced, 64 TiB. Past it the apply
  # would fail after the machine was made.
  disk_max_gi      = { for cloud, d in local.sizes.data_disk : cloud => d.max_gi }
  disk_max_problem = local.provider_machine && local.data_disk_gi > local.disk_max_gi[var.cloud] ? "the data disk needs ${local.data_disk_gi} GiB, past ${var.cloud}'s largest single disk (${local.disk_max_gi[var.cloud]} GiB): shorten short_ttl_days or query_hot_days, or use a smaller size" : ""
  fit_problems     = compact(concat(local.plan.fit_problems, [local.disk_problem, local.disk_max_problem]))
}

# SIZING.md, The cost: what a provider's machine costs a month at its list prices; none for bare metal.
locals {
  hours         = local.sizes.prices.hours_a_month
  price         = try(local.sizes.prices[var.cloud], null)
  instance_type = var.instance_type != "" ? var.instance_type : try(local.sizes.sizes[local.plan.size][var.cloud], "")
  # No list price (an instance_type sizes.yaml does not price) is unknown, not free: read as 0, the estimate
  # silently dropped the machine, $341 a month against about $525 for an Azure box on E4s_v3.
  hourly = try(coalesce(var.hourly_usd, local.price.instance_hourly_usd[local.instance_type]), null)
  # Azure bills the system disk, a Premium SSD, by the smallest tier at least its size; the data disk, Premium
  # SSD v2, by what is provisioned: GiB, and IOPS and MB/s past what is free.
  azure_system_disk_usd = var.cloud != "azure" ? 0 : [for t in local.price.premium_ssd_tiers : t[1] if t[0] >= local.sizes.system_disk_gi][0]
  azure_data_disk_usd = var.cloud != "azure" ? 0 : (
    local.data_disk_gi * local.price.premium_ssd_v2.gib_month_usd
    + max(0, local.data_disk_iops - local.price.premium_ssd_v2.iops_free) * local.price.premium_ssd_v2.iops_month_usd
    + max(0, local.data_disk_mbps - local.price.premium_ssd_v2.mbps_free) * local.price.premium_ssd_v2.mbps_month_usd
  )
  # Google Cloud bills both disks, Hyperdisk Balanced, by what is provisioned; the system disk is provisioned
  # at the free 3,000 IOPS and 140 MiB/s (box/gcp), so only its GiB.
  gcp_disks_usd = var.cloud != "gcp" ? 0 : (
    (local.sizes.system_disk_gi + local.data_disk_gi) * local.price.hyperdisk_balanced.gib_month_usd
    + max(0, local.data_disk_iops - local.price.hyperdisk_balanced.iops_free) * local.price.hyperdisk_balanced.iops_month_usd
    + max(0, local.data_disk_mbps - local.price.hyperdisk_balanced.mbps_free) * local.price.hyperdisk_balanced.mbps_month_usd
  )
  cost_usd_a_month = local.price == null ? null : {
    instance = local.hourly == null ? null : local.hourly * local.hours
    disks = var.cloud == "aws" ? local.sizes.system_disk_gi * local.price.gp3_gb_month_usd + local.data_disk_gi * local.price.io2_gb_month_usd + local.data_disk_iops * local.price.io2_iops_month_usd : (
      var.cloud == "gcp" ? local.gcp_disks_usd :
      local.azure_system_disk_usd + local.azure_data_disk_usd
    )
    # Snapshots are incremental: the first holds the data in use, the rest what changed. The volumes'
    # planned size is the bound.
    snapshots = var.backup_snapshot_days > 0 ? local.volumes * local.price.snapshot_gb_month_usd : 0
    address   = local.price.public_ipv4_hourly_usd * local.hours
  }
}
