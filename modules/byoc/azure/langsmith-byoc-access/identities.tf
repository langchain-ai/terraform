# One set per data plane with byo_iam = true. LangSmith creates only the
# federated identity credentials, because the AKS OIDC issuer exists only
# after the cluster. The grants of these identities are in grants.tf.

locals {
  byo_iam_data_planes = { for key, dp in var.data_planes : key => dp if dp.byo_iam }

  # LangSmith expects the name langsmith-<short>-identity.
  byo_iam_identity_shorts = ["aks", "cert-manager", "external-secrets", "workload", "postgres-setup", "smithdb", "sandbox", "deployment-metrics-collector"]

  # host-backend manages dedicated deployment databases and CLI build push
  # tokens as its own identity.
  host_backend_data_planes = { for key, dp in local.byo_iam_data_planes : key => dp if dp.dedicated_deployments || dp.deployment_builds }

  byo_iam_identities = merge([
    for key, dp in local.byo_iam_data_planes : {
      for short in concat(local.byo_iam_identity_shorts, contains(keys(local.host_backend_data_planes), key) ? ["host-backend"] : [], dp.deployment_builds ? ["deployment-builds"] : []) : "${key}/${short}" => {
        data_plane = key
        short      = short
        tags       = dp.tags
      }
    }
  ]...)
}

resource "azurerm_user_assigned_identity" "data_plane" {
  for_each = local.byo_iam_identities

  name                = "langsmith-${each.value.short}-identity"
  resource_group_name = azurerm_resource_group.data_plane[each.value.data_plane].name
  location            = azurerm_resource_group.data_plane[each.value.data_plane].location
  tags                = merge(var.tags, each.value.tags)
}

# The blob_objects conditions limit this role to the containers of each identity.
resource "azurerm_role_definition" "blob_objects" {
  for_each = local.byo_iam_data_planes

  name              = "langsmith-byoc-${each.key}-blob-${random_string.key_vault_suffix[each.key].result}"
  scope             = azurerm_resource_group.data_plane[each.key].id
  description       = "Read the LangSmith containers and read, write, or delete their blobs."
  assignable_scopes = [azurerm_resource_group.data_plane[each.key].id]

  permissions {
    actions = ["Microsoft.Storage/storageAccounts/blobServices/containers/read"]
    data_actions = [
      "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read",
      "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write",
      "Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete",
    ]
  }
}

# Blob access per identity and container. The storage accounts do not exist
# yet, so the scope is the resource group and a condition sets the containers.
locals {
  byo_iam_blob_access = {
    workload = { read = ["langsmith"], write = ["langsmith"] }
    smithdb  = { read = ["langsmith", "smithdb"], write = ["smithdb"] }
    sandbox  = { read = ["sandboxes"], write = ["sandboxes"] }
  }

  byo_iam_blob_conditions = {
    for short, access in local.byo_iam_blob_access : short => <<-EOT
      (
        !(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read'})
        OR
        (${join(" OR ", [for container in access.read : "@Resource[Microsoft.Storage/storageAccounts/blobServices/containers:name] StringEquals '${container}'"])})
      )
      AND
      (
        (
          !(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/write'})
          AND
          !(ActionMatches{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete'})
        )
        OR
        (${join(" OR ", [for container in access.write : "@Resource[Microsoft.Storage/storageAccounts/blobServices/containers:name] StringEquals '${container}'"])})
      )
    EOT
  }
}

resource "azurerm_role_definition" "dedicated_deployments" {
  for_each = { for key, dp in local.byo_iam_data_planes : key => dp if dp.dedicated_deployments }

  name              = "langsmith-byoc-${each.key}-deployment-postgres-${random_string.key_vault_suffix[each.key].result}"
  scope             = azurerm_resource_group.data_plane[each.key].id
  description       = "Create, configure, resize, delete, and chart the PostgreSQL servers of LangSmith dedicated deployments."
  assignable_scopes = [azurerm_resource_group.data_plane[each.key].id]

  permissions {
    actions = [
      "Microsoft.DBforPostgreSQL/flexibleServers/read",
      "Microsoft.DBforPostgreSQL/flexibleServers/write",
      "Microsoft.DBforPostgreSQL/flexibleServers/delete",
      "Microsoft.DBforPostgreSQL/flexibleServers/restart/action",
      "Microsoft.DBforPostgreSQL/flexibleServers/configurations/read",
      "Microsoft.DBforPostgreSQL/flexibleServers/configurations/write",
      "Microsoft.Insights/metrics/read",
      "Microsoft.Network/virtualNetworks/subnets/read",
      "Microsoft.Network/virtualNetworks/subnets/join/action",
      "Microsoft.Network/privateDnsZones/read",
      "Microsoft.Network/privateDnsZones/join/action",
    ]
  }
}

# LangSmith runs the cluster workloads. The cluster does not exist yet, so the
# scope is the resource group.
resource "azurerm_role_assignment" "langsmith_aks_rbac_cluster_admin" {
  for_each = local.byo_iam_data_planes

  scope                = azurerm_resource_group.data_plane[each.key].id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = local.langsmith_service_principal_object_id
  principal_type       = "ServicePrincipal"
  description          = var.external_id
}
