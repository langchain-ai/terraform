# What make up writes into the install's var.host (infra/variables.tf).
output "host" {
  value = {
    address = azurerm_public_ip.this.ip_address
    user    = local.user
    # The VM whose serial log holds its host key: make up reads the key once a new VM is made.
    id = azurerm_linux_virtual_machine.this.id
    # The data disk at LUN 0: SCSI sizes link it under scsi1 (the Azure Linux agent's udev rules), NVMe
    # sizes under data/by-lun (azure-vm-utils); the install mounts the first that exists.
    data_devices = ["/dev/disk/azure/scsi1/lun0", "/dev/disk/azure/data/by-lun/0"]
    # The disk as it is: the next plan never asks for less (box/disks.tf).
    data_disk_gi = azurerm_managed_disk.data.disk_size_gb
  }
  description = "The VM as the install reaches it: its fixed address, ssh user and id, where its data disk appears, and its size."
}

# The sender, while one is asked for: reached as the box is, and reaching the box on its private address.
output "sender" {
  value = local.sender ? {
    address     = azurerm_public_ip.sender[0].ip_address
    user        = local.user
    id          = azurerm_linux_virtual_machine.sender[0].id
    box_address = azurerm_network_interface.this.private_ip_address
  } : null
  description = "The sender machine the load test sends from, and the box's address as it sees it; null without one."
}

output "login_key" {
  value       = tls_private_key.login.private_key_openssh
  sensitive   = true
  description = "The ssh user's private key: make up writes it to the install's folder, mode 600."
}

output "resource_group" {
  value       = azurerm_resource_group.this.name
  description = "Everything this install made on Azure, for the portal and the az CLI."
}

output "vm_size" {
  value       = azurerm_linux_virtual_machine.this.size
  description = "The VM size, for the plan tests."
}

output "ssh_rules" {
  value       = sort(azurerm_network_security_rule.ssh.source_address_prefixes)
  description = "The CIDRs ssh is open to."
}

output "web_rules" {
  value       = sort(flatten([for rule in azurerm_network_security_rule.web : [for cidr in rule.source_address_prefixes : "${rule.destination_port_range}-${cidr}"]]))
  description = "Each <port>-<cidr> LangSmith is open on."
}

output "backups" {
  value       = length(azurerm_data_protection_backup_instance_disk.data) > 0
  description = "Whether the data disk is backed up daily."
}
