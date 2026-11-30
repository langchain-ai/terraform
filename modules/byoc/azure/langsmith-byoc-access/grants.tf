# Every role assignment of a data plane identity is one row here. Features
# add rows. byo_iam only decides who creates each row:
#
# | Row                         | byo_iam     | Without byo_iam                                 |
# | --------------------------- | ----------- | ----------------------------------------------- |
# | In the data plane RG        | This module | LangSmith (User Access Administrator on the RG) |
# | Outside, after_active       | This module | This module, on the identity LangSmith created  |
# | Outside, before the cluster | This module | LangSmith, with a delegation on that scope      |
#
# A delegation is Role Based Access Control Administrator on one scope. Its
# condition allows only the role of the row, only for service principals, and
# never for the LangSmith service principal itself.

locals {
  # Every row has these fields.
  grant_defaults = {
    role         = null # Built-in role name, or
    role_id      = null # custom role definition ID.
    condition    = null
    after_active = false # The identity exists before the row is needed.
  }

  # Rows in the data plane resource group. Without byo_iam, LangSmith creates them.
  internal_grant_rows = {
    for key, dp in local.byo_iam_data_planes : key => concat(
      [
        { name = "aks-network", identity = "aks", scope = azurerm_resource_group.data_plane[key].id, role = "Network Contributor" },
        # cert-manager writes the DNS records for certificate challenges.
        { name = "cert-manager-dns", identity = "cert-manager", scope = azurerm_resource_group.data_plane[key].id, role = "DNS Zone Contributor" },
        # external-secrets reads the control plane secret.
        { name = "external-secrets-key-vault", identity = "external-secrets", scope = azurerm_key_vault.data_plane[key].id, role = "Key Vault Secrets User" },
        # The workload identity reads the data store metrics, and the deployment logs and metrics.
        { name = "workload-monitoring", identity = "workload", scope = azurerm_resource_group.data_plane[key].id, role = "Monitoring Reader" },
        { name = "workload-log-analytics", identity = "workload", scope = azurerm_resource_group.data_plane[key].id, role = "Log Analytics Reader" },
        { name = "workload-monitoring-data", identity = "workload", scope = azurerm_resource_group.data_plane[key].id, role = "Monitoring Data Reader" },
        # The metrics collector writes deployment metrics.
        { name = "metrics-collector-publisher", identity = "deployment-metrics-collector", scope = azurerm_resource_group.data_plane[key].id, role = "Monitoring Metrics Publisher" },
      ],
      # Blob access per identity and container. See identities.tf.
      [
        for short in keys(local.byo_iam_blob_access) : {
          name    = "${short}-blob", identity = short, scope = azurerm_resource_group.data_plane[key].id
          role_id = azurerm_role_definition.blob_objects[key].role_definition_resource_id, condition = local.byo_iam_blob_conditions[short]
        }
      ],
      # host-backend reads deployment observability.
      contains(keys(local.host_backend_data_planes), key) ? [
        { name = "host-backend-log-analytics", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id, role = "Log Analytics Reader" },
        { name = "host-backend-monitoring-data", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id, role = "Monitoring Data Reader" },
      ] : [],
      dp.dedicated_deployments ? [
        { name = "host-backend-dedicated-deployments", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id, role_id = azurerm_role_definition.dedicated_deployments[key].role_definition_resource_id },
      ] : [],
      # LangSmith creates the registry and the source storage account when
      # builds turn on, so the scope is the resource group. The kubelet
      # identity comes from AKS. See deployment_builds.tf.
      [
        for row in [
          { name = "deployment-builds-push", identity = "deployment-builds", scope = azurerm_resource_group.data_plane[key].id, role = "AcrPush" },
          { name = "kubelet-pull", identity = "kubelet", scope = azurerm_resource_group.data_plane[key].id, role = "AcrPull" },
          { name = "host-backend-cli-builds-registry", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id, role_id = dp.deployment_builds ? azurerm_role_definition.cli_builds_registry[key].role_definition_resource_id : null },
          { name = "host-backend-image-delete", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id, role = "AcrDelete" },
          {
            name    = "host-backend-cli-builds-sources", identity = "host-backend", scope = azurerm_resource_group.data_plane[key].id
            role_id = dp.deployment_builds ? azurerm_role_definition.cli_builds_sources[key].role_definition_resource_id : null, condition = local.cli_builds_sources_condition
          },
        ] : row if dp.deployment_builds
      ],
    )
  }

  # Rows outside the data plane resource group, in every IAM mode.
  external_grant_rows = {
    for key, dp in var.data_planes : key => concat(
      # AKS puts its nodes and internal load balancers in the AKS subnet.
      dp.byo_vnet == null ? [] : [
        { name = "aks-subnet", identity = "aks", scope = dp.byo_vnet.aks_subnet_id, role = "Network Contributor", after_active = false },
      ],
      # USER_DEFINED_ROUTING: AKS reads the route table. Azure CNI writes no routes.
      dp.byo_vnet == null ? [] : dp.byo_vnet.route_table_id == null ? [] : [
        { name = "aks-route-table", identity = "aks", scope = dp.byo_vnet.route_table_id, role = "Reader", after_active = false },
      ],
      # Cognitive Services User allows inference on Claude and GPT. Set after
      # the data plane is active, so the workload identity exists.
      dp.engine_foundry_resource_id == null ? [] : [
        { name = "engine-foundry", identity = "workload", scope = dp.engine_foundry_resource_id, role = "Cognitive Services User", after_active = true },
      ],
    )
  }

  identity_grants = merge(
    {
      for row in flatten([for key, rows in local.internal_grant_rows : [for row in rows : merge(local.grant_defaults, row, { key = key, external = false })]]) :
      "${row.key}/${row.name}" => merge(row, { byo_iam = true, reduced_access = var.data_planes[row.key].reduced_access })
    },
    {
      for row in flatten([for key, rows in local.external_grant_rows : [for row in rows : merge(local.grant_defaults, row, { key = key, external = true })]]) :
      "${row.key}/${row.name}" => merge(row, { byo_iam = var.data_planes[row.key].byo_iam, reduced_access = var.data_planes[row.key].reduced_access })
    },
  )

  # This module creates the row.
  module_grants = { for id, grant in local.identity_grants : id => grant if grant.byo_iam || grant.after_active }

  # LangSmith creates the row, with a delegation on its scope. Like User
  # Access Administrator on the resource group, reduced_access removes it.
  delegated_grants = { for id, grant in local.identity_grants : id => grant if !grant.byo_iam && !grant.after_active && !grant.reduced_access }

  # Without byo_iam, LangSmith created the identity of an after_active row.
  observed_identities = { for grant in values(local.module_grants) : "${grant.key}/${grant.identity}" => grant.key... if !grant.byo_iam }

  identity_principal_ids = merge(
    { for id, identity in azurerm_user_assigned_identity.data_plane : id => identity.principal_id },
    { for key, identity in data.azurerm_user_assigned_identity.deployment_builds_kubelet : "${key}/kubelet" => identity.principal_id },
    { for id, identity in data.azurerm_user_assigned_identity.observed : id => identity.principal_id },
  )

  # Delegations name the role by ID. Built-in role IDs are the same in every tenant.
  delegable_role_ids = {
    "Network Contributor" = "4d97b98b-1d4f-4787-a291-c67834d212e7"
    "Reader"              = "acdd72a7-3385-48ef-bd42-f606fba81ae7"
  }
}

data "azurerm_user_assigned_identity" "observed" {
  for_each = local.observed_identities

  name                = "langsmith-${split("/", each.key)[1]}-identity"
  resource_group_name = "langsmith-byoc-${each.value[0]}"
}

resource "azurerm_role_assignment" "identity" {
  for_each = local.module_grants

  scope                = each.value.scope
  role_definition_name = each.value.role
  role_definition_id   = each.value.role_id
  principal_id         = local.identity_principal_ids["${each.value.key}/${each.value.identity}"]
  principal_type       = "ServicePrincipal"
  condition            = each.value.condition
  condition_version    = each.value.condition == null ? null : "2.0"
}

resource "azurerm_role_assignment" "langsmith_delegated" {
  for_each = local.delegated_grants

  scope                = each.value.scope
  role_definition_name = "Role Based Access Control Administrator"
  principal_id         = local.langsmith_service_principal_object_id
  principal_type       = "ServicePrincipal"
  description          = var.external_id
  condition_version    = "2.0"
  condition            = <<-EOT
    (
      (
        !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
      )
      OR
      (
        @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${lookup(local.delegable_role_ids, each.value.role, "")}}
        AND
        @Request[Microsoft.Authorization/roleAssignments:PrincipalType] ForAnyOfAnyValues:StringEqualsIgnoreCase {'ServicePrincipal'}
        AND
        @Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAllValues:GuidNotEquals {${local.langsmith_service_principal_object_id}}
      )
    )
    AND
    (
      (
        !(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})
      )
      OR
      (
        @Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${lookup(local.delegable_role_ids, each.value.role, "")}}
      )
    )
  EOT

  lifecycle {
    precondition {
      condition     = each.value.role != null && contains(keys(local.delegable_role_ids), each.value.role)
      error_message = "Grant ${each.key} needs a delegation, so its role must be one of: ${join(", ", keys(local.delegable_role_ids))}."
    }
  }
}
