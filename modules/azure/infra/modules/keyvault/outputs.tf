output "vault_id" {
  value       = local.vault_id
  description = "Resource ID of the Key Vault"
}

output "vault_name" {
  value       = local.vault_name
  description = "Name of the Key Vault — used by setup-env.sh to read/write secrets"
}

output "vault_uri" {
  value       = local.vault_uri
  description = "URI of the Key Vault (https://<name>.vault.azure.net/)"
}

output "terraform_admin_principal_id" {
  value       = var.manage_terraform_admin_assignment ? azurerm_role_assignment.terraform_kv_admin[0].principal_id : null
  description = "Object ID granted 'Key Vault Secrets Officer' for the apply identity, or null when that grant is skipped"
}

# Both grants this module can make, whether or not it makes them, for the root
# module's required_role_assignments output. The deployer's grant is listed at
# vault scope; when Terraform writes secrets during apply (manage_secrets) it
# has to exist before the first apply, so it is made at the vault's resource
# group, because the vault does not exist yet.
output "role_assignments" {
  description = "Role assignments for this vault: Key Vault Secrets Officer for the deployer, Key Vault Secrets User for the LangSmith workload identity."
  value = [
    {
      name               = "terraform_kv_admin"
      created            = length(azurerm_role_assignment.terraform_kv_admin) > 0
      role               = "Key Vault Secrets Officer"
      role_definition_id = "b86a8fe4-44ce-4948-aee5-eccb2c155cd7"
      scope              = local.vault_id
      principal_id       = var.terraform_principal_id
      principal_type     = var.terraform_principal_type
      needed             = var.manage_secrets ? "before the first apply, at the vault's resource group" : "after apply, before make seed-secrets"
      why                = "The identity running apply and the seed script writes secrets into the vault."
    },
    {
      name               = "managed_identity_kv_reader"
      created            = length(azurerm_role_assignment.managed_identity_kv_reader) > 0
      role               = "Key Vault Secrets User"
      role_definition_id = "4633458b-17de-408a-b874-0445c86b69e6"
      scope              = local.vault_id
      principal_id       = var.managed_identity_principal_id
      principal_type     = "ServicePrincipal"
      needed             = "optional today: no runtime path reads the vault"
      why                = "Lets LangSmith pods read secrets directly, for a future CSI Secrets Store integration."
    },
  ]
}
