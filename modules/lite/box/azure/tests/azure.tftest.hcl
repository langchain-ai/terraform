# The Azure host from the install's host_request: the VM size it asks for, a data disk of its own at LUN 0
# backed up daily, ssh from the operator only, the web ports only for the access modes that serve
# LangSmith on the address, and a network of its own outside k3s's ranges. No Azure credentials: every
# call is mocked.

mock_provider "azurerm" {
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Network/virtualNetworks/lite-test/subnets/lite" }
  }
  mock_resource "azurerm_network_interface" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Network/networkInterfaces/lite-test" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Network/networkSecurityGroups/lite-test" }
  }
  mock_resource "azurerm_managed_disk" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Compute/disks/lite-test-data" }
  }
  mock_resource "azurerm_linux_virtual_machine" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Compute/virtualMachines/lite-test" }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test" }
  }
  mock_resource "azurerm_data_protection_backup_vault" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.DataProtection/backupVaults/lite-test"
    }
  }
  mock_resource "azurerm_data_protection_backup_policy_disk" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.DataProtection/backupVaults/lite-test/backupPolicies/daily" }
  }
  mock_resource "azurerm_public_ip" {
    defaults = { ip_address = "198.51.100.4", id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Network/publicIPAddresses/lite-test" }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/lite-test/providers/Microsoft.Network/virtualNetworks/lite-test" }
  }
}

variables {
  request = {
    cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
    system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
    admin_cidrs    = ["203.0.113.7/32"]
    web_ports      = [], access_cidrs = ["0.0.0.0/0"]
  }
}

run "the_vm_is_the_size_asked_for_reached_as_azureuser" {
  command = apply
  assert {
    condition     = output.vm_size == "Standard_E4s_v5" && output.host.user == "azureuser" && output.host.address == "198.51.100.4" && output.host.id == azurerm_linux_virtual_machine.this.id && startswith(nonsensitive(output.login_key), "-----BEGIN OPENSSH PRIVATE KEY-----")
    error_message = "the VM should be the size asked for, at its fixed address, reached as azureuser, named by its id for make up to read its host key."
  }
  assert {
    condition     = azurerm_linux_virtual_machine.this.custom_data == null && length(azurerm_linux_virtual_machine.this.boot_diagnostics) == 1 && !can(output.host.host_key)
    error_message = "no host key is made here or sent in custom data: the VM makes its own, and make up reads it from its serial log."
  }
  assert {
    condition     = output.host.data_devices == ["/dev/disk/azure/scsi1/lun0", "/dev/disk/azure/data/by-lun/0"]
    error_message = "the data disk should be looked for at LUN 0, on SCSI and on NVMe sizes."
  }
}

run "the_data_disk_is_its_own_premium_ssd_v2_at_lun_0_backed_up_daily" {
  command = plan
  variables {
    request = {
      cloud                = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E16s_v5", arch = "amd64"
      system_disk_gi       = 40, data_disk_gi = 8430, data_disk_iops = 5000, data_disk_mbps = 188, zone = "2"
      backup_snapshot_days = 7, subnet_id = "", admin_cidrs = ["203.0.113.7/32"], web_ports = [], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition = (
      azurerm_managed_disk.data.disk_size_gb == 8430 && azurerm_managed_disk.data.storage_account_type == "PremiumV2_LRS" &&
      azurerm_managed_disk.data.disk_iops_read_write == 5000 && azurerm_managed_disk.data.disk_mbps_read_write == 188 &&
      azurerm_virtual_machine_data_disk_attachment.data.lun == 0 && azurerm_virtual_machine_data_disk_attachment.data.caching == "None"
    )
    error_message = "the data disk should be Premium SSD v2 at the IOPS and MB/s asked for, at LUN 0, with no host caching."
  }
  assert {
    condition     = azurerm_managed_disk.data.zone == "2" && azurerm_linux_virtual_machine.this.zone == "2"
    error_message = "Premium SSD v2 attaches only to a VM in its zone: the VM and the disk should both be in the zone asked for."
  }
  assert {
    condition     = azurerm_data_protection_backup_policy_disk.daily[0].default_retention_duration == "P7D" && length(azurerm_role_assignment.backup_reads_disk) == 1
    error_message = "the data disk should be backed up daily, kept seven days, by a vault allowed to read it."
  }
  assert {
    condition     = azurerm_data_protection_backup_vault.this[0].soft_delete == "Off"
    error_message = "Soft delete should default to Off to let make down clean up the vault."
  }
}

run "vault_soft_delete_can_be_enabled" {
  command = plan
  variables {
    request = {
      cloud              = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi     = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs        = ["203.0.113.7/32"]
      web_ports          = [], access_cidrs = []
      backup_soft_delete = "On"
    }
  }
  assert {
    condition     = azurerm_data_protection_backup_vault.this[0].soft_delete == "On"
    error_message = "Subscription policies that require soft delete must be supported."
  }
}

run "backups_can_be_turned_off" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 0, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = ["0.0.0.0/0"]
    }
  }
  assert {
    condition     = length(azurerm_data_protection_backup_vault.this) == 0 && length(azurerm_role_assignment.backup_writes_snapshots) == 0
    error_message = "backup_snapshot_days = 0 should make no vault and assign no role."
  }
}

run "localhost_opens_only_ssh_and_the_network_is_outside_k3s" {
  command = plan
  assert {
    condition     = length(output.web_rules) == 0 && toset(output.ssh_rules) == toset(["203.0.113.7/32"])
    error_message = "localhost should open ssh from admin_cidrs and nothing else."
  }
  assert {
    condition     = azurerm_virtual_network.this[0].address_space == toset(["10.200.0.0/24"])
    error_message = "the install's own network should sit outside k3s's 10.42 and 10.43 ranges."
  }
}

run "dns_opens_80_publicly_and_limits_443_to_access_cidrs" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [80, 443], access_cidrs = ["198.51.100.0/24", "203.0.113.0/24"]
    }
  }
  assert {
    condition     = toset(output.web_rules) == toset(["80-0.0.0.0/0", "443-198.51.100.0/24", "443-203.0.113.0/24"])
    error_message = "dns should open 80 for Let's Encrypt but limit 443 to access_cidrs."
  }
  assert {
    condition = { for k, rule in azurerm_network_security_rule.web : k => "${rule.name}:${rule.priority}" } == {
      https = "web-https:250", http = "web-http:3900"
    }
    error_message = "one rule a port, its names and priorities fixed whatever the CIDRs, public HTTP apart from HTTPS."
  }
}

run "ip_opens_only_443_to_access_cidrs" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [443], access_cidrs = ["198.51.100.0/24"]
    }
  }
  assert {
    condition     = toset(output.web_rules) == toset(["443-198.51.100.0/24"])
    error_message = "ip should not open any port besides 443, limited to access_cidrs."
  }
}

run "an_aws_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud          = "aws", name = "lite-test", region = "us-east-1", instance_type = "r7i.xlarge", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = []
    }
  }
  expect_failures = [var.request]
}

# A CIDR added before another renames and renumbers nothing: one rule a port lists every source.
run "adding_a_cidr_changes_no_rule_name_or_priority" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["192.0.2.1/32", "203.0.113.7/32"]
      web_ports      = [443], access_cidrs = ["192.0.2.0/24", "198.51.100.0/24"]
    }
  }
  assert {
    condition     = azurerm_network_security_rule.ssh.name == "ssh" && azurerm_network_security_rule.ssh.priority == 150 && azurerm_network_security_rule.web["https"].name == "web-https" && azurerm_network_security_rule.web["https"].priority == 250
    error_message = "each rule's name and priority should not depend on how many CIDRs come before another."
  }
  assert {
    condition     = toset(output.ssh_rules) == toset(["192.0.2.1/32", "203.0.113.7/32"]) && toset(output.web_rules) == toset(["443-192.0.2.0/24", "443-198.51.100.0/24"])
    error_message = "every CIDR should reach its port through the one rule."
  }
}

# The sender: a throwaway VM in the box's network, ssh from the operator alone, the same login key.
run "a_sender_sits_in_the_box_s_network_and_only_the_operator_reaches_it" {
  command = plan
  variables {
    request = {
      cloud          = "azure", name = "lite-test", region = "eastus", instance_type = "Standard_E4s_v5", arch = "amd64"
      system_disk_gi = 40, data_disk_gi = 130, backup_snapshot_days = 7, subnet_id = ""
      admin_cidrs    = ["203.0.113.7/32"]
      web_ports      = [], access_cidrs = [], sender_instance_type = "Standard_F4s_v2"
    }
  }
  assert {
    condition     = azurerm_linux_virtual_machine.sender[0].size == "Standard_F4s_v2" && azurerm_linux_virtual_machine.sender[0].admin_ssh_key == azurerm_linux_virtual_machine.this.admin_ssh_key
    error_message = "the sender should be its own VM of the sender's size, reached with the box's login key."
  }
  assert {
    condition     = toset(azurerm_network_security_rule.sender_ssh[0].source_address_prefixes) == toset(["203.0.113.7/32"]) && azurerm_network_security_rule.sender_ssh[0].destination_port_range == "22"
    error_message = "only ssh from the operator should reach the sender."
  }
  assert {
    condition     = length(azurerm_network_security_rule.ssh_from_sender) == 1 && azurerm_network_security_rule.ssh_from_sender[0].destination_port_range == "22" && azurerm_network_security_rule.ssh_from_sender[0].priority < azurerm_network_security_rule.deny_vnet.priority
    error_message = "the box should take ssh from the sender, ahead of the rule that refuses the rest of the network."
  }
}

# Azure admits every port from the virtual network by default; the box refuses it, as AWS and Google Cloud do,
# and keeps every rule it means ahead of that.
run "the_box_refuses_the_rest_of_its_network" {
  command = plan
  assert {
    condition = (
      azurerm_network_security_rule.deny_vnet.access == "Deny" && azurerm_network_security_rule.deny_vnet.source_address_prefix == "VirtualNetwork" &&
      azurerm_network_security_rule.ssh.priority < azurerm_network_security_rule.deny_vnet.priority &&
      alltrue([for r in values(azurerm_network_security_rule.web) : r.priority < azurerm_network_security_rule.deny_vnet.priority])
    )
    error_message = "the box should refuse the virtual network below every rule it allows."
  }
}

run "no_sender_unless_asked_for" {
  command = plan
  assert {
    condition     = length(azurerm_linux_virtual_machine.sender) == 0 && length(azurerm_public_ip.sender) == 0 && output.sender == null
    error_message = "a plain install should make no sender."
  }
}

# Trusted Launch, as the Google Cloud box's shielded instance.
run "the_box_boots_with_trusted_launch" {
  command = plan
  assert {
    condition     = azurerm_linux_virtual_machine.this.secure_boot_enabled && azurerm_linux_virtual_machine.this.vtpm_enabled
    error_message = "the box should boot with secure boot and a vTPM."
  }
}

# The domain's A record, made with the machine at its address (dns_zone).
run "the_domain_points_at_the_box_when_its_zone_is_named" {
  command = plan
  variables {
    request = merge(var.request, { dns = { zone = "dns-rg/example.com", name = "lite.example.com" } })
  }
  assert {
    condition     = azurerm_dns_a_record.domain[0].name == "lite" && azurerm_dns_a_record.domain[0].zone_name == "example.com" && azurerm_dns_a_record.domain[0].resource_group_name == "dns-rg" && azurerm_dns_a_record.domain[0].records == toset(["198.51.100.4"])
    error_message = "with a zone named, the box should own its domain's A record in it, at its public IP."
  }
}

run "a_domain_at_the_zones_apex_is_its_at_record" {
  command = plan
  variables {
    request = merge(var.request, { dns = { zone = "dns-rg/example.com", name = "example.com" } })
  }
  assert {
    condition     = azurerm_dns_a_record.domain[0].name == "@"
    error_message = "a domain that is the zone itself should be its @ record."
  }
}

run "a_domain_outside_its_zone_is_refused" {
  command = plan
  variables {
    request = merge(var.request, { dns = { zone = "dns-rg/example.com", name = "lite.example.org" } })
  }
  expect_failures = [azurerm_dns_a_record.domain[0]]
}
