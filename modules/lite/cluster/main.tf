#------------------------------------------------------------------------------
# A cluster: many Lites (install/), each a tenant, on one Kubernetes cluster. This root says what cluster it
# needs (cluster_request: a node pool for each tenant on nodes of its own), makes what every tenant shares (the
# storage classes), and installs each tenant (tenant/) with Helm, its ingress its own. On aws, azure and gcp the
# cluster is cluster/<cloud>'s own Terraform, applied first: azurerm signs in when it is configured, and this root's
# kubernetes and helm providers need a cluster to exist; a cluster of your own (existing) is reached by its
# kubeconfig.
#------------------------------------------------------------------------------

locals {
  sizes = yamldecode(file("${path.module}/../install/sizes.yaml"))
  pins  = yamldecode(file("${path.module}/../install/pins.yaml"))

  # Each tenant: its own name, where its pods run, and its Lite's settings without those two.
  tenants = { for name, t in var.tenants : name => {
    nodes = try(t.nodes, "shared")
    node  = try(t.node, null)
    size  = try(t.size, "s")
    # A tenant is reached on its own domain through its own ingress: dns unless said otherwise.
    settings = merge({ access = "dns" }, { for k, v in t : k => v if !contains(["nodes", "node"], k) }, { name = name })
  } }
  dedicated = { for name, t in local.tenants : name => t if t.nodes == "dedicated" }
  shared    = { for name, t in local.tenants : name => t if t.nodes == "shared" }

  # A dedicated tenant's nodes carry its name as a label and a taint: its pods select and tolerate them, and
  # no other tenant's pod can land there.
  tenant_key = "langsmith-lite/tenant"
  # A dedicated tenant on its own node; a shared one, on a cluster Lite made, on the shared pool, which is in one
  # zone: unplaced, a shared tenant's pods could start on a system node in another zone, where its zonal volumes
  # bind and from where a shared node could never reach them.
  placement = merge({ for name, t in local.dedicated : name => {
    node_selector = { (local.tenant_key) = name }
    tolerations   = [{ key = local.tenant_key, operator = "Equal", value = name, effect = "NoSchedule" }]
    } }, !local.provider_made ? {} : { for name, t in local.shared : name => {
    node_selector = { "langsmith-lite/pool" = "shared" }
    tolerations   = []
  } })

  provider_made = var.cloud != "existing"
  sender_key    = "langsmith-lite/sender"
  # The cloud a tenant's disks come from: the cluster's, or, on a cluster of your own, the one existing_cloud
  # names, so Lite makes the box's disk there too. Without it a cluster of your own names its classes.
  disk_cloud    = local.provider_made ? var.cloud : var.existing_cloud
  makes_classes = local.disk_cloud != ""
  csi_provisioner = local.provider_made ? var.provider_cluster.csi_provisioner : lookup(
    { aws = "ebs.csi.aws.com", azure = "disk.csi.azure.com", gcp = "pd.csi.storage.gke.io" }, var.existing_cloud, ""
  )
  region = var.region != null ? var.region : lookup({ aws = "us-east-1", azure = "eastus", gcp = "us-central1" }, var.cloud, null)

  # A tenant's volumes are the box's data disk, size for size (install/sizes.yaml, data_disk): io2 on EKS,
  # Premium SSD v2 on AKS and Hyperdisk Balanced on GKE, their IOPS and MB/s from the size's rating, XFS as
  # RustFS asks. On gp3 and ext4 a box at s's rating fell behind, on Premium SSD it ingested 22 runs/s of 50,
  # and on pd-ssd it stored half its runs (SIZING.md, The disk; terraform#615). A class a size, since
  # a class sets one IOPS for every volume it makes; each of a tenant's volumes carries its size's, as the
  # box's one disk does for all of them.
  sizes_used = toset([for t in values(local.tenants) : t.size])
  disk_spec  = try(local.sizes.data_disk[local.disk_cloud], null)
  # Every volume carries the cluster's tags, as a box's disk does: cost is read by them, and a volume a deleted
  # tenant leaves behind (Retain) is found by them. Each driver takes them its own way.
  disk_tags = merge(var.tags, { "langsmith-lite" = var.name })
  disk_tag_parameters = {
    aws   = { for i, k in sort(keys(local.disk_tags)) : "tagSpecification_${i + 1}" => "${k}=${local.disk_tags[k]}" }
    azure = { tags = join(",", [for k in sort(keys(local.disk_tags)) : "${k}=${local.disk_tags[k]}"]) }
    gcp   = { labels = join(",", [for k in sort(keys(local.disk_tags)) : "${k}=${local.disk_tags[k]}"]) }
    ""    = {}
  }[local.disk_cloud]
  # The IOPS each size's class gives, and so the smallest volume its disk can make at them (sizes.yaml, data_disk).
  disk_iops = { for size in local.sizes_used : size => local.disk_spec == null ? 0 : max(try(local.disk_spec.iops_min, 0), ceil(local.sizes.sizes[size].rated.runs_per_second * try(local.disk_spec.iops_per_run, 0))) }
  disk_mbps = { for size in local.sizes_used : size => try(max(local.disk_spec.mbps_min, ceil(local.sizes.sizes[size].rated.runs_per_second * local.disk_spec.mbps_per_run)), 0) }
  min_volume_gi = { for size in local.sizes_used : size => local.disk_spec == null || !local.makes_classes ? 0 : max(
    local.disk_spec.min_gi,
    local.disk_iops[size] <= try(local.disk_spec.iops_any_size, 0) ? 0 : ceil(local.disk_iops[size] / local.disk_spec.iops_per_gi_max),
  ) }
  disk_parameters = !local.makes_classes ? {} : { for size in local.sizes_used : size => merge(
    { "csi.storage.k8s.io/fstype" = "xfs" },
    local.disk_tag_parameters,
    local.disk_cloud == "aws" ? {
      type      = local.disk_spec.type
      iops      = tostring(local.disk_iops[size])
      encrypted = "true"
    } : {},
    local.disk_cloud == "azure" ? {
      skuName           = local.disk_spec.type
      DiskIOPSReadWrite = tostring(local.disk_iops[size])
      DiskMBpsReadWrite = tostring(local.disk_mbps[size])
      cachingMode       = "None"
    } : {},
    local.disk_cloud == "gcp" ? {
      type                             = local.disk_spec.type
      provisioned-iops-on-create       = tostring(local.disk_iops[size])
      provisioned-throughput-on-create = "${local.disk_mbps[size]}Mi"
    } : {},
  ) }
}

# What cluster this needs, which make up hands to cluster/<cloud>: known at plan time, before the cluster
# exists. A dedicated tenant's pool is one node of its size's machine, the same machine a box of that size
# gets, so a size means the same thing on both shapes. The shared pool holds the shared tenants and grows
# with their requests. AKS and GKE scale their pool between min and max; EKS runs no autoscaler here, so
# cluster/aws makes nodes fixed nodes.
locals {
  # project is Google Cloud's alone: the AWS and Azure requests carry none.
  cluster_request = !local.provider_made ? null : merge({
    cloud              = var.cloud
    name               = var.name
    region             = local.region
    kubernetes_version = local.pins.cluster_kubernetes
    admin_cidrs        = var.admin_cidrs
    # EKS: whether an administrator made the cluster's roles (aws/roles), so the operator makes none.
    roles_made = var.cloud == "aws" ? var.aws_roles_made : false
    tags       = var.tags
    # Each tenant's namespaces, for the backups that select them (AKS, GKE; EKS backs up the cluster and
    # restores a namespace).
    backup = {
      days        = var.backup_snapshot_days
      soft_delete = var.backup_soft_delete
      namespaces  = { for name, t in local.tenants : name => [coalesce(try(t.settings.namespace, null), name), "${coalesce(try(t.settings.namespace, null), name)}-data"] }
    }
    system_pool = {
      instance_type = coalesce(var.system_instance_type, { aws = "m7i.xlarge", azure = "Standard_D4s_v5", gcp = "n4-standard-4" }[var.cloud])
      min           = 2
      max           = 3
    }
    shared_pool = {
      instance_type = coalesce(var.shared_instance_type, local.sizes.sizes.l[var.cloud])
      nodes         = local.shared_nodes
      min           = local.shared_nodes
      max           = length(local.shared) > 0 ? local.shared_nodes + 1 : 0
    }
    # The sender (sender = true) is one more pool of one, labelled and tainted for the load test alone.
    tenant_pools = merge({ for name, t in local.dedicated : name => {
      instance_type = local.sizes.sizes[t.size][var.cloud]
      labels        = { (local.tenant_key) = name }
      taint         = { key = local.tenant_key, value = name, effect = "NoSchedule" }
      } }, var.sender ? { sender = {
      instance_type = local.sizes.sender[var.cloud]
      labels        = { (local.sender_key) = "true" }
      taint         = { key = local.sender_key, value = "true", effect = "NoSchedule" }
    } } : {})
    # dns_zone: the zone and each tenant's domain; the cluster's Terraform writes a tenant's record once its
    # load balancer has an address (tenant_addresses), which is only after the tenant is installed.
    dns = var.dns_zone == "" ? null : { zone = var.dns_zone, domains = { for name, t in local.tenants : name => try(t.settings.domain, "") } }
  }, var.cloud == "gcp" ? { project = var.project } : {}, var.cloud == "azure" ? { zone = var.azure_zone, resource_group = var.azure_resource_group, snapshot_resource_group = var.azure_snapshot_resource_group } : {})
}

# The stores' volumes keep their data when a claim is deleted (Retain); the query cache is disposable. On a
# cluster Lite made it makes both, a pair a size in use, from the cluster's CSI driver; on one of your own they
# are yours.
resource "kubernetes_storage_class_v1" "retain" {
  for_each = local.disk_parameters
  metadata {
    name   = "lite-retain-${each.key}"
    labels = { "langsmith-lite/cluster" = var.name, "langsmith-lite/size" = each.key }
  }
  storage_provisioner    = local.csi_provisioner
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters             = each.value
}

resource "kubernetes_storage_class_v1" "scratch" {
  for_each = local.disk_parameters
  metadata {
    name   = "lite-scratch-${each.key}"
    labels = { "langsmith-lite/cluster" = var.name, "langsmith-lite/size" = each.key }
  }
  storage_provisioner    = local.csi_provisioner
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters             = each.value
}


# On a cluster of your own a dedicated tenant's node is yours, named in its node: Lite labels and taints it,
# each under a field manager of its own, as the bare-metal module does with its SmithDB nodes (force: the
# kubelet owns a Node's labels and taints).
locals {
  # A tenant without its node is refused below, with the reason, rather than here.
  named_nodes = local.provider_made ? {} : { for name, t in local.dedicated : name => t if t.node != null }
}

resource "kubernetes_labels" "tenant_node" {
  for_each    = local.named_nodes
  api_version = "v1"
  kind        = "Node"
  metadata { name = each.value.node }
  labels        = { (local.tenant_key) = each.key }
  field_manager = "langsmith-lite-${each.key}"
  force         = true
}

resource "kubernetes_node_taint" "tenant_node" {
  for_each = local.named_nodes
  metadata { name = each.value.node }
  taint {
    key    = local.tenant_key
    value  = each.key
    effect = "NoSchedule"
  }
  field_manager = "langsmith-lite-${each.key}"
  force         = true
}

module "tenant" {
  source   = "./tenant"
  for_each = local.tenants

  settings = each.value.settings
  platform = {
    storage_class         = local.makes_classes ? "lite-retain-${each.value.size}" : var.storage_class
    scratch_storage_class = local.makes_classes ? "lite-scratch-${each.value.size}" : var.scratch_storage_class
    min_volume_gi         = local.min_volume_gi[each.value.size]
    deny_metadata         = true
    ingress               = local.tenant_ingress[each.key]
    # A dedicated node is the size's machine: its pods are fitted to it. On shared nodes the scheduler
    # places them.
    fit                   = each.value.nodes == "dedicated"
    placement             = try(local.placement[each.key], null)
    observability_default = false
    flush_ms              = try(local.disk_spec.flush_ms, null)
  }
  resolved          = var.resolved
  license_key       = var.langsmith_license_key
  store_credentials = try(var.store_credentials[each.key], {})
  datastores        = "${path.module}/../../baremetal/charts/datastores"
  objects           = "${path.module}/charts/objects"
  ingress = !local.own_ingress ? null : {
    chart         = { repo = local.pins.charts.traefik.repo, chart = local.pins.charts.traefik.chart, version = try(var.resolved.charts.traefik, local.pins.charts.traefik.version) }
    acme_email    = var.acme_email
    storage_class = local.makes_classes ? "lite-ingress" : var.storage_class
  }

  depends_on = [kubernetes_storage_class_v1.retain, kubernetes_storage_class_v1.scratch, kubernetes_labels.tenant_node, kubernetes_node_taint.tenant_node, kubernetes_storage_class_v1.ingress]
}

data "kubernetes_resources" "legacy_tenant_namespace" {
  api_version    = "v1"
  kind           = "Namespace"
  field_selector = "metadata.name=lite-tenants"
}

locals {
  unknown_tenant_settings = flatten([for name, t in var.tenants : [
    for key in sort(tolist(setsubtract(keys(t), concat(tolist(module.tenant[name].setting_keys), ["nodes", "node"])))) : "${name}.${key}"
  ]])
}

# The plan fails here, before anything is made, on a tenant this cluster cannot run.
resource "terraform_data" "tenants" {
  input = keys(local.tenants)

  lifecycle {
    precondition {
      condition     = length(data.kubernetes_resources.legacy_tenant_namespace.objects) == 0
      error_message = "The legacy lite-tenants namespace exists. The new release layout cannot be applied in place: do not uninstall the old Helm releases, which own tenant namespaces and Secrets. See OPERATE.md for the upgrade limitation."
    }
    precondition {
      condition     = alltrue([for t in module.tenant : t.lite.namespaces.langsmith != "lite-tenants"])
      error_message = "lite-tenants is reserved for detecting releases from the previous cluster layout. Choose a different tenant namespace."
    }
    # A namespace each tenant could make is no other tenant's: a tenant's policies admit its own namespaces by
    # name, so a second tenant holding one of those names would be let in.
    precondition {
      condition     = length(flatten([for t in module.tenant : values(t.lite.namespaces)])) == length(distinct(flatten([for t in module.tenant : values(t.lite.namespaces)])))
      error_message = "Two tenants' namespaces collide: each tenant takes <namespace>, -data, -observe, -tunnel and -ingress. Give each tenant a namespace no other tenant's starts with."
    }
    # A key naming no tenant, a typo, was dropped without a word.
    precondition {
      condition     = length(setsubtract(nonsensitive(keys(var.store_credentials)), keys(local.tenants))) == 0
      error_message = "STORE_CREDENTIALS names tenants this cluster does not have: ${join(", ", sort(tolist(setsubtract(nonsensitive(keys(var.store_credentials)), keys(local.tenants)))))}. Its keys are tenant names, as in tenants."
    }
    precondition {
      condition     = alltrue([for t in module.tenant : length(t.missing_credentials) == 0])
      error_message = "A tenant names a store of its own without its credentials: ${join(", ", flatten([for name, t in module.tenant : [for c in t.missing_credentials : "${name}.${c}"]]))}. Put them in cluster/.secrets.env as STORE_CREDENTIALS={\"<tenant>\": {...}} (OPERATE.md, Stores of your own)."
    }
    # As a box refuses them (box/bundle.tf): a misspelled pod name was dropped and the pod kept its sizing.
    precondition {
      condition     = alltrue([for t in module.tenant : length(t.plan.unknown_overrides) == 0])
      error_message = "A tenant's resources names pods Lite does not run: ${join(", ", flatten([for name, t in module.tenant : [for p in t.plan.unknown_overrides : "${name}.${p}"]]))}. The plan output's pods lists the names."
    }
    # The sender's pool is named sender beside the tenants' pools, so no tenant may take the name.
    precondition {
      condition     = !contains(keys(local.tenants), "sender")
      error_message = "sender is the load test's pool (sender = true): give the tenant another name."
    }
    precondition {
      condition     = length(local.unknown_tenant_settings) == 0
      error_message = "Unknown tenant settings: ${join(", ", local.unknown_tenant_settings)}. See install/variables.tf for the supported settings."
    }
    precondition {
      condition     = alltrue([for t in values(local.tenants) : contains(["dedicated", "shared"], t.nodes)])
      error_message = "each tenant's nodes must be dedicated or shared."
    }
    precondition {
      condition     = alltrue([for t in values(local.tenants) : t.settings.access == "dns" && try(t.settings.domain, "") != ""])
      error_message = "every tenant is reached on its own domain through its ingress: access = dns (the default here) and domain set."
    }
    precondition {
      condition     = local.provider_made || alltrue([for t in values(local.dedicated) : t.node != null])
      error_message = "on a cluster of your own a dedicated tenant names its node: node = \"<node name>\"."
    }
    precondition {
      condition     = var.existing_cloud == "" || !local.provider_made
      error_message = "existing_cloud is for a cluster of your own (cloud = existing); on aws, azure and gcp the cluster's cloud is known."
    }
    precondition {
      condition     = local.makes_classes || (var.storage_class != "" && var.scratch_storage_class != "")
      error_message = "on a cluster of your own set storage_class (one that keeps a volume when its claim is deleted) and scratch_storage_class."
    }
    precondition {
      condition     = var.cloud != "gcp" || (var.project == null ? false : var.project != "")
      error_message = "cloud = gcp needs project: the Google Cloud project the cluster is made in."
    }
    precondition {
      condition     = !local.provider_made || length(var.admin_cidrs) > 0
      error_message = "cloud = ${var.cloud} needs admin_cidrs: who may reach the cluster's API server."
    }
    precondition {
      condition     = !local.own_ingress || can(regex("^[^@\\s]+@[^@\\s]+$", var.acme_email))
      error_message = "acme_email is needed: the address Let's Encrypt registers each tenant's certificate to."
    }
    precondition {
      condition     = local.own_ingress || (var.cloud == "existing" && var.ingress_namespace != "")
      error_message = "ingress_class is for a cluster of your own (cloud = existing), with ingress_namespace, where its controller runs: on a cluster Lite makes, each tenant has its own."
    }
    precondition {
      condition     = var.langsmith_license_key != ""
      error_message = "No license key: make up asks for it, or set TF_VAR_langsmith_license_key."
    }
    precondition {
      condition     = var.resolved != null
      error_message = "The chart versions are not resolved: plan with make plan, not terraform directly."
    }
    # A tenant runs no Prometheus, Grafana or Mission Control of its own: they would collide with the other
    # tenants' on their cluster-wide roles. Lite provides no shared stack; the cluster's own monitoring
    # scrapes each tenant's pods (OPERATE.md, A cluster).
    precondition {
      condition     = alltrue([for t in module.tenant : t.plan.releases == ["datastores", "langsmith"]])
      error_message = "observability and mission_control are the cluster's, not a tenant's: leave them unset in every tenant."
    }
    precondition {
      condition     = length(local.shared_too_big) == 0
      error_message = "A shared tenant's pod is larger than one shared node: ${join("; ", local.shared_too_big)}. Choose a larger shared_instance_type, or a smaller request."
    }
    precondition {
      condition     = length(flatten([for t in module.tenant : t.plan.fit_problems])) == 0
      error_message = "A dedicated tenant does not fit its node: ${join("; ", flatten([for n, t in module.tenant : [for p in t.plan.fit_problems : "${n}: ${p}"]]))}."
    }
  }
}

#------------------------------------------------------------------------------
# The sender (sender = true): make soak and the experiments run the load test in a pod on the sender's own
# node (on a cluster of your own, any node), under a ServiceAccount whose Roles reach each tenant's two
# namespaces and nothing else: what the load test reads while it runs (pods, their logs, the services'
# metrics, Redis and Postgres through exec), and ingest-queue's replicas for a stall. The load itself goes
# to the tenant's own domain, through its ingress, as its users' traffic does.
#------------------------------------------------------------------------------

locals {
  sender_namespace = "lite-sender"
  sender_scopes = !var.sender ? {} : merge([for name, t in module.tenant : {
    for ns in [t.lite.namespaces.langsmith, t.lite.namespaces.data] : ns => name
  }]...)
}

resource "kubernetes_namespace_v1" "sender" {
  count = var.sender ? 1 : 0
  metadata {
    name   = local.sender_namespace
    labels = { "pod-security.kubernetes.io/enforce" = "restricted", (local.sender_key) = "true" }
  }
}

# A ServiceAccount a tenant, each bound in its own tenant's namespaces alone: one for every tenant let a run
# for one tenant exec into another's stores.
resource "kubernetes_service_account_v1" "sender" {
  for_each = var.sender ? toset(keys(module.tenant)) : toset([])
  metadata {
    name      = "lite-sender-${each.key}"
    namespace = kubernetes_namespace_v1.sender[0].metadata[0].name
  }
}

resource "kubernetes_role_v1" "sender" {
  for_each = local.sender_scopes
  metadata {
    name      = "lite-sender"
    namespace = each.key
  }
  rule {
    api_groups = [""]
    resources  = ["pods", "services", "events"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/log", "services/proxy", "pods/proxy"]
    verbs      = ["get"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create", "get"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments", "statefulsets"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = ["autoscaling"]
    resources  = ["horizontalpodautoscalers"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = ["metrics.k8s.io"]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments/scale"]
    resource_names = ["langsmith-ingest-queue"]
    verbs          = ["get", "patch", "update"]
  }
}

resource "kubernetes_role_binding_v1" "sender" {
  for_each = local.sender_scopes
  metadata {
    name      = "lite-sender"
    namespace = each.key
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.sender[each.key].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.sender[each.value].metadata[0].name
    namespace = local.sender_namespace
  }
}

# The sender's pod is kept from the node's metadata address, as every tenant's pods are (install/releases.tf).
resource "kubernetes_network_policy_v1" "sender" {
  count = var.sender ? 1 : 0
  metadata {
    name      = "langsmith-lite-no-metadata"
    namespace = kubernetes_namespace_v1.sender[0].metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        namespace_selector {}
      }
    }
    egress {
      to {
        ip_block {
          cidr   = "0.0.0.0/0"
          except = ["169.254.169.254/32", "168.63.129.16/32"]
        }
      }
    }
  }
}
