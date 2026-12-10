# Azure "simulated baremetal" host — bottom layer for a nested-virtualization SNO POC.
# Provisions: resource group, VNet/subnet, NSG (scoped to explicit CIDRs, no open SSH/API),
# a Standard public IP, and a single Linux VM with an attached data disk for the KVM pool.
#
# What this module does NOT do: install KVM/libvirt or boot the SNO guest itself — that's
# cloud-init (initial packages/mount) plus infra/scripts/*.sh (run over SSH after apply).

terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
  }
}

resource "azurerm_resource_group" "host" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

resource "azurerm_virtual_network" "host" {
  name                = "${var.project}-vnet"
  address_space       = var.vnet_address_space
  location            = azurerm_resource_group.host.location
  resource_group_name = azurerm_resource_group.host.name
  tags                = var.tags
}

resource "azurerm_subnet" "host" {
  name                 = "${var.project}-subnet"
  resource_group_name  = azurerm_resource_group.host.name
  virtual_network_name = azurerm_virtual_network.host.name
  address_prefixes     = var.subnet_address_prefix
}

resource "azurerm_public_ip" "host" {
  name                = "${var.project}-pip"
  location            = azurerm_resource_group.host.location
  resource_group_name = azurerm_resource_group.host.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

# Azure rejects a single security_rule whose source_address_prefixes mixes IPv4
# and IPv6 entries ("ResourceCannotContainAddressPrefixesFromDifferentAddressFamilies")
# — learned the hard way when app_source_cidrs = ["0.0.0.0/0", "::/0"] failed apply.
# Split each CIDR list by family and only emit a rule for a family that's actually
# present, instead of assuming callers pass single-family lists.
locals {
  admin_cidrs_v4 = [for c in var.admin_source_cidrs : c if !strcontains(c, ":")]
  admin_cidrs_v6 = [for c in var.admin_source_cidrs : c if strcontains(c, ":")]
  app_cidrs_v4   = [for c in var.app_source_cidrs : c if !strcontains(c, ":")]
  app_cidrs_v6   = [for c in var.app_source_cidrs : c if strcontains(c, ":")]

  security_rules = merge(
    length(local.admin_cidrs_v4) > 0 ? { "allow-ssh-admin-v4" = { priority = 100, port = "22", prefixes = local.admin_cidrs_v4 } } : {},
    length(local.admin_cidrs_v6) > 0 ? { "allow-ssh-admin-v6" = { priority = 101, port = "22", prefixes = local.admin_cidrs_v6 } } : {},
    length(local.admin_cidrs_v4) > 0 ? { "allow-ocp-api-admin-v4" = { priority = 110, port = "6443", prefixes = local.admin_cidrs_v4 } } : {},
    length(local.admin_cidrs_v6) > 0 ? { "allow-ocp-api-admin-v6" = { priority = 111, port = "6443", prefixes = local.admin_cidrs_v6 } } : {},
    length(local.app_cidrs_v4) > 0 ? { "allow-ingress-https-v4" = { priority = 120, port = "443", prefixes = local.app_cidrs_v4 } } : {},
    length(local.app_cidrs_v6) > 0 ? { "allow-ingress-https-v6" = { priority = 121, port = "443", prefixes = local.app_cidrs_v6 } } : {},
    length(local.app_cidrs_v4) > 0 ? { "allow-ingress-http-v4" = { priority = 130, port = "80", prefixes = local.app_cidrs_v4 } } : {},
    length(local.app_cidrs_v6) > 0 ? { "allow-ingress-http-v6" = { priority = 131, port = "80", prefixes = local.app_cidrs_v6 } } : {},
  )
}

resource "azurerm_network_security_group" "host" {
  name                = "${var.project}-nsg"
  location            = azurerm_resource_group.host.location
  resource_group_name = azurerm_resource_group.host.name
  tags                = var.tags
}

resource "azurerm_network_security_rule" "host" {
  for_each = local.security_rules

  name                        = each.key
  priority                    = each.value.priority
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = each.value.port
  source_address_prefixes     = each.value.prefixes
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.host.name
  network_security_group_name = azurerm_network_security_group.host.name
}

resource "azurerm_network_interface" "host" {
  name                = "${var.project}-nic"
  location            = azurerm_resource_group.host.location
  resource_group_name = azurerm_resource_group.host.name
  tags                = var.tags

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.host.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.host.id
  }
}

resource "azurerm_network_interface_security_group_association" "host" {
  network_interface_id      = azurerm_network_interface.host.id
  network_security_group_id = azurerm_network_security_group.host.id

  # Without this, the association can complete before the rules do (they're
  # otherwise independent resources) — an NSG with no rules yet is an implicit
  # deny-all, which is exactly the state that caused the SSH timeout this is fixing.
  depends_on = [azurerm_network_security_rule.host]
}

resource "azurerm_managed_disk" "kvm_pool" {
  name                 = "${var.project}-kvmpool"
  location             = azurerm_resource_group.host.location
  resource_group_name  = azurerm_resource_group.host.name
  storage_account_type = "Premium_LRS"
  create_option        = "Empty"
  disk_size_gb         = var.data_disk_size_gb
  tags                 = var.tags
}

resource "azurerm_linux_virtual_machine" "host" {
  name                            = "${var.project}-vm"
  location                        = azurerm_resource_group.host.location
  resource_group_name             = azurerm_resource_group.host.name
  size                            = var.vm_size
  admin_username                  = var.admin_username
  network_interface_ids           = [azurerm_network_interface.host.id]
  disable_password_authentication = true
  tags                            = var.tags

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = var.os_disk_size_gb
  }

  # Nested virtualization needs a Gen2 image; Ubuntu 22.04 LTS Gen2 is well-tested for
  # KVM/libvirt on Azure. Confirmed via 00-check-prereqs.sh, not assumed here.
  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(templatefile("${path.module}/templates/cloud-init.yaml.tpl", {}))

  # Azure's own API reports vm_agent_platform_updates_enabled drifting (true -> false)
  # on every plan/apply — not something we ever set, just an Azure-side default we
  # don't control. Left unignored, this caused a real cost today: several applies
  # for entirely unrelated resources (ClickHouse CRs) failed collaterally when this
  # drift's own update call hit a transient Azure API connectivity blip, before
  # Terraform ever got to the resources we actually cared about.
  lifecycle {
    ignore_changes = [vm_agent_platform_updates_enabled]
  }
}

resource "azurerm_virtual_machine_data_disk_attachment" "kvm_pool" {
  managed_disk_id    = azurerm_managed_disk.kvm_pool.id
  virtual_machine_id = azurerm_linux_virtual_machine.host.id
  lun                = 0
  caching            = "ReadWrite"
}

# Friendly bare record (e.g. for the SSH command in outputs.tf) — not required by
# OpenShift itself. The three records below ARE required: openshift-install/oc
# resolve api.<cluster>.<domain> and *.apps.<cluster>.<domain> directly, and the
# cluster's own components expect api-int.<cluster>.<domain> to resolve too. All
# three point at the same public IP — firewalld (01-setup-kvm.sh) forwards
# 6443/443/80 from here to the guest. Missing these was a real gap: the guest
# itself finished bootstrapping fine, but `oc`/`openshift-install` couldn't reach
# it at all because api.<cluster>.<domain> had no DNS record — discovered via
# "dial tcp: lookup api.<cluster>.<domain>: no such host" against a real cluster.
resource "azurerm_dns_a_record" "host" {
  count               = var.enable_dns_record ? 1 : 0
  name                = var.dns_record_name
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group_name
  ttl                 = 300
  records             = [azurerm_public_ip.host.ip_address]
  tags                = var.tags
}

resource "azurerm_dns_a_record" "api" {
  count               = var.enable_dns_record ? 1 : 0
  name                = "api.${var.dns_record_name}"
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group_name
  ttl                 = 300
  records             = [azurerm_public_ip.host.ip_address]
  tags                = var.tags
}

resource "azurerm_dns_a_record" "api_int" {
  count               = var.enable_dns_record ? 1 : 0
  name                = "api-int.${var.dns_record_name}"
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group_name
  ttl                 = 300
  records             = [azurerm_public_ip.host.ip_address]
  tags                = var.tags
}

resource "azurerm_dns_a_record" "apps_wildcard" {
  count               = var.enable_dns_record ? 1 : 0
  name                = "*.apps.${var.dns_record_name}"
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group_name
  ttl                 = 300
  records             = [azurerm_public_ip.host.ip_address]
  tags                = var.tags
}
