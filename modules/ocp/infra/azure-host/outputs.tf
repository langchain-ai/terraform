output "public_ip_address" {
  value       = azurerm_public_ip.host.ip_address
  description = "Public IP of the host VM."
}

output "fqdn" {
  value       = var.enable_dns_record ? "${var.dns_record_name}.${var.dns_zone_name}" : null
  description = "DNS name pointing at the host, if enable_dns_record is true."
}

output "ssh_command" {
  value       = "ssh ${var.admin_username}@${azurerm_public_ip.host.ip_address}"
  description = "SSH command to reach the host. Run infra/scripts/00-check-prereqs.sh first."
}

output "resource_group_name" {
  value       = azurerm_resource_group.host.name
  description = "Resource group the host and its networking live in."
}

output "vm_id" {
  value       = azurerm_linux_virtual_machine.host.id
  description = "Resource ID of the host VM."
}
