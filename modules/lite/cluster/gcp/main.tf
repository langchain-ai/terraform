#------------------------------------------------------------------------------
# One GKE cluster for LangSmith Lite's cluster shape: many single-tenant Lites on one cluster, each
# tenant optionally on a node pool of its own. A network of its own with Cloud NAT (the nodes have no
# public address), a system pool (the cluster's add-ons run there), a shared pool,
# and one pool a tenant. The cluster root installs Lite onto it.
#
# Why not ../../gcp's modules: they install their own ingress, gateway and add-ons, none of which Lite
# runs, and carry their own kubernetes and helm providers; Lite installs one shared Traefik itself.
#------------------------------------------------------------------------------

locals {
  r = var.request

  # GKE's API spells a taint effect in capitals; Kubernetes spells it NoSchedule.
  taint_effects = {
    NoSchedule       = "NO_SCHEDULE"
    PreferNoSchedule = "PREFER_NO_SCHEDULE"
    NoExecute        = "NO_EXECUTE"
  }

  # A pool name is at most 40 characters, lowercase, starting with a letter, so a tenant's name is not
  # always its pool's: "t" and the first 11 hex characters of its sha1, as on AKS. The real name rides in
  # the pool's label.
  pool_names = { for t, _ in local.r.tenant_pools : t => "t${substr(sha1(t), 0, 11)}" }

  # The control plane is regional; every node is in one zone, the region's first. A tenant's volumes are
  # zonal persistent disks: with its nodes in one zone a pod rescheduled after a node is replaced finds
  # its disks, and a one-node pool is one node, where a pool across three zones is three. Every zone of
  # the region, whatever its status, and the cluster ignores a later change: read from the zones that were
  # up, a zone down at a later make up moved every node, dedicated tenants' too, away from their disks.
  zone = sort(data.google_compute_zones.region.names)[0]

  # The node's own disk holds the images of every tenant's pods, as on EKS; the 100 GB default is kept
  # and said.
  boot_disk_gb = 100

  # Pods take a /24 a node at GKE's 110 a node, so a /14 holds 1,024 nodes, as on AKS. Kept apart from
  # each other and from 10.0.0.0/16.
  ranges = {
    nodes    = "10.10.0.0/20"
    pods     = "10.244.0.0/14"
    services = "10.192.0.0/20"
  }
}

data "google_compute_zones" "region" {
  region = local.r.region
}

#--- The network: private nodes, reaching the internet through Cloud NAT --------------------------------------

resource "google_compute_network" "this" {
  name                    = local.r.name
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "nodes" {
  name                     = local.r.name
  network                  = google_compute_network.this.id
  region                   = local.r.region
  ip_cidr_range            = local.ranges.nodes
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = local.ranges.pods
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = local.ranges.services
  }

  # Flow logs as the GCP module keeps them (modules/gcp, networking).
  log_config {
    aggregation_interval = "INTERVAL_10_MIN"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

# The nodes pull every image from public registries (Docker Hub, the chart's own) and Let's Encrypt is
# reached from Traefik's pod: both go out through the NAT.
resource "google_compute_router" "this" {
  name    = local.r.name
  network = google_compute_network.this.id
  region  = local.r.region
}

resource "google_compute_router_nat" "this" {
  name                               = local.r.name
  router                             = google_compute_router.this.name
  region                             = local.r.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

#--- The nodes' identity: Google's least-privileged role for a GKE node, not the Compute default ----------------

# Named for a hash of the cluster's name, as the pools are: an account ID ends in a letter or digit and is
# at most 30 characters, and a long name cut to 30 could end in a hyphen or meet another cluster's in one
# project. The real name rides in the display name.
resource "google_service_account" "nodes" {
  account_id   = "lite-${substr(sha1(local.r.name), 0, 12)}-nodes"
  display_name = "LangSmith Lite nodes: ${local.r.name}"
}

resource "google_project_iam_member" "nodes" {
  project = local.r.project
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.nodes.email}"
}

#--- The cluster ------------------------------------------------------------------------------------------------

resource "google_container_cluster" "this" {
  name                = local.r.name
  location            = local.r.region
  node_locations      = [local.zone]
  network             = google_compute_network.this.id
  subnetwork          = google_compute_subnetwork.nodes.id
  min_master_version  = local.r.kubernetes_version
  resource_labels     = merge(local.r.tags, { "langsmith-lite" = local.r.name })
  deletion_protection = false # make down destroys it, after the cluster's name is typed

  # Every pool is this root's own, so the default one is removed as soon as the cluster is made.
  remove_default_node_pool = true
  initial_node_count       = 1

  # Stable, the channel that carries pins.yaml's minor longest: on Regular GKE moved a cluster to the next
  # minor within weeks, where EKS and AKS hold the one asked for and a box holds k3s's.
  release_channel {
    channel = "STABLE"
  }

  # System and workload logs, and Managed Service for Prometheus, which scrapes the tenants' pods by the
  # chart's annotations, as modules/gcp does.
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    managed_prometheus {
      enabled = true
    }
  }

  # Workload Identity, which GKE_METADATA on every pool needs: a pod reads its own identity from GKE's
  # metadata server and never the node's service account (Trivy GCP-0057; modules/gcp does the same).
  workload_identity_config {
    workload_pool = "${local.r.project}.svc.id.goog"
  }

  # Tenants are isolated by NetworkPolicy, so it must be enforced: Dataplane V2 (Cilium) enforces it, with
  # no network_policy block of its own.
  datapath_provider = "ADVANCED_DATAPATH"
  networking_mode   = "VPC_NATIVE"
  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  # The nodes have no public address; the API server keeps its public endpoint, open to admin_cidrs alone.
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
  }
  master_authorized_networks_config {
    dynamic "cidr_blocks" {
      for_each = local.r.admin_cidrs
      content {
        cidr_block   = cidr_blocks.value
        display_name = "admin"
      }
    }
  }

  addons_config {
    gce_persistent_disk_csi_driver_config {
      enabled = true
    }
    # Backup for GKE's agent, which each tenant's backup plan runs through.
    gke_backup_agent_config {
      enabled = local.r.backup.days > 0
    }
  }

  # The zone is chosen once (local.zone): a cluster never moves its nodes away from its tenants' disks.
  lifecycle {
    ignore_changes = [node_locations]
  }

  depends_on = [google_compute_router_nat.this]
}

locals {
  node_config = {
    disk_size_gb = local.boot_disk_gb
    # Hyperdisk Balanced: the pools are N4 (install/sizes.yaml), which takes no Persistent Disk.
    disk_type       = "hyperdisk-balanced"
    service_account = google_service_account.nodes.email
  }
}

# CriticalAddonsOnly is not tainted: a shared tenant's ingress may run on these nodes too.
resource "google_container_node_pool" "system" {
  name               = "system"
  cluster            = google_container_cluster.this.id
  initial_node_count = local.r.system_pool.min

  autoscaling {
    min_node_count = local.r.system_pool.min
    max_node_count = local.r.system_pool.max
  }

  node_config {
    resource_labels = merge(local.r.tags, { "langsmith-lite" = local.r.name })
    machine_type    = local.r.system_pool.instance_type
    disk_size_gb    = local.node_config.disk_size_gb
    disk_type       = local.node_config.disk_type
    service_account = local.node_config.service_account
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    image_type      = "COS_CONTAINERD"
    labels          = { "langsmith-lite/pool" = "system" }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }
  }

  # The Regular channel upgrades nodes; a tenant's zonal disk follows its pod to the replacement node.
  management {
    auto_repair  = true
    auto_upgrade = true
  }

  depends_on = [google_project_iam_member.nodes]
}

# Tenants on shared nodes. max = 0 means none: every tenant has a pool of its own. GKE's autoscaler moves
# it between min and max, as AKS's does, and min is the nodes the shared tenants' requests need (../shared.tf),
# so it rises as tenants are added. The pool starts at min; after that the autoscaler's floor does the
# growing: initial_node_count replaces the pool when it changes, every shared tenant's node with it.
resource "google_container_node_pool" "shared" {
  count              = local.r.shared_pool.max > 0 ? 1 : 0
  name               = "shared"
  cluster            = google_container_cluster.this.id
  initial_node_count = local.r.shared_pool.min

  autoscaling {
    min_node_count = local.r.shared_pool.min
    max_node_count = local.r.shared_pool.max
  }

  lifecycle {
    ignore_changes = [initial_node_count]
  }

  node_config {
    resource_labels = merge(local.r.tags, { "langsmith-lite" = local.r.name })
    machine_type    = local.r.shared_pool.instance_type
    disk_size_gb    = local.node_config.disk_size_gb
    disk_type       = local.node_config.disk_type
    service_account = local.node_config.service_account
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    image_type      = "COS_CONTAINERD"
    labels          = { "langsmith-lite/pool" = "shared" }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }
  }

  # The Regular channel upgrades nodes; a tenant's zonal disk follows its pod to the replacement node.
  management {
    auto_repair  = true
    auto_upgrade = true
  }

  depends_on = [google_project_iam_member.nodes]
}

# One node a tenant, never scaled: the tenant's Lite is one machine's worth of work, and its taint keeps
# every other tenant's pods off it.
resource "google_container_node_pool" "tenant" {
  for_each   = local.r.tenant_pools
  name       = local.pool_names[each.key]
  cluster    = google_container_cluster.this.id
  node_count = 1

  node_config {
    resource_labels = merge(local.r.tags, { "langsmith-lite" = local.r.name })
    machine_type    = each.value.instance_type
    disk_size_gb    = local.node_config.disk_size_gb
    disk_type       = local.node_config.disk_type
    service_account = local.node_config.service_account
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    image_type      = "COS_CONTAINERD"
    labels          = each.value.labels

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    taint {
      key    = each.value.taint.key
      value  = each.value.taint.value
      effect = local.taint_effects[each.value.taint.effect]
    }
  }

  # The Regular channel upgrades nodes; a tenant's zonal disk follows its pod to the replacement node.
  management {
    auto_repair  = true
    auto_upgrade = true
  }

  depends_on = [google_project_iam_member.nodes]
}

# Each tenant's daily backup, its namespaces and their volumes, kept backup.days, at the hour a box's snapshot
# is taken: Backup for GKE, the cloud's own, so a tenant restores alone (a restore plan names its namespaces).
# A box on a cloud was backed up and a tenant was not.
resource "google_gke_backup_backup_plan" "tenant" {
  for_each = local.r.backup.days > 0 ? local.r.backup.namespaces : {}
  # Left with its backups when the cluster goes, as a box's snapshots outlive it on AWS; they expire by
  # backup_retain_days.
  deletion_policy = "ABANDON"
  name            = trimsuffix(substr("${local.r.name}-${each.key}", 0, 63), "-")
  cluster         = google_container_cluster.this.id
  location        = local.r.region
  labels          = merge(local.r.tags, { "langsmith-lite" = local.r.name, "langsmith-lite-tenant" = each.key })

  retention_policy {
    backup_retain_days = local.r.backup.days
  }
  backup_schedule {
    cron_schedule = "0 3 * * *"
  }
  backup_config {
    include_volume_data = true
    include_secrets     = true
    selected_namespaces {
      namespaces = each.value
    }
  }
}

# Each tenant's record at its own load balancer (request.dns, from dns_zone). The address exists only once the
# tenant's Traefik Service does, after the cluster's own root has installed it, so make up applies this root a
# second time with tenant_addresses; a tenant without an address yet has no record, and one removed loses its
# own (a record left at a released address sent Let's Encrypt's challenge to whoever holds it next, 2026-12-03).
locals {
  tenant_records = local.r.dns == null ? {} : { for name, domain in local.r.dns.domains : name => {
    domain  = domain
    address = var.tenant_addresses[name]
  } if domain != "" && try(var.tenant_addresses[name], "") != "" }
}

resource "google_dns_record_set" "tenant" {
  for_each     = local.tenant_records
  managed_zone = local.r.dns.zone
  name         = "${each.value.domain}."
  type         = "A"
  ttl          = 60
  rrdatas      = [each.value.address]
}
