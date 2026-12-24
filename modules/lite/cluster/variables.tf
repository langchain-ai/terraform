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
  description = "Where the cluster comes from. aws: an EKS cluster, azure: an AKS cluster, gcp: a GKE cluster, each made by its own Terraform in cluster/<cloud>, which make up applies first, with a node pool for each tenant on nodes of its own. existing: a cluster you already run (k3s, kubeadm, RKE2, or a managed one), reached through kubeconfig and kube_context, whose dedicated nodes you name per tenant."

  validation {
    condition     = contains(["aws", "azure", "gcp", "existing"], var.cloud)
    error_message = "cloud must be aws, azure, gcp or existing."
  }
}

variable "tenants" {
  type        = any
  default     = {}
  description = <<-EOT
    Each tenant by its name: a Lite's settings (install/variables.tf: size, retention, admin_email ...) and
      nodes   "dedicated": nodes of its own, a node pool of the size's machine on aws, azure and gcp (labelled and
              tainted langsmith-lite/tenant=<name>), or on existing the node named in node; "shared" (the
              default): the cluster's shared nodes, held apart by namespaces, network policies and credentials.
      node    existing with nodes = "dedicated": the Kubernetes node it runs on, which Lite labels and taints.
    A tenant is reached on its own domain through its own ingress, a Traefik in <namespace>-ingress behind
    a load balancer of its own, with its own Let's Encrypt certificate (or through the cluster's controller,
    with ingress_class): access is dns, and domain is required.
  EOT
}

variable "region" {
  type        = string
  default     = null
  description = "cloud = aws, azure or gcp: the region. Unset: us-east-1 on AWS, eastus on Azure, us-central1 on Google Cloud."
}

variable "backup_snapshot_days" {
  type        = number
  default     = 7
  description = "cloud = aws, azure or gcp: days each tenant's daily backup is kept, at 03:00 UTC, as a box's snapshots: AWS Backup for EKS, Azure Backup for AKS, Backup for GKE, each the cloud's own. 0 turns them off. On a cluster of your own, its own backup covers the tenants."

  validation {
    condition     = var.backup_snapshot_days >= 0 && floor(var.backup_snapshot_days) == var.backup_snapshot_days
    error_message = "backup_snapshot_days must be a whole number of days, 0 or more."
  }
}

variable "backup_soft_delete" {
  type        = string
  default     = "Off"
  nullable    = false
  description = "cloud = azure: the tenants' backup vault's soft delete, as a box's azure_backup_soft_delete. Off lets make down remove it whole; On or AlwaysOn if your subscription requires it."

  validation {
    condition     = contains(["Off", "On", "AlwaysOn"], var.backup_soft_delete)
    error_message = "backup_soft_delete must be Off, On, or AlwaysOn."
  }
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "cloud = aws, azure or gcp: tags (labels on Google Cloud) on everything the cluster's Terraform makes, beside langsmith-lite, which Lite sets and these cannot replace. Use this for any tags your account requires, as a box's tags."

  validation {
    condition     = !contains(keys(var.tags), "langsmith-lite")
    error_message = "tags may not set langsmith-lite: Lite sets it to the cluster's name."
  }
}

variable "azure_zone" {
  type        = string
  default     = "1"
  nullable    = false
  description = "cloud = azure: the availability zone of the tenants' node pools. Their Premium SSD v2 volumes attach only in their zone, as an Azure box's VM and disk share one; pick one that offers the sizes' VMs."

  validation {
    condition     = contains(["1", "2", "3"], var.azure_zone)
    error_message = "azure_zone must be 1, 2 or 3."
  }
}

variable "project" {
  type        = string
  default     = null
  description = "cloud = gcp: the Google Cloud project the cluster is made in. Said, not read from gcloud's configuration, so a plan never lands in whichever project is current."
}

variable "admin_cidrs" {
  type        = list(string)
  default     = []
  description = "cloud = aws, azure or gcp: who may reach the cluster's API server. Your address, as a /32."

  validation {
    condition     = alltrue([for c in var.admin_cidrs : can(cidrhost(c, 0)) && try(tonumber(split("/", c)[1]) >= 8, false)])
    error_message = "admin_cidrs must be CIDR blocks, such as 203.0.113.7/32, none wider than /8."
  }
}

variable "system_instance_type" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp: the system pool's machine, which runs the cluster's add-ons. Unset: 4 vCPU and 16 GiB (m7i.xlarge, Standard_D4s_v5, n4-standard-4; on GKE a machine that takes Hyperdisk, as every pool's disks are Hyperdisk Balanced)."
}

variable "shared_instance_type" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp: the shared pool's machine, for tenants on shared nodes: one of a size's machines for that cloud (install/sizes.yaml), so its CPU, memory and reservation are known. Unset: size l's."

  validation {
    condition     = var.cloud == "existing" || var.shared_instance_type == null || var.shared_instance_type == "" || contains([for s in values(local.sizes.sizes) : s[var.cloud]], var.shared_instance_type)
    error_message = "shared_instance_type must be one of a size's machines for this cloud (install/sizes.yaml)."
  }
}

variable "kubeconfig" {
  type        = string
  default     = null
  description = "The kubeconfig the cluster is reached through. cloud = existing: yours (~/.kube/config, for example); aws, azure and gcp: written by make up from cluster/<cloud>'s output, never by hand."
}

variable "kube_context" {
  type        = string
  default     = null
  description = "cloud = existing: the kubeconfig's context for the cluster, so a plan never lands on whatever context is current."

  # Unset, the providers and kubectl took the kubeconfig's current context, which a switch elsewhere moves:
  # a plan for one cluster could change another (Robin, @robin-agent, terraform#591).
  validation {
    condition     = var.cloud != "existing" || try(length(var.kube_context) > 0, false)
    error_message = "cloud = existing needs kube_context: the kubeconfig's context for the cluster, so nothing lands on whichever context is current."
  }
}

variable "storage_class" {
  type        = string
  default     = ""
  description = "cloud = existing: the cluster's storage class for the stores' volumes, one that keeps a volume when its claim is deleted (Retain). On aws, azure and gcp Lite makes it."
}

variable "scratch_storage_class" {
  type        = string
  default     = ""
  description = "cloud = existing: the class for SmithDB's query cache, rebuilt if lost. On aws, azure and gcp Lite makes it."
}

variable "existing_cloud" {
  type        = string
  default     = ""
  description = "cloud = existing: the cloud your cluster runs on (aws, azure or gcp), so Lite makes each size's storage classes there, the box's disk, as on a cluster it makes, with the account's tags on every volume; the tenants' nodes must take that disk (on gcp, Hyperdisk Balanced, such as N4). Empty: name storage_class and scratch_storage_class instead."

  validation {
    condition     = contains(["", "aws", "azure", "gcp"], var.existing_cloud)
    error_message = "existing_cloud must be aws, azure, gcp, or empty."
  }
}

variable "ingress_class" {
  type        = string
  default     = ""
  description = "cloud = existing: the ingress class of the cluster's own controller, to route the tenants through it rather than give each tenant a Traefik of its own. Empty: each tenant gets its own, behind its own load balancer, with its own Let's Encrypt certificate."
}

variable "ingress_namespace" {
  type        = string
  default     = ""
  description = "With ingress_class: the namespace the cluster's ingress controller runs in, which each tenant's network policy admits."
}

variable "ingress_annotations" {
  type        = map(string)
  default     = {}
  description = "With ingress_class: the annotations each tenant's Ingress carries for the cluster's controller, such as a cert-manager issuer for its certificate."
}

variable "acme_email" {
  type        = string
  default     = ""
  description = "The email Let's Encrypt registers every tenant's certificate to."
}

variable "dns_zone" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp: the zone that holds every tenant's domain, so make up writes each tenant's record at its load balancer once the cloud gives it an address, and deletes it with the tenant. aws: the Route 53 hosted zone's id; azure: <resource group>/<zone>; gcp: the Cloud DNS managed zone's name, in project. Empty: the records are yours, and make up says where each must point (OPERATE.md, Reaching it)."

  validation {
    condition = var.dns_zone == "" || (
      var.cloud == "aws" ? can(regex("^Z[A-Z0-9]{1,31}$", var.dns_zone)) :
      var.cloud == "azure" ? can(regex("^[A-Za-z0-9._()-]{1,90}/[a-z0-9.-]{1,253}$", var.dns_zone)) :
      var.cloud == "gcp" ? can(regex("^[a-z][a-z0-9-]{0,62}$", var.dns_zone)) : false
    )
    error_message = "dns_zone is a Route 53 hosted zone id on aws (Z...), <resource group>/<zone> on azure, or a Cloud DNS managed zone's name on gcp; on a cluster of your own the records are yours."
  }
}

variable "provider_cluster" {
  type = object({
    name            = string
    endpoint        = string
    csi_provisioner = string
    tenant_pools    = map(string)
  })
  default     = null
  description = "cloud = aws, azure or gcp: the cluster cluster/<cloud> made, written by make up to provider_cluster.auto.tfvars.json from that Terraform's output. Never set by hand."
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

variable "store_credentials" {
  type = map(object({
    postgres_password       = optional(string, "")
    redis_password          = optional(string, "")
    object_store_access_key = optional(string, "")
    object_store_secret_key = optional(string, "")
  }))
  default     = {}
  sensitive   = true
  description = "Each tenant's stores of its own (a tenant's stores), keyed by tenant: their credentials (install/variables.tf, store_credentials), from cluster/.secrets.env's STORE_CREDENTIALS line as TF_VAR_store_credentials."
}

variable "sender" {
  type        = bool
  default     = false
  description = "A throwaway node the load test runs from (make soak, the experiments): on aws, azure and gcp a pool of one of install/sizes.yaml's sender machine, labelled and tainted for it alone; on existing, the pod runs on any node. sender = false removes it."
}

variable "aws_roles_made" {
  type        = bool
  default     = false
  description = "cloud = aws: an administrator has made the cluster's IAM roles with aws/roles (OPERATE.md, Permissions), and make up uses them by name, <name>-cluster and the rest, making none. False: make up makes them itself, which the identity running it must be allowed to do."
}

variable "azure_resource_group" {
  type        = string
  default     = ""
  description = "cloud = azure: a resource group an administrator made, to make the cluster in, with the operator's roles assigned on it and on azure_snapshot_resource_group alone (OPERATE.md, Permissions). Empty: the cluster makes groups of its own, which needs the roles on the subscription."
}

variable "azure_snapshot_resource_group" {
  type        = string
  default     = ""
  description = "cloud = azure, with azure_resource_group: the resource group an administrator made for the tenants' backup snapshots, beside the cluster's."

  # Backups on a given group with no snapshot group would make one at the subscription, where the operator's
  # roles do not reach, and fail part way through the apply.
  validation {
    condition     = var.azure_resource_group == "" || var.backup_snapshot_days == 0 || var.azure_snapshot_resource_group != ""
    error_message = "with azure_resource_group and backups on, azure_snapshot_resource_group must name a group of its own too; or set backup_snapshot_days = 0."
  }
}
