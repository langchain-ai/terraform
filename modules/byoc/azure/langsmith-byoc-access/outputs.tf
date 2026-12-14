output "azure_entra_tenant_id" {
  description = "Entra tenant ID of the subscription."
  value       = data.azurerm_client_config.current.tenant_id
}

output "data_planes" {
  description = "Per data plane key: the resource group ID, the region, the Key Vault name, and the optional image mirror registry."
  value = {
    for key, rg in azurerm_resource_group.data_plane : key => {
      resource_group_id = rg.id
      region            = rg.location
      key_vault_name    = azurerm_key_vault.data_plane[key].name
      image_mirror_registry = var.data_planes[key].image_mirror_registry_name == null ? null : {
        name         = lower(data.azurerm_container_registry.image_mirror[key].name)
        login_server = lower(data.azurerm_container_registry.image_mirror[key].login_server)
      }
    }
  }
}
