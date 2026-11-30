# Role assignments of the data plane identities. One line per grant.
#
# Who creates them:
#   byo_iam             this module
#   without byo_iam     LangSmith, with User Access Administrator on the resource
#                       group, or with a delegation outside it (byo_vnet)
#   engine_foundry      this module, in both modes: the identity exists by then

locals {
  # The scope is the data plane resource group, unless the line sets one.
  base_grants = merge([
    for key, dp in local.byo_iam_data_planes : {
      "${key}/aks-network"                 = { identity = "aks", role = "Network Contributor" }
      "${key}/cert-manager-dns"            = { identity = "cert-manager", role = "DNS Zone Contributor" }
      "${key}/external-secrets-key-vault"  = { identity = "external-secrets", role = "Key Vault Secrets User", scope = azurerm_key_vault.data_plane[key].id }
      "${key}/workload-monitoring"         = { identity = "workload", role = "Monitoring Reader" }
      "${key}/workload-log-analytics"      = { identity = "workload", role = "Log Analytics Reader" }
      "${key}/workload-monitoring-data"    = { identity = "workload", role = "Monitoring Data Reader" }
      "${key}/metrics-collector-publisher" = { identity = "deployment-metrics-collector", role = "Monitoring Metrics Publisher" }
      "${key}/workload-blob"               = { identity = "workload", role_id = azurerm_role_definition.blob_objects[key].role_definition_resource_id, condition = local.byo_iam_blob_conditions.workload }
      "${key}/smithdb-blob"                = { identity = "smithdb", role_id = azurerm_role_definition.blob_objects[key].role_definition_resource_id, condition = local.byo_iam_blob_conditions.smithdb }
      "${key}/sandbox-blob"                = { identity = "sandbox", role_id = azurerm_role_definition.blob_objects[key].role_definition_resource_id, condition = local.byo_iam_blob_conditions.sandbox }
    }
  ]...)

  host_backend_grants = merge([
    for key, dp in local.host_backend_data_planes : {
      "${key}/host-backend-log-analytics"   = { identity = "host-backend", role = "Log Analytics Reader" }
      "${key}/host-backend-monitoring-data" = { identity = "host-backend", role = "Monitoring Data Reader" }
    }
  ]...)

  dedicated_deployments_grants = merge([
    for key, dp in local.byo_iam_data_planes : {
      "${key}/host-backend-dedicated-deployments" = { identity = "host-backend", role_id = azurerm_role_definition.dedicated_deployments[key].role_definition_resource_id }
    } if dp.dedicated_deployments
  ]...)

  deployment_builds_grants = merge([
    for key, dp in local.deployment_builds_data_planes : {
      "${key}/deployment-builds-push"           = { identity = "deployment-builds", role = "AcrPush" }
      "${key}/kubelet-pull"                     = { identity = "kubelet", role = "AcrPull" }
      "${key}/host-backend-cli-builds-registry" = { identity = "host-backend", role_id = azurerm_role_definition.cli_builds_registry[key].role_definition_resource_id }
      "${key}/host-backend-image-delete"        = { identity = "host-backend", role = "AcrDelete" }
      "${key}/host-backend-cli-builds-sources"  = { identity = "host-backend", role_id = azurerm_role_definition.cli_builds_sources[key].role_definition_resource_id, condition = local.cli_builds_sources_condition }
    }
  ]...)

  # AKS puts its nodes and load balancers in the subnet, and reads the route table.
  byo_vnet_grants = merge([
    for key, dp in var.data_planes : {
      for name, grant in {
        "aks-subnet"      = { scope = dp.byo_vnet.aks_subnet_id, role = "Network Contributor" }
        "aks-route-table" = { scope = dp.byo_vnet.route_table_id, role = "Reader" }
      } : "${key}/${name}" => merge(grant, { identity = "aks", data_plane = key }) if grant.scope != null
    } if dp.byo_vnet != null
  ]...)

  engine_grants = {
    for key, dp in var.data_planes : "${key}/engine-foundry" => { identity = "workload", role = "Cognitive Services User", scope = dp.engine_foundry_resource_id }
    if dp.engine_foundry_resource_id != null
  }

  this_module_creates = merge(
    local.base_grants,
    local.host_backend_grants,
    local.dedicated_deployments_grants,
    local.deployment_builds_grants,
    { for id, grant in local.byo_vnet_grants : id => grant if var.data_planes[grant.data_plane].byo_iam },
    local.engine_grants,
  )

  # Every line with the same fields.
  module_grants = {
    for id, grant in local.this_module_creates : id => {
      data_plane = split("/", id)[0]
      identity   = grant.identity
      scope      = lookup(grant, "scope", azurerm_resource_group.data_plane[split("/", id)[0]].id)
      role       = lookup(grant, "role", null)
      role_id    = lookup(grant, "role_id", null)
      condition  = lookup(grant, "condition", null)
    }
  }

  # reduced_access removes the delegation, like User Access Administrator.
  delegated_grants = {
    for id, grant in local.byo_vnet_grants : id => grant
    if !var.data_planes[grant.data_plane].byo_iam && !var.data_planes[grant.data_plane].reduced_access
  }

  principal_ids = merge(
    { for id, identity in azurerm_user_assigned_identity.data_plane : id => identity.principal_id },
    { for key, identity in data.azurerm_user_assigned_identity.deployment_builds_kubelet : "${key}/kubelet" => identity.principal_id },
    { for key, identity in data.azurerm_user_assigned_identity.engine_workload : "${key}/workload" => identity.principal_id },
  )

  # Built-in role IDs are the same in every tenant.
  builtin_role_ids = {
    "Network Contributor" = "4d97b98b-1d4f-4787-a291-c67834d212e7"
    "Reader"              = "acdd72a7-3385-48ef-bd42-f606fba81ae7"
  }
}

# Without byo_iam, LangSmith created the workload identity.
data "azurerm_user_assigned_identity" "engine_workload" {
  for_each = { for key, dp in var.data_planes : key => dp if dp.engine_foundry_resource_id != null && !dp.byo_iam }

  name                = "langsmith-workload-identity"
  resource_group_name = "langsmith-byoc-${each.key}"
}

resource "azurerm_role_assignment" "identity" {
  for_each = local.module_grants

  scope                = each.value.scope
  role_definition_name = each.value.role
  role_definition_id   = each.value.role_id
  principal_id         = local.principal_ids["${each.value.data_plane}/${each.value.identity}"]
  principal_type       = "ServicePrincipal"
  condition            = each.value.condition
  condition_version    = each.value.condition == null ? null : "2.0"
}

# LangSmith may grant this one role on this one scope, to service principals
# other than itself. See delegation.tftpl.
resource "azurerm_role_assignment" "langsmith_delegated" {
  for_each = local.delegated_grants

  scope                = each.value.scope
  role_definition_name = "Role Based Access Control Administrator"
  principal_id         = local.langsmith_service_principal_object_id
  principal_type       = "ServicePrincipal"
  description          = var.external_id
  condition_version    = "2.0"
  condition = templatefile("${path.module}/delegation.tftpl", {
    role_id      = local.builtin_role_ids[each.value.role]
    langsmith_id = local.langsmith_service_principal_object_id
  })
}
