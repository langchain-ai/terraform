output "cluster_id" {
  description = "The ID of the AKS cluster"
  value       = local.cluster_id
}

output "cluster_name" {
  description = "The name of the AKS cluster"
  value       = local.cluster_name_actual
}

output "oidc_issuer_url" {
  description = "The OIDC issuer URL of the AKS cluster, used for workload identity federation"
  value       = local.cluster_oidc_issuer_url
}

output "host" {
  description = "The Kubernetes API server endpoint"
  value       = local.cluster_kube_config[0].host
  sensitive   = true
}

output "kube_config_raw" {
  description = "Raw kubeconfig for the AKS cluster"
  value       = local.cluster_kube_config_raw
  sensitive   = true
}

output "client_certificate" {
  description = "Base64-encoded client certificate for Kubernetes provider auth"
  value       = local.cluster_kube_config[0].client_certificate
  sensitive   = true
}

output "client_key" {
  description = "Base64-encoded client key for Kubernetes provider auth"
  value       = local.cluster_kube_config[0].client_key
  sensitive   = true
}

output "cluster_ca_certificate" {
  description = "Base64-encoded cluster CA certificate for Kubernetes provider auth"
  value       = local.cluster_kube_config[0].cluster_ca_certificate
  sensitive   = true
}

output "workload_identity_client_id" {
  description = "Client ID of the User-Assigned Managed Identity for LangSmith pods (Workload Identity)"
  value       = azurerm_user_assigned_identity.k8s_app.client_id
}

output "workload_identity_principal_id" {
  description = "Principal (Object) ID of the Managed Identity — used by keyvault and storage modules for RBAC role assignments"
  value       = azurerm_user_assigned_identity.k8s_app.principal_id
}

output "cert_manager_identity_client_id" {
  description = "Client ID of the cert-manager Managed Identity — annotated on the cert-manager service account for DNS-01 Workload Identity auth"
  value       = azurerm_user_assigned_identity.cert_manager.client_id
}

output "cert_manager_identity_principal_id" {
  description = "Principal ID of the cert-manager Managed Identity — granted DNS Zone Contributor by the dns module"
  value       = azurerm_user_assigned_identity.cert_manager.principal_id
}

output "agw_public_ip_address" {
  description = "Public IP address of the Application Gateway (empty when ingress_controller != 'agic', or when attaching to a cluster whose gateway the customer owns)"
  value       = local.agic_managed ? azurerm_public_ip.agw[0].ip_address : ""
}

output "agw_public_ip_fqdn" {
  description = "FQDN of the Application Gateway public IP (<dns-label>.<region>.cloudapp.azure.com). Empty when ingress_controller != 'agic', no DNS label is set, or the gateway belongs to a pre-existing cluster."
  value       = local.agic_managed ? azurerm_public_ip.agw[0].fqdn : ""
}

output "agw_name" {
  description = "Name of the Application Gateway resource (empty when ingress_controller != 'agic', or when attaching to a cluster whose gateway the customer owns)"
  value       = local.agic_managed ? azurerm_application_gateway.agw[0].name : ""
}

# Read through one() rather than repeating the condition its siblings use, so this
# keeps returning null whatever ends up gating the gateway's count.
output "agw_id" {
  description = "Resource ID of the Application Gateway, for the diagnostics module to attach a setting to. Null when no gateway is created."
  value       = one(azurerm_application_gateway.agw[*].id)
}

output "live_network_profile" {
  description = "The network profile Azure reports for the cluster at plan time: mode (node-subnet or overlay), data plane, policy engine (none when no engine is installed) and pod range (null in node-subnet mode). null until the cluster exists, and when create_cluster = false."
  value = local.live_cluster == null ? null : {
    mode      = coalesce(try(local.live_cluster.mode, null), "node-subnet")
    dataplane = coalesce(try(local.live_cluster.dataplane, null), "azure")
    policy    = coalesce(try(local.live_cluster.policy, null), "none")
    pod_cidr  = try(local.live_cluster.pod_cidr, null)
  }
}

output "network_profile" {
  description = "The network profile the cluster is planned or created with: plugin mode (null is node-subnet), pod_cidr, data plane and policy engine. null when create_cluster = false."
  # Keyed off the flag rather than the resource object: a comparison against the
  # whole object would carry its sensitive kube-config marks into this output.
  value = !var.create_cluster ? null : {
    network_plugin_mode = one(azurerm_kubernetes_cluster.main[*].network_profile[0].network_plugin_mode)
    pod_cidr            = one(azurerm_kubernetes_cluster.main[*].network_profile[0].pod_cidr)
    network_data_plane  = one(azurerm_kubernetes_cluster.main[*].network_profile[0].network_data_plane)
    network_policy      = one(azurerm_kubernetes_cluster.main[*].network_profile[0].network_policy)
  }
}

output "sku_tier" {
  description = "The AKS tier the cluster is planned or created with. null when create_cluster = false."
  value       = one(azurerm_kubernetes_cluster.main[*].sku_tier)
}

output "default_node_pool_os_sku" {
  description = "OS SKU the default node pool is planned or created with. null when create_cluster = false."
  value       = one(azurerm_kubernetes_cluster.main[*].default_node_pool[0].os_sku)
}

output "node_pool_os_skus" {
  description = "OS SKU of each additional node pool, keyed by pool name."
  value       = { for name, pool in azurerm_kubernetes_cluster_node_pool.node_pool : name => pool.os_sku }
}

output "support_plan" {
  description = "The AKS support plan the cluster is planned or created with. null when create_cluster = false."
  value       = one(azurerm_kubernetes_cluster.main[*].support_plan)
}

output "workload_identity_service_accounts" {
  description = "Service accounts federated with the LangSmith workload identity."
  value       = local.service_accounts_for_workload_identity
}

output "envoy_gateway_version" {
  description = "Version of the Envoy Gateway release, empty when ingress_controller is not 'envoy-gateway'. k8s-bootstrap reads it to install cert-manager after the Gateway API CRDs this release ships."
  value       = join("", helm_release.envoy_gateway[*].version)
}

output "node_subnet_ids" {
  description = "Distinct subnets the cluster's node pools run in, lowercased. A created cluster runs in subnet_id alone."
  value       = var.create_cluster ? [var.subnet_id] : distinct([for id in compact(data.azurerm_kubernetes_cluster.existing[0].agent_pool_profile[*].vnet_subnet_id) : lower(id)])
}

output "kube_auth" {
  description = "How the module's Kubernetes and Helm providers sign in to the cluster: 'entra' (kubelogin with the caller's az session) or 'certificate' (kube_config client certificate)."
  value       = local.kube_auth
}

# Every grant the AGIC add-on identity needs, whether or not this module creates
# them, for the root module's required_role_assignments output. With
# agic_network_contributor_scope = "none" the network grant is listed at subnet
# scope, the narrowest Azure documents for AGIC.
output "role_assignments" {
  description = "Role assignments the AGIC add-on identity needs on a cluster this module creates."
  value = local.agic_managed ? [
    {
      name               = "agic_rg_reader"
      created            = length(azurerm_role_assignment.agic_rg_reader) > 0
      role               = "Reader"
      role_definition_id = "acdd72a7-3385-48ef-bd42-f606fba81ae7"
      scope              = "/subscriptions/${var.subscription_id}/resourceGroups/${var.resource_group_name}"
      principal_id       = local.agic_addon_principal_id
      principal_type     = "ServicePrincipal"
      needed             = "after apply, before make deploy"
      why                = "AGIC reads the resource group that holds the Application Gateway."
    },
    {
      name               = "agic_agw_contributor"
      created            = length(azurerm_role_assignment.agic_agw_contributor) > 0
      role               = "Contributor"
      role_definition_id = "b24988ac-6180-42a0-ab88-20f7382dd24c"
      scope              = azurerm_application_gateway.agw[0].id
      principal_id       = local.agic_addon_principal_id
      principal_type     = "ServicePrincipal"
      needed             = "after apply, before make deploy"
      why                = "AGIC writes the gateway's listeners, rules and backends."
    },
    {
      name               = "agic_vnet_network_contributor"
      created            = length(azurerm_role_assignment.agic_vnet_network_contributor) > 0
      role               = "Network Contributor"
      role_definition_id = "4d97b98b-1d4f-4787-a291-c67834d212e7"
      scope              = var.agic_network_contributor_scope == "vnet" ? local.agic_vnet_id : var.agic_subnet_id
      principal_id       = local.agic_addon_principal_id
      principal_type     = "ServicePrincipal"
      needed             = "after apply, before make deploy"
      why                = "AGIC joins the gateway's subnet (subnets/join/action and subnets/read)."
    },
  ] : []
}
