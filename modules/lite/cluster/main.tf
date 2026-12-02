#------------------------------------------------------------------------------
# A cluster: many Lites (install/), each a tenant, on one Kubernetes cluster. This root says what cluster it
# needs (cluster_request: a node pool for each tenant on nodes of its own), makes what every tenant shares (the
# storage classes, one ingress), and installs each tenant (tenant/) with Helm. On aws, azure and gcp the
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
    # A tenant is reached on its own domain through the cluster's ingress: dns unless said otherwise.
    settings = merge({ access = "dns" }, { for k, v in t : k => v if !contains(["nodes", "node"], k) }, { name = name })
  } }
  dedicated = { for name, t in local.tenants : name => t if t.nodes == "dedicated" }
  shared    = { for name, t in local.tenants : name => t if t.nodes == "shared" }

  # A dedicated tenant's nodes carry its name as a label and a taint: its pods select and tolerate them, and
  # no other tenant's pod can land there.
  tenant_key = "langsmith-lite/tenant"
  placement = { for name, t in local.dedicated : name => {
    node_selector = { (local.tenant_key) = name }
    tolerations   = [{ key = local.tenant_key, operator = "Equal", value = name, effect = "NoSchedule" }]
  } }

  provider_made = var.cloud != "existing"
  region        = var.region != null ? var.region : lookup({ aws = "us-east-1", azure = "eastus", gcp = "us-central1" }, var.cloud, null)

  # Each cloud's disk for the stores' volumes and the query cache: SSD-backed, as the box's, and XFS, as
  # RustFS asks: on ext4 a box's object writes queued behind one journal commit at a time
  # (box/machine/install.sh). ponytail: gp3 on EKS, where the box has io2; a class can set IOPS only by a
  # volume's size, and a tenant's need follows its rate. The upgrade path is a class a tenant, its IOPS
  # from its rating, once a cluster has been measured under load.
  disk_parameters = { for cloud, p in {
    aws   = { type = "gp3", encrypted = "true" }
    azure = { skuName = "Premium_LRS" }
    gcp   = { type = "pd-balanced" }
  } : cloud => merge(p, { "csi.storage.k8s.io/fstype" = "xfs" }) }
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
    system_pool = {
      instance_type = coalesce(var.system_instance_type, { aws = "m7i.xlarge", azure = "Standard_D4s_v5", gcp = "n2-standard-4" }[var.cloud])
      min           = 2
      max           = 3
    }
    shared_pool = {
      instance_type = coalesce(var.shared_instance_type, local.sizes.sizes.l[var.cloud])
      nodes         = local.shared_nodes
      min           = local.shared_nodes
      max           = length(local.shared) > 0 ? local.shared_nodes + 1 : 0
    }
    tenant_pools = { for name, t in local.dedicated : name => {
      instance_type = local.sizes.sizes[t.size][var.cloud]
      labels        = { (local.tenant_key) = name }
      taint         = { key = local.tenant_key, value = name, effect = "NoSchedule" }
    } }
  }, var.cloud == "gcp" ? { project = var.project } : {})
}

# The stores' volumes keep their data when a claim is deleted (Retain); the query cache is disposable. On a
# cluster Lite made it makes both from the cluster's CSI driver; on one of your own they are yours.
resource "kubernetes_storage_class_v1" "retain" {
  count = local.provider_made ? 1 : 0
  metadata {
    name   = "lite-retain"
    labels = { "langsmith-lite/cluster" = var.name }
  }
  storage_provisioner    = var.provider_cluster.csi_provisioner
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters             = local.disk_parameters[var.cloud]
}

resource "kubernetes_storage_class_v1" "scratch" {
  count = local.provider_made ? 1 : 0
  metadata {
    name   = "lite-scratch"
    labels = { "langsmith-lite/cluster" = var.name }
  }
  storage_provisioner    = var.provider_cluster.csi_provisioner
  reclaim_policy         = "Delete"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters             = local.disk_parameters[var.cloud]
}

locals {
  storage_class         = local.provider_made ? "lite-retain" : var.storage_class
  scratch_storage_class = local.provider_made ? "lite-scratch" : var.scratch_storage_class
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
    storage_class         = local.storage_class
    scratch_storage_class = local.scratch_storage_class
    ingress = {
      enabled     = true
      class       = local.ingress_class
      annotations = local.tenant_ingress_annotations
      namespaces  = [local.ingress_namespace]
    }
    # A dedicated node is the size's machine: its pods are fitted to it. On shared nodes the scheduler
    # places them.
    fit                   = each.value.nodes == "dedicated"
    placement             = try(local.placement[each.key], null)
    observability_default = false
  }
  resolved    = var.resolved
  license_key = var.langsmith_license_key
  datastores  = "${path.module}/../../baremetal/charts/datastores"
  objects     = "${path.module}/charts/objects"

  depends_on = [kubernetes_storage_class_v1.retain, kubernetes_storage_class_v1.scratch, kubernetes_labels.tenant_node, kubernetes_node_taint.tenant_node, helm_release.ingress]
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
      error_message = "every tenant is reached on its own domain through the cluster's ingress: access = dns (the default here) and domain set."
    }
    precondition {
      condition     = local.provider_made || alltrue([for t in values(local.dedicated) : t.node != null])
      error_message = "on a cluster of your own a dedicated tenant names its node: node = \"<node name>\"."
    }
    precondition {
      condition     = local.provider_made || (var.storage_class != "" && var.scratch_storage_class != "")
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
      condition     = can(regex("^[^@\\s]+@[^@\\s]+$", var.acme_email))
      error_message = "acme_email is needed: the address Let's Encrypt registers every tenant's certificate to."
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
