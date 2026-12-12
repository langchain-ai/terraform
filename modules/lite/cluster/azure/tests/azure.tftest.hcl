# The Azure cluster from the cluster root's request: the version and region asked for with Cilium
# enforcing NetworkPolicy, a pool a tenant with its label and taint, no shared pool at max = 0, the
# 100-pool limit, and the API server never open to the world. No Azure credentials: every call is mocked.

mock_provider "azurerm" {
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test" }
  }
  mock_resource "azurerm_kubernetes_cluster" {
    defaults = {
      id              = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.ContainerService/managedClusters/lite-test"
      fqdn            = "lite-test-abc123.hcp.eastus.azmk8s.io"
      kube_config_raw = "apiVersion: v1\nkind: Config\n"
    }
  }
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.OperationalInsights/workspaces/lite-test-audit" }
  }
  mock_resource "azurerm_kubernetes_cluster_node_pool" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.ContainerService/managedClusters/lite-test/agentPools/pool" }
  }
}

variables {
  request = {
    cloud       = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
    admin_cidrs = ["203.0.113.7/32"]
    system_pool = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
    shared_pool = { instance_type = "Standard_E8s_v5", nodes = 3, min = 1, max = 4 }
    tenant_pools = {
      "acme-prod" = { instance_type = "Standard_E4s_v5", labels = { "langsmith-lite/tenant" = "acme-prod" }, taint = { key = "langsmith-lite/tenant", value = "acme-prod", effect = "NoSchedule" } }
    }
  }
}

run "the_cluster_is_the_version_and_region_asked_for_and_enforces_cilium_policy" {
  command = plan
  assert {
    condition     = azurerm_kubernetes_cluster.this.kubernetes_version == "1.35" && azurerm_kubernetes_cluster.this.location == "eastus" && azurerm_resource_group.this[0].name == "lite-test"
    error_message = "the cluster should be Kubernetes 1.35 in eastus, in a resource group named for it."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.network_profile[0].network_policy == "cilium" && azurerm_kubernetes_cluster.this.network_profile[0].network_data_plane == "cilium" && azurerm_kubernetes_cluster.this.network_profile[0].network_plugin_mode == "overlay"
    error_message = "tenants are isolated by NetworkPolicy, so Cilium must enforce it."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.this.api_server_access_profile[0].authorized_ip_ranges == toset(["203.0.113.7/32"]) && azurerm_kubernetes_cluster.this.tags["langsmith-lite"] == "lite-test"
    error_message = "the API server should be open to admin_cidrs only, and the cluster tagged for the install."
  }
}

run "each_tenant_gets_a_pool_with_its_label_and_taint_and_a_short_name" {
  command = apply
  assert {
    condition     = length(azurerm_kubernetes_cluster_node_pool.tenant) == 1 && azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].node_labels["langsmith-lite/tenant"] == "acme-prod" && azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].node_taints == tolist(["langsmith-lite/tenant=acme-prod:NoSchedule"]) && azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].node_count == 1
    error_message = "a tenant's pool should be one node with its label and a NoSchedule taint."
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].zones == toset(["1"]) && azurerm_kubernetes_cluster_node_pool.shared[0].zones == toset(["1"]) && azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].os_disk_size_gb == 100
    error_message = "the tenants' pools should be in one zone, where their Premium SSD v2 volumes attach, each node's disk 100 GB."
  }
  assert {
    condition     = length(output.cluster.tenant_pools["acme-prod"]) <= 12 && can(regex("^[a-z0-9]+$", output.cluster.tenant_pools["acme-prod"]))
    error_message = "a pool name should be lowercase alphanumeric, at most 12 characters."
  }
  assert {
    condition = (
      azurerm_monitor_diagnostic_setting.aks_audit.target_resource_id == azurerm_kubernetes_cluster.this.id
      && azurerm_monitor_diagnostic_setting.aks_audit.log_analytics_workspace_id == azurerm_log_analytics_workspace.audit.id
      && azurerm_monitor_diagnostic_setting.aks_audit.log_analytics_destination_type == "Dedicated"
      && one(azurerm_monitor_diagnostic_setting.aks_audit.enabled_log).category == "kube-audit"
      && azurerm_log_analytics_workspace.audit.retention_in_days == 30
    )
    error_message = "AKS audit logs must go to a dedicated table in the cluster's 30-day Log Analytics workspace."
  }
  assert {
    condition     = output.cluster.csi_provisioner == "disk.csi.azure.com" && output.cluster.name == "lite-test"
    error_message = "the cluster output should name the cluster and the disk CSI driver."
  }
}

run "no_shared_pool_when_its_max_is_zero" {
  command = plan
  variables {
    request = {
      cloud        = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool  = { instance_type = "Standard_E8s_v5", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  assert {
    condition     = length(azurerm_kubernetes_cluster_node_pool.shared) == 0
    error_message = "shared_pool.max = 0 should make no shared pool."
  }
}

run "ninety_nine_tenants_pass_the_pool_limit_by_one_with_the_shared_pool" {
  command = plan
  variables {
    request = {
      cloud        = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool  = { instance_type = "Standard_E8s_v5", nodes = 3, min = 1, max = 4 }
      tenant_pools = { for i in range(99) : "t-${i}" => { instance_type = "Standard_E4s_v5", labels = { tenant = "t-${i}" }, taint = { key = "tenant", value = "t-${i}", effect = "NoSchedule" } } }
    }
  }
  expect_failures = [azurerm_kubernetes_cluster.this]
}

run "an_aws_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud        = "aws", name = "lite-test", region = "us-east-1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "m6i.xlarge", min = 2, max = 3 }
      shared_pool  = { instance_type = "r7i.2xlarge", nodes = 3, min = 1, max = 4 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

run "an_open_api_server_is_refused" {
  command = plan
  variables {
    request = {
      cloud        = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs  = ["0.0.0.0/0"]
      system_pool  = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool  = { instance_type = "Standard_E8s_v5", nodes = 3, min = 1, max = 4 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

# Each tenant's daily backup: Azure Backup for AKS, a backup instance a tenant on its own namespaces, with the
# role assignments Microsoft lists, the snapshot controller on.
run "each_tenant_gets_its_own_backup_instance" {
  command = plan
  variables {
    request = {
      cloud       = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs = ["203.0.113.7/32"]
      system_pool = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool = { instance_type = "Standard_E8s_v5", nodes = 3, min = 1, max = 4 }
      tenant_pools = {
        "acme-prod" = { instance_type = "Standard_E4s_v5", labels = { "langsmith-lite/tenant" = "acme-prod" }, taint = { key = "langsmith-lite/tenant", value = "acme-prod", effect = "NoSchedule" } }
      }
      backup = { days = 7, namespaces = { acme = ["acme", "acme-data"], beta = ["beta", "beta-data"] } }
    }
  }
  assert {
    condition = (
      length(azurerm_data_protection_backup_instance_kubernetes_cluster.tenant) == 2 &&
      one(azurerm_data_protection_backup_instance_kubernetes_cluster.tenant["acme"].backup_datasource_parameters).included_namespaces == tolist(["acme", "acme-data"]) &&
      one(azurerm_data_protection_backup_instance_kubernetes_cluster.tenant["acme"].backup_datasource_parameters).volume_snapshot_enabled &&
      azurerm_data_protection_backup_policy_kubernetes_cluster.daily[0].backup_repeating_time_intervals == tolist(["R/2026-01-01T03:00:00+00:00/P1D"]) &&
      one(azurerm_data_protection_backup_policy_kubernetes_cluster.daily[0].default_retention_rule[0].life_cycle).duration == "P7D" &&
      length(azurerm_role_assignment.backup) == 7 &&
      azurerm_kubernetes_cluster.this.storage_profile[0].snapshot_controller_enabled
    )
    error_message = "each tenant should have a daily Azure Backup for AKS instance of its own namespaces and volumes, kept 7 days, with the seven role assignments Microsoft lists."
  }
}

# Resource groups an administrator made: the cluster goes in the one given and the snapshots in the other, Lite
# makes neither, and its role assignments on snapshots are scoped to the snapshots' group, so the operator's roles never need the
# subscription.
run "given_resource_groups_hold_the_cluster_and_its_snapshots" {
  command = plan
  override_data {
    target = data.azurerm_resource_group.given[0]
    values = { name = "team-lite", location = "eastus", id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/team-lite" }
  }
  override_data {
    target = data.azurerm_resource_group.snapshots[0]
    values = { name = "team-lite-snapshots", location = "eastus", id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/team-lite-snapshots" }
  }
  variables {
    request = {
      cloud                   = "azure", name = "lite-test", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs             = ["203.0.113.7/32"]
      resource_group          = "team-lite"
      snapshot_resource_group = "team-lite-snapshots"
      system_pool             = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool             = { instance_type = "Standard_E8s_v5", nodes = 1, min = 1, max = 2 }
      tenant_pools            = {}
      backup                  = { days = 7, namespaces = { acme = ["acme", "acme-data"] } }
    }
  }
  assert {
    condition = (
      length(azurerm_resource_group.this) == 0 && length(azurerm_resource_group.snapshots) == 0 &&
      azurerm_kubernetes_cluster.this.resource_group_name == "team-lite" &&
      azurerm_storage_account.backup[0].resource_group_name == "team-lite" &&
      azurerm_data_protection_backup_vault.tenants[0].resource_group_name == "team-lite" &&
      alltrue([for k in ["vault_reads_snapshots", "vault_takes_snapshots", "vault_operates_disks", "cluster_owns_snapshots"] : azurerm_role_assignment.backup[k].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/team-lite-snapshots"])
    )
    error_message = "with given resource groups the cluster should go in the one, the snapshots in the other, Lite make neither, and the snapshot role assignments be scoped to the snapshots' group."
  }
}

# The shared pool is labelled, so shared tenants' pods land on it and not on the system pool. The system pool
# is in the tenants' zone, and rotates through a temporary pool, so a change to it replaces nodes rather than
# the cluster.
run "the_shared_pool_is_labelled_and_the_system_pool_rotates_in_the_tenants_zone" {
  command = plan
  assert {
    condition = (
      azurerm_kubernetes_cluster_node_pool.shared[0].node_labels["langsmith-lite/pool"] == "shared" &&
      azurerm_kubernetes_cluster.this.default_node_pool[0].temporary_name_for_rotation == "systemtmp" &&
      azurerm_kubernetes_cluster_node_pool.shared[0].temporary_name_for_rotation == "sharedtmp" &&
      azurerm_kubernetes_cluster_node_pool.tenant["acme-prod"].temporary_name_for_rotation == "r${substr(sha1("acme-prod"), 0, 11)}" &&
      azurerm_kubernetes_cluster.this.default_node_pool[0].zones == toset(["1"])
    )
    error_message = "the shared pool should carry langsmith-lite/pool = shared, every pool rotate through a temporary one of its own, and the system pool sit in zone 1."
  }
}

run "a_tenant_with_an_address_gets_its_record_and_one_without_none_yet" {
  command = plan
  variables {
    request          = merge(var.request, { dns = { zone = "dns-rg/lite.example.com", domains = { acme = "acme.lite.example.com", beta = "beta.lite.example.com" } } })
    tenant_addresses = { acme = "198.51.100.10" }
  }
  assert {
    condition     = length(azurerm_dns_a_record.tenant) == 1 && azurerm_dns_a_record.tenant["acme"].name == "acme" && azurerm_dns_a_record.tenant["acme"].zone_name == "lite.example.com" && azurerm_dns_a_record.tenant["acme"].resource_group_name == "dns-rg" && one(azurerm_dns_a_record.tenant["acme"].records) == "198.51.100.10"
    error_message = "a tenant whose load balancer has an address should get a record there; one without an address, none yet."
  }
}

run "no_records_without_a_dns_zone" {
  command = plan
  variables {
    tenant_addresses = { acme = "198.51.100.10" }
  }
  assert {
    condition     = length(azurerm_dns_a_record.tenant) == 0
    error_message = "without dns_zone the records are the operator's."
  }
}
