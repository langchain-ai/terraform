locals {
  image_mirror_data_planes = { for key, dp in local.byo_iam_data_planes : key => dp if dp.image_mirror_registry_name != null }
}

resource "azurerm_role_assignment" "image_mirror_push" {
  for_each = local.image_mirror_data_planes

  scope                = data.azurerm_container_registry.image_mirror[each.key].id
  role_definition_name = "AcrPush"
  principal_id         = azurerm_user_assigned_identity.data_plane["${each.key}/image-mirror"].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "image_mirror_pull" {
  for_each = local.image_mirror_data_planes

  scope                = data.azurerm_container_registry.image_mirror[each.key].id
  role_definition_name = "AcrPull"
  principal_id         = data.azurerm_user_assigned_identity.kubelet[each.key].principal_id
  principal_type       = "ServicePrincipal"
}

data "azurerm_container_registry" "image_mirror" {
  for_each = { for key, dp in var.data_planes : key => dp if dp.image_mirror_registry_name != null }

  name                = each.value.image_mirror_registry_name
  resource_group_name = azurerm_resource_group.data_plane[each.key].name

  lifecycle {
    postcondition {
      condition     = self.sku == "Premium"
      error_message = "The image mirror registry needs Premium for Azure Private Link."
    }

    postcondition {
      condition     = self.admin_enabled == false
      error_message = "Disable the admin user on image mirror registry ${each.value.image_mirror_registry_name} before enabling mirroring."
    }

    postcondition {
      condition     = self.location == azurerm_resource_group.data_plane[each.key].location
      error_message = "The image mirror registry must be in the same region as data plane ${each.key}."
    }
  }
}
