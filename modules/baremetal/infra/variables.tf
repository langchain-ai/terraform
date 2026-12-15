#------------------------------------------------------------------------------
# Inputs for the bare-metal root module, grouped by concern: cluster access,
# declared node capacity (for the budget gate), sizing, LangSmith features,
# platform add-ons, the optional Cloudflare Tunnel, pinned images and the
# LangSmith hostname. Set them in terraform.tfvars; terraform.tfvars.example
# shows the ones a first install sets and most others. No secrets here except the tunnel
# token, which is marked sensitive and should come from TF_VAR_.
#------------------------------------------------------------------------------

#------------------------------------------------------------------------------
# Cluster access
#------------------------------------------------------------------------------
variable "kubeconfig_path" {
  type        = string
  default     = "~/.kube/config"
  description = "Path to the kubeconfig for the target cluster."
}

variable "kube_context" {
  type        = string
  description = "Context in kubeconfig_path to deploy into. Required: never fall back to the current context."

  validation {
    condition     = length(trimspace(var.kube_context)) > 0
    error_message = "kube_context must name a context in kubeconfig_path."
  }
}

#------------------------------------------------------------------------------
# Cluster capacity (declared) — the budget check compares sizing to this
#------------------------------------------------------------------------------
variable "cluster_nodes" {
  type = map(object({
    cpu       = number
    memory_gi = number
    disk_gi   = number
    role      = optional(string, "worker")
  }))
  description = <<-EOT
    Nodes as Kubernetes sees them: allocatable CPU (cores), memory (GiB), and
    ephemeral storage (GiB) from `kubectl get nodes -o custom-columns=...`.
    Only role = "worker" nodes count toward the LangSmith budget.
    role = "smithdb-cache" / "smithdb-compute" dedicates nodes to SmithDB
    (labeled and tainted by Terraform), like the cloud modules' node pools.
    Map keys must be the Kubernetes node names.
  EOT

  validation {
    condition     = length([for n in values(var.cluster_nodes) : n if n.role == "worker"]) > 0
    error_message = "cluster_nodes needs at least one node with role = \"worker\"."
  }

  validation {
    condition     = alltrue([for n in values(var.cluster_nodes) : contains(["worker", "control-plane", "smithdb-cache", "smithdb-compute"], n.role)])
    error_message = "role must be one of: worker, control-plane, smithdb-cache, smithdb-compute."
  }
}

variable "node_reserved" {
  type = object({
    cpu       = number
    memory_gi = number
  })
  # Measured on a small reference cluster with metrics-server: an idle worker uses ~90m CPU
  # and ~1.6 Gi for the OS, kubelet, containerd, Calico, and kube-proxy, none
  # of which set requests. Memory is rounded up to 2 Gi.
  default = {
    cpu       = 0.5
    memory_gi = 2
  }
  description = "Held back per worker for the OS, kubelet, containerd, and the CNI (none of which set requests)."
}

variable "max_request_ratio" {
  type        = number
  default     = 0.7
  description = "Highest share of (worker capacity - node_reserved) that the sizing profile may request."

  validation {
    condition     = var.max_request_ratio > 0 && var.max_request_ratio <= 1
    error_message = "max_request_ratio must be greater than 0 and at most 1."
  }
}

#------------------------------------------------------------------------------
# Sizing
#------------------------------------------------------------------------------
variable "sizing_profile" {
  type        = string
  default     = "minimum"
  description = "LangSmith sizing profile: minimum | lab | dev | production | production-large."

  validation {
    condition     = contains(["minimum", "lab", "dev", "production", "production-large"], var.sizing_profile)
    error_message = "sizing_profile must be one of: minimum, lab, dev, production, production-large."
  }
}

variable "redis_memory_gi" {
  type        = number
  default     = null
  description = "Memory request and limit of redis-langsmith, where every run waits until ingest-queue moves it, when the load and not the sizing profile should set it (SIZING.md, Redis; maxmemory is 75% of the limit). Each product sharing it still adds its own. Null: the profile's."

  validation {
    condition     = var.redis_memory_gi == null || try(var.redis_memory_gi >= 0.5, false)
    error_message = "redis_memory_gi must be at least 0.5, or null for the profile's."
  }
}

variable "postgres_source" {
  type        = string
  default     = "in-cluster"
  description = "in-cluster: the module runs LangSmith's Postgres. external: one outside the cluster, reached through postgres_secret, which saves the cluster its memory and CPU at a little latency (the same name as the cloud modules' input)."

  validation {
    condition     = contains(["in-cluster", "external"], var.postgres_source)
    error_message = "postgres_source must be in-cluster or external."
  }
}

variable "postgres_secret" {
  type        = string
  default     = "langsmith-postgres"
  description = "With postgres_source = external: a Secret you create in LangSmith's namespace, key connection_url as user:password@host:port/database (no scheme, the chart's format). Each standalone product (Insights, Polly, Fleet) then needs its own: langsmith-<product>-postgres, key postgres_connection_url, with a scheme."
}

variable "redis_source" {
  type        = string
  default     = "in-cluster"
  description = "in-cluster: the module runs LangSmith's Redis. external: one outside the cluster, reached through redis_secret, with maxmemory-policy noeviction (the same name as the cloud modules' input)."

  validation {
    condition     = contains(["in-cluster", "external"], var.redis_source)
    error_message = "redis_source must be in-cluster or external."
  }
}

variable "redis_secret" {
  type        = string
  default     = "langsmith-redis"
  description = "With redis_source = external: a Secret you create in LangSmith's namespace, key connection_url as redis://:password@host:port/0 (with its scheme, the chart's format). Each standalone product then needs its own: langsmith-<product>-redis, key redis_connection_url."
}

variable "smithdb_metastore_source" {
  type        = string
  default     = "in-cluster"
  description = "in-cluster: the module runs SmithDB's metastore Postgres. external: a dedicated, empty PostgreSQL 18 database outside the cluster, reached through smithdb_metastore_secret."

  validation {
    condition     = contains(["in-cluster", "external"], var.smithdb_metastore_source)
    error_message = "smithdb_metastore_source must be in-cluster or external."
  }
}

variable "smithdb_metastore_secret" {
  type        = string
  default     = "smithdb-metastore"
  description = "With smithdb_metastore_source = external: a Secret you create in LangSmith's namespace, keys smithdb_metastore_host, smithdb_metastore_db, smithdb_metastore_user and smithdb_metastore_password. The module copies them into smithdb-config, the one Secret SmithDB reads (its object store's keys are there too)."
}

variable "smithdb_metastore_port" {
  type        = number
  default     = 5432
  description = "The metastore's port; an external one's may differ."
}

variable "smithdb_metastore_tls" {
  type        = bool
  default     = false
  description = "Reach the metastore over TLS, as most managed Postgres services require. The module's own speaks plain inside the cluster."
}

variable "object_store_source" {
  type        = string
  default     = "in-cluster"
  description = "in-cluster: the module runs RustFS for SmithDB's bucket and the blob bucket. external: an S3-compatible store outside the cluster, at object_store_endpoint, its keys in object_store_secret. A bucket missing there is created, the blob bucket with its expiry; one that exists is left as it is. With enable_sandboxes, RustFS still runs in the cluster for the sandboxes' JuiceFS bucket alone."

  validation {
    condition     = contains(["in-cluster", "external"], var.object_store_source)
    error_message = "object_store_source must be in-cluster or external."
  }
}

variable "object_store_endpoint" {
  type        = string
  default     = ""
  description = "With object_store_source = external: the S3 API URL."
}

variable "object_store_region" {
  type        = string
  default     = "us-east-1"
  description = "With object_store_source = external: the region the S3 API expects. MinIO, RustFS, StorageGRID and ECS take any; Ceph RGW wants its zonegroup's name, and MinIO its MINIO_REGION when set. A bucket the module creates outside us-east-1 is created with it as its LocationConstraint."
}

variable "object_store_path_style" {
  type        = bool
  default     = true
  description = "With object_store_source = external: path-style addressing, which most S3-compatible stores need."
}

variable "object_store_buckets" {
  type        = object({ smithdb = string, blobs = string })
  default     = { smithdb = "smithdb", blobs = "langsmith-blobs" }
  description = "With object_store_source = external: SmithDB's bucket and the blob bucket, which must differ (the SmithDB bucket takes no lifecycle rules)."
}

variable "object_store_secret" {
  type        = string
  default     = "object-store"
  description = "With object_store_source = external: the Secret in LangSmith's namespace holding the store's keys, access_key_id and secret_access_key. You create it, or with object_store_secret_managed the module writes it. The module copies them into smithdb-config, the one Secret SmithDB reads; blob storage reads the same keys."
}

# Who writes object_store_secret is a setting, not whether the keys happen to be in this run's
# environment: decided by the keys' presence, one apply without TF_VAR_ (a CI pipeline, a plain
# terraform apply) deleted the Secret the last one wrote, and the bucket Jobs and the next plan failed
# on it (Dzmitry Dubarau's review of #488).
variable "object_store_secret_managed" {
  type        = bool
  default     = false
  description = "With object_store_source = external: true, the module writes object_store_secret from object_store_access_key_id and object_store_secret_access_key, which every plan and apply must then be given (make plan and make apply pass them from infra/.secrets.env); a run without them stops instead of deleting the Secret. false, you create the Secret before the first apply and the keys stay out of terraform.tfvars and the environment (they reach state through smithdb-config either way)."
}

variable "object_store_access_key_id" {
  type        = string
  default     = ""
  sensitive   = true
  description = "With object_store_secret_managed: the store's access key. Give it as TF_VAR_object_store_access_key_id, never in terraform.tfvars; it is kept in Terraform state."

  validation {
    condition     = (var.object_store_access_key_id != "") == (var.object_store_source == "external" && var.object_store_secret_managed)
    error_message = "object_store_access_key_id is given exactly when object_store_source = external and object_store_secret_managed = true. Managed and missing: run make setup-env, or export TF_VAR_object_store_access_key_id. Not managed: unset it and remove OBJECT_STORE_ACCESS_KEY_ID from infra/.secrets.env."
  }
}

variable "object_store_secret_access_key" {
  type        = string
  default     = ""
  sensitive   = true
  description = "With object_store_secret_managed: its secret key, as TF_VAR_object_store_secret_access_key."

  validation {
    condition     = (var.object_store_secret_access_key != "") == (var.object_store_source == "external" && var.object_store_secret_managed)
    error_message = "object_store_secret_access_key is given exactly when object_store_source = external and object_store_secret_managed = true. Managed and missing: run make setup-env, or export TF_VAR_object_store_secret_access_key. Not managed: unset it and remove OBJECT_STORE_SECRET_ACCESS_KEY from infra/.secrets.env."
  }
}

variable "datastore_requests" {
  type = map(object({
    cpu_m  = number
    mem_mi = number
  }))
  default     = {}
  description = "CPU (millicores) and memory (MiB) requests of postgres_langsmith, postgres_smithdb or rustfs_smithdb, measured under load, replacing the profile's and the shared products' increments; limits stay the profile's (and Postgres tunes itself from its limit). The profile's requests are sized for nodes that can be added; on a fixed set of machines they reserve what the stores never use. Empty: the profile's."

  validation {
    condition     = alltrue([for k, r in var.datastore_requests : contains(["postgres_langsmith", "postgres_smithdb", "rustfs_smithdb"], k) && r.cpu_m > 0 && r.mem_mi > 0])
    error_message = "datastore_requests takes postgres_langsmith, postgres_smithdb and rustfs_smithdb, each with cpu_m and mem_mi above 0."
  }
}

variable "values_local_file" {
  type        = string
  default     = ""
  description = "The values overlay helm/scripts/deploy.sh applies last (langsmith-values-local.yaml). The budget counts the requests and replica floors set there over the sizing file's, since they are what Helm deploys. Empty: helm/values/langsmith-values-local.yaml when it exists, else the sizing file alone."
}

variable "object_store_gi" {
  type        = number
  default     = null
  description = "Volume of the in-cluster object store (rustfs: SmithDB's bucket and the blob bucket), when the retained volume and not the sizing profile should set it (SIZING.md, Object storage). The budget counts it against the node's disk; local-path does not enforce it, and a running store keeps its claim. Null: the profile's."

  validation {
    condition     = var.object_store_gi == null || try(var.object_store_gi >= 1, false)
    error_message = "object_store_gi must be at least 1, or null for the profile's."
  }
}

#------------------------------------------------------------------------------
# Features (same flags as the cloud modules)
#------------------------------------------------------------------------------
variable "enable_deployments" {
  type        = bool
  default     = false
  description = "LangGraph Platform Deployments (host-backend, listener, operator). Requires the Deployments entitlement and a gateway."
}


variable "enable_fleet" {
  type        = bool
  default     = false
  description = "Fleet (replaces the legacy Agent Builder). Uses database langsmith_fleet on postgres-langsmith and Redis DB 1. Does not require enable_deployments."
}

variable "enable_llm_gateway" {
  type        = bool
  default     = false
  description = "LLM Gateway (chart agentGateway, beta): one LangSmith API key calls models across the providers an organization configures, every call is traced, and spend and rate policies apply centrally. Clients use <langsmith url>/gateway/v1 (OpenAI formats) or /gateway (Anthropic Messages). Uses LangSmith's own Postgres and Redis. deploy.sh adds /gateway to the no-timeout langsmith-fleet-streams route, so a long model call is not cut at the route timeout."
}

variable "enable_standalone_insights" {
  type        = bool
  default     = false
  description = "Insights standalone deployment. Uses database langsmith_insights on postgres-langsmith and Redis DB 3."
}

variable "enable_standalone_polly" {
  type        = bool
  default     = false
  description = "Polly standalone deployment. Uses database langsmith_polly on postgres-langsmith and Redis DB 2."
}

variable "enable_sso_oidc" {
  type        = bool
  default     = false
  description = "SSO via OIDC (config only, no extra pods). Enable after the first admin login works."
}

variable "enable_usage_telemetry" {
  type        = bool
  default     = false
  description = "Extended usage telemetry reporting: sets PHONE_HOME_USAGE_REPORTING_ENABLED on every LangSmith component (commonEnv in langsmith-values-overrides.yaml)."
}

# commonEnv is one list and Helm replaces a list whole: proxy variables set in langsmith-values-local.yaml
# dropped the usage and Engine gateway entries the module writes.
variable "common_env" {
  type        = list(object({ name = string, value = string }))
  default     = []
  description = "Environment variables for every LangSmith component, appended to the chart's commonEnv after the module's own: a corporate proxy (HTTP_PROXY, HTTPS_PROXY, NO_PROXY), for instance. Set here, never as commonEnv in langsmith-values-local.yaml, which would replace the whole list."
}

variable "enable_blob_storage" {
  type        = bool
  default     = true
  description = "Store large run payloads (inputs, outputs, events, errors) in a second RustFS bucket instead of Redis (chart config.blobStorage). Keeps Redis memory several times smaller for agent-sized traces."
}

variable "blob_storage_min_size_kb" {
  type        = number
  default     = 20
  description = "Payload parts at or above this size (KiB, as uploaded) go to blob storage; smaller ones stay in Redis. The chart default is 20."

  validation {
    condition     = var.blob_storage_min_size_kb >= 0 && floor(var.blob_storage_min_size_kb) == var.blob_storage_min_size_kb
    error_message = "blob_storage_min_size_kb must be a whole number of KiB, 0 or more."
  }
}

variable "blob_storage_ttl_days" {
  type        = object({ short = number, long = number })
  default     = { short = 14, long = 400 }
  description = "Days before the blob bucket deletes ttl_s/ (short-lived) and ttl_l/ (long-lived) payloads, as the cloud modules' lifecycle rules do. LangSmith expects the bucket to expire them; match the chart's config.ttl if you change it. RustFS takes them on every apply. An external store takes them once, when the module creates the bucket: a later change, and a bucket of yours, take the rules by hand (put-bucket-lifecycle-configuration), since writing them replaces every rule the bucket has."

  validation {
    condition     = var.blob_storage_ttl_days.short >= 1 && var.blob_storage_ttl_days.long >= var.blob_storage_ttl_days.short
    error_message = "blob_storage_ttl_days: short must be at least 1 and long at least short."
  }
}

variable "expected_agent_deployments" {
  type        = number
  default     = 0
  description = "Agent deployments you expect to run. The operator creates their pods at runtime, so the budget reserves an estimate for each."

  validation {
    condition     = var.expected_agent_deployments >= 0 && var.expected_agent_deployments <= 20 && floor(var.expected_agent_deployments) == var.expected_agent_deployments
    error_message = "expected_agent_deployments must be a whole number from 0 to 20."
  }

  validation {
    condition     = var.expected_agent_deployments == 0 || var.enable_deployments
    error_message = "expected_agent_deployments > 0 requires enable_deployments = true."
  }
}

#------------------------------------------------------------------------------
# Platform add-ons
#------------------------------------------------------------------------------
variable "metrics_server_chart_version" {
  type        = string
  default     = "3.14.0"
  description = "metrics-server Helm chart version (kubernetes-sigs)."
}

variable "metrics_server_kubelet_insecure_tls" {
  type        = bool
  default     = true
  description = "Pass --kubelet-insecure-tls to metrics-server. Needed while kubelets use kubeadm's self-signed serving certs; set false after enabling serverTLSBootstrap."
}

variable "local_path_image" {
  type        = string
  default     = "docker.io/rancher/local-path-provisioner:v0.0.37"
  description = "local-path-provisioner image."
}

variable "local_path_helper_image" {
  type        = string
  default     = "docker.io/library/busybox:1.37.0"
  description = "Helper pod image used to create and delete volume directories."
}

variable "local_path_node_path" {
  type        = string
  default     = "/opt/local-path-provisioner"
  description = "Directory on each node for local-path volumes, the datastores' included. Put it on ext4 or XFS, or on a btrfs subvolume with copy-on-write off: on copy-on-write btrfs, RustFS's commits stall under load (TROUBLESHOOTING.md, Storage)."
}

variable "metallb_chart_version" {
  type        = string
  default     = "0.16.1"
  description = "MetalLB Helm chart version."
}

variable "metallb_addresses" {
  type        = list(string)
  description = "LoadBalancer IP pool for MetalLB (ranges a.b.c.d-a.b.c.e or CIDRs), outside the router's DHCP pool. Required with install_metallb."
  default     = []

  validation {
    condition = alltrue([
      for a in var.metallb_addresses :
      can(cidrhost(a, 0)) || can(regex("^\\d{1,3}(\\.\\d{1,3}){3}-\\d{1,3}(\\.\\d{1,3}){3}$", a))
    ])
    error_message = "Each metallb_addresses entry must be a CIDR (10.20.0.48/29) or a range (10.20.0.50-10.20.0.59)."
  }
}

variable "metallb_l2_node_selector" {
  type        = map(string)
  default     = {}
  description = "Nodes allowed to answer ARP for LoadBalancer IPs. Default {}: every node except those labeled node.kubernetes.io/exclude-from-external-load-balancers, which kubeadm puts on control-plane nodes. Set a label here only if your workers carry it (stock kubeadm, k3s and RKE2 don't label workers)."
}

variable "envoy_proxy_node_selector" {
  type        = map(string)
  default     = {}
  description = "Nodes the Envoy proxy pods may run on. With metallb_l2_node_selector naming the same node, a client's bytes come in on that node and reach the proxy there; elsewhere, every request crosses a second node's link to the proxy and back. Default {}: wherever the scheduler puts them."
}

variable "pinned_priority_class" {
  type        = string
  default     = ""
  description = "A PriorityClass the module creates for pods pinned to one node (by kubernetes.io/hostname), above every pod with none. The scheduler places pods as they arrive: pods that may run on several nodes can take the room a pinned pod has nowhere else to find, and it sits Pending; with this class the pinned pod preempts them and they reschedule on another node they may use. Name it in each pinned pod's priorityClassName. Default \"\": none."
}

variable "keda_chart_version" {
  type        = string
  default     = "2.21.0"
  description = "KEDA Helm chart version (https://kedacore.github.io/charts). Installed only with enable_deployments: the LangSmith operator scales agent deployments with KEDA ScaledObjects."
}

variable "envoy_gateway_chart_version" {
  type        = string
  default     = "v1.9.2"
  description = "Envoy Gateway Helm chart version (oci://docker.io/envoyproxy/gateway-helm)."
}

variable "envoy_gateway_lb_ip" {
  type        = string
  default     = ""
  description = "LAN IP pinned to the Envoy proxy LoadBalancer Service. MetalLB serves it from its own pool (autoAssign off), so it must be an unused address on the node subnet OUTSIDE metallb_addresses. Required when this module installs both MetalLB and Envoy Gateway (platform.tf)."

  validation {
    condition     = var.envoy_gateway_lb_ip == "" || can(regex("^\\d{1,3}(\\.\\d{1,3}){3}$", var.envoy_gateway_lb_ip))
    error_message = "envoy_gateway_lb_ip must be an IPv4 address."
  }
}

variable "envoy_gateway_route_timeout" {
  type        = string
  default     = "60s"
  description = "Request timeout on the LangSmith chart's route and the LAN route (Envoy BackendTrafficPolicy); the stream routes have none. Empty string keeps Envoy's own 15 s. Why: README, Configuration."

  validation {
    condition     = var.envoy_gateway_route_timeout == "" || can(regex("^[0-9]+(ms|s|m|h)$", var.envoy_gateway_route_timeout))
    error_message = "envoy_gateway_route_timeout must be a duration like \"60s\" or \"2m\", or \"\" for the Envoy default."
  }
}

#------------------------------------------------------------------------------
# Cloudflare Tunnel (optional). Connector only: create the tunnel and its
# public hostname in the Cloudflare dashboard, then paste the token here.
#------------------------------------------------------------------------------
variable "enable_cloudflare_tunnel" {
  type        = bool
  default     = false
  description = "Run a cloudflared connector for a remotely-managed Cloudflare Tunnel. Outbound only: no port-forward, no inbound firewall rule."
}

variable "cloudflare_tunnel_token" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Tunnel token from Zero Trust -> Networks -> Tunnels. Prefer TF_VAR_cloudflare_tunnel_token over terraform.tfvars. Stored in Terraform state and in Secret cloudflared/cloudflared-token."

  validation {
    condition     = !var.enable_cloudflare_tunnel || length(trimspace(var.cloudflare_tunnel_token)) > 0
    error_message = "enable_cloudflare_tunnel = true needs cloudflare_tunnel_token (export TF_VAR_cloudflare_tunnel_token)."
  }
}

variable "cloudflared_image" {
  type        = string
  default     = "docker.io/cloudflare/cloudflared:2026.10.0"
  description = "cloudflared image, exact tag."
}

variable "postgres_image" {
  type        = string
  default     = "docker.io/library/postgres:18.6"
  description = "Postgres image for both instances (LangSmith and SmithDB metastore require 18+ for the metastore)."
}

variable "redis_image" {
  type        = string
  default     = "docker.io/library/redis:7.4.11"
  description = "Redis image (LangSmith supports Redis >= 6.2 or Valkey 8)."
}

variable "rustfs_image" {
  type        = string
  default     = "docker.io/rustfs/rustfs:1.0.1"
  description = "RustFS image (S3-compatible object storage, Apache 2.0). Replaces MinIO, whose community edition is unmaintained."
}

variable "aws_cli_image" {
  type        = string
  default     = "docker.io/amazon/aws-cli:2.37.8"
  description = "AWS CLI image for bucket-creation Jobs."
}
