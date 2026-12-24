# ══════════════════════════════════════════════════════════════════════════════
# Module: aks
# Purpose: Azure Kubernetes Service cluster for running LangSmith workloads.
#
# Key design decisions:
#   • Azure CNI network plugin, in one of two IPAM modes. Overlay (Microsoft's
#     recommendation) gives pods addresses from a private pod_cidr and keeps
#     the subnet for nodes; node-subnet mode gives pods VNet addresses and
#     needs a subnet sized for nodes x pods. Either way pods reach
#     PostgreSQL/Redis over the VNet (overlay traffic leaves the node SNATed).
#   • Data plane: Cilium (eBPF, Microsoft's recommendation, needs overlay) or
#     Azure Network Policy Manager, whose Linux support ends 2028-09-30.
#   • OIDC issuer + Workload Identity: allows Kubernetes service accounts to
#     federate with Azure AD and assume Managed Identities — used by LangSmith
#     pods to authenticate to Azure Blob Storage without static keys.
#   • Control-plane Managed Identity: system-assigned by default, or a
#     user-assigned identity the caller pre-grants, for pulling images,
#     accessing the node resource group, and VMSS operations.
#   • Optional private API server and Entra-only access (Azure RBAC, local
#     accounts disabled); providers then authenticate through kubelogin.
#   • Default node pool: Standard_D8s_v5 (8 vCPU, 32 GB RAM) — Dsv5 family,
#     the production baseline (matches the root module default). Dsv3
#     (D8s_v3 / D16s_v3) is the documented fallback when Dsv5 quota is short.
#   • Additional "large" pool: Standard_D16s_v5 (16 vCPU, 64 GB) for ClickHouse
#     and other stateful/memory-intensive workloads.
#   • Ingress controller (Envoy Gateway by default): deployed via Helm,
#     exposes a single Azure Load Balancer IP that routes to all LangSmith
#     services by path/host.
# ══════════════════════════════════════════════════════════════════════════════

locals {
  # ── Internal ingress load balancer ─────────────────────────────────────────
  # Microsoft, "Create an internal load balancer in AKS" (updated 2026-07-31):
  # azure-load-balancer-internal makes the Service's load balancer private,
  # azure-load-balancer-internal-subnet names a subnet of the cluster's VNet
  # by name, and azure-load-balancer-ipv4 pins the address. Every controller
  # the module installs gets the same set, so one map serves them all.
  ingress_internal = var.ingress_load_balancer == "internal"
  ingress_internal_annotations = local.ingress_internal ? merge(
    { "service.beta.kubernetes.io/azure-load-balancer-internal" = "true" },
    var.ingress_load_balancer_subnet_id != "" ? {
      "service.beta.kubernetes.io/azure-load-balancer-internal-subnet" = element(split("/", var.ingress_load_balancer_subnet_id), length(split("/", var.ingress_load_balancer_subnet_id)) - 1)
    } : {},
    var.ingress_load_balancer_ip != "" ? {
      "service.beta.kubernetes.io/azure-load-balancer-ipv4" = var.ingress_load_balancer_ip
    } : {},
  ) : {}

  # A subnet other than the node subnet needs subnets/join/action and
  # subnets/read for the cluster identity (same page, "Use an internal load
  # balancer with private networks"). The root decides from known inputs, so
  # the grant's count is known at plan even when the node subnet is carved.
  ingress_lb_other_subnet = var.ingress_load_balancer_needs_subnet_grant

  # The node subnet needs the same two actions. A system-assigned identity this
  # module creates holds nothing there: AKS gives it Contributor on the node
  # resource group alone. The az CLI adds the subnet grant when it creates a
  # cluster in the caller's VNet; an ARM or Terraform create leaves it to the
  # caller, after the cluster exists (Microsoft, "Managed identities in AKS",
  # updated 2026-10-20; "AKS service permissions reference", updated
  # 2026-04-19). Without it the frontend's subnets/read is refused and the
  # Service stays <pending>. A user-assigned identity holds Network Contributor
  # on the node subnet already, from control_plane_network_contributor or the
  # network owner, and an attached cluster's identity was granted by whoever
  # created it.
  ingress_lb_node_subnet  = local.ingress_internal && !local.ingress_lb_other_subnet && var.create_cluster && var.control_plane_identity == "system"
  ingress_lb_subnet_grant = local.ingress_lb_other_subnet || local.ingress_lb_node_subnet
  ingress_lb_grant_scope  = local.ingress_lb_other_subnet ? var.ingress_load_balancer_subnet_id : var.subnet_id

  # With an internal load balancer, the add-on's internal gateway serves
  # LangSmith and the public one is off, so nothing answers from outside.
  istio_addon_external_gateway = var.istio_external_gateway_enabled && !local.ingress_internal
  istio_addon_internal_gateway = var.istio_internal_gateway_enabled || local.ingress_internal

  # A user-assigned control-plane identity leaves identity[0].principal_id
  # empty on the cluster, so the grant goes to that identity's principal. An
  # attached cluster's is read from the identity it names.
  cluster_identity_principal_id = local.control_plane_user ? local.control_plane_principal_id : (
    var.create_cluster ? try(azurerm_kubernetes_cluster.main[0].identity[0].principal_id, null) : (
      length(data.azurerm_user_assigned_identity.existing_control_plane) > 0
      ? data.azurerm_user_assigned_identity.existing_control_plane[0].principal_id
      : try(data.azurerm_kubernetes_cluster.existing[0].identity[0].principal_id, null)
    )
  )
}

# An attached cluster with a user-assigned control-plane identity, read for the
# principal the load-balancer subnet grant goes to. The ID comes from Azure, so
# the name and group are positions 8 and 4.
data "azurerm_user_assigned_identity" "existing_control_plane" {
  count               = !var.create_cluster && local.ingress_lb_other_subnet && try(data.azurerm_kubernetes_cluster.existing[0].identity[0].type, "") == "UserAssigned" ? 1 : 0
  name                = split("/", data.azurerm_kubernetes_cluster.existing[0].identity[0].identity_ids[0])[8]
  resource_group_name = split("/", data.azurerm_kubernetes_cluster.existing[0].identity[0].identity_ids[0])[4]
}

locals {
  # azurerm reports an unzoned default node pool as null, not [], so the drift
  # check below has to normalize before toset() and sort() ever see it. one()
  # also folds away the count, returning null when create_cluster = false.
  live_node_pool_zones = (
    one(azurerm_kubernetes_cluster.main[*].default_node_pool[0].zones) == null
    ? toset([])
    : toset(one(azurerm_kubernetes_cluster.main[*].default_node_pool[0].zones))
  )

  # Each additional pool's zones: its own when it sets them, availability_zones
  # otherwise, as the default pool takes availability_zones. An empty list here
  # becomes null on the resource, a regional pool, so a cluster built under the
  # [] default plans no change.
  node_pool_zones = {
    for name, pool in var.additional_node_pools :
    name => pool.zones != null ? pool.zones : var.availability_zones
  }

  # Live zones of each additional pool, with null (a regional pool) normalized
  # to an empty set as live_node_pool_zones does for the default pool. Keyed by
  # the pool resources that exist, so an attached cluster whose pools this
  # module does not manage has nothing here.
  live_additional_node_pool_zones = {
    for name, pool in azurerm_kubernetes_cluster_node_pool.node_pool :
    name => pool.zones == null ? toset([]) : toset(pool.zones)
  }

  # Additional pools whose live zones differ from the zones requested for them.
  # A pool with no requested zones is exempt, as the default pool is under an
  # empty availability_zones: [] asks Azure to place it, so whatever zones it
  # reports are not drift from a request nobody made.
  additional_node_pool_zone_drift = [
    for name in sort(keys(local.live_additional_node_pool_zones)) : name
    if length(local.node_pool_zones[name]) > 0 && local.live_additional_node_pool_zones[name] != toset(local.node_pool_zones[name])
  ]

  service_accounts_for_workload_identity = [
    "${var.langsmith_release_name}-backend",
    "${var.langsmith_release_name}-platform-backend",
    "${var.langsmith_release_name}-queue",
    "${var.langsmith_release_name}-ingest-queue",
    "${var.langsmith_release_name}-host-backend",
    "${var.langsmith_release_name}-listener",
    "${var.langsmith_release_name}-fleet-tool-server",
    "${var.langsmith_release_name}-fleet-trigger-server",
    # LLM Gateway (chart agentGateway) and its optional Presidio PII analyzer. Both
    # carry langsmith.commonEnv, so both get the blob identity. Federated whether or
    # not enable_llm_gateway is set: a credential for an absent service account is
    # inert, and keeping the list fixed means turning the gateway on needs no apply.
    "${var.langsmith_release_name}-agent-gateway",
    "${var.langsmith_release_name}-presidio-analyzer",
  ]

  # AGIC add-on identity — extracted from the cluster resource after apply.
  # Azure creates this identity automatically in the MC_ node resource group.
  # The identity needs 3 role assignments (see below).
  # var.create_cluster is checked first so that with create_cluster = false the
  # count = 0 resource is never indexed here — otherwise an "Invalid index" error
  # would fire alongside (and obscure) the data source's precondition message.
  agic_addon_principal_id = var.create_cluster && var.ingress_controller == "agic" ? try(
    azurerm_kubernetes_cluster.main[0].ingress_application_gateway[0].ingress_application_gateway_identity[0].object_id,
    null
  ) : null

  # Derive VNet resource ID from the AGIC subnet ID by stripping the /subnets/... suffix.
  # e.g. /subscriptions/.../virtualNetworks/langsmith-vnet-dz/subnets/langsmith-vnet-dz-subnet-agic
  #   →  /subscriptions/.../virtualNetworks/langsmith-vnet-dz
  agic_vnet_id = var.ingress_controller == "agic" && var.agic_subnet_id != "" ? (
    join("/subnets/", slice(split("/subnets/", var.agic_subnet_id), 0, 1))
  ) : ""

  # Whether this module builds the AGIC stack (gateway, public IP, add-on identity
  # role grants) or only consumes one that already exists. Enabling the add-on is an
  # argument on the cluster resource, so on an attached cluster Terraform cannot turn
  # it on and the customer enables it themselves against their own gateway. That makes
  # the gateway and its RBAC grants theirs too: re-creating the grants here would
  # collide with the ones az aks enable-addons already made (RoleAssignmentExists),
  # and the gateway is not ours to manage. The postcondition below is what catches an
  # attached cluster that never had the add-on turned on.
  agic_managed = var.ingress_controller == "agic" && var.create_cluster

  # Unified accessors so the rest of this module doesn't care whether the cluster
  # was created here or already existed — resolves to the resource when
  # create_cluster = true, or the read-only data source when false.
  cluster_id              = var.create_cluster ? azurerm_kubernetes_cluster.main[0].id : data.azurerm_kubernetes_cluster.existing[0].id
  cluster_name_actual     = var.create_cluster ? azurerm_kubernetes_cluster.main[0].name : data.azurerm_kubernetes_cluster.existing[0].name
  cluster_oidc_issuer_url = var.create_cluster ? azurerm_kubernetes_cluster.main[0].oidc_issuer_url : data.azurerm_kubernetes_cluster.existing[0].oidc_issuer_url
  cluster_kube_config     = var.create_cluster ? azurerm_kubernetes_cluster.main[0].kube_config : data.azurerm_kubernetes_cluster.existing[0].kube_config
  cluster_kube_config_raw = var.create_cluster ? azurerm_kubernetes_cluster.main[0].kube_config_raw : data.azurerm_kubernetes_cluster.existing[0].kube_config_raw

  # A private cluster with no private DNS zone ("None") is reached through its
  # public FQDN, whose A record points at the private IP: the credentials Azure
  # returns name the private FQDN, which no zone resolves. Terraform's providers
  # use the public FQDN instead, and the scripts pass --public-fqdn to
  # az aks get-credentials (output api_server_public_fqdn). The zone comes from
  # the settings for a cluster created here, and from Azure for an attached one,
  # since the settings are ignored when attaching.
  api_server_public_fqdn = var.create_cluster ? var.private_cluster_enabled && var.private_dns_zone_id == "None" : lower(try(data.azapi_resource.existing_security_profile[0].output.properties.apiServerAccessProfile.privateDNSZone, "")) == "none"
  cluster_fqdn           = var.create_cluster ? azurerm_kubernetes_cluster.main[0].fqdn : data.azurerm_kubernetes_cluster.existing[0].fqdn
  # fqdn is empty until the public FQDN is on: on the plan that turns it on for
  # a cluster already deployed with None, the providers keep the kubeconfig's
  # host, and switch on the next plan.
  cluster_host = local.api_server_public_fqdn && local.cluster_fqdn != "" ? "https://${local.cluster_fqdn}:443" : local.cluster_kube_config[0].host

  # On a cluster with Entra ID integration, azurerm returns kube_config with an
  # empty client certificate and key (flattenKubernetesClusterDataSourceKubeConfigAAD),
  # whether or not local accounts are disabled, so certificate sign-in cannot work
  # there. Such clusters are signed in to through Entra ID with kubelogin, reusing
  # the caller's az session; the server ID is the AKS-managed Entra server
  # application, the same in every Azure cloud (kubelogin docs/book concepts/aks.md).
  # A cluster still on the legacy, customer-registered server app needs that
  # app's ID instead, which this module does not take.
  # On the create path the live cluster wins over the planned block, so a plan
  # that turns Entra on for an existing cluster still refreshes with the
  # certificate the cluster accepts today.
  cluster_entra_profile = var.create_cluster ? azurerm_kubernetes_cluster.main[0].azure_active_directory_role_based_access_control : data.azurerm_kubernetes_cluster.existing[0].azure_active_directory_role_based_access_control
  cluster_entra         = var.create_cluster && local.live_cluster != null ? try(local.live_cluster.entra, null) == true : try(length(local.cluster_entra_profile) > 0, false)
  kube_auth             = var.kube_auth == "auto" ? (local.cluster_entra ? "entra" : "certificate") : var.kube_auth

  # var.location for a cluster created here, so the location check below is
  # trivially satisfied and only has something to say under create_cluster = false.
  cluster_location = var.create_cluster ? var.location : data.azurerm_kubernetes_cluster.existing[0].location
}

# Read-only lookup of a pre-existing AKS cluster (BYOC). Never creates, modifies,
# or deletes the customer's cluster — Terraform only reads its attributes so the
# Managed Identities/federated credentials/node pools below can attach to it.
data "azurerm_kubernetes_cluster" "existing" {
  count               = var.create_cluster ? 0 : 1
  name                = var.cluster_name
  resource_group_name = var.existing_cluster_resource_group_name

  lifecycle {
    precondition {
      # Without this the lookup falls back to the derived "langsmith-aks<id>"
      # name and Azure reports a missing cluster, which reads like a permissions
      # or region problem rather than an unset variable.
      condition     = var.cluster_name != ""
      error_message = "create_cluster = false requires existing_cluster_name to be set to the name of the AKS cluster to attach to."
    }

    precondition {
      # Not derived from resource_group_name. That is the resource group this
      # module creates for Key Vault and Storage, which is not where a cluster
      # the customer's platform team owns lives, so guessing it produces a
      # "cluster not found" naming a resource group the operator never mentioned.
      condition     = var.existing_cluster_resource_group_name != ""
      error_message = "create_cluster = false requires existing_cluster_resource_group_name to be set to the resource group holding cluster '${var.cluster_name}'. Find it with: az aks list --query \"[?name=='${var.cluster_name}'].resourceGroup\" -o tsv"
    }

    precondition {
      # 'istio-addon' (Azure Service Mesh) is configured through service_mesh_profile,
      # an argument on the azurerm_kubernetes_cluster *resource* block. With
      # create_cluster = false that resource doesn't exist in this module's state, so
      # the mesh would silently never get configured rather than erroring. 'agic' is
      # no longer rejected here: it needs the same resource-only argument to be turned
      # on, but unlike the mesh it is usable on an attached cluster when the customer
      # has already enabled the add-on, which the postcondition below checks for.
      condition     = var.ingress_controller != "istio-addon"
      error_message = "ingress_controller = 'istio-addon' requires create_cluster = true — Azure Service Mesh is configured through service_mesh_profile on a Terraform-owned cluster resource, and this module cannot enable it on a cluster it only reads. Use 'istio' for the self-managed Helm install, or 'agic' or 'envoy-gateway'."
    }

    precondition {
      # A subnet Terraform is about to carve can never be one the cluster's nodes
      # already run in, so the postcondition below could never pass. Catching the
      # combination here names the real problem; left to the postcondition it
      # reads as a subnet mismatch instead of an impossible configuration.
      condition     = !var.create_vnet
      error_message = "create_cluster = false requires create_vnet = false. An attached cluster's nodes already run in an existing subnet, and Terraform cannot carve a new one they belong to. Set create_vnet = false and supply vnet_id plus the subnet ids."
    }

    precondition {
      # Under create_cluster = false there is nothing to derive this from, and the
      # postcondition that would catch a blank value compares it against the
      # cluster's agent pools — a comparison that reports a mismatch rather than
      # an unset variable.
      condition     = var.existing_cluster_subnet_id != ""
      error_message = "create_cluster = false requires aks_subnet_id to be set to a subnet cluster '${var.cluster_name}' already runs nodes in. It also drives the Blob and Key Vault firewall allowlists, so it cannot be left for Terraform to derive."
    }

    postcondition {
      # Federated credentials below use the cluster's OIDC issuer URL as their
      # trust anchor. Without the issuer the URL is empty and every credential is
      # created pointing at nothing — pods then fail to authenticate to Blob
      # Storage/Key Vault at runtime, long after a "successful" apply.
      condition     = self.oidc_issuer_enabled
      error_message = "Existing cluster '${var.cluster_name}' does not have the OIDC issuer enabled, which Workload Identity federation requires. Enable both on the cluster first: az aks update --name ${var.cluster_name} --resource-group ${var.existing_cluster_resource_group_name} --enable-oidc-issuer --enable-workload-identity"
    }

    postcondition {
      # The root module feeds this same subnet to the default-deny Blob firewall
      # and the Key Vault network ACLs, so it has to be a subnet the cluster's
      # nodes actually run in. Point it anywhere else and apply succeeds, pods
      # schedule, and every Blob write and Key Vault read 403s at runtime. It's
      # also the only subnet an added node pool can join, since a node pool can
      # only live in its cluster's VNet.
      condition     = contains(compact(self.agent_pool_profile[*].vnet_subnet_id), var.existing_cluster_subnet_id)
      error_message = "aks_subnet_id must be one of the subnets cluster '${var.cluster_name}' already runs nodes in, because it also drives the Blob and Key Vault firewall allowlists. Set aks_subnet_id to one of: [${join(", ", compact(self.agent_pool_profile[*].vnet_subnet_id))}]"
    }

    postcondition {
      # Enabling ingress-appgw is an argument on the cluster resource, so on an
      # attached cluster the add-on has to already be on. Without this the apply
      # succeeds having created no gateway and no IngressClass, and the failure
      # surfaces later as LangSmith Ingress objects that no controller ever picks up.
      # This only proves the add-on exists. It cannot prove the add-on identity holds
      # the three role assignments AGIC needs, because ARM has no way to list
      # assignments by principal from Terraform — an under-permissioned identity still
      # 403s at runtime, so the README documents how to verify the grants.
      condition     = var.ingress_controller != "agic" || length(self.ingress_application_gateway) > 0
      error_message = "ingress_controller = 'agic' on an attached cluster requires the ingress-appgw add-on to already be enabled on cluster '${var.cluster_name}', because Terraform can only enable it on a cluster it creates. Enable it against your Application Gateway first: az aks enable-addons --name ${var.cluster_name} --resource-group ${var.existing_cluster_resource_group_name} --addons ingress-appgw --appgw-id <application-gateway-resource-id>"
    }
  }
}

# Workload Identity has to be enabled on top of the OIDC issuer — they're
# separate AKS flags, so "issuer on, Workload Identity off" is a reachable state
# that passes the check above, applies cleanly, and then leaves pods without a
# projected service account token. The azurerm data source doesn't expose the
# flag, so read the cluster's ARM properties directly. Read-only GET, no writes.
# The same read gives the private DNS zone, which the data source doesn't expose
# either, for local.api_server_public_fqdn.
data "azapi_resource" "existing_security_profile" {
  count       = var.create_cluster ? 0 : 1
  type        = "Microsoft.ContainerService/managedClusters@2024-09-01"
  resource_id = data.azurerm_kubernetes_cluster.existing[0].id
  response_export_values = [
    "properties.securityProfile.workloadIdentity.enabled",
    "properties.apiServerAccessProfile.privateDNSZone",
  ]

  lifecycle {
    postcondition {
      condition     = try(self.output.properties.securityProfile.workloadIdentity.enabled, false)
      error_message = "Existing cluster '${var.cluster_name}' has the OIDC issuer enabled but not Workload Identity, so the federated credentials this module creates would never mint a token. Enable it: az aks update --name ${var.cluster_name} --resource-group ${var.existing_cluster_resource_group_name} --enable-oidc-issuer --enable-workload-identity"
    }
  }
}

# Key Vault, Blob, PostgreSQL, and Redis are all created in var.location, which
# nothing ties to the region the existing cluster runs in. A mismatch works, at
# the cost of cross-region latency and egress on every trace write, so warn
# rather than fail — a deliberate split-region deployment stays possible.
check "existing_cluster_location" {
  assert {
    # Azure accepts both "East US" and "eastus" for the same region.
    condition     = lower(replace(local.cluster_location, " ", "")) == lower(replace(var.location, " ", ""))
    error_message = "Cluster '${var.cluster_name}' runs in ${local.cluster_location} but location is set to ${var.location}. Key Vault, Blob, PostgreSQL, and Redis will be created in ${var.location}, so pod traffic to them crosses regions."
  }
}

# Helm provider uses the AKS cluster credentials to deploy charts
# (the ingress controller, and later cert-manager/KEDA via k8s-bootstrap).
# Credentials come from the AKS cluster (created here or pre-existing) —
# no external kubeconfig needed. On an Entra cluster the client certificate is
# empty, so the provider runs kubelogin for a token as the az CLI identity
# instead. The server ID is the AKS Entra server application, the same in
# every cloud.
provider "helm" {
  kubernetes {
    host                   = local.cluster_host
    client_certificate     = local.kube_auth == "entra" ? null : base64decode(local.cluster_kube_config[0].client_certificate)
    client_key             = local.kube_auth == "entra" ? null : base64decode(local.cluster_kube_config[0].client_key)
    cluster_ca_certificate = base64decode(local.cluster_kube_config[0].cluster_ca_certificate)

    dynamic "exec" {
      for_each = local.kube_auth == "entra" ? [1] : []
      content {
        api_version = "client.authentication.k8s.io/v1beta1"
        command     = "kubelogin"
        args        = ["get-token", "--login", "azurecli", "--server-id", "6dae42f8-4368-4678-94ff-3960e28e3630"]
      }
    }
  }
}

# The AKS cluster — the Kubernetes control plane + node pools.
# All LangSmith application pods, supporting tools (cert-manager, KEDA),
# and the ingress controller run here.
# count = 0 when attaching to a pre-existing cluster (create_cluster = false);
# see data.azurerm_kubernetes_cluster.existing above for that path.
# Reads the network profile the cluster runs today, so the root module can
# refuse a tfvars edit that Azure would apply as a one-way migration, or that
# the provider would apply by replacing the cluster. It is a list at
# subscription scope rather than a GET by ID because a GET on a cluster that
# does not exist yet fails the plan, while a list that finds nothing is the
# "no cluster yet" answer a first apply needs. Its inputs are variables only,
# so the read happens during plan and never defers to apply, where the cluster
# update it exists to stop could already be under way. The query keeps only the
# cluster with this name, so state holds one entry and not every cluster the
# caller can read; the resource group is matched in Terraform below, since a
# name can repeat across groups. The comparison lives in the root module
# (terraform_data.aks_network_mode_guard), where a failing precondition is
# reachable by the test suite. The same read feeds the access guard
# (terraform_data.aks_access_guard), with the control-plane identity it runs
# as, and tells the providers whether the cluster already takes Entra tokens.
# Read-only GET, no writes.
data "azapi_resource_list" "clusters" {
  count     = var.create_cluster ? 1 : 0
  type      = "Microsoft.ContainerService/managedClusters@2024-09-01"
  parent_id = "/subscriptions/${var.subscription_id}"
  response_export_values = {
    clusters = "value[?name=='${var.cluster_name}'].{id: id, name: name, mode: properties.networkProfile.networkPluginMode, dataplane: properties.networkProfile.networkDataplane, policy: properties.networkProfile.networkPolicy, pod_cidr: properties.networkProfile.podCidr, outbound: properties.networkProfile.outboundType, private: properties.apiServerAccessProfile.enablePrivateCluster, private_dns_zone: properties.apiServerAccessProfile.privateDNSZone, entra: properties.aadProfile.managed, identity: identity.type, identity_ids: identity.userAssignedIdentities, disk_encryption_set: properties.diskEncryptionSetID}"
  }
}

locals {
  # The cluster this module manages, if Azure already has it. Azure treats
  # resource group and cluster names case-insensitively, so this does too.
  # try() covers a mocked provider, whose output has no such shape.
  live_cluster = one([
    for c in try(data.azapi_resource_list.clusters[0].output.clusters, []) : c
    if lower(c.name) == lower(var.cluster_name) && lower(split("/", c.id)[4]) == lower(var.resource_group_name)
  ])
}

# ── Control-plane identity ────────────────────────────────────────────────────
# A system-assigned identity exists only once the cluster does, so its grants on
# a supplied VNet can only be made at or after creation. A user-assigned one is
# created, or supplied, and granted first, which is Microsoft's recommendation
# for a cluster in a VNet, route table, or private DNS zone the caller owns.
locals {
  control_plane_user   = var.create_cluster && var.control_plane_identity == "user"
  control_plane_create = local.control_plane_user && var.control_plane_identity_id == ""

  # The identity's ID as the access guard compares it, known at plan for both
  # sources: the created identity's ID is built from its name.
  control_plane_identity_id = !local.control_plane_user ? null : (
    local.control_plane_create
    ? "/subscriptions/${var.subscription_id}/resourceGroups/${var.resource_group_name}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/${var.cluster_name}-control-plane"
    : var.control_plane_identity_id
  )
  control_plane_principal_id = !local.control_plane_user ? null : (
    local.control_plane_create
    ? one(azurerm_user_assigned_identity.control_plane[*].principal_id)
    : one(data.azurerm_user_assigned_identity.control_plane[*].principal_id)
  )

  # AKS registers a private API server in a zone the caller supplies as the
  # control-plane identity; System and None need no grant.
  control_plane_dns_zone = var.private_cluster_enabled && !contains(["", "System", "None"], var.private_dns_zone_id)

  # AKS links a supplied zone to the cluster's VNet unless the zone's owner
  # already has, which takes Network Contributor on the VNet. Terraform cannot
  # tell which, so the grants it makes cover the VNet. Without a zone, Microsoft
  # documents the node subnet as enough.
  control_plane_network_scope = local.control_plane_dns_zone ? var.vnet_id : var.subnet_id

  control_plane_grant = local.control_plane_user && var.control_plane_identity_manage_grants
  control_plane_check = local.control_plane_user && !var.control_plane_identity_manage_grants && var.control_plane_grant_check
}

resource "azurerm_user_assigned_identity" "control_plane" {
  count               = local.control_plane_create ? 1 : 0
  name                = "${var.cluster_name}-control-plane"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# A supplied identity is read for its principal ID, which the grants and the
# check below are keyed on. Its resource ID passed validation, so the name and
# group are positions 8 and 4.
data "azurerm_user_assigned_identity" "control_plane" {
  count               = local.control_plane_user && !local.control_plane_create ? 1 : 0
  name                = split("/", var.control_plane_identity_id)[8]
  resource_group_name = split("/", var.control_plane_identity_id)[4]
}

# principal_type spares a just-created identity the directory lookup Azure
# otherwise makes before the identity has replicated.
resource "azurerm_role_assignment" "control_plane_network_contributor" {
  count                = local.control_plane_grant ? 1 : 0
  scope                = local.control_plane_network_scope
  role_definition_name = "Network Contributor"
  principal_id         = local.control_plane_principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "control_plane_dns_zone_contributor" {
  count                = local.control_plane_grant && local.control_plane_dns_zone ? 1 : 0
  scope                = var.private_dns_zone_id
  role_definition_name = "Private DNS Zone Contributor"
  principal_id         = local.control_plane_principal_id
  principal_type       = "ServicePrincipal"
}

# Reader on the disk encryption set for the cluster identity: the Azure Disk
# CSI driver reads the set before it creates an encrypted data disk, and AKS
# refuses the volume without it. The set is usually in the platform team's
# resource group, where the identity running apply holds nothing, so the grant
# is the module's only on request; otherwise it is made after the apply that
# creates the cluster and before the first persistent volume. The principal
# is the user-assigned identity when the cluster runs as one, else the
# system-assigned identity the cluster reports once it exists.
resource "azurerm_role_assignment" "disk_encryption_set_reader" {
  count                = var.create_cluster && var.disk_encryption_set_reader_grant && var.disk_encryption_set_id != "" ? 1 : 0
  scope                = var.disk_encryption_set_id
  role_definition_name = "Reader"
  principal_id         = local.control_plane_user ? local.control_plane_principal_id : azurerm_kubernetes_cluster.main[0].identity[0].principal_id
  principal_type       = "ServicePrincipal"
}

# The same grant on each further set a StorageClass names (one key per store).
# Unlike the cluster's own set, these are not fixed at creation, so an attached
# cluster takes them too: the grant goes to the identity it reports.
resource "azurerm_role_assignment" "additional_disk_encryption_set_reader" {
  for_each             = var.additional_disk_encryption_set_reader_grant ? var.additional_disk_encryption_set_ids : {}
  scope                = each.value
  role_definition_name = "Reader"
  principal_id         = local.cluster_identity_principal_id
  principal_type       = "ServicePrincipal"

  lifecycle {
    precondition {
      condition     = local.cluster_identity_principal_id != null
      error_message = "The cluster identity's principal ID could not be read, so Reader on the further disk encryption sets cannot be granted. On an attached cluster, check that the cluster reports a managed identity, or leave aks_additional_disk_encryption_set_reader_grant false and have each set's owner grant Reader."
    }
  }
}

# AKS documents up to 60 minutes for a grant to its identity to take effect,
# and a cluster created before then fails on the network it cannot yet join.
# Hold the cluster back once, when the grants are made. 300s covers the common
# case, as time_sleep.agic_identity_propagation below does for the AGIC grants.
resource "time_sleep" "control_plane_grant_propagation" {
  count           = local.control_plane_grant ? 1 : 0
  create_duration = "300s"
  depends_on = [
    azurerm_role_assignment.control_plane_network_contributor,
    azurerm_role_assignment.control_plane_dns_zone_contributor,
  ]
}

# With grants left to the network's owner, the cluster's preconditions check
# that the identity holds a role at each scope. Any role counts: Microsoft's
# minimum for a custom role differs between its pages, so Azure, not this
# check, decides whether the role is enough when the cluster is created.
# Azure lists a principal's assignments at, above, and below the scope it is
# asked about, so each check keeps the ones at or above it. The network check
# stays on the node subnet with a supplied zone: an owner who linked the zone to
# the VNet first leaves AKS nothing to do on the VNet, and the check cannot tell
# a linked zone from one AKS would link. The root requires a supplied identity
# here, so its principal, and the check, resolve at plan. A route table on the
# subnet is checked too: Microsoft lists it among the identity's scopes.
data "azurerm_role_assignments" "control_plane" {
  for_each = local.control_plane_check ? merge(
    { network = var.subnet_id },
    var.subnet_route_table_id != "" ? { route_table = var.subnet_route_table_id } : {},
    local.control_plane_dns_zone ? { dns_zone = var.private_dns_zone_id } : {},
  ) : {}
  scope        = each.value
  principal_id = local.control_plane_principal_id
}

locals {
  control_plane_missing_grants = [
    for g in [
      { key = "network", role = "Network Contributor", scope = var.subnet_id },
      { key = "route_table", role = "Network Contributor", scope = var.subnet_route_table_id },
      { key = "dns_zone", role = "Private DNS Zone Contributor", scope = var.private_dns_zone_id },
    ] : g
    # ?: rather than &&, which evaluates both sides and would index a check
    # that does not exist.
    if contains(keys(data.azurerm_role_assignments.control_plane), g.key) ? !anytrue([
      for a in data.azurerm_role_assignments.control_plane[g.key].role_assignments :
      startswith("${lower(g.scope)}/", "${lower(trimsuffix(a.role_assignment_scope, "/"))}/")
    ]) : false
  ]
}

# Orders the cluster after anything its egress needs that the root module
# creates (a NAT gateway's association with the node subnet). A module-level
# depends_on would also defer this module's plan-time reads to apply, so the
# dependency is carried by this resource alone.
resource "terraform_data" "egress_ready" {
  count = var.create_cluster ? 1 : 0
  input = var.egress_dependencies
}

resource "azurerm_kubernetes_cluster" "main" {
  count               = var.create_cluster ? 1 : 0
  name                = var.cluster_name
  location            = var.location
  resource_group_name = var.resource_group_name
  dns_prefix          = var.cluster_name
  kubernetes_version  = var.kubernetes_version

  # Customer-managed keys for the node OS disks and, by default, every managed
  # disk the Azure Disk CSI driver creates. Creation-time only on AKS.
  disk_encryption_set_id = var.disk_encryption_set_id != "" ? var.disk_encryption_set_id : null
  tags                   = merge(var.tags, { module = "aks" })

  # Free has no SLA. Standard carries the financially backed uptime SLA (99.95%
  # when the control plane spans availability zones) and is where a production
  # cluster starts; Premium adds long-term support. The provider updates the tier
  # in place, so an existing cluster moves tiers without a rebuild.
  sku_tier     = var.sku_tier
  support_plan = var.support_plan

  role_based_access_control_enabled = true

  # OIDC issuer: exposes a discovery document at a well-known URL so Azure AD
  # can verify tokens issued by this cluster. Required for Workload Identity.
  oidc_issuer_enabled = true

  # Workload Identity: enables the mutating webhook that injects the OIDC
  # token into pods annotated with azure.workload.identity/use: "true".
  workload_identity_enabled = true

  # Default system node pool — runs kube-system, cert-manager, KEDA, ingress,
  # and LangSmith services that don't require extra resources.
  default_node_pool {
    name = "default"

    # Node pools carry their own tags, separate from the cluster's, and AKS
    # applies them to the pool's scale set and its VMs.
    tags = merge(var.tags, { module = "aks", pool = "default" })

    # Default Standard_D8s_v5: 8 vCPU, 32 GB RAM — Dsv5 family, the production baseline.
    # LangSmith backend requests 100m CPU / 500Mi; all pods use lightweight mode.
    vm_size = var.default_node_pool_vm_size

    # Cluster autoscaler scales between min_count and max_count based on pending pods.
    auto_scaling_enabled = true
    min_count            = var.default_node_pool_min_count
    max_count            = var.default_node_pool_max_count

    # Azure CNI default is 30 pods/node — too low for a full LangSmith deployment.
    # Pass 2 alone deploys 17 pods; system pods (kube-system, cert-manager, KEDA) add ~15 more.
    # Setting to 60 fits all passes on 1 node, avoiding autoscaler scale-out and vCPU quota pressure.
    max_pods = var.default_node_pool_max_pods

    # The provider updates os_sku in place when the old and new values both start
    # with Ubuntu or AzureLinux, which covers every value the root accepts; only a
    # value outside those would cycle the pool through temporary_name_for_rotation.
    os_sku = var.default_node_pool_os_sku

    # Nodes live in the main subnet. In node-subnet mode pods take their IPs
    # from it too; in overlay mode they come from pod_cidr instead.
    vnet_subnet_id = var.subnet_id

    # Temporary node pool name used during node pool upgrades/rotations.
    # Required when auto_scaling_enabled = true and the pool is being replaced.
    temporary_name_for_rotation = "defaulttmp"

    # max_surge = "0" prevents AKS from creating a temporary surge node during
    # node pool updates (e.g. max_pods change). Instead it drains the existing
    # node in-place. Required when vCPU quota is tight (surge needs quota for
    # a full extra node of the same VM size).
    zones = var.availability_zones
  }

  # Internal CAs in every Linux node's trust store, so containerd on the node can
  # pull from an image mirror whose certificate an internal CA signed. A change
  # replaces every node: AKS creates new nodes, drains and deletes the old ones.
  # Null when there are none, so a cluster created before this setting plans no
  # change. The module sets it because the provider reads the live value back:
  # a CA added by hand with az aks update would be removed by the next apply.
  # Each entry is the certificate block the root validation checked, with one
  # trailing newline, not the raw file: whitespace around the block, such as an
  # editor adding or dropping a final newline, would otherwise change the value
  # and replace every node for the same certificate.
  custom_ca_trust_certificates_base64 = length(var.aks_custom_ca_trust_certificate_files) > 0 ? [for f in var.aks_custom_ca_trust_certificate_files : base64encode("${trimspace(file(f))}\n")] : null

  # Upgrade channels and planned maintenance. Null channels leave AKS's and the
  # provider's defaults (no version auto-upgrade; NodeImage for the node OS), and
  # a null window sets no block, so a cluster created before these settings
  # plans no change. azurerm reads both windows back from the cluster's
  # maintenance configurations, so a window added with az aks and not described
  # here is removed on the next apply: set it here.
  automatic_upgrade_channel = var.automatic_upgrade_channel
  node_os_upgrade_channel   = var.node_os_upgrade_channel

  dynamic "maintenance_window_node_os" {
    for_each = var.maintenance_window_node_os == null ? [] : [var.maintenance_window_node_os]
    content {
      frequency    = maintenance_window_node_os.value.frequency
      interval     = maintenance_window_node_os.value.interval
      duration     = maintenance_window_node_os.value.duration
      start_time   = maintenance_window_node_os.value.start_time
      utc_offset   = maintenance_window_node_os.value.utc_offset
      day_of_week  = maintenance_window_node_os.value.day_of_week
      day_of_month = maintenance_window_node_os.value.day_of_month
      week_index   = maintenance_window_node_os.value.week_index
      start_date   = maintenance_window_node_os.value.start_date

      dynamic "not_allowed" {
        for_each = maintenance_window_node_os.value.not_allowed
        content {
          start = not_allowed.value.start
          end   = not_allowed.value.end
        }
      }
    }
  }

  dynamic "maintenance_window_auto_upgrade" {
    for_each = var.maintenance_window_auto_upgrade == null ? [] : [var.maintenance_window_auto_upgrade]
    content {
      frequency    = maintenance_window_auto_upgrade.value.frequency
      interval     = maintenance_window_auto_upgrade.value.interval
      duration     = maintenance_window_auto_upgrade.value.duration
      start_time   = maintenance_window_auto_upgrade.value.start_time
      utc_offset   = maintenance_window_auto_upgrade.value.utc_offset
      day_of_week  = maintenance_window_auto_upgrade.value.day_of_week
      day_of_month = maintenance_window_auto_upgrade.value.day_of_month
      week_index   = maintenance_window_auto_upgrade.value.week_index
      start_date   = maintenance_window_auto_upgrade.value.start_date

      dynamic "not_allowed" {
        for_each = maintenance_window_auto_upgrade.value.not_allowed
        content {
          start = not_allowed.value.start
          end   = not_allowed.value.end
        }
      }
    }
  }

  # Control-plane identity: AKS uses it to manage node VMs, pull from ACR (if
  # configured), and interact with the node resource group. System-assigned,
  # or the user-assigned identity above, granted before the cluster exists.
  # The provider updates a change of identity in place, but grants held by the
  # old identity do not follow it, so the root module refuses the change.
  identity {
    type         = local.control_plane_user ? "UserAssigned" : "SystemAssigned"
    identity_ids = local.control_plane_user ? [local.control_plane_create ? azurerm_user_assigned_identity.control_plane[0].id : var.control_plane_identity_id] : null
  }

  # Entra-only access: Kubernetes authorization through Azure RBAC, and no
  # local admin account, so kube_config carries no client certificate and the
  # providers authenticate through kubelogin (see the exec blocks). Azure
  # refuses to turn Entra integration off once it is on; the root module
  # refuses the edit before Azure gets the chance.
  local_account_disabled = var.entra_only ? true : null

  dynamic "azure_active_directory_role_based_access_control" {
    for_each = var.entra_only ? [1] : []
    content {
      azure_rbac_enabled     = true
      admin_group_object_ids = var.entra_admin_group_object_ids
    }
  }

  # Private API server: the endpoint lives in the cluster's VNet and the
  # public FQDN goes away. Both settings force a new cluster, which is why the
  # root module refuses to flip them on a cluster that already exists.
  private_cluster_enabled = var.private_cluster_enabled
  private_dns_zone_id     = var.private_cluster_enabled ? (var.private_dns_zone_id == "" ? "System" : var.private_dns_zone_id) : null
  # Except with no private zone ("None"): then the API server resolves only
  # through its public FQDN, an A record to the private IP. Microsoft does not
  # support None with the public FQDN off, and the provider defaults it to off.
  private_cluster_public_fqdn_enabled = local.api_server_public_fqdn

  # API server authorized IP ranges. Empty list (default) omits the block so
  # the master endpoint stays publicly reachable — required for the apply
  # host's Helm/kubectl steps that install cert-manager / KEDA / ESO and for
  # operators running ad-hoc kubectl from anywhere. Production deployments
  # populate var.authorized_ip_ranges with their CI runner / jumpbox CIDRs.
  dynamic "api_server_access_profile" {
    for_each = length(var.authorized_ip_ranges) > 0 ? [1] : []
    content {
      authorized_ip_ranges = var.authorized_ip_ranges
    }
  }

  # Azure CNI in the mode the root module selected. network_plugin_mode = null
  # is node-subnet mode: pods get VNet addresses and reach PostgreSQL/Redis
  # without NAT. "overlay" gives pods addresses from pod_cidr, a range private
  # to the cluster; pod traffic to the VNet leaves the node with the node's
  # address, which is what the Blob firewall and Key Vault ACLs allowlist.
  # service_cidr must NOT overlap with the VNet or any peered network.
  # A network_policy engine is what makes NetworkPolicy resources deny traffic;
  # without one they are accepted by the API and never enforced. With the
  # Cilium data plane the engine has to be Cilium as well.
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = var.network_plugin_mode
    pod_cidr            = var.pod_cidr
    network_data_plane  = var.network_data_plane
    network_policy      = var.network_policy
    service_cidr        = var.service_cidr   # default: 10.0.64.0/20 (K8s ClusterIP range)
    dns_service_ip      = var.dns_service_ip # default: 10.0.64.10  (CoreDNS ClusterIP)

    # Egress. loadBalancer (the provider's default) gives the cluster an
    # AKS-managed outbound public IP. userDefinedRouting sends it by the node
    # subnet's route table, to a firewall or on-premises, and AKS creates no
    # outbound IP; userAssignedNATGateway leaves through the NAT gateway on the
    # subnet. The provider updates a change in place, and Azure supports each
    # change between these three on a cluster in a supplied VNet, but it moves
    # the egress IP and drops connections, so the root refuses one unasked.
    outbound_type = var.outbound_type
  }

  # Key Vault CSI Secrets Store driver — enables pods to mount secrets from
  # Azure Key Vault as files or environment variables via SecretProviderClass.
  # secret_rotation_enabled: the driver periodically re-reads secrets from KV
  # and updates mounted volumes so pods see rotated values without a restart.
  key_vault_secrets_provider {
    secret_rotation_enabled  = true
    secret_rotation_interval = "2m"
  }

  # Azure managed Istio add-on (Azure Service Mesh).
  # Enabled when ingress_controller = "istio-addon". Azure manages the Istio
  # control plane — no separate Helm install needed. Supports external and
  # internal ingress gateways backed by Azure Load Balancers.
  dynamic "service_mesh_profile" {
    for_each = var.ingress_controller == "istio-addon" ? [1] : []
    content {
      mode                             = "Istio"
      revisions                        = [var.istio_addon_revision]
      external_ingress_gateway_enabled = local.istio_addon_external_gateway
      internal_ingress_gateway_enabled = local.istio_addon_internal_gateway
    }
  }

  # AGIC add-on — Azure Application Gateway Ingress Controller (AKS managed).
  # Microsoft deprecated the AGIC Helm chart repo (appgwingress.blob.core.windows.net).
  # The AKS ingress_application_gateway add-on is the supported path going forward.
  # Azure manages the AGIC pod lifecycle; no separate Helm install required.
  dynamic "ingress_application_gateway" {
    for_each = var.ingress_controller == "agic" ? [1] : []
    content {
      gateway_id = azurerm_application_gateway.agw[0].id
    }
  }

  lifecycle {
    # upgrade_settings change during rolling node upgrades; ignore to prevent
    # drift between Terraform state and live cluster configuration.
    #
    # zones: azurerm ~> 4.0 does support re-zoning an existing default node
    # pool. It is one of the cycleNodePoolProperties, so a change is applied by
    # cycling the system node pool through temporary_name_for_rotation (set to
    # "defaulttmp" above) rather than by recreating the cluster. We suppress it
    # deliberately: the provider's cycle does not cordon and drain, so it hard-
    # disrupts every pod on the system pool. Editing one tfvars line should not
    # do that unannounced. The check block below reports the resulting drift.
    ignore_changes = [
      default_node_pool[0].upgrade_settings,
      default_node_pool[0].zones,
    ]

    precondition {
      condition = length(local.control_plane_missing_grants) == 0
      error_message = join(" ", concat(
        [
          "The control-plane identity (principal ${coalesce(local.control_plane_principal_id, "unknown")}) holds no role on ${join(" or ", [for g in local.control_plane_missing_grants : g.scope])}.",
          "aks_control_plane_identity_manage_grants = false leaves these grants to the network's owner, and AKS needs them before the cluster is created.",
          "A grant counts at that scope or above it, in the built-in role below or a custom role with the same permissions. Run, then apply again:",
        ],
        [for g in local.control_plane_missing_grants : "az role assignment create --assignee-object-id ${coalesce(local.control_plane_principal_id, "unknown")} --assignee-principal-type ServicePrincipal --role \"${g.role}\" --scope ${g.scope};"],
      ))
    }
  }

  depends_on = [time_sleep.control_plane_grant_propagation, terraform_data.egress_ready]
}

# ignore_changes on default_node_pool[0].zones makes an availability_zones edit
# a silent no-op: the plan comes back clean and the node pool stays put. Surface
# that as a warning on every plan so a requested zone change is never mistaken
# for an applied one.
#
# A check block rather than a postcondition on purpose. A failing postcondition
# aborts planning even when the cluster has no planned changes, so a deployment
# already sitting in this state cannot apply anything at all until it is
# resolved. The drift is worth reporting, not worth blocking unrelated work.
#
# An empty availability_zones is exempt. [] is the default and asks Azure to
# place the pool, so whatever zones a pool already reports are not drift from a
# request nobody made. Without the exemption every cluster created under the
# earlier ["1"] default would warn on every plan.
#
# create_cluster = false is exempt too. local.live_node_pool_zones folds the
# count away to an empty set there, which would otherwise read as drift against
# any requested zones on a cluster this module does not manage.
check "aks_node_pool_zone_drift" {
  assert {
    condition = length(var.availability_zones) == 0 || length(azurerm_kubernetes_cluster.main) == 0 ? true : local.live_node_pool_zones == toset(var.availability_zones)
    error_message = join("", [
      "AKS node pool zones are [",
      join(",", sort(tolist(local.live_node_pool_zones))),
      "] but availability_zones requests [",
      join(",", sort(var.availability_zones)),
      "]. This module ignores zone changes on an existing node pool, so the ",
      "request was discarded and the live zones above are what you have. To ",
      "make it take effect, either revert availability_zones to the live value, ",
      "or drop default_node_pool[0].zones from the ignore_changes block in ",
      "modules/k8s-cluster/main.tf and apply during a maintenance window. That ",
      "cycles the system node pool, which does not cordon and drain and will ",
      "disrupt every pod running on it.",
    ])
  }
}

# The same for the additional pools. ignore_changes on zones in
# azurerm_kubernetes_cluster_node_pool.node_pool makes an edit to
# availability_zones, or to a pool's own zones, a silent no-op there too, and a
# pool created before availability_zones reached additional pools is regional
# whatever the variable says. One warning names every pool whose live zones
# differ from the request, with both values. The exemptions are the default
# pool's: a pool with no requested zones, and a cluster whose pools this module
# does not manage, where local.live_additional_node_pool_zones is empty.
check "aks_additional_node_pool_zone_drift" {
  assert {
    condition = length(local.additional_node_pool_zone_drift) == 0
    error_message = join("", [
      "AKS additional node pool zones differ from the request: ",
      join("; ", [
        for name in local.additional_node_pool_zone_drift :
        "pool ${name} is in [${join(",", sort(tolist(local.live_additional_node_pool_zones[name])))}] but [${join(",", sort(local.node_pool_zones[name]))}] is requested"
      ]),
      ". This module ignores zone changes on an existing node pool, so the ",
      "request was discarded and the live zones above are what you have: a ",
      "pool's zones cannot change after creation, and letting the plan change ",
      "them would rotate the pool through its temporary pool and drain every ",
      "node on it. To make it take effect, either revert the request to the ",
      "live value, add a new pool with the zones to additional_node_pools and ",
      "move the workloads to it, or drop zones from the ignore_changes block of ",
      "azurerm_kubernetes_cluster_node_pool.node_pool in ",
      "modules/k8s-cluster/main.tf and apply during a maintenance window, ",
      "which rotates each pool named above and drains every node on it. To ",
      "keep a regional pool as it is and silence this, set zones = [] on its ",
      "additional_node_pools entry. For the default large pool, that means ",
      "copying its default entry from variables.tf into additional_node_pools ",
      "and adding zones = []. On a zoned cluster with SmithDB on, plan refuses ",
      "zones = [], and the pool has to be replaced with a zonal one.",
    ])
  }
}

# Additional node pools for workloads that need different compute profiles.
# Default: one "large" pool (Standard_D16s_v5, 16 vCPU / 64 GB) for ClickHouse
# and other memory-intensive services. Scales 0→2 (scales to zero when idle).
resource "azurerm_kubernetes_cluster_node_pool" "node_pool" {
  for_each = var.additional_node_pools

  name                  = each.key
  kubernetes_cluster_id = local.cluster_id
  vm_size               = each.value.vm_size
  auto_scaling_enabled  = true
  vnet_subnet_id        = var.subnet_id
  min_count             = each.value.min_count
  max_count             = each.value.max_count
  node_labels           = each.value.node_labels
  node_taints           = each.value.node_taints
  kubelet_disk_type     = each.value.kubelet_disk_type
  os_disk_size_gb       = each.value.os_disk_size_gb
  tags                  = merge(var.tags, { module = "aks", pool = each.key })

  # Follows the default pool unless the pool sets its own. In place between any
  # two Ubuntu* or AzureLinux* values; the provider replaces the pool otherwise.
  os_sku = coalesce(each.value.os_sku, var.default_node_pool_os_sku)

  # "User" mode: these pools run application workloads.
  # "System" mode pools are reserved for system pods (kube-system).
  mode = "User"

  # AKS limits rotation names to 12 lowercase alphanumeric characters. Include
  # a stable hash fragment so truncating long pool names cannot collide.
  temporary_name_for_rotation = "${substr(each.key, 0, 7)}${substr(sha1(each.key), 0, 2)}tmp"

  # availability_zones unless the pool sets its own zones; null, a regional
  # pool, when neither names a zone, so a cluster built under the [] default
  # plans no change here. Set once: see ignore_changes below.
  zones = length(local.node_pool_zones[each.key]) > 0 ? local.node_pool_zones[each.key] : null

  # Written only when the pool sets a soak or a surge, so a pool without them
  # plans no change; an unset max_surge leaves AKS's default. Applied at
  # creation only: upgrade_settings is in ignore_changes below.
  dynamic "upgrade_settings" {
    for_each = each.value.node_soak_duration_in_minutes == null && each.value.max_surge == null ? [] : [each.value]
    content {
      max_surge                     = upgrade_settings.value.max_surge
      node_soak_duration_in_minutes = upgrade_settings.value.node_soak_duration_in_minutes
    }
  }

  lifecycle {
    # upgrade_settings change during rolling node upgrades; ignore to prevent
    # drift between Terraform state and live cluster configuration.
    #
    # zones: a pool's zones cannot change after creation. The provider applies
    # a change by rotating the pool through temporary_name_for_rotation, a
    # replacement scale set that drains every node of a pool holding workloads
    # (4.5 to 6 minutes per pool on a test cluster). A tfvars edit should not
    # do that unannounced, and a pool created regional before availability_zones
    # reached additional pools should not be rotated by the first plan after the
    # upgrade. check.aks_additional_node_pool_zone_drift above names the
    # mismatch instead.
    ignore_changes = [upgrade_settings, zones]
  }
}

# ── Workload Identity ─────────────────────────────────────────────────────────
# User-Assigned Managed Identity for LangSmith pods.
# Centralised here because the AKS OIDC issuer URL (needed for federated
# credentials) is produced by this module. Having identity creation and
# federation in the same place avoids circular dependency.
resource "azurerm_user_assigned_identity" "k8s_app" {
  name                = var.workload_identity_name != "" ? var.workload_identity_name : "${var.cluster_name}-app-identity"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = merge(var.tags, { module = "aks" })
}

# cert-manager Managed Identity — used exclusively for DNS-01 ACME challenges.
# Separate from the LangSmith app identity so cert-manager only gets DNS Zone
# Contributor (not Storage Blob Contributor) and vice versa.
# The dns module grants DNS Zone Contributor to this identity's principal_id.
resource "azurerm_user_assigned_identity" "cert_manager" {
  name                = "${var.cluster_name}-cert-manager-identity"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = merge(var.tags, { module = "aks" })
}

# Federated credential for cert-manager controller service account.
# Allows cert-manager pod to exchange its K8s OIDC token for an Azure AD token
# so it can call the Azure DNS API without a static service principal secret.
resource "azurerm_federated_identity_credential" "cert_manager" {
  name                      = "${var.cluster_name}-cert-manager-federated"
  user_assigned_identity_id = azurerm_user_assigned_identity.cert_manager.id

  audience = ["api://AzureADTokenExchange"]
  issuer   = local.cluster_oidc_issuer_url
  subject  = "system:serviceaccount:cert-manager:cert-manager"
}

# Federated Identity Credentials — bind each LangSmith K8s service account to
# the Managed Identity via OIDC. One credential per service account.
resource "azurerm_federated_identity_credential" "k8s_app" {
  for_each = toset(local.service_accounts_for_workload_identity)

  name                      = "langsmith-federated-${each.value}"
  user_assigned_identity_id = azurerm_user_assigned_identity.k8s_app.id

  audience = ["api://AzureADTokenExchange"]
  issuer   = local.cluster_oidc_issuer_url
  subject  = "system:serviceaccount:${var.langsmith_namespace}:${each.value}"
}

# ── Istio (self-managed Helm) ──────────────────────────────────────────────────
# Used when ingress_controller = "istio". Installs istio-base (CRDs), istiod
# (control plane), and istio-ingressgateway (external LB) into istio-system.
# For Azure-managed Istio, use ingress_controller = "istio-addon" instead —
# it enables the AKS service mesh add-on via service_mesh_profile on the cluster.

# istio-base: installs the Istio CRDs (VirtualService, Gateway, DestinationRule, etc.)
# into the cluster. Must be applied first — istiod and the gateway depend on these CRDs.
resource "helm_release" "istio_base" {
  count      = var.ingress_controller == "istio" ? 1 : 0
  name       = "istio-base"
  namespace  = "istio-system"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "base"
  version    = var.istio_version

  create_namespace = true
}

# istiod: the Istio control plane — manages service mesh policy, certificate
# rotation, and injects Envoy sidecars into pods in mesh-enabled namespaces.
resource "helm_release" "istiod" {
  count      = var.ingress_controller == "istio" ? 1 : 0
  name       = "istiod"
  namespace  = "istio-system"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "istiod"
  version    = var.istio_version

  # Enable Kubernetes Ingress support in istiod.
  # Without meshConfig.ingressControllerMode, istiod ignores Ingress resources
  # and the istio-ingressgateway has no routes — site returns connection refused.
  # ingressClass must match the ingressClassName used in LangSmith Helm values.
  set {
    name  = "meshConfig.ingressControllerMode"
    value = "STRICT"
  }
  set {
    name  = "meshConfig.ingressClass"
    value = "istio"
  }

  depends_on = [helm_release.istio_base]
}

# Istio ingress gateway: the external-facing Load Balancer for all LangSmith traffic.
# Gateway + VirtualService resources
# (in use-cases/istio/) route traffic to LangSmith services.
resource "helm_release" "istio_gateway" {
  count      = var.ingress_controller == "istio" && (var.istio_external_gateway_enabled || local.ingress_internal) ? 1 : 0
  name       = "istio-ingressgateway"
  namespace  = "istio-system"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "gateway"
  version    = var.istio_version

  # The gateway chart puts service.annotations on its LoadBalancer Service.
  values = local.ingress_internal ? [yamlencode({
    service = { annotations = local.ingress_internal_annotations }
  })] : []

  # Helm waits for the address the subnet grant makes possible.
  depends_on = [helm_release.istiod, azurerm_role_assignment.ingress_lb_subnet]
}

# ── AGIC (Application Gateway Ingress Controller) ─────────────────────────────
# Provisions an Azure Application Gateway v2 and enables the AKS ingress-appgw add-on.
# AGIC watches Kubernetes Ingress resources with ingressClassName: azure-application-gateway
# and programs AGW routing rules dynamically. Auth uses Workload Identity (ARM auth).
#
# Prerequisites: agic_subnet_id must point to a dedicated /24+ subnet in the same VNet.
# The AGW itself has a placeholder backend/listener/rule — AGIC overwrites these.
# ignore_changes lifecycle prevents Terraform from reverting AGIC-managed state.

# Public IP for the Application Gateway frontend.
# dns_label sets a DNS name: <dns_label>.<region>.cloudapp.azure.com on the AGW public IP.
# For AGIC, the DNS label is set directly on the Azure public IP resource (not via K8s annotation).
resource "azurerm_public_ip" "agw" {
  count               = local.agic_managed ? 1 : 0
  name                = "${var.cluster_name}-agw-pip"
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = var.dns_label != "" ? var.dns_label : null
  tags                = merge(var.tags, { module = "aks", component = "agic" })
}

# Application Gateway v2 — AGIC manages all routing rules after initial creation.
# The placeholder backend/listener/rule below satisfies the required AGW schema;
# AGIC replaces them with actual LangSmith routing on first reconcile.
resource "azurerm_application_gateway" "agw" {
  count               = local.agic_managed ? 1 : 0
  name                = "${var.cluster_name}-agw"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = merge(var.tags, { module = "aks", component = "agic" })

  # Attached only when the caller passes a policy, which it does with the
  # WAF_v2 tier. Azure supports policy associations on no other tier, and the
  # provider does not check the pair, so a Standard_v2 gateway with a policy
  # plans clean and fails at apply.
  firewall_policy_id = var.firewall_policy_id

  sku {
    name     = var.agw_sku_tier
    tier     = var.agw_sku_tier
    capacity = 2
  }

  gateway_ip_configuration {
    name      = "agw-ip-config"
    subnet_id = var.agic_subnet_id
  }

  frontend_port {
    name = "http"
    port = 80
  }

  frontend_port {
    name = "https"
    port = 443
  }

  frontend_ip_configuration {
    name                 = "agw-frontend-ip"
    public_ip_address_id = azurerm_public_ip.agw[0].id
  }

  # Placeholder backend pool — AGIC replaces this with actual pod endpoints.
  backend_address_pool {
    name = "placeholder-backend"
  }

  backend_http_settings {
    name                  = "placeholder-http-settings"
    cookie_based_affinity = "Disabled"
    port                  = 80
    protocol              = "Http"
    request_timeout       = 60
  }

  http_listener {
    name                           = "placeholder-listener"
    frontend_ip_configuration_name = "agw-frontend-ip"
    frontend_port_name             = "http"
    protocol                       = "Http"
  }

  request_routing_rule {
    name                       = "placeholder-rule"
    rule_type                  = "Basic"
    http_listener_name         = "placeholder-listener"
    backend_address_pool_name  = "placeholder-backend"
    backend_http_settings_name = "placeholder-http-settings"
    priority                   = 1
  }

  lifecycle {
    # Azure rejects a WAF_v2 gateway that has no policy attached, with
    # ApplicationGatewayFirewallNotConfiguredForSelectedSku. There is no mode
    # where the tier runs without one, so catch the pair here rather than 15
    # minutes into an apply. Deliberately not a silent downgrade to Standard_v2:
    # an operator who asked for WAF should not end up with no firewall.
    precondition {
      condition     = var.agw_sku_tier != "WAF_v2" || var.firewall_policy_id != null
      error_message = "agw_sku_tier is WAF_v2 but no WAF policy was supplied. Set create_waf = true, which creates the policy and selects the WAF_v2 tier for you, or set agw_sku_tier = \"Standard_v2\"."
    }

    # AGIC manages these resources after initial creation.
    # Ignoring prevents Terraform from overwriting AGIC-programmed routing rules
    # on every subsequent apply.
    ignore_changes = [
      backend_address_pool,
      backend_http_settings,
      frontend_port,
      http_listener,
      probe,
      request_routing_rule,
      redirect_configuration,
      ssl_certificate,
      url_path_map,
      tags,
    ]
  }

  depends_on = [azurerm_public_ip.agw]
}

# ── AGIC add-on identity role assignments ─────────────────────────────────────
# The AKS ingress_application_gateway add-on creates its own managed identity
# (ingressapplicationgateway-<cluster> in the MC_ resource group).
# Azure does NOT automatically grant the required permissions — they must be
# assigned explicitly. Three permissions are required:
#   1. Reader on the resource group (discover AGW and related resources)
#   2. Contributor on the Application Gateway (update routing rules)
#   3. Network Contributor for the subnet join action on the AGW subnet, at VNet
#      scope by default and narrowed by agic_network_contributor_scope
#
# The add-on identity object_id is exposed via:
#   azurerm_kubernetes_cluster.main.ingress_application_gateway[0]
#     .ingress_application_gateway_identity[0].object_id
# Both agic_addon_principal_id and agic_vnet_id are defined in the locals block at the top of this file.
#
# Root cause: AKS creates the AGIC managed identity during cluster provisioning, but the identity
# is not immediately usable for RBAC evaluation. Role assignments created too soon result in
# persistent 403 errors from the AGIC controller even though the assignments exist in ARM.
# A 5-minute wait after cluster creation allows Azure AD to fully register the identity.
resource "time_sleep" "agic_identity_propagation" {
  count           = local.agic_managed ? 1 : 0
  create_duration = "300s"
  depends_on      = [azurerm_kubernetes_cluster.main]
}

# principal_type is set explicitly on each AGIC assignment: subscriptions that
# delegate roleAssignments/write with an ABAC condition on principalType return 403
# when the request omits it.
resource "azurerm_role_assignment" "agic_rg_reader" {
  count                = local.agic_managed ? 1 : 0
  scope                = "/subscriptions/${var.subscription_id}/resourceGroups/${var.resource_group_name}"
  role_definition_name = "Reader"
  principal_id         = local.agic_addon_principal_id
  principal_type       = "ServicePrincipal"
  depends_on           = [time_sleep.agic_identity_propagation]
}

resource "azurerm_role_assignment" "agic_agw_contributor" {
  count                = local.agic_managed ? 1 : 0
  scope                = azurerm_application_gateway.agw[0].id
  role_definition_name = "Contributor"
  principal_id         = local.agic_addon_principal_id
  principal_type       = "ServicePrincipal"
  depends_on           = [azurerm_application_gateway.agw, time_sleep.agic_identity_propagation]
}

# Network Contributor is Microsoft.Network/* with no NotActions, so at VNet scope
# this identity can write to every subnet in the VNet, including which NSG or
# route table each one carries. AGIC needs subnets/join/action and subnets/read on
# one subnet, and Azure documents those as assignable "on the virtual network or
# subnet", so 'subnet' is sufficient and is what a VNet you do not own should get.
#
# The default stays 'vnet' because scope is ForceNew: narrowing it destroys and
# recreates the assignment, which is a non-empty plan and a window of 403s for
# every deployment already running. 'none' leaves the grant to an operator whose
# network team will not delegate roleAssignments/write on their VNet.
resource "azurerm_role_assignment" "agic_vnet_network_contributor" {
  count                = local.agic_managed && var.agic_network_contributor_scope != "none" ? 1 : 0
  scope                = var.agic_network_contributor_scope == "subnet" ? var.agic_subnet_id : local.agic_vnet_id
  role_definition_name = "Network Contributor"
  principal_id         = local.agic_addon_principal_id
  principal_type       = "ServicePrincipal"
  depends_on           = [time_sleep.agic_identity_propagation]
}

# ── Envoy Gateway ─────────────────────────────────────────────────────────────
# CNCF Gateway API implementation and the default ingress_controller. Uses
# Gateway/HTTPRoute resources (not classic Ingress). Published via OCI registry,
# so no separate Helm repository is needed. The chart ships the Gateway API CRDs.
# Terraform installs only the controller: helm/scripts/deploy.sh creates the
# EnvoyProxy (which carries the DNS label onto the proxy Service), GatewayClass
# and Gateway, and the LangSmith chart renders the HTTPRoutes.

#
# With envoy_gateway_image_registry, the controller (and its certgen job) pull
# from the mirror through the chart's global image value, and the proxy image is
# exported for deploy.sh, which sets it on the EnvoyProxy.
# envoy_gateway_image_registry_keeps_source_host decides whether docker.io sits
# between the registry and the image path: a mirror that keeps the source host
# serves <registry>/docker.io/<path>, a Docker Hub proxy repository serves
# <registry>/<path>.
locals {
  envoy_gateway_mirror = var.envoy_gateway_image_registry != ""
  envoy_mirror_prefix  = local.envoy_gateway_mirror ? (var.envoy_gateway_image_registry_keeps_source_host ? "${var.envoy_gateway_image_registry}/docker.io/" : "${var.envoy_gateway_image_registry}/") : ""
  envoy_gateway_image  = local.envoy_gateway_mirror ? "${local.envoy_mirror_prefix}envoyproxy/gateway:${var.envoy_gateway_version}" : ""
  envoy_proxy_image    = local.envoy_gateway_mirror ? "${local.envoy_mirror_prefix}${var.envoy_proxy_default_image}" : ""
}

resource "helm_release" "envoy_gateway" {
  count     = var.ingress_controller == "envoy-gateway" ? 1 : 0
  name      = "envoy-gateway"
  namespace = "envoy-gateway-system"
  # An OCI repository carries the chart in its reference; an https repository
  # names it. The default gives the reference this release always used, so an
  # existing install plans no change.
  repository = startswith(var.envoy_gateway_chart_repository, "oci://") ? null : var.envoy_gateway_chart_repository
  chart      = startswith(var.envoy_gateway_chart_repository, "oci://") ? "${var.envoy_gateway_chart_repository}/gateway-helm" : "gateway-helm"
  version    = var.envoy_gateway_version

  repository_username = var.envoy_gateway_chart_repository_username != "" ? var.envoy_gateway_chart_repository_username : null
  repository_password = var.envoy_gateway_chart_repository_password != "" ? var.envoy_gateway_chart_repository_password : null

  create_namespace = true

  values = [
    yamlencode(merge(
      {
        deployment = {
          envoyGateway = {
            resources = {
              requests = {
                cpu    = "100m"
                memory = "256Mi"
              }
            }
          }
        }
      },
      local.envoy_gateway_mirror ? {
        global = {
          images = {
            envoyGateway = merge(
              { image = local.envoy_gateway_image },
              var.envoy_gateway_image_pull_secret_name != "" ? { pullSecrets = [{ name = var.envoy_gateway_image_pull_secret_name }] } : {}
            )
          }
        }
      } : {}
    ))
  ]
}

# ── Internal ingress load balancer: the subnet grant ─────────────────────────
# The cluster identity creates the frontend in the load balancer's subnet, which
# takes subnets/join/action and subnets/read (Microsoft, "Create an internal
# load balancer in AKS", updated 2026-07-31); Network Contributor carries both.
# Made on a subnet other than the node subnet, and on the node subnet for a
# cluster this module creates with a system-assigned identity, which exists
# only once the cluster does. Gated so a network owner who keeps role
# assignments to itself can make it instead: the
# ingress_load_balancer_subnet_grant output names what to grant.
resource "azurerm_role_assignment" "ingress_lb_subnet" {
  count = local.ingress_lb_subnet_grant && var.ingress_load_balancer_manage_subnet_assignment ? 1 : 0

  scope                = local.ingress_lb_grant_scope
  role_definition_name = "Network Contributor"
  principal_id         = local.cluster_identity_principal_id
  principal_type       = "ServicePrincipal"
}
