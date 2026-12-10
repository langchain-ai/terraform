# This module is the OCP analog of azure/infra/modules/k8s-cluster: where that module's
# azurerm_kubernetes_cluster resource IS the cluster, there is no native "nested SNO"
# Azure resource — so this module drives the KVM/agent-install bootstrap over SSH via
# null_resource provisioners and exposes a kubeconfig path, matching the same
# "one terraform apply produces a usable cluster" contract the AKS module provides.

variable "host_public_ip" {
  type        = string
  description = "Public IP of the azure-host VM (module.azure_host.public_ip_address)."
}

variable "admin_username" {
  type        = string
  description = "SSH username on the host VM. Must match azure-host's admin_username."
}

variable "ssh_private_key" {
  type        = string
  sensitive   = true
  description = "Private key (contents, not a path) matching the public key authorized on the host VM. Used only for the SSH connection that drives the bootstrap — never written to disk in cleartext by this module."
}

variable "pull_secret" {
  type        = string
  sensitive   = true
  description = "Red Hat pull secret (JSON, contents) required by openshift-install / the agent installer."
}

variable "cluster_name" {
  type        = string
  description = "SNO cluster name, e.g. \"sno-langsmith\"."
  default     = "sno-langsmith"
}

variable "base_domain" {
  type        = string
  description = "Base domain the cluster's API/apps FQDNs are built under, e.g. an Azure DNS zone name. Must resolve to host_public_ip (see azure-host's enable_dns_record)."
}

variable "scripts_path" {
  type        = string
  description = "Local path to the infra/scripts directory uploaded to the host and run in order (00-05). Empty string resolves to ../../scripts relative to this module (see locals.tf) — variable defaults can't reference path.module directly."
  default     = ""
}

variable "kubeconfig_output_path" {
  type        = string
  description = "Local path this module writes the cluster's kubeconfig to after install completes. The root module's kubeconfig_path variable should point here. Empty string resolves to ../../../generated/kubeconfig relative to this module (see locals.tf)."
  default     = ""
}

variable "kubeadmin_password_output_path" {
  type        = string
  description = "Local path this module writes the cluster's kubeadmin web-console password to. Empty string resolves to ../../../generated/kubeadmin-password relative to this module (see locals.tf)."
  default     = ""
}

variable "bootstrap_timeout" {
  type        = string
  description = "Timeout for the remote-exec step that waits for install-complete (Terraform duration string)."
  default     = "90m"
}

# Single source of truth for every guest's static IP and MAC — previously
# duplicated as matching hardcoded literals across 01-setup-kvm.sh (bridge/
# firewall forward target), 03-generate-sno-iso.sh (agent-config.yaml's
# rendezvousIP + per-host network config), and 04-deploy-sno.sh (virt-install's
# --network mac= flag). Editing one without the others silently breaks a
# guest's static IP assignment — passing the whole list in from here once, via
# the same remote-exec `export` mechanism CLUSTER_NAME/BASE_DOMAIN already use,
# removes that risk.
#
# Rebuilt 2026-10-23 from the prior single sno-master guest into a 3-node
# compact OpenShift cluster (3 masters, all schedulable, compute.replicas=0) —
# same existing Azure host, no new vCPU/quota, just more/smaller KVM guests so
# MinIO (and anything else relying on pod anti-affinity) has genuinely distinct
# nodes to spread across. guest_nodes[0] is still the agent installer's
# rendezvousIP (that part of the agent-based install flow is unavoidable — one
# host has to coordinate discovery), but external/API access no longer targets
# it specifically — see api_vip/ingress_vip below. (2026-12-09: guest_nodes[0]
# WAS also api./api-int.'s sole target — a hard circular dependency, root-caused
# via assisted-service + bootkube.sh log evidence: master-0 plays bootstrap AND
# permanent-master roles, so during the window between "temporary bootstrap
# control plane torn down" and "master-0 reboots into its permanent apiserver",
# nothing could ever serve api-int, because api-int pointed at master-0 alone.
# `wait-for-ceo` needs api-int up to let master-0 proceed to reboot — a genuine
# deadlock, not a timing race. Fixed by switching install-config.yaml's platform
# from `none: {}` to `baremetal` with apiVIPs/ingressVIPs set, which makes the
# agent-based installer deploy the standard keepalived+CoreDNS VIP management
# across all 3 masters (documented, supported path for compact/non-SNO clusters
# with no external LB) — now any master that's up can serve api-int.)
variable "guest_nodes" {
  type = list(object({
    name = string
    ip   = string
    mac  = string
  }))
  description = "One entry per KVM guest / OpenShift node. First entry is the agent-based installer's rendezvous host (discovery coordination only — no longer the sole API/ingress target, see api_vip/ingress_vip)."
  default = [
    { name = "master-0", ip = "192.168.126.10", mac = "52:54:00:12:34:10" },
    { name = "master-1", ip = "192.168.126.11", mac = "52:54:00:12:34:11" },
    { name = "master-2", ip = "192.168.126.12", mac = "52:54:00:12:34:12" },
  ]
}

# Floating VIPs for api-int/api (apiVIPs) and *.apps (ingressVIPs), owned by
# whichever master currently wins the keepalived VRRP election — baked into
# install-config.yaml's `platform.baremetal` block (03-generate-sno-iso.sh),
# so the OpenShift installer itself deploys and manages keepalived + CoreDNS
# static pods on all 3 masters; nothing hand-rolled. Deliberately OUTSIDE
# 01-setup-kvm.sh's DHCP range (192.168.126.2-252, shrunk from .254 to make
# room) — a VIP inside the DHCP pool risks a real lease collision; Red Hat's
# own docs call this out for the same reason. 01-setup-kvm.sh's host-side
# firewalld forward-port rules and 00-check-prereqs.sh's /etc/hosts entries
# both target these instead of guest_nodes[0] now.
variable "api_vip" {
  type        = string
  description = "Floating VIP for api./api-int.<cluster>.<domain>, managed by keepalived across all masters once OpenShift deploys it. Must be in bridge_network_cidr, outside 01-setup-kvm.sh's DHCP range."
  default     = "192.168.126.253"
}

variable "ingress_vip" {
  type        = string
  description = "Floating VIP for *.apps.<cluster>.<domain>, managed by keepalived across all masters once OpenShift deploys it. Must be in bridge_network_cidr, outside 01-setup-kvm.sh's DHCP range."
  default     = "192.168.126.254"
}

variable "bridge_network_cidr" {
  type        = string
  description = "CIDR of the virbr1 NAT bridge guest_ip lives on, used in install-config.yaml's networking.machineNetwork (the installer validates the host's IP falls within this) and as 01-setup-kvm.sh's firewalld trusted-source scope. NOT actually a free knob yet: 01-setup-kvm.sh hardcodes the bridge's own gateway/netmask (192.168.126.1/24) and DHCP range (.2-.252) rather than deriving them from this value, so changing it without also updating the script would desync the two — the validation below pins it to the one value the script actually supports until that's fixed."
  default     = "192.168.126.0/24"

  validation {
    condition     = var.bridge_network_cidr == "192.168.126.0/24"
    error_message = "01-setup-kvm.sh hardcodes the bridge gateway/netmask/DHCP range for 192.168.126.0/24 and does not derive them from this variable. Changing this value alone would desync install-config.yaml's machineNetwork from the actual bridge topology."
  }
}
