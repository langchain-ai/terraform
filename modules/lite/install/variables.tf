#------------------------------------------------------------------------------
# One Lite: a tenant's LangSmith, tracing only, as data. Two inputs: what a person chooses for it
# (settings), and what the shape it runs in gives it (platform: a box, or a cluster's tenant). Every
# default is the size's (sizes.yaml); SIZING.md says where each number comes from.
#------------------------------------------------------------------------------

variable "settings" {
  type = object({
    name      = optional(string, "langsmith-lite")
    namespace = optional(string)
    size      = optional(string, "s")

    runs_per_second     = optional(number)
    readers             = optional(number)
    payload_kib_per_run = optional(number, 40)

    code_evaluators = optional(bool, false)
    llm_evaluators  = optional(bool, false)
    observability   = optional(bool)
    mission_control = optional(bool)
    resources       = optional(map(object({ cpu_m = number, mem_mi = number, lim_cpu_m = number, lim_mem_mi = number })), {})

    short_ttl_days         = optional(number)
    long_ttl_days          = optional(number)
    extended_retention_pct = optional(number, 5)
    attachment_kib_per_run = optional(number, 0)
    query_hot_days         = optional(number, 7)
    volumes = optional(object({
      postgres_gi      = optional(number)
      redis_gi         = optional(number)
      object_store_gi  = optional(number)
      smithdb_cache_gi = optional(number)
      prometheus_gi    = optional(number)
    }), {})

    postgres_max_connections  = optional(number)
    max_payload_mb            = optional(number, 25)
    blob_min_kb               = optional(number, 20)
    ingest_workers_per_cpu    = optional(number, 32)
    smithdb_merge             = optional(object({ l0_flush_ms = optional(number), l1_timeout_minutes = optional(number, 1), l1_jitter_seconds = optional(number, 10) }), {})
    redis_runs_expiry_hours   = optional(number, 2)
    prometheus_retention_days = optional(number, 15)

    access      = optional(string, "localhost")
    domain      = optional(string, "")
    admin_email = optional(string, "admin@langsmith.lite")

    stores = optional(object({
      postgres = optional(object({
        host               = string
        port               = optional(number, 5432)
        user               = string
        database           = optional(string, "langsmith")
        metastore_database = optional(string, "smithdb_metastore")
        tls                = optional(bool, true)
      }))
      redis = optional(object({
        host     = string
        port     = number
        database = optional(number, 0)
        tls      = optional(bool, true)
        mode     = optional(string, "standalone")
      }))
      object_store = optional(object({
        type           = string
        endpoint       = optional(string, "")
        region         = optional(string, "us-east-1")
        account        = optional(string, "")
        smithdb_bucket = optional(string, "smithdb")
        blobs_bucket   = optional(string, "langsmith-blobs")
      }))
    }), {})
  })
  default     = {}
  description = <<-EOT
    What a person chooses for one Lite. On a box, its tfvars' lite = { ... }; on a cluster, each entry of tenants.

    name                      Names the Lite: its namespaces, its objects' label, its cloud resources.
    namespace                 LangSmith's namespace; the stores go in <namespace>-data. Unset: name.
    size                      xs (2 vCPU, 16 GiB, rated 25 runs/s), s (4, 32, 50), m (8, 64, 125), l (16, 128, 250) or
                              xl (32, 256, 500): the machine (on a cluster, the node), the rating and every per-size number
                              (sizes.yaml; SIZING.md, What each size carries).
    runs_per_second           Peak runs a second it is sized for; sizes the services by the measured model, and may not
                              pass the size's rating (sizes.yaml, rated). Unset: the size's rated rate.
    readers                   People reading traces at once; sizes the frontend and backend. Unset: the size's.
    payload_kib_per_run       Average KiB a run sends, its inputs and outputs; the stores keep about 1.2 times it
                              (sizes.yaml, storage). Unset: 40, the application traffic Lite is measured with.
    code_evaluators           Run ace-backend, which executes the custom code evaluators LangSmith runs itself: online
                              on traces, or bound to a dataset on each experiment. Off: Lite is tracing. Evaluators run
                              in your own code with the SDK need neither switch (README.md, Which evaluations run).
    llm_evaluators            Run playground, which calls a model provider for LLM-as-a-judge evaluators LangSmith runs
                              itself and for the Playground. Needs egress to the provider and its key in the workspace's
                              secrets.
    observability             Prometheus, Grafana and the exporters of its own. Unset: the size's on a box (off at xs);
                              off on a cluster, which watches every tenant from one stack.
    mission_control           Mission Control of its own. Unset: as observability.
    resources                 Requests and limits that replace a pod's computed ones, keyed as in the plan's pods. For
                              a size a load test measured; document the evidence beside it.
    short_ttl_days            Days a trace is kept, the largest lever on the disk. Unset: 7, said on every plan.
    long_ttl_days             Days on extended retention, and SmithDB's long retention (14 or more). Unset: 30.
    extended_retention_pct    Percent of runs on extended retention.
    attachment_kib_per_run    Average KiB of attachments a run carries; they go to the blob bucket.
    query_hot_days            Days of recent traces SmithDB's query cache holds on local disk.
    volumes                   Volume sizes in GiB, each defaulting to the computed one.
    postgres_max_connections  Unset: derived from the pods' pools; set it only from what the dashboard showed in use.
    max_payload_mb            Largest request body the frontend accepts (nginx client_max_body_size).
    blob_min_kb               Payloads at or above this many KB go to the object store (minBlobStorageSizeKb).
    ingest_workers_per_cpu    Ingest tasks ingest-queue runs at once a CPU of its limit (GO_INGESTION_CONCURRENCY_PER_CPU).
                              SmithDB answers an ingest call only once the session's segment is flushed (smithdb-ingestion
                              ingestion_grpc_service.rs), so a worker spends most of a task waiting and their count, not
                              CPU, sets how fast ingest drains. Lite defaults to 32 workers per CPU of its limit.
    smithdb_merge             How SmithDB batches what it ingests (SIZING.md, SmithDB's merges): a small segment a
                              partition at most every l0_flush_ms (unset: 3 s on a cloud's network disk, 1 s on one of
                              your own; sizes.yaml, data_disk); a partition's merged into one L1 segment every
                              l1_timeout_minutes (plus up to l1_jitter_seconds and the 30-second check) or at 25,000 rows.
                              A shorter merge interval reduces the number of segments each query has to scan
                              (SIZING.md, SmithDB's merges).
    redis_runs_expiry_hours   Hours Redis keeps a run's record, for its late updates and feedback, and a run waits for the
                              ingest workers before it is dropped (1 or more). Redis holds about 2 KB a run for it, so its
                              memory for records is the run rate multiplied by the record size and expiry window
                              (SIZING.md, Two ceilings). Unset: 2. A run that ends, or feedback that
                              arrives, later than this after the run starts is skipped as expired.
    prometheus_retention_days Days of metrics its own Prometheus keeps.
    access                    How LangSmith is reached. localhost: not served on the box's addresses, make access
                              forwards it; ip: HTTPS on the box's address, self-signed; dns: HTTPS on domain, Let's
                              Encrypt; tunnel: a Cloudflare Tunnel to domain. A tenant is dns, on its own ingress.
    domain                    The hostname for dns and tunnel.
    admin_email               The first organization admin's login; its password is generated.
    stores                    A store of the operator's own in place of the one Lite runs beside LangSmith, each on its
                              own: a managed Postgres, Redis or object store. One left out runs in the cluster as before.
                              Its credentials are never here: store_credentials. Its backups, monitoring and size are
                              then its provider's (OPERATE.md, Stores of your own).
      postgres                host and user; port, database and metastore_database (SmithDB's metastore, a second
                              database the user owns, made before the install) default to 5432, langsmith and
                              smithdb_metastore. tls (default true) asks sslmode=require, as Azure Database for
                              PostgreSQL and RDS do.
      redis                   host and port (Azure Managed Redis serves TLS on 10000, Azure Cache for Redis on 6380);
                              database 0 and tls (rediss://) by default. mode: standalone (default); cluster for a
                              Redis Cluster endpoint the client discovers the nodes from (Azure Managed Redis's OSS
                              cluster policy, ElastiCache's configuration endpoint); cluster_safe for one that takes the
                              standalone client but refuses cross-slot commands (Azure Managed Redis's Enterprise
                              cluster policy). LangSmith needs noeviction: a store that evicts drops queued runs.
      object_store            type s3 or azure, for LangSmith's blobs and SmithDB's objects alike, in two buckets
                              (containers on Azure), smithdb_bucket and blobs_bucket, made before the install. s3: an
                              https endpoint, empty for AWS, and region. azure: account, the storage account; endpoint
                              only to override the account's blob URL.
  EOT

  validation {
    condition     = can(regex("^[a-z]([a-z0-9-]{0,39}[a-z0-9])?$", var.settings.name)) && (var.settings.namespace == null || can(regex("^[a-z]([a-z0-9-]{0,39}[a-z0-9])?$", var.settings.namespace)))
    error_message = "name and namespace must be at most 41 characters, using lowercase letters, digits and hyphens, starting with a letter and ending with a letter or digit."
  }
  validation {
    condition     = contains(["xs", "s", "m", "l", "xl"], var.settings.size)
    error_message = "size must be xs, s, m, l or xl; past xl, a full deployment: a cloud module (../aws, ../gcp, ../azure)."
  }
  validation {
    condition     = (var.settings.runs_per_second == null || try(var.settings.runs_per_second > 0, false)) && (var.settings.readers == null || try(var.settings.readers >= 1, false))
    error_message = "runs_per_second must be above 0 and readers at least 1."
  }
  validation {
    condition     = var.settings.payload_kib_per_run >= 0.1 && var.settings.payload_kib_per_run <= 25600
    error_message = "payload_kib_per_run must be from 0.1 to 25600 KiB (25 MB, the largest field the ingest API accepts)."
  }
  validation {
    condition     = alltrue([for r in values(var.settings.resources) : r.cpu_m > 0 && r.mem_mi > 0 && r.lim_mem_mi >= r.mem_mi && (r.lim_cpu_m == 0 || r.lim_cpu_m >= r.cpu_m)])
    error_message = "Each resources entry needs requests above 0, a memory limit at least its request, and a CPU limit at least its request (or 0 for none)."
  }
  validation {
    condition     = (var.settings.short_ttl_days == null || try(var.settings.short_ttl_days >= 1 && floor(var.settings.short_ttl_days) == var.settings.short_ttl_days, false)) && (var.settings.long_ttl_days == null || try(var.settings.long_ttl_days >= 14 && floor(var.settings.long_ttl_days) == var.settings.long_ttl_days, false))
    error_message = "short_ttl_days must be a whole number of days, at least 1; long_ttl_days at least 14 (the chart refuses less)."
  }
  validation {
    condition     = var.settings.extended_retention_pct >= 0 && var.settings.extended_retention_pct <= 100 && var.settings.attachment_kib_per_run >= 0 && var.settings.query_hot_days >= 1
    error_message = "extended_retention_pct must be from 0 to 100, attachment_kib_per_run 0 or more, query_hot_days at least 1."
  }
  validation {
    condition     = var.settings.max_payload_mb >= 1 && floor(var.settings.max_payload_mb) == var.settings.max_payload_mb
    error_message = "max_payload_mb must be a whole number of MB, at least 1."
  }
  validation {
    condition     = var.settings.ingest_workers_per_cpu >= 1 && var.settings.ingest_workers_per_cpu <= 128 && floor(var.settings.ingest_workers_per_cpu) == var.settings.ingest_workers_per_cpu
    error_message = "ingest_workers_per_cpu must be a whole number, 1 to 128."
  }
  validation {
    condition     = (var.settings.smithdb_merge.l0_flush_ms == null ? true : var.settings.smithdb_merge.l0_flush_ms >= 1 && var.settings.smithdb_merge.l0_flush_ms <= 30000) && var.settings.smithdb_merge.l1_jitter_seconds >= 0 && var.settings.smithdb_merge.l1_jitter_seconds <= 900
    error_message = "smithdb_merge.l0_flush_ms must be 1 to 30000 and l1_jitter_seconds 0 to 900, the ranges SmithDB accepts."
  }
  validation {
    condition     = var.settings.smithdb_merge.l1_timeout_minutes >= 1 && var.settings.smithdb_merge.l1_timeout_minutes <= 60 && floor(var.settings.smithdb_merge.l1_timeout_minutes) == var.settings.smithdb_merge.l1_timeout_minutes
    error_message = "smithdb_merge.l1_timeout_minutes must be a whole number of minutes, 1 to 60."
  }
  validation {
    condition     = var.settings.redis_runs_expiry_hours >= 1
    error_message = "redis_runs_expiry_hours must be at least 1: below it a short outage of the workers loses runs."
  }
  validation {
    condition     = contains(["localhost", "ip", "dns", "tunnel"], var.settings.access)
    error_message = "access must be localhost, ip, dns or tunnel."
  }
  validation {
    condition     = var.settings.domain == "" || can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,}$", var.settings.domain))
    error_message = "domain must be a DNS name such as langsmith.example.com, without a scheme or port."
  }
  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.settings.admin_email))
    error_message = "admin_email must be an email address."
  }
  validation {
    condition = (
      try(var.settings.stores.object_store, null) == null ? true :
      var.settings.stores.object_store.type == "s3" ? (var.settings.stores.object_store.endpoint == "" || startswith(var.settings.stores.object_store.endpoint, "https://")) :
      var.settings.stores.object_store.type == "azure" ? var.settings.stores.object_store.account != "" :
      false
    )
    error_message = "stores.object_store.type must be s3 or azure; an s3 endpoint must be https:// (empty for AWS); azure needs account, the storage account."
  }
  validation {
    condition     = try(var.settings.stores.redis, null) == null ? true : contains(["standalone", "cluster", "cluster_safe"], var.settings.stores.redis.mode)
    error_message = "stores.redis.mode must be standalone, cluster or cluster_safe."
  }
}

# The credentials of the stores in settings.stores, never in a tfvars: the shape's .secrets.env carries them
# as STORE_CREDENTIALS, one JSON object, which bin/lite passes as TF_VAR_store_credentials.
# ponytail: static credentials only; workload identity (the chart's iamAuthProvider, Azure Workload Identity on the
# object store) is the upgrade path, and needs a ServiceAccount annotation per tenant.
variable "store_credentials" {
  type = object({
    postgres_password       = optional(string, "")
    redis_password          = optional(string, "")
    object_store_access_key = optional(string, "")
    object_store_secret_key = optional(string, "")
  })
  default     = {}
  sensitive   = true
  description = "postgres_password, redis_password, and the object store's object_store_access_key with object_store_secret_key (S3), or object_store_access_key alone (Azure, the storage account key)."
}

variable "platform" {
  type = object({
    # Where its volumes go: on a box k3s's local-path with Retain, which the box makes; on a cluster the
    # cluster's own classes, one that keeps a volume when its claim is deleted.
    storage_class         = string
    scratch_storage_class = string
    # Its Ingress, and who besides itself may reach its pods: the ingress controller's namespace.
    ingress = object({
      enabled     = bool
      class       = string
      annotations = map(string)
      namespaces  = list(string)
      # An ingress controller of this Lite's own, in <namespace>-ingress: a cluster's tenant, whose
      # internet-facing pod shares nothing with another tenant's. The namespace is made here; the shape
      # installs the controller.
      own = optional(bool, false)
    })
    # The smallest volume the platform's disk can make at the IOPS its class gives every volume: a cluster's
    # io2 holds at most 500 IOPS a GiB and 4 GiB at least, so a tenant's 2 GiB Redis at 3,000 IOPS was
    # refused and never started. A box's volumes share one disk: 0.
    min_volume_gi = optional(number, 0)
    # The node's metadata address closed to the Lite's pods: on a cluster's node it answers with the node's own
    # identity (AKS's kubelet identity, an EC2 or GCE instance's), which no tenant needs. A box keeps AWS's
    # one-hop limit and an Azure VM with no identity.
    deny_metadata = optional(bool, false)
    # Whether its pods are fitted to one machine: a box's, or a tenant's dedicated node. Not on shared
    # nodes, where the cluster's scheduler places them.
    fit = bool
    # The machine, when it is not the size's: a box of another shape.
    machine = optional(object({
      cpu          = number
      memory_gi    = number
      disk_gi      = number
      data_disk_gi = optional(number)
    }))
    # Its pods held to a tenant's own nodes; null on a box or shared nodes.
    placement = optional(object({
      node_selector = map(string)
      tolerations   = list(object({ key = string, operator = string, value = optional(string), effect = string }))
    }))
    # The box's own: k3s's pods counted in the fit, a Cloudflare tunnel, where the data disk is mounted
    # (the disk alert), and the address an ip-access URL names.
    k3s        = optional(bool, false)
    tunnel     = optional(bool, false)
    data_mount = optional(string, "/")
    address    = optional(string, "")
    # A box runs its own observability unless asked not to; a cluster's tenants share the cluster's.
    observability_default = bool
    # SmithDB's flush on the platform's disk (sizes.yaml, data_disk): a cloud's network disk; null on a disk of
    # the operator's own, which keeps the install's 1 s.
    flush_ms = optional(number)
  })
  description = "What the shape gives this Lite: set by box/ for a box, by cluster/ for each tenant. Never set by hand."

}

variable "resolved" {
  type = object({
    charts        = map(string)
    app_versions  = map(string)
    scrape_values = optional(string, "")
  })
  default     = null
  description = "The exact versions pins.yaml's lines resolve to, their appVersions and the chart's scrape values at that release, written by make plan (lib/versions.sh). null in the offline tests, where each chart keeps its line."
}

variable "license_key" {
  type        = string
  default     = ""
  sensitive   = true
  description = "The LangSmith license key, kept in the shape's .secrets.env and passed as TF_VAR_langsmith_license_key."
}

variable "tunnel_token" {
  type        = string
  default     = ""
  sensitive   = true
  description = "access = tunnel on a box: the Cloudflare Tunnel's token."
}
