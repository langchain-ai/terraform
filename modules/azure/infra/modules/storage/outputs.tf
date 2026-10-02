output "storage_account_name" {
  value = azurerm_storage_account.storage_account.name
}

output "container_name" {
  value = azurerm_storage_container.container.name
}

output "storage_account_id" {
  description = "Resource ID of the LangSmith trace-blob Storage Account."
  value       = azurerm_storage_account.storage_account.id
}

output "k8s_managed_identity_client_id" {
  value = var.workload_identity_client_id
}

output "k8s_managed_identity_principal_id" {
  description = "Object ID of the managed identity — used by the keyvault module to grant Key Vault Secrets User role"
  value       = var.workload_identity_principal_id
}

output "blob_endpoint" {
  description = "Blob service endpoint of the trace-blob account, as Azure reports it for this cloud (https://<name>.blob.core.windows.net/ in commercial Azure)."
  value       = azurerm_storage_account.storage_account.primary_blob_endpoint
}

output "replication_type" {
  description = "Replication the account is planned or created with."
  value       = azurerm_storage_account.storage_account.account_replication_type
}

# Every grant this module needs, whether or not it creates it, for the root
# module's required_role_assignments output.
output "role_assignments" {
  description = "Role assignments this module needs: Storage Blob Data Contributor on the account for the LangSmith workload identity."
  value = [{
    name               = "blob_data_contributor"
    created            = length(azurerm_role_assignment.blob_data_contributor) > 0
    role               = "Storage Blob Data Contributor"
    role_definition_id = "ba92f5b4-2d11-453d-a403-e96b0029c9fe"
    scope              = azurerm_storage_account.storage_account.id
    principal_id       = var.workload_identity_principal_id
    principal_type     = "ServicePrincipal"
    needed             = "after apply, before make deploy"
    why                = "LangSmith pods read and write trace payloads in this account through Workload Identity."
  }]
}
