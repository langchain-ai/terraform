#------------------------------------------------------------------------------
# A cluster: many Lites on one Kubernetes cluster, each a tenant with its own data and its own access.
# Where the cluster comes from, who may reach it, and the tenants; each tenant's fields are a Lite's
# settings (install/variables.tf) and where its pods run (nodes).
#------------------------------------------------------------------------------

variable "name" {
  type        = string
  default     = "langsmith-lite"
  description = "Names the cluster and what Lite makes on it beside the tenants."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,30}$", var.name))
    error_message = "name must be lowercase letters, digits and hyphens, starting with a letter, at most 31 characters."
  }
}

variable "cloud" {
  type        = string
  default     = "existing"
  description = "Where the cluster comes from. aws: an EKS cluster, azure: an AKS cluster, each made by its own Terraform in cluster/<cloud>, which make up applies first, with a node pool for each tenant on nodes of its own. existing: a cluster you already run (k3s, kubeadm, RKE2, or a managed one), reached through kubeconfig and kube_context, whose dedicated nodes you name per tenant."

  validation {
    condition     = contains(["aws", "azure", "existing"], var.cloud)
    error_message = "cloud must be aws, azure or existing."
  }
}

variable "tenants" {
  type        = any
  default     = {}
  description = <<-EOT
    Each tenant by its name: a Lite's settings (install/variables.tf: size, retention, admin_email ...) and
      nodes   "dedicated": nodes of its own, a node pool of the size's machine on aws and azure (labelled and
              tainted langsmith-lite/tenant=<name>), or on existing the node named in node; "shared" (the
              default): the cluster's shared nodes, held apart by namespaces, network policies and credentials.
      node    existing with nodes = "dedicated": the Kubernetes node it runs on, which Lite labels and taints.
    A tenant is reached on its own domain through the cluster's one ingress, with a Let's Encrypt
    certificate: access is dns, and domain is required.
  EOT
}

variable "region" {
  type        = string
  default     = null
  description = "cloud = aws or azure: the region. Unset: us-east-1 on AWS, eastus on Azure."
}

variable "admin_cidrs" {
  type        = list(string)
  default     = []
  description = "cloud = aws or azure: who may reach the cluster's API server. Your address, as a /32."

  validation {
    condition     = alltrue([for c in var.admin_cidrs : can(cidrhost(c, 0)) && !endswith(c, "/0")])
    error_message = "admin_cidrs must be CIDR blocks, such as 203.0.113.7/32, and never the whole internet."
  }
}

variable "system_instance_type" {
  type        = string
  default     = ""
  description = "cloud = aws or azure: the system pool's machine, which runs the cluster's add-ons and its one ingress. Unset: 4 vCPU and 16 GiB (m7i.xlarge, Standard_D4s_v5)."
}

variable "shared_instance_type" {
  type        = string
  default     = ""
  description = "cloud = aws or azure: the shared pool's machine, for tenants on shared nodes. Unset: size l's machine. Must be one of install/sizes.yaml's types for that cloud, with room for every shared pod after reservation and headroom."

  validation {
    condition     = !local.provider_made || var.shared_instance_type == null || var.shared_instance_type == "" || contains(keys(local.shared_machines), var.shared_instance_type)
    error_message = "shared_instance_type must be one of install/sizes.yaml's types for this cloud, so its CPU, memory and reservation are known."
  }

  validation {
    condition     = !local.provider_made || length(lookup(local.shared_fit_problems, coalesce(var.shared_instance_type, local.default_shared_instance_type), [])) == 0
    error_message = "A shared tenant's pod does not fit: ${join("; ", lookup(local.shared_fit_problems, coalesce(var.shared_instance_type, local.default_shared_instance_type), []))}. Choose a larger shared_instance_type or reduce the pod's request."
  }
}

variable "kubeconfig" {
  type        = string
  default     = null
  description = "The kubeconfig the cluster is reached through. cloud = existing: yours (~/.kube/config, for example); aws and azure: written by make up from cluster/<cloud>'s output, never by hand."
}

variable "kube_context" {
  type        = string
  default     = null
  description = "cloud = existing: the kubeconfig's context for the cluster, so a plan never lands on whatever context is current."
}

variable "storage_class" {
  type        = string
  default     = ""
  description = "cloud = existing: the cluster's storage class for the stores' volumes, one that keeps a volume when its claim is deleted (Retain). On aws and azure Lite makes it."
}

variable "scratch_storage_class" {
  type        = string
  default     = ""
  description = "cloud = existing: the class for SmithDB's query cache, rebuilt if lost. On aws and azure Lite makes it."
}

variable "acme_email" {
  type        = string
  default     = ""
  description = "The email Let's Encrypt registers every tenant's certificate to."
}

variable "provider_cluster" {
  type = object({
    name            = string
    endpoint        = string
    csi_provisioner = string
    tenant_pools    = map(string)
  })
  default     = null
  description = "cloud = aws or azure: the cluster cluster/<cloud> made, written by make up to provider_cluster.auto.tfvars.json from that Terraform's output. Never set by hand."
}

variable "resolved" {
  type = object({
    charts        = map(string)
    app_versions  = map(string)
    scrape_values = optional(string, "")
  })
  default     = null
  description = "Written to cluster/resolved.auto.tfvars.json by make plan (lib/versions.sh): the exact versions install/pins.yaml's lines resolve to. null in the offline tests."
}

variable "langsmith_license_key" {
  type        = string
  default     = ""
  sensitive   = true
  description = "The LangSmith license key every tenant runs with. make up asks for it once and keeps it in cluster/.secrets.env."
}
