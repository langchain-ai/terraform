output "public_ip" {
  description = "Public IP address of the bastion VM"
  value       = azurerm_public_ip.bastion.ip_address
}

output "vm_id" {
  description = "Resource ID of the bastion VM"
  value       = azurerm_linux_virtual_machine.bastion.id
}

output "vm_name" {
  description = "Name of the bastion VM"
  value       = azurerm_linux_virtual_machine.bastion.name
}

output "ssh_command" {
  description = "az CLI command to SSH into the bastion VM using Azure AD auth"
  value       = "az ssh vm --name ${azurerm_linux_virtual_machine.bastion.name} --resource-group ${var.resource_group_name}"
}

# Every grant this module needs, whether or not it creates it, for the root
# module's required_role_assignments output.
output "role_assignments" {
  description = "Role assignments this module needs: Virtual Machine Administrator Login on the VM for its own system identity."
  value = [{
    name               = "vm_admin_login"
    created            = length(azurerm_role_assignment.vm_admin_login) > 0
    role               = "Virtual Machine Administrator Login"
    role_definition_id = "1c0163c0-47e6-4577-8991-ea5c82e286e4"
    scope              = azurerm_linux_virtual_machine.bastion.id
    principal_id       = azurerm_linux_virtual_machine.bastion.identity[0].principal_id
    principal_type     = "ServicePrincipal"
    needed             = "after apply, before the first az ssh vm"
    why                = "The Entra ID SSH login extension issues login tokens as the VM's identity."
  }]
}
