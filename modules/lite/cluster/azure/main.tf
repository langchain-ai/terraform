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

  # AKS allows 100 node pools a cluster (Microsoft's quotas page); the system pool and the shared pool
  # count against it.
  pool_limit = 100
  pools_used = length(local.r.tenant_pools) + 1 + (local.r.shared_pool.max > 0 ? 1 : 0)
}

resource "azurerm_resource_group" "this" {
  name     = local.r.name
  location = local.r.region
  tags     = local.tags
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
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

  # CriticalAddonsOnly is not tainted: the shared ingress and observability run on these nodes too.
  default_node_pool {
    name                 = "system"
    vm_size              = local.r.system_pool.instance_type
    auto_scaling_enabled = true
    min_count            = local.r.system_pool.min
    max_count            = local.r.system_pool.max
    tags                 = local.tags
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
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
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
  vm_size               = local.r.shared_pool.instance_type
  zones                 = [local.r.zone]
  os_disk_size_gb       = 100
  auto_scaling_enabled  = true
  min_count             = local.r.shared_pool.min
  max_count             = local.r.shared_pool.max
  tags                  = local.tags
}

# One node a tenant, never scaled: the tenant's Lite is one machine's worth of work, and its taint keeps
# every other tenant's pods off it.
resource "azurerm_kubernetes_cluster_node_pool" "tenant" {
  for_each              = local.r.tenant_pools
  name                  = local.pool_names[each.key]
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  vm_size               = each.value.instance_type
  zones                 = [local.r.zone]
  os_disk_size_gb       = 100
  node_count            = 1
  node_labels           = each.value.labels
  node_taints           = ["${each.value.taint.key}=${each.value.taint.value}:${each.value.taint.effect}"]
  tags                  = local.tags
}
