output "azure_entra_tenant_id" {
  description = "Entra tenant ID of the subscription."
  value       = data.azurerm_client_config.current.tenant_id
}

output "data_planes" {
  description = "Per data plane key: resource group ID, region, Key Vault name, and the byovnet object for the create request (null without byo_vnet)."
  value = {
    for key, rg in azurerm_resource_group.data_plane : key => {
      resource_group_id = rg.id
      region            = rg.location
      key_vault_name    = azurerm_key_vault.data_plane[key].name
      byovnet = var.data_planes[key].byo_vnet == null ? null : {
        vnet_id                     = var.data_planes[key].byo_vnet.vnet_id
        aks_subnet_id               = var.data_planes[key].byo_vnet.aks_subnet_id
        private_endpoints_subnet_id = var.data_planes[key].byo_vnet.private_endpoints_subnet_id
        outbound_type               = var.data_planes[key].byo_vnet.outbound_type
      }
    }
  }
}

output "grants" {
  description = "Role assignments for the data plane identities that this module creates or delegates, per data plane key and grant name. created_by: module, or langsmith (with a delegation on the scope). Without byo_iam, LangSmith also creates the grants in the data plane resource group, which are not listed."
  value = {
    for id, grant in merge(local.module_grants, local.delegated_grants) : id => {
      identity   = grant.identity
      role       = coalesce(lookup(grant, "role", null), "custom")
      scope      = grant.scope
      created_by = contains(keys(local.module_grants), id) ? "module" : "langsmith"
    }
  }
}
