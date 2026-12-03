#------------------------------------------------------------------------------
# One Azure VM for Lite: Ubuntu 24.04 LTS, a Premium SSD data disk of its own, a fixed public address, and
# a network security group that admits ssh from the operator and HTTPS only when LangSmith is served on
# the address. k3s and everything on it are installed over ssh, so this root makes a machine and nothing
# more. Its own Terraform, applied by make up before the install's (infra/hosts.tf says why), from the
# install's host_request. Everything is in one resource group named for the install.
#------------------------------------------------------------------------------

locals {
  r    = var.request
  tags = merge(local.r.tags, { "langsmith-lite" = local.r.name })
  # Canonical's Ubuntu 24.04 LTS, generation 2; the arm64 SKU for an Arm size (Dpsv5 and the like).
  image_sku      = local.r.arch == "arm64" ? "server-arm64" : "server"
  trusted_launch = local.r.arch == "amd64"
  user           = "azureuser"
}

# The install's resource group: its own, or one an administrator made and handed the operator's roles at
# (resource_group), so the operator reaches that group and nothing else of the subscription.
resource "azurerm_resource_group" "this" {
  count    = local.r.resource_group == "" ? 1 : 0
  name     = local.r.name
  location = local.r.region
  tags     = local.tags
}

data "azurerm_resource_group" "given" {
  count = local.r.resource_group != "" ? 1 : 0
  name  = local.r.resource_group
}

locals {
  rg = {
    name     = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].name : azurerm_resource_group.this[0].name
    location = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].location : azurerm_resource_group.this[0].location
    id       = local.r.resource_group != "" ? data.azurerm_resource_group.given[0].id : azurerm_resource_group.this[0].id
  }
}

# A network of the install's own unless subnet_id names one; one VM needs a handful of addresses. Outside
# k3s's pod and service ranges (10.42.0.0/16, 10.43.0.0/16), which the node routes itself.
resource "azurerm_virtual_network" "this" {
  count               = local.r.subnet_id == "" ? 1 : 0
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  address_space       = ["10.200.0.0/24"]
  tags                = local.tags
}

resource "azurerm_subnet" "this" {
  count                = local.r.subnet_id == "" ? 1 : 0
  name                 = "lite"
  resource_group_name  = local.rg.name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = ["10.200.0.0/26"]
}

locals {
  subnet_id = local.r.subnet_id != "" ? local.r.subnet_id : azurerm_subnet.this[0].id
}

# A fixed address: a DNS record and the operator's ssh config outlive a stop and start.
resource "azurerm_public_ip" "this" {
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

# A Standard public IP admits nothing that the security group does not: ssh from the operator, and the web
# ports only for ip and dns access.
resource "azurerm_network_security_group" "this" {
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  tags                = local.tags
}

# One rule a port, each listing its sources, as box/gcp's firewall rules do. A rule a CIDR, named and ordered by
# its place in the list, was renamed and renumbered whenever a CIDR was added before another, and Azure refuses
# two rules of one priority while the old and new are swapped (Robin, @robin-agent, terraform#591).
resource "azurerm_network_security_rule" "ssh" {
  name                        = "ssh"
  priority                    = 150
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefixes     = local.r.admin_cidrs
  destination_address_prefix  = "*"
  resource_group_name         = local.rg.name
  network_security_group_name = azurerm_network_security_group.this.name
}

# The sender's ssh to the box, from its private address: the one way in from the network beside the box.
resource "azurerm_network_security_rule" "ssh_from_sender" {
  count                       = local.sender ? 1 : 0
  name                        = "ssh-from-sender"
  priority                    = 160
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = azurerm_network_interface.sender[0].private_ip_address
  destination_address_prefix  = "*"
  resource_group_name         = local.rg.name
  network_security_group_name = azurerm_network_security_group.this.name
}

# Azure's default rules admit every port from the virtual network (AllowVnetInBound, 65000), and a box in a
# given subnet sat open to every machine in it, and in any network peered with it, on the Kubernetes API and
# the kubelet. AWS's security group and Google Cloud's firewall admit nothing unlisted; this makes Azure's the
# same. The load balancer's probes come from AzureLoadBalancer, which this does not match.
resource "azurerm_network_security_rule" "deny_vnet" {
  name                        = "deny-virtual-network"
  priority                    = 4000
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "*"
  resource_group_name         = local.rg.name
  network_security_group_name = azurerm_network_security_group.this.name
}

# 443 from access_cidrs for ip and dns; 80 from anywhere for dns, for Let's Encrypt's HTTP challenge and the
# redirect. 443 with no access_cidrs makes no rule: nobody but make access.
resource "azurerm_network_security_rule" "web" {
  for_each = merge(
    contains(local.r.web_ports, 443) && length(local.r.access_cidrs) > 0 ? { https = { port = 443, cidrs = local.r.access_cidrs, priority = 250 } } : {},
    contains(local.r.web_ports, 80) ? { http = { port = 80, cidrs = ["0.0.0.0/0"], priority = 3900 } } : {},
  )

  name                        = "web-${each.key}"
  priority                    = each.value.priority
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(each.value.port)
  source_address_prefixes     = each.value.cidrs
  destination_address_prefix  = "*"
  resource_group_name         = local.rg.name
  network_security_group_name = azurerm_network_security_group.this.name
}

resource "azurerm_network_interface" "this" {
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  tags                = local.tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = local.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.this.id
  }
}

resource "azurerm_network_interface_security_group_association" "this" {
  network_interface_id      = azurerm_network_interface.this.id
  network_security_group_id = azurerm_network_security_group.this.id
}

# The login key for the ssh user, made here (box/aws/main.tf says why).
resource "tls_private_key" "login" {
  algorithm = "ED25519"
}

resource "azurerm_linux_virtual_machine" "this" {
  name                            = local.r.name
  location                        = local.rg.location
  resource_group_name             = local.rg.name
  size                            = local.r.instance_type
  admin_username                  = local.user
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.this.id]
  zone                            = local.r.zone
  tags                            = local.tags
  # Trusted Launch, as box/gcp's shielded instance: a boot chain that is signed and measured. On the Gen2
  # amd64 image the sizes use; an Arm size boots as before.
  secure_boot_enabled = local.trusted_launch
  vtpm_enabled        = local.trusted_launch

  admin_ssh_key {
    username   = local.user
    public_key = trimspace(tls_private_key.login.public_key_openssh)
  }

  os_disk {
    name                 = "${local.r.name}-system"
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = local.r.system_disk_gi
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = local.image_sku
    version   = "latest"
  }

  # No custom data: the VM makes its own ssh host keys at first boot, and make up reads the public one from its
  # serial log through boot diagnostics, in storage Azure manages (lib/console_key.py). A key made here and
  # sent in custom data sat beside the VM's other settings, for whoever could read them to pass for the box.
  boot_diagnostics {}

  # A newer image would replace the VM; a VM made with a key in custom data keeps the key it booted with.
  lifecycle {
    ignore_changes = [source_image_reference, custom_data]
  }
}

# The stores use a separate managed disk. Replacing the VM is not a data recovery procedure;
# replacing the disk or running make down deletes it. Premium SSD v2, not Premium SSD: on Premium SSD each
# write took about 2.9 ms and box s ingested 22 runs/s against its 50 (install/sizes.yaml, data_disk). Its
# IOPS and MB/s are provisioned from the rating, and it attaches only to a VM in the same zone.
resource "azurerm_managed_disk" "data" {
  name                 = "${local.r.name}-data"
  location             = local.rg.location
  resource_group_name  = local.rg.name
  storage_account_type = "PremiumV2_LRS"
  zone                 = local.r.zone
  create_option        = "Empty"
  disk_size_gb         = local.r.data_disk_gi
  disk_iops_read_write = local.r.data_disk_iops
  disk_mbps_read_write = local.r.data_disk_mbps
  tags                 = merge(local.tags, { "langsmith-lite-data" = local.r.name })
}

# LUN 0: the install finds the disk by it (outputs.tf). No host caching: Premium SSD v2 has none, and a write
# is on the disk when Postgres or RustFS is told it is.
resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  managed_disk_id    = azurerm_managed_disk.data.id
  virtual_machine_id = azurerm_linux_virtual_machine.this.id
  lun                = 0
  caching            = "None"
}

# Daily snapshots of the data disk through Azure Backup: crash-consistent copies Postgres and RustFS
# recover from, kept backup_snapshot_days. The vault reads the disk and writes the snapshots into this
# resource group, which needs two role assignments: the person applying must be allowed to make them
# (Owner or User Access Administrator), or set backup_snapshot_days = 0.
resource "azurerm_data_protection_backup_vault" "this" {
  count               = local.r.backup_snapshot_days > 0 ? 1 : 0
  name                = local.r.name
  location            = local.rg.location
  resource_group_name = local.rg.name
  datastore_type      = "VaultStore"
  redundancy          = "LocallyRedundant"
  soft_delete         = local.r.backup_soft_delete
  tags                = local.tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "backup_reads_disk" {
  count                = local.r.backup_snapshot_days > 0 ? 1 : 0
  scope                = azurerm_managed_disk.data.id
  role_definition_name = "Disk Backup Reader"
  principal_id         = azurerm_data_protection_backup_vault.this[0].identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "backup_writes_snapshots" {
  count                = local.r.backup_snapshot_days > 0 ? 1 : 0
  scope                = local.rg.id
  role_definition_name = "Disk Snapshot Contributor"
  principal_id         = azurerm_data_protection_backup_vault.this[0].identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_data_protection_backup_policy_disk" "daily" {
  count                           = local.r.backup_snapshot_days > 0 ? 1 : 0
  name                            = "daily"
  vault_id                        = azurerm_data_protection_backup_vault.this[0].id
  backup_repeating_time_intervals = ["R/2026-01-01T03:00:00+00:00/P1D"]
  default_retention_duration      = "P${local.r.backup_snapshot_days}D"
}

resource "azurerm_data_protection_backup_instance_disk" "data" {
  count                        = local.r.backup_snapshot_days > 0 ? 1 : 0
  name                         = "${local.r.name}-data"
  location                     = local.rg.location
  vault_id                     = azurerm_data_protection_backup_vault.this[0].id
  disk_id                      = azurerm_managed_disk.data.id
  snapshot_resource_group_name = local.rg.name
  backup_policy_id             = azurerm_data_protection_backup_policy_disk.daily[0].id
  depends_on                   = [azurerm_role_assignment.backup_reads_disk, azurerm_role_assignment.backup_writes_snapshots]
}

#------------------------------------------------------------------------------
# The sender (sender = true): a throwaway VM in the box's network that make soak and the experiments send their
# load from, so a laptop's upload never caps a run. It reaches the box on its private address, over ssh, as the
# laptop would; Azure's default rule admits traffic within the virtual network, so the box's security group
# needs no rule of its own for it. Only ssh from the operator reaches the sender. Its host key is read from its
# boot diagnostics, as the box's is (lib/console_key.py).
#------------------------------------------------------------------------------

locals {
  sender = local.r.sender_instance_type != ""
}

resource "azurerm_public_ip" "sender" {
  count               = local.sender ? 1 : 0
  name                = "${local.r.name}-sender"
  location            = local.rg.location
  resource_group_name = local.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

resource "azurerm_network_security_group" "sender" {
  count               = local.sender ? 1 : 0
  name                = "${local.r.name}-sender"
  location            = local.rg.location
  resource_group_name = local.rg.name
  tags                = local.tags
}

resource "azurerm_network_security_rule" "sender_ssh" {
  count                       = local.sender ? 1 : 0
  name                        = "ssh"
  priority                    = 150
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefixes     = local.r.admin_cidrs
  destination_address_prefix  = "*"
  resource_group_name         = local.rg.name
  network_security_group_name = azurerm_network_security_group.sender[0].name
}

resource "azurerm_network_interface" "sender" {
  count               = local.sender ? 1 : 0
  name                = "${local.r.name}-sender"
  location            = local.rg.location
  resource_group_name = local.rg.name
  tags                = local.tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = local.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.sender[0].id
  }
}

resource "azurerm_network_interface_security_group_association" "sender" {
  count                     = local.sender ? 1 : 0
  network_interface_id      = azurerm_network_interface.sender[0].id
  network_security_group_id = azurerm_network_security_group.sender[0].id
}

resource "azurerm_linux_virtual_machine" "sender" {
  count                           = local.sender ? 1 : 0
  name                            = "${local.r.name}-sender"
  location                        = local.rg.location
  resource_group_name             = local.rg.name
  size                            = local.r.sender_instance_type
  admin_username                  = local.user
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.sender[0].id]
  tags                            = local.tags
  secure_boot_enabled             = true
  vtpm_enabled                    = true

  admin_ssh_key {
    username   = local.user
    public_key = trimspace(tls_private_key.login.public_key_openssh)
  }

  os_disk {
    name                 = "${local.r.name}-sender"
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
    disk_size_gb         = 30
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  boot_diagnostics {}

  lifecycle {
    ignore_changes = [source_image_reference]
  }
}

# The domain's A record at the box's address, made with the box and moved with a rebuilt one (dns_zone, as box/aws
# makes its). The zone is <resource group>/<zone>; the record's name is the domain within it, @ at its apex.
locals {
  dns_zone_group = local.r.dns == null ? "" : split("/", local.r.dns.zone)[0]
  dns_zone_name  = local.r.dns == null ? "" : split("/", local.r.dns.zone)[1]
}

resource "azurerm_dns_a_record" "domain" {
  count               = local.r.dns == null ? 0 : 1
  name                = local.r.dns.name == local.dns_zone_name ? "@" : trimsuffix(local.r.dns.name, ".${local.dns_zone_name}")
  zone_name           = local.dns_zone_name
  resource_group_name = local.dns_zone_group
  ttl                 = 60
  records             = [azurerm_public_ip.this.ip_address]
  tags                = local.tags

  lifecycle {
    precondition {
      condition     = local.r.dns.name == local.dns_zone_name || endswith(local.r.dns.name, ".${local.dns_zone_name}")
      error_message = "lite.domain ${local.r.dns.name} is not inside the dns_zone ${local.dns_zone_name}."
    }
  }
}
