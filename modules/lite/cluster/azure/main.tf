#------------------------------------------------------------------------------
# One AKS cluster for LangSmith Lite's cluster shape: many single-tenant Lites on one cluster, each
# tenant optionally on a node pool of its own. A lean root on purpose, not azure/infra/modules/k8s-cluster:
# that module carries its own helm provider, so it cannot sit beside the cluster root's, and installs its
# own ingress, where Lite installs one shared Traefik itself. Everything is in one resource group named
# for the cluster.
#------------------------------------------------------------------------------

locals {
  r    = var.request
  tags = merge(local.r.tags, { "langsmith-lite" = local.r.name })

  # A Linux user pool name is lowercase alphanumeric, at most 12 characters, so a tenant's name cannot be
  # its pool's: "t" and the first 11 hex characters of its sha1. The real name rides in the pool's label.
  pool_names = { for t, _ in local.r.tenant_pools : t => "t${substr(sha1(t), 0, 11)}" }
  # Twelve characters at most, as a pool's name, and never another pool's.
  rotation_names = { for t, _ in local.r.tenant_pools : t => "r${substr(sha1(t), 0, 11)}" }

  # AKS allows 100 node pools a cluster (Microsoft's quotas page); the system pool and the shared pool
  # count against it.
  pool_limit = 100
  pools_used = length(local.r.tenant_pools) + 1 + (local.r.shared_pool.max > 0 ? 1 : 0)
}

# The install's resource group: its own, or one an administrator made and handed the operator's roles at
# (resource_group), so the operator reaches that group and nothing else of the subscription.
resource "azurerm_resource_group" "this" {
  count    = local.r.resource_group == "" ? 1 : 0
  name     = local.r.name
  location = local.r.region
  tags     = local.tags
}

data "azurerm_resource_group" "given" {
  count = local.r.resource_group != "" ? 1 : 0
  name  = local.r.resource_group
}

locals {
  rg = {
    name     = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].name : azurerm_resource_group.this[0].name
    location = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].location : azurerm_resource_group.this[0].location
    id       = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].id : azurerm_resource_group.this[0].id
  }
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  dns_prefix          = local.r.name
  kubernetes_version  = local.r.kubernetes_version
  tags                = local.tags

  # The deploy workflow uses the local-account kubeconfig. Disable local accounts only together
  # with Entra authentication and operator authorization; the API allowlist does not rotate this credential.
  local_account_disabled = false
  # Kubernetes RBAC on, said rather than left to the provider's default: the operator's access and every
  # tenant's ServiceAccounts rest on it.
  role_based_access_control_enabled = true

  identity {
    type = "SystemAssigned"
  }

  # CriticalAddonsOnly is not tainted: a shared tenant's ingress and the cluster's add-ons run on these nodes too.
  # The system pool is rotated through a temporary pool when its machine changes, as ../../azure's is: without
  # it a new system_instance_type replaced the cluster, and its node resource group, every tenant's disk in it.
  # In the tenants' zone, so nothing a tenant runs is ever placed in a zone its volumes cannot reach.
  default_node_pool {
    name                        = "system"
    temporary_name_for_rotation = "systemtmp"
    vm_size                     = local.r.system_pool.instance_type
    zones                       = [local.r.zone]
    auto_scaling_enabled        = true
    min_count                   = local.r.system_pool.min
    max_count                   = local.r.system_pool.max
    tags                        = local.tags
  }

  # The disk CSI driver makes the tenants' volumes and its snapshot controller takes their backups' snapshots
  # (Azure Backup for AKS asks for both).
  storage_profile {
    disk_driver_enabled         = true
    snapshot_controller_enabled = true
  }

  # Tenants are isolated by NetworkPolicy, so it must be enforced: Cilium is, and the Azure plugin's own
  # policy engines are not as wide in what they support. In overlay each node takes a /24 of the pod CIDR,
  # so 10.244.0.0/16 (the default) holds 256 nodes; a /14 holds 1,024. Kept outside the service range
  # and outside 10.0.0.0/16, the range an AKS-made network defaults to.
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    pod_cidr            = "10.244.0.0/14"
    service_cidr        = "10.192.0.0/16"
    dns_service_ip      = "10.192.0.10"
  }

  api_server_access_profile {
    authorized_ip_ranges = local.r.admin_cidrs
  }

  # A tenant over the limit fails at the 101st pool's apply, after the others were made.
  lifecycle {
    precondition {
      condition     = local.pools_used <= local.pool_limit
      error_message = "AKS allows at most 100 node pools a cluster and this request needs ${local.pools_used} (one per tenant, plus the system pool and the shared pool). Split the tenants over more clusters."
    }
  }
}

resource "azurerm_log_analytics_workspace" "audit" {
  name                = "${local.r.name}-audit"
  location            = local.rg.location
  resource_group_name = local.rg.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = local.tags
}

resource "azurerm_monitor_diagnostic_setting" "aks_audit" {
  name                           = "kube-audit"
  target_resource_id             = azurerm_kubernetes_cluster.this.id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.audit.id
  log_analytics_destination_type = "Dedicated"

  enabled_log {
    category = "kube-audit"
  }
}

# The tenants' pools are in one zone: their Premium SSD v2 volumes attach only there, and a node replaced in
# another zone could not reach its tenant's disks (EKS pins a subnet, GKE a zone, for the same reason). Each
# node's disk 100 GB, as EKS's and GKE's.
# Tenants on shared nodes. max = 0 means none: every tenant has a pool of its own.
resource "azurerm_kubernetes_cluster_node_pool" "shared" {
  count                 = local.r.shared_pool.max > 0 ? 1 : 0
  name                  = "shared"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  # A new machine type cycles the pool through a temporary one, as the system pool does; without the name the
  # change could not be applied in place (Robin, @robin-agent, terraform#591).
  temporary_name_for_rotation = "sharedtmp"
  vm_size                     = local.r.shared_pool.instance_type
  zones                       = [local.r.zone]
  os_disk_size_gb             = 100
  node_labels                 = { "langsmith-lite/pool" = "shared" }
  auto_scaling_enabled        = true
  min_count                   = local.r.shared_pool.min
  max_count                   = local.r.shared_pool.max
  tags                        = local.tags
}

# One node a tenant, never scaled: the tenant's Lite is one machine's worth of work, and its taint keeps
# every other tenant's pods off it.
resource "azurerm_kubernetes_cluster_node_pool" "tenant" {
  for_each                    = local.r.tenant_pools
  name                        = local.pool_names[each.key]
  kubernetes_cluster_id       = azurerm_kubernetes_cluster.this.id
  temporary_name_for_rotation = local.rotation_names[each.key]
  vm_size                     = each.value.instance_type
  zones                       = [local.r.zone]
  os_disk_size_gb             = 100
  node_count                  = 1
  node_labels                 = each.value.labels
  node_taints                 = ["${each.value.taint.key}=${each.value.taint.value}:${each.value.taint.effect}"]
  tags                        = local.tags
}

# Each tenant's daily backup: Azure Backup for AKS, the cloud's own, backs up a tenant's namespaces and the
# snapshots of their disks at the hour a box's backup runs, and restores that tenant alone. A box on Azure was
# backed up and a tenant was not. Built as the azurerm provider's own example builds it: the backup extension
# writes to a storage account, the vault reaches the cluster through Trusted Access, and the roles are the ones
# Microsoft lists for the vault, the cluster and the extension (Azure Backup for AKS, backup concepts).
locals {
  backup = local.r.backup.days > 0
}

data "azurerm_client_config" "current" {}

# The tenants' snapshots' group: its own, or one an administrator made beside the install's group.
resource "azurerm_resource_group" "snapshots" {
  count    = local.backup && local.r.snapshot_resource_group == "" ? 1 : 0
  name     = "${local.r.name}-snapshots"
  location = local.rg.location
  tags     = local.tags
}

data "azurerm_resource_group" "snapshots" {
  count = local.backup && local.r.snapshot_resource_group != "" ? 1 : 0
  name  = local.r.snapshot_resource_group
}

locals {
  snapshots_rg = !local.backup ? null : {
    name = local.r.snapshot_resource_group != "" ? data.azurerm_resource_group.snapshots[0].name : azurerm_resource_group.snapshots[0].name
    id   = local.r.snapshot_resource_group != "" ? data.azurerm_resource_group.snapshots[0].id : azurerm_resource_group.snapshots[0].id
  }
}

resource "azurerm_data_protection_backup_vault" "tenants" {
  count               = local.backup ? 1 : 0
  name                = "${local.r.name}-tenants"
  resource_group_name = local.rg.name
  location            = local.rg.location
  datastore_type      = "VaultStore"
  redundancy          = "LocallyRedundant"
  # Off, as an Azure box's vault: soft-deleted backups held the resource group past make down. A subscription
  # whose policy requires it sets backup_soft_delete.
  soft_delete = local.r.backup.soft_delete
  tags        = local.tags

  identity {
    type = "SystemAssigned"
  }
}

# A storage account name is 3 to 24 lowercase letters and digits, unique in Azure: the cluster's name hashed.
resource "azurerm_storage_account" "backup" {
  count                             = local.backup ? 1 : 0
  name                              = "lite${substr(sha1("${data.azurerm_client_config.current.subscription_id}/${local.r.name}"), 0, 20)}"
  resource_group_name               = local.rg.name
  location                          = local.rg.location
  account_kind                      = "StorageV2"
  account_tier                      = "Standard"
  account_replication_type          = "LRS"
  min_tls_version                   = "TLS1_2"
  allow_nested_items_to_be_public   = false
  infrastructure_encryption_enabled = true
  tags                              = local.tags
}

resource "azurerm_storage_container" "backup" {
  count                 = local.backup ? 1 : 0
  name                  = "tenants"
  storage_account_id    = azurerm_storage_account.backup[0].id
  container_access_type = "private"
}

resource "azurerm_kubernetes_cluster_extension" "backup" {
  count             = local.backup ? 1 : 0
  name              = "azure-aks-backup"
  cluster_id        = azurerm_kubernetes_cluster.this.id
  extension_type    = "Microsoft.DataProtection.Kubernetes"
  release_train     = "stable"
  release_namespace = "dataprotection-microsoft"
  configuration_settings = {
    "configuration.backupStorageLocation.bucket"                = azurerm_storage_container.backup[0].name
    "configuration.backupStorageLocation.config.resourceGroup"  = local.rg.name
    "configuration.backupStorageLocation.config.storageAccount" = azurerm_storage_account.backup[0].name
    "configuration.backupStorageLocation.config.subscriptionId" = data.azurerm_client_config.current.subscription_id
    "credentials.tenantId"                                      = data.azurerm_client_config.current.tenant_id
  }
}

resource "azurerm_kubernetes_cluster_trusted_access_role_binding" "backup" {
  count                 = local.backup ? 1 : 0
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  name                  = "backup"
  roles                 = ["Microsoft.DataProtection/backupVaults/backup-operator"]
  source_resource_id    = azurerm_data_protection_backup_vault.tenants[0].id
}

locals {
  backup_roles = !local.backup ? {} : {
    extension_on_storage   = { role = "Storage Account Contributor", scope = azurerm_storage_account.backup[0].id, principal = azurerm_kubernetes_cluster_extension.backup[0].aks_assigned_identity[0].principal_id }
    vault_reads_cluster    = { role = "Reader", scope = azurerm_kubernetes_cluster.this.id, principal = azurerm_data_protection_backup_vault.tenants[0].identity[0].principal_id }
    vault_reads_snapshots  = { role = "Reader", scope = local.snapshots_rg.id, principal = azurerm_data_protection_backup_vault.tenants[0].identity[0].principal_id }
    vault_takes_snapshots  = { role = "Disk Snapshot Contributor", scope = local.snapshots_rg.id, principal = azurerm_data_protection_backup_vault.tenants[0].identity[0].principal_id }
    vault_operates_disks   = { role = "Data Operator for Managed Disks", scope = local.snapshots_rg.id, principal = azurerm_data_protection_backup_vault.tenants[0].identity[0].principal_id }
    vault_on_storage       = { role = "Storage Blob Data Contributor", scope = azurerm_storage_account.backup[0].id, principal = azurerm_data_protection_backup_vault.tenants[0].identity[0].principal_id }
    cluster_owns_snapshots = { role = "Contributor", scope = local.snapshots_rg.id, principal = azurerm_kubernetes_cluster.this.identity[0].principal_id }
  }
}

resource "azurerm_role_assignment" "backup" {
  for_each             = local.backup_roles
  scope                = each.value.scope
  role_definition_name = each.value.role
  principal_id         = each.value.principal
  principal_type       = "ServicePrincipal"
}

resource "azurerm_data_protection_backup_policy_kubernetes_cluster" "daily" {
  count                           = local.backup ? 1 : 0
  name                            = "daily"
  resource_group_name             = local.rg.name
  vault_name                      = azurerm_data_protection_backup_vault.tenants[0].name
  backup_repeating_time_intervals = ["R/2026-01-01T03:00:00+00:00/P1D"]

  default_retention_rule {
    life_cycle {
      duration        = "P${local.r.backup.days}D"
      data_store_type = "OperationalStore"
    }
  }
}

resource "azurerm_data_protection_backup_instance_kubernetes_cluster" "tenant" {
  for_each                     = local.backup ? local.r.backup.namespaces : {}
  name                         = each.key
  location                     = local.rg.location
  vault_id                     = azurerm_data_protection_backup_vault.tenants[0].id
  kubernetes_cluster_id        = azurerm_kubernetes_cluster.this.id
  snapshot_resource_group_name = local.snapshots_rg.name
  backup_policy_id             = azurerm_data_protection_backup_policy_kubernetes_cluster.daily[0].id

  backup_datasource_parameters {
    included_namespaces              = each.value
    cluster_scoped_resources_enabled = false
    volume_snapshot_enabled          = true
  }

  depends_on = [azurerm_role_assignment.backup, azurerm_kubernetes_cluster_trusted_access_role_binding.backup]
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

# The zone is <resource group>/<zone>; a record's name is the domain within it, @ at its apex.
locals {
  dns_zone_group = local.r.dns == null ? "" : split("/", local.r.dns.zone)[0]
  dns_zone_name  = local.r.dns == null ? "" : split("/", local.r.dns.zone)[1]
}

resource "azurerm_dns_a_record" "tenant" {
  for_each            = local.tenant_records
  name                = each.value.domain == local.dns_zone_name ? "@" : trimsuffix(each.value.domain, ".${local.dns_zone_name}")
  zone_name           = local.dns_zone_name
  resource_group_name = local.dns_zone_group
  ttl                 = 60
  records             = [each.value.address]
  tags                = local.tags

  lifecycle {
    precondition {
      condition     = each.value.domain == local.dns_zone_name || endswith(each.value.domain, ".${local.dns_zone_name}")
      error_message = "tenant ${each.key}'s domain ${each.value.domain} is not inside the dns_zone ${local.dns_zone_name}."
    }
  }
}
