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
  image_sku = local.r.arch == "arm64" ? "server-arm64" : "server"
  user      = "azureuser"
}

resource "azurerm_resource_group" "this" {
  name     = local.r.name
  location = local.r.region
  tags     = local.tags
}

# A network of the install's own unless subnet_id names one; one VM needs a handful of addresses. Outside
# k3s's pod and service ranges (10.42.0.0/16, 10.43.0.0/16), which the node routes itself.
resource "azurerm_virtual_network" "this" {
  count               = local.r.subnet_id == "" ? 1 : 0
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = ["10.200.0.0/24"]
  tags                = local.tags
}

resource "azurerm_subnet" "this" {
  count                = local.r.subnet_id == "" ? 1 : 0
  name                 = "lite"
  resource_group_name  = azurerm_resource_group.this.name
  virtual_network_name = azurerm_virtual_network.this[0].name
  address_prefixes     = ["10.200.0.0/26"]
}

locals {
  subnet_id = local.r.subnet_id != "" ? local.r.subnet_id : azurerm_subnet.this[0].id
}

# A fixed address: a DNS record and the operator's ssh config outlive a stop and start.
resource "azurerm_public_ip" "this" {
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

# A Standard public IP admits nothing that the security group does not: ssh from the operator, and the web
# ports only for ip and dns access.
resource "azurerm_network_security_group" "this" {
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  tags                = local.tags
}

resource "azurerm_network_security_rule" "ssh" {
  for_each                    = { for i, c in local.r.admin_cidrs : c => i }
  name                        = "ssh-${each.value}"
  priority                    = 100 + each.value
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = each.key
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.this.name
}

resource "azurerm_network_security_rule" "web" {
  for_each                    = { for i, pair in setproduct(local.r.web_ports, local.r.access_cidrs) : "${pair[0]}-${pair[1]}" => { port = pair[0], cidr = pair[1], i = i } }
  name                        = "web-${each.value.i}"
  priority                    = 200 + each.value.i
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(each.value.port)
  source_address_prefix       = each.value.cidr
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.this.name
  network_security_group_name = azurerm_network_security_group.this.name
}

resource "azurerm_network_interface" "this" {
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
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

# The VM's ssh host key, made here and given to it at boot, so the first ssh, which carries every
# credential, checks the key it is shown (accept-new took any key; security review, 2026-11-24). Like
# every credential, it lives in Terraform's state.
resource "tls_private_key" "host" {
  algorithm = "ED25519"
}

# The login key for the ssh user, made here (box/aws/main.tf says why).
resource "tls_private_key" "login" {
  algorithm = "ED25519"
}

resource "azurerm_linux_virtual_machine" "this" {
  name                            = local.r.name
  location                        = azurerm_resource_group.this.location
  resource_group_name             = azurerm_resource_group.this.name
  size                            = local.r.instance_type
  admin_username                  = local.user
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.this.id]
  tags                            = local.tags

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

  custom_data = base64encode("#cloud-config\n${yamlencode({
    ssh_deletekeys  = true
    ssh_genkeytypes = []
    ssh_keys        = { ed25519_private = tls_private_key.host.private_key_openssh, ed25519_public = trimspace(tls_private_key.host.public_key_openssh) }
  })}")

  # A newer image or a changed boot script would replace the VM; the data disk would survive, but the
  # replacement is never wanted from a plan alone.
  lifecycle {
    ignore_changes = [source_image_reference, custom_data]
  }
}

# Every store's volume, apart from the system. It outlives the VM (a replaced or resized VM reattaches
# it); make down deletes it after the install's name is typed.
resource "azurerm_managed_disk" "data" {
  name                 = "${local.r.name}-data"
  location             = azurerm_resource_group.this.location
  resource_group_name  = azurerm_resource_group.this.name
  storage_account_type = "Premium_LRS"
  create_option        = "Empty"
  disk_size_gb         = local.r.data_disk_gi
  tags                 = merge(local.tags, { "langsmith-lite-data" = local.r.name })
}

# LUN 0: the install finds the disk by it (outputs.tf). Read caching only, so a write is on the disk
# when Postgres or RustFS is told it is.
resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  managed_disk_id    = azurerm_managed_disk.data.id
  virtual_machine_id = azurerm_linux_virtual_machine.this.id
  lun                = 0
  caching            = "ReadOnly"
}

# Daily snapshots of the data disk through Azure Backup: crash-consistent copies Postgres and RustFS
# recover from, kept backup_snapshot_days. The vault reads the disk and writes the snapshots into this
# resource group, which needs two role assignments: the person applying must be allowed to make them
# (Owner or User Access Administrator), or set backup_snapshot_days = 0.
resource "azurerm_data_protection_backup_vault" "this" {
  count               = local.r.backup_snapshot_days > 0 ? 1 : 0
  name                = local.r.name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  datastore_type      = "VaultStore"
  redundancy          = "LocallyRedundant"
  # Off: azurerm's default keeps a deleted disk backup 14 days, Azure refuses to delete a vault holding
  # one, and make down stopped with the resource group half deleted (Robin's review, PR 591).
  soft_delete = "Off"
  tags        = local.tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "backup_reads_disk" {
  count                = local.r.backup_snapshot_days > 0 ? 1 : 0
  scope                = azurerm_managed_disk.data.id
  role_definition_name = "Disk Backup Reader"
  principal_id         = azurerm_data_protection_backup_vault.this[0].identity[0].principal_id
}

resource "azurerm_role_assignment" "backup_writes_snapshots" {
  count                = local.r.backup_snapshot_days > 0 ? 1 : 0
  scope                = azurerm_resource_group.this.id
  role_definition_name = "Disk Snapshot Contributor"
  principal_id         = azurerm_data_protection_backup_vault.this[0].identity[0].principal_id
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
  location                     = azurerm_resource_group.this.location
  vault_id                     = azurerm_data_protection_backup_vault.this[0].id
  disk_id                      = azurerm_managed_disk.data.id
  snapshot_resource_group_name = azurerm_resource_group.this.name
  backup_policy_id             = azurerm_data_protection_backup_policy_disk.daily[0].id
  depends_on                   = [azurerm_role_assignment.backup_reads_disk, azurerm_role_assignment.backup_writes_snapshots]
}
