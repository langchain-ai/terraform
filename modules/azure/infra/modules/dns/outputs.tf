output "zone_id" {
  description = "Resource ID of the Azure DNS zone"
  value       = azurerm_dns_zone.main.id
}

output "zone_name" {
  description = "Name of the DNS zone (same as the domain)"
  value       = azurerm_dns_zone.main.name
}

output "nameservers" {
  description = "Azure nameservers for this zone — configure these as NS records at your domain registrar to delegate the zone"
  value       = azurerm_dns_zone.main.name_servers
}

output "a_record_fqdn" {
  description = "Fully qualified domain name of the A record (empty until ingress_ip is set)"
  value       = length(azurerm_dns_a_record.langsmith) > 0 ? azurerm_dns_a_record.langsmith[0].fqdn : ""
}

# Every grant this module needs, whether or not it creates it, for the root
# module's required_role_assignments output.
output "role_assignments" {
  description = "Role assignments this module needs: DNS Zone Contributor on the zone for cert-manager, with DNS-01 only."
  value = var.grant_cert_manager_dns ? [{
    name               = "cert_manager_dns"
    created            = length(azurerm_role_assignment.cert_manager_dns) > 0
    role               = "DNS Zone Contributor"
    role_definition_id = "befefa01-2a29-4197-83a8-272ff33ce314"
    scope              = azurerm_dns_zone.main.id
    principal_id       = var.cert_manager_principal_id
    principal_type     = "ServicePrincipal"
    needed             = "after apply, before make deploy"
    why                = "cert-manager writes the DNS-01 challenge TXT records in this zone."
  }] : []
}
