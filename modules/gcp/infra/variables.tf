# Variables for LangSmith GKE Terraform Configuration

#------------------------------------------------------------------------------
# Project Configuration
#------------------------------------------------------------------------------
variable "project_id" {
  description = "GCP Project ID where resources will be created"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Project ID must be 6-30 characters, start with a letter, and contain only lowercase letters, numbers, and hyphens."
  }
}

variable "region" {
  description = "GCP region for resources"
  type        = string
  default     = "us-west2"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]$", var.region))
    error_message = "Region must be a valid GCP region (e.g., us-west2, europe-west1)."
  }
}

variable "zone" {
  description = "GCP zone for zonal resources"
  type        = string
  default     = "us-west2-a"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]-[a-z]$", var.zone))
    error_message = "Zone must be a valid GCP zone (e.g., us-west2-a)."
  }
}

variable "environment" {
  description = "Environment name (e.g., dev, staging, prod)"
  type        = string
  default     = "prod"

  validation {
    condition     = contains(["dev", "staging", "prod", "test", "uat"], var.environment)
    error_message = "Environment must be one of: dev, staging, prod, test, uat."
  }
}

#------------------------------------------------------------------------------
# Naming Configuration (IMPORTANT: Prevents resource collisions)
#------------------------------------------------------------------------------
variable "name_prefix" {
  description = "Prefix for all resource names to avoid collisions (e.g., 'mycompany', 'team1'). Use lowercase letters, numbers, and hyphens only."
  type        = string
  default     = "ls" # Short for LangSmith

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,10}$", var.name_prefix))
    error_message = "Name prefix must be 1-11 characters, start with a letter, and contain only lowercase letters, numbers, and hyphens."
  }
}

variable "langsmith_admin_email" {
  description = "Initial LangSmith organization admin email. Stored as configuration and written to initialOrgAdminEmail in Helm values."
  type        = string
  default     = ""
}

variable "unique_suffix" {
  description = "Add a unique random suffix to resource names (recommended for multi-tenant projects)"
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# Networking Configuration
#------------------------------------------------------------------------------
# Note: External PostgreSQL and Redis always use private connections (VPC peering)

variable "subnet_cidr" {
  description = "CIDR range for the subnet (must not overlap with existing ranges)"
  type        = string
  default     = "10.0.0.0/20"

  validation {
    condition     = can(cidrhost(var.subnet_cidr, 0))
    error_message = "Subnet CIDR must be a valid CIDR notation."
  }
}

variable "pods_cidr" {
  description = "CIDR range for GKE pods (must not overlap with subnet or services)"
  type        = string
  default     = "10.4.0.0/14"

  validation {
    condition     = can(cidrhost(var.pods_cidr, 0))
    error_message = "Pods CIDR must be a valid CIDR notation."
  }
}

variable "services_cidr" {
  description = "CIDR range for GKE services (must not overlap with subnet or pods)"
  type        = string
  default     = "10.8.0.0/20"

  validation {
    condition     = can(cidrhost(var.services_cidr, 0))
    error_message = "Services CIDR must be a valid CIDR notation."
  }
}

# Used only when sandbox_runtime_source = "external". They must not
# overlap each other, the ranges above, or the private services range Google
# picked when the VPC was first applied (see the README if the subnet create
# fails with an overlap error).
variable "sandbox_subnet_cidr" {
  description = "Primary CIDR range of the sandbox cluster's subnet (sandbox node IPs). Used only when sandbox_runtime_source = \"external\"."
  type        = string
  default     = "10.10.0.0/20"

  validation {
    condition     = can(cidrhost(var.sandbox_subnet_cidr, 0))
    error_message = "sandbox_subnet_cidr must be a valid CIDR notation."
  }
}

variable "sandbox_pods_cidr" {
  description = "Secondary CIDR range for the sandbox cluster's pods. Used only when sandbox_runtime_source = \"external\"."
  type        = string
  default     = "10.12.0.0/16"

  validation {
    condition     = can(cidrhost(var.sandbox_pods_cidr, 0))
    error_message = "sandbox_pods_cidr must be a valid CIDR notation."
  }
}

variable "sandbox_services_cidr" {
  description = "Secondary CIDR range for the sandbox cluster's services. Used only when sandbox_runtime_source = \"external\"."
  type        = string
  default     = "10.10.16.0/20"

  validation {
    condition     = can(cidrhost(var.sandbox_services_cidr, 0))
    error_message = "sandbox_services_cidr must be a valid CIDR notation."
  }
}

#------------------------------------------------------------------------------
# GKE Configuration
#------------------------------------------------------------------------------
variable "gke_use_autopilot" {
  description = "Use GKE Autopilot mode (recommended for simplicity, managed node pools)"
  type        = bool
  default     = false
}

variable "gke_node_count" {
  description = "Initial number of nodes per zone (Standard mode only)"
  type        = number
  default     = 2

  validation {
    condition     = var.gke_node_count >= 1 && var.gke_node_count <= 100
    error_message = "Node count must be between 1 and 100."
  }
}

variable "gke_min_nodes" {
  description = "Minimum number of nodes per zone for autoscaling"
  type        = number
  default     = 2

  validation {
    condition     = var.gke_min_nodes >= 1
    error_message = "Minimum nodes must be at least 1."
  }
}

variable "gke_max_nodes" {
  description = "Maximum number of nodes per zone for autoscaling"
  type        = number
  default     = 10

  validation {
    condition     = var.gke_max_nodes >= 1 && var.gke_max_nodes <= 1000
    error_message = "Maximum nodes must be between 1 and 1000."
  }
}

variable "gke_machine_type" {
  description = "Machine type for GKE nodes (e.g., e2-standard-4, n2-standard-8)"
  type        = string
  default     = "e2-standard-4"
}

variable "gke_spot" {
  description = "Create the primary GKE node pool from Spot VMs. False leaves the pool on demand. Sandbox-host and SmithDB pools stay on demand."
  type        = bool
  default     = false
}

variable "gke_disk_size" {
  description = "Disk size in GB for GKE nodes"
  type        = number
  default     = 100

  validation {
    condition     = var.gke_disk_size >= 30 && var.gke_disk_size <= 65536
    error_message = "Disk size must be between 30 and 65536 GB."
  }
}

variable "gke_node_service_account_email" {
  description = "Service account email to run standard-mode GKE nodes. Null keeps the GKE default; production deployments should pass a minimally privileged node service account. Pods use Workload Identity separately."
  type        = string
  default     = null
}

variable "gke_release_channel" {
  description = "GKE release channel: RAPID, REGULAR, or STABLE"
  type        = string
  default     = "REGULAR"

  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE"], var.gke_release_channel)
    error_message = "Release channel must be RAPID, REGULAR, or STABLE."
  }
}

variable "gke_deletion_protection" {
  description = "Enable deletion protection for the GKE cluster (recommended for production)"
  type        = bool
  default     = true
}

variable "gke_network_policy_provider" {
  description = "GKE network policy provider: CALICO (legacy) or DATA_PLANE_V2 (Cilium-based, recommended). Note: Autopilot clusters always use Dataplane V2."
  type        = string
  default     = "DATA_PLANE_V2"

  validation {
    condition     = contains(["CALICO", "DATA_PLANE_V2"], var.gke_network_policy_provider)
    error_message = "Network policy provider must be CALICO or DATA_PLANE_V2."
  }
}

variable "gke_master_authorized_cidrs" {
  description = "External CIDRs permitted to reach the GKE master endpoint. Empty list (default) omits the master_authorized_networks_config block, leaving the master publicly reachable so Terraform-managed Helm/kubectl steps work from any apply host. Production deployments populate this with operator/CI egress CIDRs."
  type = list(object({
    cidr_block   = string
    display_name = string
  }))
  default = []
}

#------------------------------------------------------------------------------
# Cloud SQL (PostgreSQL) Configuration
#------------------------------------------------------------------------------
variable "postgres_version" {
  description = "PostgreSQL version"
  type        = string
  default     = "POSTGRES_15"

  validation {
    condition     = can(regex("^POSTGRES_[0-9]+$", var.postgres_version))
    error_message = "PostgreSQL version must be in format POSTGRES_XX."
  }
}

variable "postgres_tier" {
  description = "Cloud SQL instance tier (e.g., db-f1-micro, db-custom-2-8192)"
  type        = string
  default     = "db-custom-2-8192"
}

variable "postgres_disk_size" {
  description = "Disk size in GB for Cloud SQL"
  type        = number
  default     = 50

  validation {
    condition     = var.postgres_disk_size >= 10 && var.postgres_disk_size <= 65536
    error_message = "Disk size must be between 10 and 65536 GB."
  }
}

variable "postgres_high_availability" {
  description = "Enable high availability for Cloud SQL (REGIONAL)"
  type        = bool
  default     = true
}

variable "postgres_deletion_protection" {
  description = "Prevent deletion of the LangSmith Cloud SQL instance, both from Terraform and from the Cloud SQL API. Keep true for production. Set false for dev/test environments that are destroyed and rebuilt, and apply that change before running destroy."
  type        = bool
  default     = true
}

variable "postgres_database_flags" {
  description = "List of database flags to set on the Cloud SQL instance"
  type = list(object({
    name  = string
    value = string
  }))
  default = [
    {
      name  = "max_connections"
      value = "500"
    },
    {
      name  = "log_checkpoints"
      value = "on"
    },
    {
      name  = "log_connections"
      value = "on"
    },
    {
      name  = "log_disconnections"
      value = "on"
    },
    {
      name  = "log_lock_waits"
      value = "on"
    },
    {
      name  = "log_temp_files"
      value = "0"
    }
  ]
}

variable "postgres_source" {
  description = "PostgreSQL deployment type: 'external' (default, Cloud SQL with private IP), or 'in-cluster' (deployed via Helm)"
  type        = string
  default     = "external"

  validation {
    condition     = contains(["external", "in-cluster"], var.postgres_source)
    error_message = "postgres_source must be one of: external, in-cluster"
  }
}

variable "postgres_password" {
  description = "PostgreSQL database password (required when postgres_source='external', sensitive - use TF_VAR_postgres_password env var)"
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = var.postgres_password == "" || length(var.postgres_password) >= 8
    error_message = "PostgreSQL password must be at least 8 characters long when provided."
  }
}

variable "postgres_ssl_mode" {
  description = "Cloud SQL SSL enforcement. ENCRYPTED_ONLY (default) requires TLS for every connection — LangSmith already speaks TLS. ALLOW_UNENCRYPTED_AND_ENCRYPTED accepts plaintext, only choose this if a legacy migration tool cannot be configured for SSL. TRUSTED_CLIENT_CERTIFICATE_REQUIRED additionally requires a client cert."
  type        = string
  default     = "ENCRYPTED_ONLY"

  validation {
    condition     = contains(["ALLOW_UNENCRYPTED_AND_ENCRYPTED", "ENCRYPTED_ONLY", "TRUSTED_CLIENT_CERTIFICATE_REQUIRED"], var.postgres_ssl_mode)
    error_message = "postgres_ssl_mode must be one of ALLOW_UNENCRYPTED_AND_ENCRYPTED, ENCRYPTED_ONLY, TRUSTED_CLIENT_CERTIFICATE_REQUIRED."
  }
}

#------------------------------------------------------------------------------
# Redis Configuration
#------------------------------------------------------------------------------
variable "redis_source" {
  description = "Redis deployment type: 'external' (default, Memorystore with private IP), or 'in-cluster' (deployed via Helm)"
  type        = string
  default     = "external"

  validation {
    condition     = contains(["external", "in-cluster"], var.redis_source)
    error_message = "redis_source must be one of: external, in-cluster"
  }
}

variable "redis_version" {
  description = "Redis version"
  type        = string
  default     = "REDIS_7_0"

  validation {
    condition     = can(regex("^REDIS_[0-9]+_[0-9]+$", var.redis_version))
    error_message = "Redis version must be in format REDIS_X_Y."
  }
}

variable "redis_memory_size" {
  description = "Redis memory size in GB"
  type        = number
  default     = 5

  validation {
    condition     = var.redis_memory_size >= 1 && var.redis_memory_size <= 300
    error_message = "Redis memory size must be between 1 and 300 GB."
  }
}

variable "redis_high_availability" {
  description = "Enable high availability for Redis (Standard HA tier)"
  type        = bool
  default     = true
}

variable "redis_prevent_destroy" {
  description = "Prevent accidental Terraform destroy of Redis instance"
  type        = bool
  default     = false
}

#------------------------------------------------------------------------------
# Sandboxes
#------------------------------------------------------------------------------
variable "enable_sandboxes" {
  description = "Enable infrastructure prerequisites for LangSmith Sandboxes. Requires Standard GKE, external Redis, Workload Identity, and sandbox-host nodes with usable Linux KVM (/dev/kvm)."
  type        = bool
  default     = false
}

variable "platform_backend_component_label" {
  description = "app.kubernetes.io/component label of the chart's platform-backend pods, excluded from the langsmith-default default-deny on GKE Dataplane V2 when sandboxes are enabled so the host-networked sandbox-host can reach it. The label is '<helm-release>-platform-backend'; the default matches the standard 'langsmith' release, so override this if your Helm release name differs."
  type        = string
  default     = "langsmith-platform-backend"
}

variable "sandbox_host_node_count" {
  description = "Initial number of sandbox-host nodes per zone when enable_sandboxes = true."
  type        = number
  default     = 1
}

variable "sandbox_host_min_node_count" {
  description = "Minimum number of sandbox-host nodes per zone when enable_sandboxes = true. The pool is regional, so a minimum of 1 keeps one node in every zone. The default of 0 lets the autoscaler keep only the nodes that sandbox-host needs, one for each replica. When sandbox-host is Pending, the autoscaler adds a node in a healthy zone."
  type        = number
  default     = 0
  nullable    = false
}

variable "sandbox_host_max_node_count" {
  description = "Maximum number of sandbox-host nodes per zone when enable_sandboxes = true."
  type        = number
  default     = 5
}

variable "sandbox_host_machine_type" {
  description = "GCE machine type for sandbox-host nodes. Must support nested virtualization and expose usable Linux KVM (/dev/kvm). null (default) follows sizing_profile: production and production-large use n2-standard-32, every other profile uses n2-standard-8. Other examples: n2-highmem-8, c3-standard-8. C4 accepts only Hyperdisk, and this pool uses a pd-ssd boot disk."
  type        = string
  default     = null
}

variable "sandbox_host_disk_size_gb" {
  description = "Boot disk size in GB for sandbox-host nodes."
  type        = number
  default     = 200
}

variable "sandbox_host_ephemeral_local_ssd_count" {
  description = "Number of 375 GB local SSDs that back kubelet and container runtime ephemeral storage on sandbox-host nodes. The JuiceFS host cache stays on the boot disk (/var/cache/juicefs), so these disks do not speed up sandbox file I/O. Compute Engine accepts only specific counts per machine type: N2 with 2-10 vCPU takes 1, 2, 4, 8, 16 or 24; 12-20 vCPU takes 2, 4, 8, 16 or 24; 22-40 vCPU takes 4, 8, 16 or 24. Standard C3 types take none."
  type        = number
  default     = 0

  validation {
    condition     = contains([0, 1, 2, 4, 8, 16, 24], var.sandbox_host_ephemeral_local_ssd_count)
    error_message = "sandbox_host_ephemeral_local_ssd_count must be one of 0, 1, 2, 4, 8, 16 or 24 (the N2 set), and the machine type must accept that count."
  }
}

variable "sandbox_default_container_requests" {
  description = "Default CPU and memory requests injected into sandbox namespace containers that omit them. No default limits are imposed, so sandbox-host keeps access to dedicated node capacity."
  type        = map(string)
  default = {
    cpu    = "100m"
    memory = "128Mi"
  }

  validation {
    condition = (
      length(var.sandbox_default_container_requests) == 2 &&
      contains(keys(var.sandbox_default_container_requests), "cpu") &&
      contains(keys(var.sandbox_default_container_requests), "memory") &&
      alltrue([for value in values(var.sandbox_default_container_requests) : trimspace(value) != ""])
    )
    error_message = "sandbox_default_container_requests must contain exactly non-empty cpu and memory values."
  }
}

variable "sandbox_juicefs_name" {
  description = "JuiceFS volume name used for sandbox snapshots and filesystem state."
  type        = string
  default     = "sandbox-juicefs"
}

variable "sandbox_juicefs_redis_memory_size" {
  description = "Memory size in GB for the dedicated JuiceFS metadata Redis created when enable_sandboxes = true. Use 20 GB or higher for SaaS-like production scale."
  type        = number
  default     = 5

  validation {
    condition     = var.sandbox_juicefs_redis_memory_size >= 1 && var.sandbox_juicefs_redis_memory_size <= 300
    error_message = "sandbox_juicefs_redis_memory_size must be between 1 and 300 GB."
  }
}

variable "sandbox_juicefs_redis_high_availability" {
  description = "Enable Standard HA tier for the dedicated JuiceFS metadata Redis."
  type        = bool
  default     = true
}

variable "sandbox_juicefs_redis_prevent_destroy" {
  description = "Prevent accidental Terraform destroy of the dedicated JuiceFS metadata Redis."
  type        = bool
  default     = false
}

variable "sandbox_juicefs_redis_rdb_snapshot_period" {
  description = "Optional RDB snapshot period for the dedicated JuiceFS metadata Redis. Use ONE_HOUR for SaaS-like production durability; null disables RDB persistence."
  type        = string
  default     = null

  validation {
    condition     = var.sandbox_juicefs_redis_rdb_snapshot_period == null ? true : contains(["ONE_HOUR", "SIX_HOURS", "TWELVE_HOURS", "TWENTY_FOUR_HOURS"], var.sandbox_juicefs_redis_rdb_snapshot_period)
    error_message = "sandbox_juicefs_redis_rdb_snapshot_period must be null, ONE_HOUR, SIX_HOURS, TWELVE_HOURS, or TWENTY_FOUR_HOURS."
  }
}

variable "sandbox_juicefs_csi_config_secret_name" {
  description = "Kubernetes Secret name holding the sandbox JuiceFS config (name, metaurl, storage, bucket). Created in the LangSmith namespace when enable_sandboxes = true and passed to the chart as sandboxes.juicefs.existingSecretName."
  type        = string
  default     = "juicefs-csi-config"
}

variable "sandbox_juicefs_csi_config_secret_revision" {
  description = "Revision for the write-only sandbox JuiceFS config Secret. Increment to intentionally rewrite the secret. The chart does not restart sandbox-host for an in-place rewrite, so restart it after the apply."
  type        = number
  default     = 1
}

# tflint-ignore: terraform_unused_declarations
variable "sandbox_host_image_tag" {
  type        = string
  description = "Deprecated and ignored. deploy.sh sets images.sandboxHostImage.tag from the resolved chart appVersion, so the sandbox-host image cannot lag a chart upgrade. Kept so that older terraform.tfvars files still plan; remove it from tfvars."
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "sandbox_service_url_base_url" {
  type        = string
  description = "Optional base URL used by init-values.sh to generate browser/programmatic service URLs for HTTP services running inside sandboxes. Requires wildcard DNS and TLS for the host when set."
  default     = ""
}

variable "sandbox_runtime_source" {
  type        = string
  description = "Sandbox runtime location when enable_sandboxes = true: 'in-cluster' (default, sandbox-host in the LangSmith GKE cluster) or 'external' (a dedicated sandbox GKE cluster in the same VPC, running the langsmith-sandbox chart)."
  default     = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "external"], var.sandbox_runtime_source)
    error_message = "sandbox_runtime_source must be 'in-cluster' or 'external'."
  }
}

variable "sandbox_namespace" {
  type        = string
  description = "Kubernetes namespace for the langsmith-sandbox release in the dedicated sandbox cluster (external runtime only). It must differ from langsmith_namespace: GKE Workload Identity trusts a namespace and ServiceAccount name across every cluster in the project."
  default     = "langsmith-sandbox"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.sandbox_namespace))
    error_message = "sandbox_namespace must be a valid Kubernetes namespace name."
  }
}

variable "sandbox_runtime_secret_name" {
  type        = string
  description = "Name of the minimal Secret Terraform writes into the sandbox cluster for the langsmith-sandbox chart (external runtime only). It holds sandbox_service_auth_secret and sandbox_callback_signing_jwk."
  default     = "langsmith-sandbox-runtime"
}

variable "sandbox_runtime_secret_revision" {
  type        = number
  description = "Revision for the write-only sandbox runtime Secret (keys sandbox_service_auth_secret and sandbox_callback_signing_jwk). Increment to rewrite it, for example after rotating either value."
  default     = 1
}

variable "sandbox_gke_master_ipv4_cidr" {
  type        = string
  description = "/28 control-plane range for the dedicated sandbox GKE cluster (external runtime only). The LangSmith cluster uses 172.17.0.0/28, and two private clusters in one VPC cannot share a range."
  default     = "172.17.0.16/28"

  validation {
    condition     = can(cidrhost(var.sandbox_gke_master_ipv4_cidr, 0)) && endswith(var.sandbox_gke_master_ipv4_cidr, "/28")
    error_message = "sandbox_gke_master_ipv4_cidr must be a /28 CIDR, for example 172.17.0.16/28."
  }
}

variable "sandbox_system_node_machine_type" {
  type        = string
  description = "Machine type for the sandbox cluster's system node pool (external runtime only). It runs GKE's own add-ons, such as kube-dns, which cannot tolerate the sandbox-host taint."
  default     = "e2-standard-4"
}

variable "sandbox_system_node_max_count" {
  type        = number
  description = "Maximum nodes per zone in the sandbox cluster's system pool (external runtime only). The pool starts with one node per zone."
  default     = 3

  validation {
    condition     = var.sandbox_system_node_max_count >= 1
    error_message = "sandbox_system_node_max_count must be at least 1."
  }
}

#------------------------------------------------------------------------------
# Cloud Storage Configuration
#------------------------------------------------------------------------------
variable "storage_ttl_short_days" {
  description = "Short term TTL in days for ttl_s/ prefix (default: 14 days per LangSmith docs)"
  type        = number
  default     = 14

  validation {
    condition     = var.storage_ttl_short_days > 0 && var.storage_ttl_short_days <= 3650
    error_message = "TTL short days must be between 1 and 3650 (10 years)."
  }
}

variable "storage_ttl_long_days" {
  description = "Long term TTL in days for ttl_l/ prefix (default: 400 days per LangSmith docs)"
  type        = number
  default     = 400

  validation {
    condition     = var.storage_ttl_long_days > 0 && var.storage_ttl_long_days <= 3650
    error_message = "TTL long days must be between 1 and 3650 (10 years)."
  }
}

variable "storage_force_destroy" {
  description = "Allow bucket deletion even with objects inside (use with caution)"
  type        = bool
  default     = false
}

#------------------------------------------------------------------------------
# LangSmith Configuration
#------------------------------------------------------------------------------
variable "langsmith_namespace" {
  description = "Kubernetes namespace for LangSmith"
  type        = string
  default     = "langsmith"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.langsmith_namespace))
    error_message = "Namespace must be a valid Kubernetes namespace name."
  }
}

variable "langsmith_domain" {
  description = "Domain name for LangSmith (e.g., langsmith.example.com)"
  type        = string
  default     = "langsmith.example.com"
}

variable "langsmith_license_key" {
  description = "LangSmith license key (sensitive - use TF_VAR_langsmith_license_key env var)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "langsmith_helm_chart_version" {
  description = "Optional LangSmith Helm chart version to pin in install/upgrade commands (e.g., 0.10.12). Empty = use latest chart."
  type        = string
  default     = ""
}

variable "langsmith_release_name" {
  description = "Helm release name for LangSmith. Must match what Pass 2 installs, because chart-created service account names derive from it (see the SmithDB Workload Identity binding)."
  type        = string
  default     = "langsmith"
}

#------------------------------------------------------------------------------
# Optional GCP modules
#------------------------------------------------------------------------------
variable "enable_gcp_iam_module" {
  description = "Enable GCP IAM module for Workload Identity and bucket IAM bindings."
  type        = bool
  default     = true
}

variable "enable_secret_manager_module" {
  description = "Enable Secret Manager module to store generated/bootstrap credentials."
  type        = bool
  default     = false
}

variable "grant_project_secret_accessor" {
  description = "Grant the LangSmith service account roles/secretmanager.secretAccessor on the whole project. No module component needs it. Set true only for a workload you added that reads Secret Manager as that service account; a per-secret grant is safer."
  type        = bool
  default     = false
}

variable "enable_dns_module" {
  description = "Enable Cloud DNS + managed certificate module wiring."
  type        = bool
  default     = false
}

variable "dns_create_zone" {
  description = "Create a new Cloud DNS managed zone when enable_dns_module is true."
  type        = bool
  default     = true
}

variable "dns_existing_zone_name" {
  description = "Existing Cloud DNS zone name to use when dns_create_zone is false."
  type        = string
  default     = ""
}

variable "dns_create_certificate" {
  description = "Create a Google-managed SSL certificate when enable_dns_module is true."
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# Ingress Configuration
#------------------------------------------------------------------------------
variable "install_ingress" {
  description = "Whether to install ingress through Terraform. For the Envoy Gateway path, tls_certificate_source = 'none' (the default) creates an HTTP-only listener, 'letsencrypt' creates HTTP and HTTPS listeners, and 'existing' creates an HTTPS-only listener."
  type        = bool
  default     = true
}

variable "ingress_type" {
  description = "Type of ingress to install: 'envoy' (implemented), 'istio' or 'other' (reserved for future implementation)"
  type        = string
  default     = "envoy"

  validation {
    condition     = contains(["envoy", "istio", "other"], var.ingress_type)
    error_message = "Ingress type must be 'envoy' (currently implemented), 'istio', or 'other' (reserved for future)."
  }
}

variable "gateway_load_balancer_type" {
  description = "Load balancer for the Envoy Gateway: 'external' (the default, a public IP) or 'internal' (a private IP in the VPC, reachable only from inside it). Separate-cluster sandboxes call the LangSmith API through this load balancer; 'internal' keeps that call inside the VPC. Choose it before the first deploy: GKE does not move an existing load balancer between external and internal, so a later change needs the Envoy proxy Service deleted and recreated."
  type        = string
  default     = "external"

  validation {
    condition     = contains(["external", "internal"], var.gateway_load_balancer_type)
    error_message = "gateway_load_balancer_type must be 'external' or 'internal'."
  }
}

#------------------------------------------------------------------------------
# ClickHouse Configuration
# Reference: https://docs.langchain.com/langsmith/langsmith-managed-clickhouse
#------------------------------------------------------------------------------
variable "clickhouse_source" {
  description = "ClickHouse deployment type: 'in-cluster' (dev/POC only), 'langsmith-managed' (recommended for production — see https://docs.langchain.com/langsmith/langsmith-managed-clickhouse), or 'external' (self-hosted)"
  type        = string
  default     = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "langsmith-managed", "external"], var.clickhouse_source)
    error_message = "clickhouse_source must be one of: in-cluster, langsmith-managed, external"
  }
}

variable "clickhouse_host" {
  description = "ClickHouse host (required for 'langsmith-managed' or 'external')"
  type        = string
  default     = ""
}

variable "clickhouse_port" {
  description = "ClickHouse native port (default: 9440 for TLS, 9000 for non-TLS)"
  type        = number
  default     = 9440
}

variable "clickhouse_http_port" {
  description = "ClickHouse HTTP port (default: 8443 for TLS, 8123 for non-TLS)"
  type        = number
  default     = 8443
}

variable "clickhouse_user" {
  description = "ClickHouse username (required for 'langsmith-managed' or 'external')"
  type        = string
  default     = "default"
}

variable "clickhouse_password" {
  description = "ClickHouse password (required for 'langsmith-managed' or 'external')"
  type        = string
  default     = ""
  sensitive   = true
}

variable "clickhouse_database" {
  description = "ClickHouse database name"
  type        = string
  default     = "default"
}

variable "clickhouse_tls" {
  description = "Enable TLS for ClickHouse connections"
  type        = bool
  default     = true
}

variable "clickhouse_ca_cert" {
  description = "ClickHouse CA certificate (PEM format) for TLS verification. Leave empty to use system CAs."
  type        = string
  default     = ""
  sensitive   = true
}

#------------------------------------------------------------------------------
# LangSmith Deployment Configuration
# Reference: https://docs.langchain.com/langsmith/deploy-self-hosted-full-platform
#------------------------------------------------------------------------------
variable "enable_langsmith_deployment" {
  description = "Enable LangSmith Deployment feature (deploy agents/apps from UI). Installs KEDA."
  type        = bool
  default     = true
}

#------------------------------------------------------------------------------
# TLS / Certificate Configuration
#------------------------------------------------------------------------------
variable "tls_certificate_source" {
  description = "Source of TLS certificates: 'none' (no TLS), 'letsencrypt' (auto via cert-manager), 'existing' (provide your own certs)"
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "letsencrypt", "existing"], var.tls_certificate_source)
    error_message = "tls_certificate_source must be one of: none, letsencrypt, existing"
  }
}

variable "install_cert_manager" {
  description = "Install cert-manager for automatic TLS certificates with Let's Encrypt"
  type        = bool
  default     = false
}

variable "letsencrypt_email" {
  description = "Email for Let's Encrypt notifications (required if tls_certificate_source is 'letsencrypt')"
  type        = string
  default     = ""
}

variable "tls_certificate_crt" {
  description = "TLS certificate in PEM format (required if tls_certificate_source is 'existing'). Use file() to load from a file."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_certificate_key" {
  description = "TLS private key in PEM format (required if tls_certificate_source is 'existing'). Use file() to load from a file."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_secret_name" {
  description = "Name for the TLS secret in Kubernetes"
  type        = string
  default     = "langsmith-tls"
}

#------------------------------------------------------------------------------
# Tags/Labels (Applied to all resources)
#------------------------------------------------------------------------------
variable "labels" {
  description = "Custom labels to apply to all resources (in addition to default labels)"
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for k, v in var.labels : can(regex("^[a-z][a-z0-9_-]{0,62}$", k))])
    error_message = "Label keys must be valid GCP label keys."
  }
}

variable "owner" {
  description = "Owner of the resources (team or individual) - used in labels"
  type        = string
  default     = "platform-team"
}

variable "cost_center" {
  description = "Cost center for billing attribution - used in labels"
  type        = string
  default     = ""
}

variable "product" {
  description = "Product label. Applied as the product label when non-empty."
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-z0-9_-]{0,63}$", var.product))
    error_message = "product must be a valid GCP label value: up to 63 lowercase letters, digits, underscores, or hyphens."
  }
}

#------------------------------------------------------------------------------
# LangGraph Platform Features
# Boolean flags that control which product addons are active in Helm (Pass 2).
# init-values.sh and deploy.sh read these to select the right values overlays.
# Each addon requires the corresponding entitlement in your LangSmith license.
#------------------------------------------------------------------------------
variable "enable_deployments" {
  type        = bool
  description = "Enable LangGraph Platform Deployments (listener, operator, host-backend). Requires Deployments entitlement in license."
  default     = false
}

variable "enable_agent_builder" {
  type        = bool
  description = "Enable Agent Builder (visual agent building UI). Requires enable_deployments = true and Agent Builder entitlement in license."
  default     = false
}

# No Terraform resource reads this one, and unlike enable_deployments and
# enable_agent_builder above it is not referenced in a precondition either (the
# "enable_agent_builder requires enable_deployments" precondition in main.tf is
# what keeps those two out of this rule), so tflint sees nothing using it.
# helm/scripts/deploy.sh and init-values.sh parse it out of terraform.tfvars to
# pick the values overlay.
# tflint-ignore: terraform_unused_declarations
variable "enable_insights" {
  type        = bool
  description = "Enable Insights (ClickHouse-backed analytics). Requires Insights entitlement in license."
  default     = false
}

#------------------------------------------------------------------------------
# Secret Manager-managed core secrets
# Declared so setup-env.sh can export TF_VAR_* values without Terraform
# discarding them as undeclared. Helm reads the same values from the environment.
# Terraform uses none of them, except that sandbox_runtime_source =
# "external" checks that sandbox_service_auth_secret is not the API key
# salt.
#------------------------------------------------------------------------------
variable "langsmith_api_key_salt" {
  type        = string
  description = "API key salt for LangSmith. Auto-generated by setup-env.sh and stored in Secret Manager. Must never change after first deployment."
  sensitive   = true
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_jwt_secret" {
  type        = string
  description = "JWT signing secret for LangSmith. Auto-generated by setup-env.sh and stored in Secret Manager. Must never change after first deployment."
  sensitive   = true
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_admin_password" {
  type        = string
  description = "Initial LangSmith admin password. Collected by setup-env.sh and stored in Secret Manager."
  sensitive   = true
  default     = ""
}

#------------------------------------------------------------------------------
# LangGraph Platform Encryption Keys
# Fernet keys for optional feature modules. Generate once and never change.
# Set via TF_VAR_* environment variables — do not commit to terraform.tfvars.
# Required only when enabling the corresponding feature overlay in Helm.
#
# Never read by Terraform: infra/scripts/manage-secrets.sh puts them in Secret
# Manager and helm/scripts/init-values.sh injects them into the values files.
# They stay declared so the module states the full set of inputs an operator has
# to supply, and so setting one in terraform.tfvars is legal rather than a
# "value for undeclared variable" warning on every plan.
#------------------------------------------------------------------------------
# tflint-ignore: terraform_unused_declarations
variable "langsmith_deployments_encryption_key" {
  type        = string
  description = "Fernet key for LangSmith Deployments. Generate once: python3 -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'."
  sensitive   = true
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_agent_builder_encryption_key" {
  type        = string
  description = "Fernet key for Agent Builder. Generate once and keep stable — changing requires re-encrypting all Agent Builder configs."
  sensitive   = true
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_insights_encryption_key" {
  type        = string
  description = "Fernet key for Insights. Generate once — changing breaks existing Insights data. Shared by enable_insights and enable_standalone_insights."
  sensitive   = true
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_polly_encryption_key" {
  type        = string
  description = "Fernet key for Polly. Generate once — changing breaks existing Polly data. Shared by enable_polly and enable_standalone_polly."
  sensitive   = true
  default     = ""
}

variable "sandbox_callback_signing_jwk" {
  type        = string
  description = "Sandbox callback signing private JWK. Generate once and keep stable. Used by init-values.sh when sandboxes are enabled. With sandbox_runtime_source = \"external\", Terraform also writes it into the sandbox cluster's runtime Secret (write-only, kept out of state)."
  sensitive   = true
  default     = ""
}

variable "sandbox_service_auth_secret" {
  type        = string
  description = "Dedicated sandbox service-auth secret for sandbox_runtime_source = \"external\": it signs calls between LangSmith and the sandbox hosts, so the sandbox cluster never holds langsmith_api_key_salt. At least 32 characters and different from the salt. Auto-generated by setup-env.sh and stored in Secret Manager as sandbox-service-auth-secret. deploy.sh adds it to langsmith-config, and Terraform writes the same value into the sandbox cluster's runtime Secret. Unused with the in-cluster runtime."
  sensitive   = true
  default     = ""
}

#------------------------------------------------------------------------------
# Helm Sizing Profile
# Sizing is a chart concern. deploy.sh, init-values.sh, and
# patch-lgp-resources.sh parse it out of terraform.tfvars; the validation block
# below is what keeps a typo from reaching them. Terraform also reads it for
# the SmithDB sizing default (smithdb_sizing).
#------------------------------------------------------------------------------
variable "sizing_profile" {
  type        = string
  description = "Helm sizing profile. See https://docs.langchain.com/langsmith/self-host-scale for workload patterns. 'production' (~20 users, ~100 traces/sec), 'production-large' (~50 users, ~1000 traces/sec), 'dev' (single-replica, minimal resources for dev/CI/demos), 'minimum' (absolute floor for cost parking/demos), or 'default' (chart defaults, no sizing file). With enable_smithdb = true, it also sets the default of smithdb_sizing."
  default     = "default"

  validation {
    condition     = contains(["production", "production-large", "dev", "minimum", "default"], var.sizing_profile)
    error_message = "sizing_profile must be one of: production, production-large, dev, minimum, default."
  }
}

#------------------------------------------------------------------------------
# Optional Feature Addons
#------------------------------------------------------------------------------
variable "enable_polly" {
  type        = bool
  description = "Enable Polly (AI-powered evaluation and monitoring). Requires enable_deployments = true and Polly entitlement in license."
  default     = false
}

variable "enable_fleet" {
  type        = bool
  description = "Enable Fleet standalone deployment (chart v0.15+). Does NOT require enable_deployments. Reuses langsmith_agent_builder_encryption_key when migrating from enable_agent_builder."
  default     = false
}

variable "enable_standalone_polly" {
  type        = bool
  description = "Enable Polly standalone deployment (chart v0.15+). Does NOT require enable_deployments. Reuses langsmith_polly_encryption_key."
  default     = false
}

variable "enable_standalone_insights" {
  type        = bool
  description = "Enable Insights standalone deployment (chart v0.15+). Does NOT require enable_deployments. Reuses langsmith_insights_encryption_key."
  default     = false
}

# Read by helm/scripts/init-values.sh out of terraform.tfvars, not by Terraform.
# tflint-ignore: terraform_unused_declarations
variable "enable_usage_telemetry" {
  type        = bool
  description = "Enable extended usage telemetry reporting (PHONE_HOME_USAGE_REPORTING_ENABLED)."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_sso_oidc" {
  type        = bool
  description = "Enable SSO login via any standard OIDC provider (config.oauth.enabled) — Entra ID, Okta, Auth0, Google Workspace, etc. all work through the same generic client_id/secret/issuer_url. Client ID/secret/issuer URL are read by init-values.sh from TF_VAR_langsmith_oauth_client_id/secret/issuer_url (populated by setup-env.sh from Secret Manager), not from this variable. Requires authType 'mixed' (already the default in the base values). WARNING: enable only after the initial install has completed with basic auth and you've confirmed org-admin access — this disables config.basicAuth, and flipping it on before an admin account exists locks you out of the UI. Set up SCIM (if you're using it) after this, since SCIM's user matching depends on the OIDC provider this creates."
  default     = false
}

#------------------------------------------------------------------------------
# SmithDB (chart 0.17, optional)
#
# SmithDB is the in-chart columnar store/query engine that runs alongside
# ClickHouse. Enabling it provisions a dedicated Cloud SQL metastore, its own GCS
# bucket, a Workload Identity service account, and two GKE node pools (cache and
# compute, none for smithdb_sizing = minimal). Off by default — no effect on
# existing deployments.
#
# Enabling the infrastructure never changes the chart line on its own: Pass 2
# uses the pinned 0.17 chart line, and every LangSmith integration gate below
# defaults to false.
#------------------------------------------------------------------------------
variable "enable_smithdb" {
  type        = bool
  description = "Provision the SmithDB cloud dependencies (Cloud SQL metastore, GCS object store, Workload Identity service account, cache + compute node pools). Pass 2 uses the repository's pinned 0.17 chart line. Requires GKE Standard rather than Autopilot."
  default     = false
}

# --- Staged rollout gates ---------------------------------------------------
# SmithDB services deploy fully detached from LangSmith. Each gate is a separate
# validated stage: stand the services up, confirm they reach the metastore and
# the bucket, then enable ingestion, then move reads.
# Keep ClickHouse enabled throughout.
variable "smithdb_ingestion_enabled" {
  type        = bool
  description = "Route new LangSmith writes to SmithDB as well as ClickHouse. Enable only after the SmithDB services pass readiness checks."
  default     = false
}

variable "smithdb_query_enabled" {
  type        = bool
  description = "Serve LangSmith UI and API reads from SmithDB. Requires smithdb_ingestion_enabled, and any historical migration you need, to be validated first."
  default     = false
}

# --- Sizing -------------------------------------------------------------------
# See SMITHDB.md#sizing for what each size and cache mode resolves to.
variable "smithdb_sizing" {
  type        = string
  description = "SmithDB size: minimal, small, medium, or large. Null follows sizing_profile: minimum gives minimal, dev and default give small, production gives medium, and production-large gives large. minimal uses the chart small tier with reduced resources and runs on the general node pool, with no SmithDB node pools."
  default     = null

  validation {
    condition     = contains(["minimal", "small", "medium", "large"], coalesce(var.smithdb_sizing, "small"))
    error_message = "smithdb_sizing must be one of: minimal, small, medium, large."
  }
}

variable "smithdb_cache_storage" {
  type        = string
  description = "SmithDB cache storage: local-ssd (emptyDir on node Local SSD) or network-disk. network-disk is a per-pod Hyperdisk Balanced volume on a C3 or C3D cache pool, or standard-rwo for minimal. Null gives network-disk for minimal and local-ssd for the other sizes. A change replaces the cache node pool."
  default     = null

  validation {
    condition     = contains(["local-ssd", "network-disk"], coalesce(var.smithdb_cache_storage, "local-ssd"))
    error_message = "smithdb_cache_storage must be local-ssd or network-disk."
  }
}

# --- Metastore --------------------------------------------------------------
variable "smithdb_metastore_source" {
  type        = string
  description = "SmithDB metastore Postgres: 'create' (dedicated Cloud SQL instance) or 'external' (bring your own, e.g. AlloyDB behind the Auth Proxy). Must be a dedicated, empty database — never the LangSmith operational Postgres."
  default     = "create"

  validation {
    condition     = contains(["create", "external"], var.smithdb_metastore_source)
    error_message = "smithdb_metastore_source must be 'create' or 'external'."
  }
}

variable "smithdb_metastore_database_version" {
  type        = string
  description = "Cloud SQL Postgres version for the SmithDB metastore. SmithDB requires Postgres 18 or later."
  default     = "POSTGRES_18"

  validation {
    condition     = can(regex("^POSTGRES_(1[89]|[2-9][0-9])$", var.smithdb_metastore_database_version))
    error_message = "SmithDB requires Postgres 18 or later, e.g. POSTGRES_18."
  }
}

variable "smithdb_metastore_tier" {
  type        = string
  description = "Cloud SQL machine tier for a created SmithDB metastore (smithdb_metastore_source = 'create'). Null follows the resolved smithdb_sizing: minimal gives db-custom-2-8192, small gives db-custom-4-16384, medium gives db-custom-6-32768, and large gives db-custom-10-65536. A tier change takes the instance offline for less than 60 seconds. An external metastore does not use this variable."
  default     = null
}

variable "smithdb_metastore_disk_size" {
  type        = number
  description = "Disk size in GB for the SmithDB metastore. Autoresize is on, so this is a floor."
  default     = 50
}

variable "smithdb_metastore_high_availability" {
  type        = bool
  description = "Run the SmithDB metastore as a REGIONAL (HA) Cloud SQL instance."
  default     = false
}

variable "smithdb_metastore_deletion_protection" {
  type        = bool
  description = "Prevent deletion of the SmithDB metastore instance, both from Terraform and from the Cloud SQL API. Keep true for production. Set false for dev/test environments that are destroyed and rebuilt, and apply that change before running destroy."
  default     = true
}

variable "smithdb_metastore_ssl_mode" {
  type        = string
  description = "Cloud SQL SSL enforcement for the SmithDB metastore. ENCRYPTED_ONLY requires TLS on every connection."
  default     = "ENCRYPTED_ONLY"

  validation {
    condition     = contains(["ALLOW_UNENCRYPTED_AND_ENCRYPTED", "ENCRYPTED_ONLY", "TRUSTED_CLIENT_CERTIFICATE_REQUIRED"], var.smithdb_metastore_ssl_mode)
    error_message = "smithdb_metastore_ssl_mode must be one of ALLOW_UNENCRYPTED_AND_ENCRYPTED, ENCRYPTED_ONLY, TRUSTED_CLIENT_CERTIFICATE_REQUIRED."
  }
}

variable "smithdb_metastore_use_ssl" {
  type        = bool
  description = "Tell SmithDB to connect to the metastore over TLS directly. Null resolves to the opposite of the resolved smithdb_metastore_use_auth_proxy. Must be false with the Auth Proxy, because the proxy terminates TLS and the SmithDB hop is loopback."
  default     = null
}

variable "smithdb_metastore_use_auth_proxy" {
  type        = bool
  description = "Run a Cloud SQL Auth Proxy sidecar in every SmithDB Pod and connect through it on 127.0.0.1. The proxy holds the TLS session to Cloud SQL, so the instance stays at ENCRYPTED_ONLY while SmithDB itself speaks plaintext over the Pod loopback. Null resolves to true for smithdb_metastore_source = 'create', because direct TLS from SmithDB to Cloud SQL fails with UnknownIssuer, and to false for 'external'. Requires smithdb_metastore_source = 'create' and smithdb_metastore_use_ssl = false."
  default     = null
}

variable "smithdb_auth_proxy_image" {
  type        = string
  description = "Cloud SQL Auth Proxy image for the sidecar. Pin an exact tag; a floating tag would change the proxy under a running release."
  default     = "gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.25.0"

  validation {
    condition     = can(regex(":[^:/]+$", var.smithdb_auth_proxy_image))
    error_message = "smithdb_auth_proxy_image must carry an explicit tag or digest, e.g. gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.25.0."
  }
}

variable "smithdb_metastore_master_username" {
  type        = string
  description = "Master username for the SmithDB metastore."
  default     = "smithdb"
}

variable "smithdb_metastore_master_password" {
  type        = string
  description = "Master password for the SmithDB metastore. Leave null to auto-generate. Use TF_VAR_smithdb_metastore_master_password if setting explicitly."
  default     = null
  sensitive   = true
}

variable "smithdb_external_metastore_host" {
  type        = string
  description = "Hostname of an existing Postgres instance for the SmithDB metastore. Use 127.0.0.1 when fronting AlloyDB with the Auth Proxy sidecar."
  default     = null
}

variable "smithdb_external_metastore_port" {
  type        = number
  description = "Port of the existing SmithDB metastore Postgres instance."
  default     = 5432
}

variable "smithdb_external_metastore_database" {
  type        = string
  description = "Database name on the existing SmithDB metastore Postgres instance."
  default     = "smithdb"
}

variable "smithdb_external_metastore_username" {
  type        = string
  description = "Username for the existing SmithDB metastore Postgres instance."
  default     = null
}

variable "smithdb_external_metastore_password" {
  type        = string
  description = "Password for the existing SmithDB metastore. Empty when using AlloyDB IAM database authentication. Use TF_VAR_smithdb_external_metastore_password."
  default     = null
  sensitive   = true
}

# --- Object store -----------------------------------------------------------
variable "smithdb_bucket_name" {
  type        = string
  description = "Name of the SmithDB object-store bucket. Empty auto-generates {project_id}-{prefix}-{env}-smithdb{suffix}. Single-region is strongly recommended to avoid replication cost and unpredictable tail latency."
  default     = ""
}

variable "smithdb_bucket_kms_key" {
  type        = string
  description = "Cloud KMS key for CMEK on the SmithDB bucket. Empty uses Google-managed encryption."
  default     = ""
}

variable "smithdb_bucket_versioning_enabled" {
  type        = bool
  description = "Enable object versioning on the SmithDB object-store bucket. Off by default: SmithDB never overwrites a segment in place, so versioning only retains a noncurrent copy of everything compaction deletes."
  default     = false
}

variable "smithdb_bucket_force_destroy" {
  type        = bool
  description = "Allow Terraform to delete a non-empty SmithDB bucket on destroy. Set true only for test stacks."
  default     = false
}

variable "smithdb_service_account_email" {
  type        = string
  description = "Existing GCP service account email for the SmithDB pods. Leave null to create a dedicated least-privilege one."
  default     = null
}

# --- Node pools -------------------------------------------------------------
variable "smithdb_node_locations" {
  type        = list(string)
  description = "Zones for the SmithDB node pools. Empty uses every zone in the region, which fails if the machine type or Local SSD count is unavailable in any of them. Pin this after verifying availability."
  default     = []
}

# The four shape variables below default to null, which takes the default for
# the resolved smithdb_sizing and smithdb_cache_storage (local.smithdb_pool_defaults).
variable "smithdb_instance_store_machine_type" {
  type        = string
  description = "Machine type for the SmithDB cache pool. Null takes the default for the size and cache mode. N2/N2D take an explicit disk count; C3 and Z3 '-lssd' types bundle a fixed count and require smithdb_instance_store_local_ssd_count = 0. network-disk requires a C3 or C3D type."
  default     = null
}

variable "smithdb_instance_store_local_ssd_count" {
  type        = number
  description = "Number of 375 GB Local SSDs per cache node, combined into one ephemeral-storage filesystem. Null takes the default for the size, and 0 for network-disk. Compute Engine accepts only specific counts per machine type; see SMITHDB.md#sizing."
  default     = null

  validation {
    # coalesce, because Terraform 1.11 evaluates both sides of || and a null
    # guard does not keep null out of contains().
    condition     = contains([0, 1, 2, 4, 8, 16, 24], coalesce(var.smithdb_instance_store_local_ssd_count, 0))
    error_message = "smithdb_instance_store_local_ssd_count must be one of 0, 1, 2, 4, 8, 16, 24. Counts in between (3, 5, 6, ...) are rejected by Compute Engine at node pool creation. For n2-standard-16, use 2, 4, 8, 16 or 24."
  }
}

variable "smithdb_instance_store_disk_size" {
  type        = number
  description = "Boot disk size in GB for cache pool nodes. Null gives 100 for local-ssd and 300 for network-disk."
  default     = null
}

variable "smithdb_instance_store_min_nodes" {
  type        = number
  description = "Minimum nodes per zone in the cache pool. 0 lets the autoscaler scale to zero when SmithDB is idle."
  default     = 0
}

variable "smithdb_instance_store_max_nodes" {
  type        = number
  description = "Maximum nodes per zone in the cache pool."
  default     = 3
}

variable "smithdb_compute_machine_type" {
  type        = string
  description = "Machine type for the SmithDB compute pool (compaction, clusterManager). Null takes the default for the size."
  default     = null
}

variable "smithdb_compute_disk_size" {
  type        = number
  description = "Boot disk size in GB for compute pool nodes."
  default     = 100
}

variable "smithdb_compute_min_nodes" {
  type        = number
  description = "Minimum nodes per zone in the SmithDB compute pool."
  default     = 0
}

variable "smithdb_compute_max_nodes" {
  type        = number
  description = "Maximum nodes per zone in the SmithDB compute pool."
  default     = 3
}

#------------------------------------------------------------------------------
# Add-on Mirrors
# Optional. Pull KEDA, cert-manager and Envoy Gateway from a registry you control.
#------------------------------------------------------------------------------
variable "keda_image_registry" {
  description = "Registry that mirrors the KEDA images, as host[:port][/path] with no scheme, e.g. 'us-central1-docker.pkg.dev/my-project/mirror'. Empty pulls from ghcr.io."
  type        = string
  default     = ""

  validation {
    condition     = var.keda_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.keda_image_registry))
    error_message = "keda_image_registry must be a registry host with an optional port and lowercase path, with no scheme and no trailing slash."
  }
}

variable "keda_image_registry_keeps_source_host" {
  description = "true: images are at <registry>/ghcr.io/kedacore/keda. false: they are at <registry>/kedacore/keda, as a remote repository serves them."
  type        = bool
  default     = true
}

variable "keda_image_pull_secret_name" {
  description = "dockerconfigjson Secret in the keda namespace to pull the KEDA images with. Not needed when the node service account can read the registry."
  type        = string
  default     = ""

  validation {
    condition     = var.keda_image_pull_secret_name == "" || var.keda_image_registry != ""
    error_message = "keda_image_pull_secret_name needs keda_image_registry."
  }
}

variable "keda_chart_repository" {
  description = "Repository that the machine running Terraform fetches the KEDA chart from, as https:// or oci://."
  type        = string
  default     = "https://kedacore.github.io/charts"

  validation {
    condition     = can(regex("^(https|oci)://[^/ ][^ ]*[^/ ]$", var.keda_chart_repository))
    error_message = "keda_chart_repository must start with https:// or oci:// and have no trailing slash."
  }
}

variable "keda_chart_repository_username" {
  description = "Username for keda_chart_repository. Empty uses no login from Terraform."
  type        = string
  default     = ""
}

variable "keda_chart_repository_password" {
  description = "Password for keda_chart_repository_username. It is stored in the Terraform state."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = (var.keda_chart_repository_username == "") == (var.keda_chart_repository_password == "")
    error_message = "Set both keda_chart_repository_username and keda_chart_repository_password, or neither."
  }
}

variable "cert_manager_image_registry" {
  description = "Registry that mirrors the cert-manager images, as host[:port][/path] with no scheme, e.g. 'us-central1-docker.pkg.dev/my-project/mirror'. Empty pulls from quay.io."
  type        = string
  default     = ""

  validation {
    condition     = var.cert_manager_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.cert_manager_image_registry))
    error_message = "cert_manager_image_registry must be a registry host with an optional port and lowercase path, with no scheme and no trailing slash."
  }
}

variable "cert_manager_image_registry_keeps_source_host" {
  description = "true: images are at <registry>/quay.io/jetstack/cert-manager-controller. false: they are at <registry>/jetstack/cert-manager-controller, as a remote repository serves them."
  type        = bool
  default     = true
}

variable "cert_manager_image_pull_secret_name" {
  description = "dockerconfigjson Secret in the cert-manager namespace to pull the cert-manager images with. Not needed when the node service account can read the registry. It does not reach the solver pod of tls_certificate_source = 'letsencrypt', so the nodes must be able to read the registry in that case."
  type        = string
  default     = ""

  validation {
    condition     = var.cert_manager_image_pull_secret_name == "" || var.cert_manager_image_registry != ""
    error_message = "cert_manager_image_pull_secret_name needs cert_manager_image_registry."
  }
}

variable "cert_manager_chart_repository" {
  description = "Repository that the machine running Terraform fetches the cert-manager chart from, as https:// or oci://."
  type        = string
  default     = "https://charts.jetstack.io"

  validation {
    condition     = can(regex("^(https|oci)://[^/ ][^ ]*[^/ ]$", var.cert_manager_chart_repository))
    error_message = "cert_manager_chart_repository must start with https:// or oci:// and have no trailing slash."
  }
}

variable "cert_manager_chart_repository_username" {
  description = "Username for cert_manager_chart_repository. Empty uses no login from Terraform."
  type        = string
  default     = ""
}

variable "cert_manager_chart_repository_password" {
  description = "Password for cert_manager_chart_repository_username. It is stored in the Terraform state."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = (var.cert_manager_chart_repository_username == "") == (var.cert_manager_chart_repository_password == "")
    error_message = "Set both cert_manager_chart_repository_username and cert_manager_chart_repository_password, or neither."
  }
}

variable "envoy_gateway_image_registry" {
  description = "Registry that mirrors the Envoy Gateway images, as host[:port][/path] with no scheme, e.g. 'us-central1-docker.pkg.dev/my-project/mirror'. Empty pulls from docker.io."
  type        = string
  default     = ""

  validation {
    condition     = var.envoy_gateway_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.envoy_gateway_image_registry))
    error_message = "envoy_gateway_image_registry must be a registry host with an optional port and lowercase path, with no scheme and no trailing slash."
  }
}

variable "envoy_gateway_image_registry_keeps_source_host" {
  description = "true: images are at <registry>/docker.io/envoyproxy/gateway. false: they are at <registry>/envoyproxy/gateway, as a remote repository serves them."
  type        = bool
  default     = true
}

variable "envoy_gateway_image_pull_secret_name" {
  description = "dockerconfigjson Secret in the envoy-gateway-system namespace to pull the Envoy Gateway images with. Not needed when the node service account can read the registry."
  type        = string
  default     = ""

  validation {
    condition     = var.envoy_gateway_image_pull_secret_name == "" || var.envoy_gateway_image_registry != ""
    error_message = "envoy_gateway_image_pull_secret_name needs envoy_gateway_image_registry."
  }
}

variable "envoy_gateway_chart_repository" {
  description = "Repository that the machine running Terraform fetches the Envoy Gateway chart from, as https:// or oci://."
  type        = string
  default     = "oci://docker.io/envoyproxy"

  validation {
    condition     = can(regex("^(https|oci)://[^/ ][^ ]*[^/ ]$", var.envoy_gateway_chart_repository))
    error_message = "envoy_gateway_chart_repository must start with https:// or oci:// and have no trailing slash."
  }
}

variable "envoy_gateway_chart_repository_username" {
  description = "Username for envoy_gateway_chart_repository. Empty uses no login from Terraform."
  type        = string
  default     = ""
}

variable "envoy_gateway_chart_repository_password" {
  description = "Password for envoy_gateway_chart_repository_username. It is stored in the Terraform state."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = (var.envoy_gateway_chart_repository_username == "") == (var.envoy_gateway_chart_repository_password == "")
    error_message = "Set both envoy_gateway_chart_repository_username and envoy_gateway_chart_repository_password, or neither."
  }
}

variable "gateway_api_crds_url" {
  description = "https:// mirror of the Gateway API v1.6.1 standard-install.yaml. It must be identical to the release file, because its sha256 is checked. It must be readable without a login. Empty downloads from github.com."
  type        = string
  default     = ""

  validation {
    condition     = var.gateway_api_crds_url == "" || can(regex("^https://[^/ ][^ ]*$", var.gateway_api_crds_url))
    error_message = "gateway_api_crds_url must be empty or an https:// URL."
  }
}

variable "envoy_gateway_crds_url" {
  description = "https:// mirror of the Envoy Gateway v1.9.4 envoy-gateway-crds.yaml. It must be identical to the release file, because its sha256 is checked. It must be readable without a login. Empty downloads from github.com."
  type        = string
  default     = ""

  validation {
    condition     = var.envoy_gateway_crds_url == "" || can(regex("^https://[^/ ][^ ]*$", var.envoy_gateway_crds_url))
    error_message = "envoy_gateway_crds_url must be empty or an https:// URL."
  }
}
