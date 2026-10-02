output "metastore_host" {
  description = "Private hostname of the SmithDB PostgreSQL metastore."
  value       = azurerm_postgresql_flexible_server.metastore.fqdn
}

output "metastore_database" {
  description = "Database name of the SmithDB metastore."
  value       = azurerm_postgresql_flexible_server_database.metastore.name
}

output "storage_account_name" {
  description = "Name of the SmithDB object-store Storage Account."
  value       = azurerm_storage_account.smithdb.name
}

output "container_name" {
  description = "Name of the SmithDB object-store Blob container."
  value       = azapi_resource.smithdb_container.name
}

output "workload_identity_client_id" {
  description = "Client ID of the SmithDB user-assigned identity."
  value       = azurerm_user_assigned_identity.smithdb.client_id
}

output "workload_identity_principal_id" {
  description = "Principal ID of the SmithDB user-assigned identity."
  value       = azurerm_user_assigned_identity.smithdb.principal_id
}

output "metastore_auth_mode" {
  description = "SmithDB metastore authentication mode: entra or password."
  value       = local.use_entra_auth ? "entra" : "password"
}

output "metastore_username" {
  description = "Username SmithDB uses to connect to the metastore."
  value       = local.use_entra_auth ? azurerm_user_assigned_identity.smithdb.name : var.metastore_admin_username
}

output "storage_blob_endpoint" {
  description = "Blob service endpoint of the SmithDB object-store account, as Azure reports it for this cloud."
  value       = azurerm_storage_account.smithdb.primary_blob_endpoint
}

output "storage_replication_type" {
  description = "Replication the SmithDB account is planned or created with."
  value       = azurerm_storage_account.smithdb.account_replication_type
}

output "storage_account_id" {
  description = "Resource ID of the SmithDB storage account."
  value       = azurerm_storage_account.smithdb.id
}

# Every grant this module needs, whether or not it creates it, for the root
# module's required_role_assignments output.
output "role_assignments" {
  description = "Role assignments this module needs: Storage Blob Data Contributor on the SmithDB account for the SmithDB workload identity."
  value = [{
    name               = "smithdb_storage"
    created            = length(azurerm_role_assignment.smithdb_storage) > 0
    role               = "Storage Blob Data Contributor"
    role_definition_id = "ba92f5b4-2d11-453d-a403-e96b0029c9fe"
    scope              = azurerm_storage_account.smithdb.id
    principal_id       = azurerm_user_assigned_identity.smithdb.principal_id
    principal_type     = "ServicePrincipal"
    needed             = "after apply, before make deploy"
    why                = "SmithDB pods read and write their object store through Workload Identity."
  }]
}
