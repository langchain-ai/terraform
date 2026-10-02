# ══════════════════════════════════════════════════════════════════════════════
# Module: dns
# Purpose: Azure DNS zone + A record for the LangSmith public domain.
#
# Creates a public DNS zone, points it at the ingress LB IP, and
# grants cert-manager the DNS Zone Contributor role so it can create TXT
# records for ACME DNS-01 challenges (more reliable than HTTP-01 for wildcard
# certs and private clusters).
#
# Usage:
#   1. Apply this module → note the nameservers in outputs
#   2. Delegate the zone at your registrar (add NS records pointing to Azure)
#   3. cert-manager DNS-01 challenges will auto-complete once NS delegation propagates
#
# Equivalent to AWS: Route 53 hosted zone + ACM cert + alias record.
# ══════════════════════════════════════════════════════════════════════════════

# Public DNS zone for the LangSmith domain.
resource "azurerm_dns_zone" "main" {
  name                = var.domain
  resource_group_name = var.resource_group_name
  tags                = merge(var.tags, { module = "dns" })
}

# A record pointing the root domain at the ingress LB IP.
# Only created once ingress_ip is set — leave it empty on first apply,
# then set ingress_ip after kubectl get svc and re-apply.
resource "azurerm_dns_a_record" "langsmith" {
  count               = var.ingress_ip != "" ? 1 : 0
  name                = "@"
  zone_name           = azurerm_dns_zone.main.name
  resource_group_name = var.resource_group_name
  ttl                 = 300
  records             = [var.ingress_ip]
  tags                = merge(var.tags, { module = "dns" })
}

# cert-manager needs DNS Zone Contributor to create/delete TXT records
# for ACME DNS-01 challenge verification.
# Scoped to this specific zone — cert-manager cannot modify other zones.
#
# principal_type is set explicitly: subscriptions that delegate roleAssignments/write
# with an ABAC condition on principalType return 403 when the request omits it.
resource "azurerm_role_assignment" "cert_manager_dns" {
  count                = var.grant_cert_manager_dns && var.manage_role_assignments ? 1 : 0
  scope                = azurerm_dns_zone.main.id
  role_definition_name = "DNS Zone Contributor"
  principal_id         = var.cert_manager_principal_id
  principal_type       = "ServicePrincipal"
}
