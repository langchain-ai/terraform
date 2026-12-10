# Azure "simulated baremetal" host for a nested-virtualization Single Node OpenShift POC.
# See ../../ARCHITECTURE.md for the overall shape this module provisions the bottom layer of.

variable "resource_group_name" {
  type        = string
  description = "Resource group to create for the host VM and its networking."
}

variable "location" {
  type        = string
  description = "Azure region, e.g. \"eastus\"."
}

variable "project" {
  type        = string
  description = "Short name used as a prefix for all resource names (e.g. \"ls-ocp-poc\")."
}

variable "vm_size" {
  type        = string
  description = "VM size for the nested-virtualization host. Must support nested virtualization. Root module defaults to Standard_D16s_v3 (DSv3 family) — see infra/variables.tf for why (Dsv5-family quota is 0 on this subscription, no instant self-service increase available)."
  default     = "Standard_D16s_v3"
}

variable "admin_username" {
  type        = string
  description = "Admin username for the VM. Auth is SSH-key only — no password auth."
  default     = "azureuser"
}

variable "ssh_public_key" {
  type        = string
  description = "SSH public key (contents, not a path) authorized for admin_username."
}

variable "admin_source_cidrs" {
  type        = list(string)
  description = <<-EOT
    CIDR ranges allowed to reach SSH (22) and the OCP API (6443) on this host.
    Required, non-empty — deliberately no default, so an operator must explicitly
    scope this rather than inherit an open range. Use your own egress IP(s)/32,
    not 0.0.0.0/0.
  EOT

  validation {
    condition     = length(var.admin_source_cidrs) > 0
    error_message = "admin_source_cidrs must list at least one explicit CIDR — it is not left open by default."
  }
}

variable "app_source_cidrs" {
  type        = list(string)
  description = <<-EOT
    CIDR ranges allowed to reach the OCP console / LangSmith ingress (443, 80).
    Required, non-empty. Can be broader than admin_source_cidrs (e.g. a team's
    office/VPN range) but must be stated explicitly, not defaulted to the internet.
  EOT

  validation {
    condition     = length(var.app_source_cidrs) > 0
    error_message = "app_source_cidrs must list at least one explicit CIDR — it is not left open by default."
  }
}

variable "vnet_address_space" {
  type        = list(string)
  description = "Address space for the host's VNet."
  default     = ["10.10.0.0/24"]
}

variable "subnet_address_prefix" {
  type        = list(string)
  description = "Address prefix for the single subnet the host NIC lives in."
  default     = ["10.10.0.0/27"]
}

variable "os_disk_size_gb" {
  type        = number
  description = "OS disk size in GB (Premium SSD)."
  default     = 128
}

variable "data_disk_size_gb" {
  type        = number
  description = "Data disk size in GB (Premium SSD) — backs the KVM/libvirt storage pool for the nested SNO guest plus its in-cluster PVs."
  default     = 1024
}

variable "enable_dns_record" {
  type        = bool
  description = "Whether to create an A record in an existing Azure DNS zone pointing at the host's public IP."
  default     = false
}

variable "dns_zone_name" {
  type        = string
  description = "Name of an existing Azure DNS zone to add the record to. Required if enable_dns_record is true."
  default     = ""
}

variable "dns_zone_resource_group_name" {
  type        = string
  description = "Resource group containing dns_zone_name. Required if enable_dns_record is true."
  default     = ""
}

variable "dns_record_name" {
  type        = string
  description = "Record name (subdomain label) to create under dns_zone_name, e.g. \"ocp-poc\"."
  default     = "ocp-poc"
}

variable "tags" {
  type        = map(string)
  description = "Common Azure resource tags."
  default     = {}
}
