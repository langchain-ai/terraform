# LangSmith on Azure — Deployment Guide

Self-hosted LangSmith on Azure Kubernetes Service (AKS), managed with Terraform.

> **Deploy from a release tag, not `main`.** Check out the latest `v0.18.*` tag before deploying (don't hardcode a patch): `git fetch --tags && git checkout "$(git tag -l 'v0.18.*' --sort=-v:refname | head -1)"`. Tags pin the LangSmith chart line (`~0.18.0` = latest `0.18.x`), so an unpinned deploy never crosses a breaking minor on its own. SmithDB is part of that line — see [SMITHDB.md](SMITHDB.md#version-requirements). See [Versioning and releases](../../README.md#versioning-and-releases).

---

## Quick Start

Install the [required tools](#required-tools) and [authenticate](#authenticate) first. The identity you deploy as needs the roles in [Required Azure RBAC](#required-azure-rbac).

```bash
cd terraform/modules/azure

# 1. Generate terraform.tfvars. Quick setup asks for the profile, subscription, name, region, and an
#    optional domain, then takes the profile's defaults. Answer n to walk through all 10 sections.
make quickstart

# No prompts, for CI and scripts: dev defaults (in-cluster Postgres, Redis, ClickHouse; HTTP)
# make quickstart ARGS="--yes"
# Production sizing and HTTPS on your own domain (flags: infra/scripts/quickstart.sh --help)
# make quickstart ARGS="--yes --profile prod --location westus2 --domain langsmith.example.com --email ops@example.com"

# Prefer editing manually? Copy the example instead:
# cp infra/terraform.tfvars.example infra/terraform.tfvars
# vi infra/terraform.tfvars

# 2. Bootstrap Terraform inputs (Postgres password, license key, admin email)
make setup-env

# 3. Check prerequisites
make preflight

# 4. Deploy infrastructure (~15–20 min)
# Note: make apply runs three targeted stages so the Kubernetes resources land
# after the cluster they connect to.
make init
make apply

# 5. Seed the LangSmith app secrets into Key Vault (prompts for the admin password)
make seed-secrets

# 6. Get cluster credentials + K8s secrets
make kubeconfig
make k8s-secrets

# 7. Generate Helm values from Terraform outputs
make init-values

# 8. Deploy LangSmith (~10 min)
make deploy

# 9. Check status
make status
```

Or run everything after `make apply` in one shot:

```bash
make deploy-all   # seed-secrets → kubeconfig → k8s-secrets → init-values → deploy
```

For the full copy-paste guide with expected outputs and gotchas, see [QUICK_REFERENCE.md](QUICK_REFERENCE.md).

Deploying onto an existing cluster, Key Vault, resource group, or VNet, or into Azure Government? Read the matching section under [Overview](#overview) before step 1.

---

## Overview

This directory contains the Terraform configuration to deploy LangSmith on Azure. Deployment is split into five passes:

| Pass | What | How | Time |
|------|------|-----|------|
| **Pass 1** | AKS cluster, Postgres, Redis, Blob, Key Vault, cert-manager, KEDA | `make apply` | ~15–20 min |
| **Pass 1.5** | App secrets into Key Vault, then cluster credentials + K8s secrets | `make seed-secrets && make kubeconfig && make k8s-secrets` | ~2 min |
| **Pass 2** | LangSmith Helm chart (~25 pods production) | `make init-values` → `make deploy` | ~10 min |
| **Pass 3** | + LangSmith Deployments (`enable_deployments = true`) — scale nodes to min 5 first | `make apply && make init-values && make deploy` | ~5 min |
| **Pass 4** | Fleet (`enable_fleet = true`) — Agent Builder (`enable_agent_builder = true`) is the deprecated legacy path | `make init-values && make deploy` | ~5 min |
| **Optional** | SmithDB Azure infrastructure (`enable_smithdb = true`) — needs a stable chart release on the 0.18 line; see [SMITHDB.md](SMITHDB.md#version-requirements) | `terraform -chdir=infra apply` | ~15–30 min |
| **Optional** | Sandboxes (`enable_sandboxes = true`), chart 0.17; see [Sandboxes](#sandboxes) | `make apply && make seed-secrets && make init-values && make deploy` | ~15–30 min |
| **Pass 5** | Insights + Polly (`enable_insights = true`, `enable_polly = true`) | `make init-values && make deploy` | ~5 min |

A [Makefile](Makefile) wraps all commands — run `make help` to see available targets.

### Two deployment tiers

| Tier | Postgres | Redis | ClickHouse | Use case |
|------|---------|-------|-----------|---------|
| **Light** | In-cluster pod | In-cluster pod | In-cluster pod | Demo / POC |
| **Production** | Azure DB for PostgreSQL (private) | Azure Managed Redis (private) | [LangChain Managed](https://docs.langchain.com/langsmith/langsmith-managed-clickhouse) | Scalable / persistent |

Three variables pick the tier: `postgres_source`, `redis_source`, and
`clickhouse_source`, each `"external"` or `"in-cluster"`. Postgres and Redis
default to `external`, ClickHouse to `in-cluster`.

> **Blob storage is always required.** Trace payloads must go to Azure Blob — never to ClickHouse.
>
> **In-cluster ClickHouse is for dev/POC only.** It runs as a single pod with no replication or backups. For production, use [LangChain Managed ClickHouse](https://docs.langchain.com/langsmith/langsmith-managed-clickhouse).

### Deploying onto an existing AKS cluster

Set `create_cluster = false` to attach to a cluster the customer already runs. Terraform still provisions Key Vault, Blob storage, Managed Identities, and the Workload Identity federated credentials — it reads the cluster instead of creating it, and never modifies or destroys it.

```hcl
create_cluster                       = false
existing_cluster_name                = "customer-aks-cluster"
existing_cluster_resource_group_name = "customer-platform-rg"  # omit if same RG

# Required, not optional: the cluster's nodes already run in an existing subnet,
# and a subnet Terraform carves could never be one of them.
create_vnet        = false
vnet_id            = "/subscriptions/.../virtualNetworks/<vnet>"
aks_subnet_id      = "/subscriptions/.../virtualNetworks/<vnet>/subnets/<aks-subnet>"
postgres_subnet_id = "/subscriptions/.../virtualNetworks/<vnet>/subnets/<pg-subnet>"
redis_subnet_id    = "/subscriptions/.../virtualNetworks/<vnet>/subnets/<redis-subnet>"

# The ClusterIP range the cluster was created with, outside the VNet:
# az aks show -n <cluster> -g <rg> --query networkProfile.serviceCidr -o tsv
aks_service_cidr   = "<service-cidr>"
```

To test this path without a customer cluster, [`test/existing-aks-cluster/`](test/existing-aks-cluster/) builds a cluster and network of this shape in its own state and prints the matching tfvars.

Cluster prerequisites — verify before applying:

```bash
az aks show --name <cluster> --resource-group <rg> \
  --query "{oidc:oidcIssuerProfile.enabled, wi:securityProfile.workloadIdentity.enabled, entra:aadProfile.managed}"
```

| Requirement | Why | Fix |
|---|---|---|
| OIDC issuer + Workload Identity enabled | Federated credentials trust the cluster's OIDC issuer; without it pods can't reach Blob or Key Vault | `az aks update -n <cluster> -g <rg> --enable-oidc-issuer --enable-workload-identity` (in-place, no recreate) |
| On an Entra ID cluster: `kubelogin` on the PATH, and cluster-admin rights in Kubernetes for whoever runs the apply | azurerm returns no client certificate for any Entra-integrated cluster (local accounts on or off), so the Kubernetes and Helm providers sign in through `kubelogin` with your `az` session (`aks_kube_auth = "auto"`, the default). Pass 1 installs cluster-scoped resources (cert-manager and KEDA CRDs), so namespace rights are not enough | `az aks install-cli`, then grant the rights the way the cluster authorizes. **Azure RBAC** (`azure_rbac_enabled = true` on the cluster's Entra profile): an Azure role such as Azure Kubernetes Service RBAC Cluster Admin. **Kubernetes RBAC** (`azure_rbac_enabled = false`): Azure roles grant nothing inside the cluster; add the identity to one of the cluster's `admin_group_object_ids`, or bind it to `cluster-admin` with a ClusterRoleBinding. After a group change, `az login` again so the token carries the new membership |
| API server reachable from the apply host | Pass 1 installs cert-manager and KEDA into the cluster | Add the apply host's egress CIDR to the cluster's authorized IP ranges |

`aks_subnet_id` must be a subnet the existing cluster already runs nodes in. It's what the Blob and Key Vault firewalls allowlist and the only subnet an added node pool can join, so a mismatch leaves pods unable to read secrets or write traces. Terraform checks it against the cluster's agent pools and fails the plan with the list of subnets it accepts.

Attaching adds no node pools by default, so the cluster's own pools run every workload and you must confirm they have capacity for ClickHouse and LangGraph. Set `existing_cluster_node_pools_managed = true` to have Terraform add the `large` pool for ClickHouse alongside the customer's pools. Terraform never adopts existing pools, only adds new ones.

That subnet also needs the `Microsoft.Storage` and `Microsoft.KeyVault` service endpoints. The Blob and Key Vault firewalls allowlist it by subnet ID, which only matches when a service endpoint keeps the traffic on the Azure backbone instead of NATing it out to a public IP. Without them Azure rejects the firewall rule and the apply fails naming the subnet. Terraform enables both on the subnets it creates, so this applies to any `create_vnet = false` deployment, not only an existing cluster:

```bash
# The update replaces the endpoint list rather than appending, so check first
# and repeat anything already there.
az network vnet subnet show --ids <aks-subnet-id> --query "serviceEndpoints[].service"

az network vnet subnet update --ids <aks-subnet-id> \
  --service-endpoints Microsoft.Storage Microsoft.KeyVault
```

Terraform also warns when `location` doesn't match the cluster's region, since Key Vault, Blob, PostgreSQL, and Redis are created in `location` and pod traffic to them would cross regions.

These variables shape the cluster itself, so Terraform reads and ignores them once it no longer owns the cluster — change them on the cluster directly:

- `default_node_pool_vm_size`, `default_node_pool_min_count`, `default_node_pool_max_count`, `default_node_pool_max_pods`, `aks_os_sku` (for the default pool; additional pools Terraform manages still follow it)
- `aks_network_mode`, `aks_pod_cidr`, `aks_network_dataplane`, `aks_sku_tier`, `aks_support_plan`
- `aks_service_cidr`, `aks_dns_service_ip`
- `aks_authorized_ip_ranges`
- `aks_private_cluster_enabled`, `aks_private_dns_zone_id`, `aks_entra_only`, `aks_entra_admin_group_object_ids`, `aks_control_plane_identity`, `aks_control_plane_identity_id`, `aks_control_plane_identity_manage_grants`. Terraform makes no control-plane grants on an attached cluster, and detects Entra on the cluster itself and switches to `kubelogin` without `aks_entra_only`
- `availability_zones`, for the cluster's default pool only — additional pools Terraform manages still follow it, and PostgreSQL still uses it

`istio-addon` requires `create_cluster = true`. Azure Service Mesh is configured through `service_mesh_profile` on the cluster resource, so Terraform cannot enable it on a cluster it only reads. Use `istio` for the self-managed Helm install instead.

`agic` works on an attached cluster, but the add-on is a prerequisite rather than something Terraform turns on. Enable it against your own Application Gateway before applying:

```bash
az aks enable-addons --name <cluster> --resource-group <cluster-rg> \
  --addons ingress-appgw --appgw-id <application-gateway-resource-id>
```

Terraform then creates no Application Gateway, no public IP, and no role assignments: the gateway is yours, and `az aks enable-addons` grants the add-on identity its roles as part of enabling. The plan fails if the add-on isn't enabled.

What the plan cannot check is whether the add-on identity actually holds those roles, because ARM has no way to list role assignments by principal from Terraform. If `az aks enable-addons` ran without RBAC write on the gateway's scopes, it enables the add-on and skips the grants, and AGIC then 403s at runtime against a green apply. Confirm all three before deploying:

```bash
AGIC_ID=$(az aks show --name <cluster> --resource-group <cluster-rg> \
  --query "addonProfiles.ingressApplicationGateway.identity.objectId" -o tsv)
az role assignment list --assignee "$AGIC_ID" --all \
  --query "[].{role:roleDefinitionName, scope:scope}" -o table
```

Expect `Reader` on the gateway's resource group, `Contributor` on the Application Gateway, and `Network Contributor` on its VNet.

### Deploying against an existing Key Vault

Set `create_keyvault = false` to write LangSmith's secrets into a Key Vault the customer already owns. Terraform reads the vault, writes the two secrets it manages, and changes nothing else about it: the auth mode, network rules, retention, and purge protection stay as the vault's owner configured them, and `keyvault_default_action`, `keyvault_allowed_ips`, and `keyvault_purge_protection` are ignored.

```hcl
create_keyvault                       = false
existing_keyvault_name                = "customer-platform-kv"
existing_keyvault_resource_group_name = "customer-platform-rg"
```

Vault prerequisites, all answerable from one command:

```bash
az keyvault show --name <vault> --query "{rbac:properties.enableRbacAuthorization, \
  purgeProtection:properties.enablePurgeProtection, \
  softDeleteDays:properties.softDeleteRetentionInDays, \
  networkDefaultAction:properties.networkAcls.defaultAction, resourceGroup:resourceGroup}"
```

| Requirement | Why | Fix |
|---|---|---|
| Azure RBAC authorization, not access policies | Terraform grants access with `azurerm_role_assignment`, which grants nothing on an access-policy vault while the apply still reports success | Migrate the vault to RBAC or pick a different one. The plan fails naming this rather than applying |
| Deployer already holds Key Vault Secrets Officer | Terraform writes `postgres-admin-password` and `langsmith-license-key` through the data plane, and it does not create its own grant on a vault it doesn't own | Have the vault's owner grant it on the vault or its resource group before apply, or set `keyvault_manage_terraform_admin_assignment = true` if the deployer has `roleAssignments/write` on the vault. Failing both, set `keyvault_manage_secrets = false`: apply then writes nothing to the vault, and whoever runs `make seed-secrets` afterwards needs the role instead of the apply identity |
| Apply host's IP allowlisted, if the vault firewall is on | A vault with `default_action = Deny` accepts the role assignment and then rejects the secret writes partway through apply, with an error that reads nothing like a permissions error | Add the apply host's egress IP to the vault firewall, or add the AKS subnet with the `Microsoft.KeyVault` service endpoint |
| Purge protection off, on any vault you intend to tear down | Destroying the deployment soft-deletes the ten secrets, reserving their names for the vault's retention window. Purging early needs a permission the deployer won't have on a vault someone else owns, so the next apply blocks until the window passes | Leave purge protection off on dev vaults |

Both role assignments follow `create_keyvault`, so neither is attempted on a vault Terraform doesn't own:

- `keyvault_manage_terraform_admin_assignment` grants the deployer Key Vault Secrets Officer. Pre-grant it, per the table above.
- `keyvault_manage_managed_identity_assignment` grants the pod identity Key Vault Secrets User. Nobody can pre-grant this one, because the identity is created partway through the same apply. Skipping it costs nothing today: secrets reach pods through the `langsmith-config-secret` that `make k8s-secrets` writes, and nothing reads the vault from inside the cluster. It would matter to a future CSI Secrets Store path.

Terraform writes no diagnostic setting on an attached vault, since `enable_keyvault_diag` follows `create_keyvault` too, and a vault owned by a platform team almost certainly collects AuditEvent already.

`keyvault_name` is ignored when attaching. `existing_keyvault_name` is the name, with no fallback: leaving it empty fails the plan instead of quietly deriving `langsmith-kv{identifier}` and creating a vault nobody asked for.

> **Attach to a vault dedicated to this deployment.** Microsoft recommends [one vault per application, per environment, and per region](https://learn.microsoft.com/en-us/azure/key-vault/general/secure-key-vault), because grouping unrelated secrets into one vault widens the blast radius of a compromise, and vault-level RBAC is what grants read access to every secret in it. A vault shared with the customer's other applications adds two failures this module can't prevent: secret names like `postgres-admin-password` colliding with theirs, where a write lands as a new version and breaks their app silently, and a `terraform destroy` that deletes secrets belonging to something else.

Pass 1 installs cert-manager and KEDA. Helm will not adopt a release it does not own, so on a cluster already running either one the install fails on CRDs that are already registered, partway through an apply that has already built Azure resources. Turn off whichever the cluster provides:

```hcl
install_cert_manager = false   # cluster already runs cert-manager
install_keda         = false   # cluster already runs KEDA
```

Both default to `true`. Something still has to provide the component: the LangSmith Deployments operator scales agent deployments through KEDA, and cert-manager is what issues and renews the certificate. Neither is replaced by turning the flag off. With `install_keda` on, Terraform also creates the NetworkPolicy `allow-keda-to-postgres`, which admits the `keda` namespace to the LangSmith namespace on TCP 5432: each agent deployment's ScaledObject polls that deployment's PostgreSQL, which runs in the LangSmith namespace under its default-deny policy. A KEDA you install yourself needs the same rule for its own namespace. With `ingress_controller = "envoy-gateway"` and `tls_certificate_source = "letsencrypt"`, the cluster's cert-manager must also run with Gateway API support enabled: Terraform turns that on only for the cert-manager it installs.

`install_cert_manager = false` rules out `tls_certificate_source = "dns01"`, and Terraform rejects that pair at plan. The DNS-01 solver reaches the Azure DNS API as a Managed Identity, bound to the pod by a workload-identity annotation Terraform adds to the service account of the release it installs; a cert-manager it did not install has no such annotation, so every ACME challenge would fail on an Azure auth error. Use `letsencrypt` (HTTP-01 needs no Azure credential and works through any cert-manager), or `none` with your own ClusterIssuer.


### Private endpoints and central private DNS zones

For networks that require private endpoints and keep their `privatelink` zones in a central hub:

```hcl
# Blob: both storage accounts, public endpoint off.
storage_private_endpoint_enabled = true
storage_private_dns_zone_id      = "/subscriptions/<hub-sub>/resourceGroups/<dns-rg>/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"

# Key Vault: the vault this module creates, public network access off.
keyvault_private_endpoint_enabled = true
keyvault_private_dns_zone_id      = "/subscriptions/<hub-sub>/resourceGroups/<dns-rg>/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"

# PostgreSQL Flexible Server (VNet integration): register in the central zone.
postgres_private_dns_zone_id = "/subscriptions/<hub-sub>/resourceGroups/<dns-rg>/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com"
```

- **A supplied zone replaces the module's own.** For each `*_private_dns_zone_id` you set, Terraform creates no zone and no virtual network link. Linking the zone to every network that must resolve these names stays with the zone's owner.
- **An empty zone ID** creates the zone in the deployment resource group and links it to the VNet, as before.
- **Supplied zones fit a VNet the zone's owner already links** (`create_vnet = false`). With `create_vnet = true` the VNet exists only once the apply has created it, so nothing in it resolves the zone's records until the owner adds the link, and a Key Vault secret write from inside that VNet fails until then.
- **PostgreSQL** stays in VNet-integration mode (a delegated subnet); the zone input only changes where its record lives. The SmithDB metastore uses the same zone.
- **Moving an existing server to a supplied zone** is an in-place update in azurerm (`private_dns_zone_id` is not ForceNew in v4.65.0 or v4.81.0), and the zone and link the module created are then deleted. Azure refuses the change while high availability is on (Microsoft Learn, "Network with private access (virtual network integration)", updated 2026-09-06), so turn `postgres_high_availability` off for that apply, or set the zone before the first one.
- **Key Vault with the endpoint on** is reachable only from networks that resolve its `privatelink.vaultcore` record, and that includes the machine running `terraform plan`, `apply` and `make seed-secrets`. It applies only with `create_keyvault = true`.
- **Permissions:** registering in a zone you don't own needs `Microsoft.Network/privateDnsZones/join/action` on it, and the grant can take tens of minutes to take effect. See [PERMISSIONS.md](PERMISSIONS.md#private-dns-zones-you-own).

### Deploying into an existing resource group

Set `create_resource_group = false` to deploy into a resource group someone else created, typically one a platform team hands out with the deployer's rights granted on that group alone. Terraform reads the group and changes nothing about it: its tags, locks, and policy assignments stay as its owner configured them, and `terraform destroy` removes the LangSmith resources and leaves the group in place.

```hcl
create_resource_group        = false
existing_resource_group_name = "platform-langsmith-rg"
```

`resource_group_name` is refused when attaching, and `existing_resource_group_name` has no fallback: leaving it empty fails the plan instead of deriving a name and creating a group. Every resource still deploys to `location`, whatever region the group itself records, since a group's region only says where its metadata lives.

An existing deployment picks up this release as a `moved` block on its resource group, with nothing replaced. To hand a group Terraform created over to its new owner, set `existing_resource_group_name` to the same name and remove the group from state first, so Terraform forgets it rather than deleting it:

```bash
terraform state rm 'azurerm_resource_group.resource_group[0]'
```

---

### Deploying to Azure Government

Set the cloud in `terraform.tfvars` and point the Azure CLI at the same one before `make preflight`:

```hcl
azure_environment = "usgovernment"
location          = "usgovvirginia"
redis_source      = "in-cluster"
```

```bash
az cloud set --name AzureUSGovernment
az login
```

`azure_environment` sets the `azurerm` and `azapi` provider environment and picks the names that differ between the clouds:

| | `public` (default) | `usgovernment` |
|---|---|---|
| PostgreSQL private DNS zone | `privatelink.postgres.database.azure.com` | `privatelink.postgres.database.usgovcloudapi.net` |
| Blob private DNS zone | `privatelink.blob.core.windows.net` | `privatelink.blob.core.usgovcloudapi.net` |
| Key Vault private DNS zone (with `keyvault_private_endpoint_enabled`) | `privatelink.vaultcore.azure.net` | `privatelink.vaultcore.usgovcloudapi.net` |
| Public IP DNS label | `<label>.<region>.cloudapp.azure.com` | `<label>.<region>.cloudapp.usgovcloudapi.net` |
| Blob endpoint in Helm values | chart default | `azureStorageServiceUrlOverride` from the `storage_blob_endpoint` output |
| cert-manager `azureDNS` environment | `AzurePublicCloud` | `AzureUSGovernmentCloud` |

The zone names are Microsoft's recommended names from the [private endpoint DNS reference](https://learn.microsoft.com/azure/private-link/private-endpoint-dns#government). `make preflight` fails when the CLI's active cloud does not match `azure_environment`.

Limits in Azure Government:

- **No Azure Managed Redis.** The service is not offered there, so `redis_source = "external"` is refused at plan. Use `in-cluster`, or point the chart at a Redis you run. The same applies to the Sandboxes JuiceFS Redis: with `enable_sandboxes = true`, set `sandbox_juicefs_redis_source = "in-cluster"` or `"external"`. See [Sandboxes](#sandboxes)
- **PostgreSQL high availability.** Check which HA modes the region offers before setting `postgres_high_availability = true`; a region with only `SameZone` takes `postgres_high_availability_mode = "SameZone"` (#291)
- **SmithDB metastore needs a password.** SmithDB requests its Entra token for the commercial Azure scope, which a Government Flexible Server refuses (LG-913), so `enable_smithdb = true` without `TF_VAR_smithdb_metastore_admin_password` is refused at plan. See [SMITHDB.md](SMITHDB.md)
- **PostgreSQL 18 for SmithDB is unconfirmed.** The SmithDB metastore pins PostgreSQL 18, and Microsoft's [general availability announcement](https://techcommunity.microsoft.com/blog/adforpostgresql/postgresql-18-now-ga-on-azure-postgres-flexible-server/4469802) covers public regions only. Before `enable_smithdb = true`, check that the region offers it: `az postgres flexible-server list-skus --location usgovvirginia` from a Government subscription

**The state backend needs the cloud too.** `azure_environment` configures the providers, not the `azurerm` backend, which Terraform initializes before it reads any variable. A state storage account in Government needs `environment = "usgovernment"` in the `backend "azurerm"` block, or `ARM_ENVIRONMENT=usgovernment` in the shell that runs `terraform init`.

The scripts (`make init-values`, `make deploy`, the quickstart wizard) read the cloud from the `azure_environment` output once the infrastructure is applied, then from `terraform.tfvars`, then from `TF_VAR_azure_environment`. The wizard keeps Redis in-cluster in Government.


### Private API server and Entra-only access

Some landing zones' Azure Policy requires a private API server, Entra ID with Azure RBAC, local accounts disabled, or a control-plane identity the network team grants in advance. Each setting is off by default and independent of the others:

```hcl
aks_private_cluster_enabled = true
aks_private_dns_zone_id     = "/subscriptions/.../resourceGroups/<dns-rg>/providers/Microsoft.Network/privateDnsZones/privatelink.<region>.azmk8s.io"   # Government: privatelink.<region>.cx.aks.containerservice.azure.us

aks_entra_only                   = true
aks_entra_admin_group_object_ids = ["<entra-group-object-id>"]

aks_control_plane_identity = "user"
```

| Variable | Effect |
|---|---|
| `aks_private_cluster_enabled` | The API server gets a private endpoint in the cluster VNet and no public address. Refused alongside `aks_authorized_ip_ranges`, which filters the public endpoint |
| `aks_private_dns_zone_id` | Empty or `System`: AKS creates the private zone in the node resource group. `None`: AKS creates no zone, and the module turns on the public FQDN, which Azure requires with `None`: the API server's name resolves through public DNS to its private IP, so the nodes' and operators' DNS must resolve public names. A zone ID: AKS registers the API server in your zone, which requires `aks_control_plane_identity = "user"` |
| `aks_entra_only` | Entra ID integration with Azure RBAC for Kubernetes authorization, and local accounts disabled |
| `aks_entra_admin_group_object_ids` | Entra groups granted cluster-admin. Requires `aks_entra_only` |
| `aks_control_plane_identity` | `system` (default): AKS creates a system-assigned control-plane identity. `user`: the control plane runs as a user-assigned identity, `<cluster_name>-control-plane` in the deployment's resource group |
| `aks_control_plane_identity_id` | An existing user-assigned identity to use instead of the one Terraform creates. Requires `aks_control_plane_identity = "user"`, and is required when `aks_control_plane_identity_manage_grants` is false |
| `aks_control_plane_identity_manage_grants` | Whether Terraform grants the user-assigned identity its roles. Defaults to `create_vnet`: Terraform grants on a VNet it built, and leaves a supplied VNet's grants to its owner |
| `aks_network_owner_checks` | Default `true`. `false` skips two plan-time reads of a supplied network: the route table, which feeds the default-route refusal and the warnings for a missing default route and for service-tag-only egress, and the control-plane identity's direct role assignments. Use it when the deploying identity cannot read the route table, or when the owner grants the identity through group membership, which the direct-assignment check cannot see. Azure still checks both at create |

The zone's name has to match the cloud and `location`, and plan refuses one that doesn't: `privatelink.<location>.azmk8s.io` in commercial Azure, and `privatelink.<location>.cx.aks.containerservice.azure.us` in Azure Government (for example `privatelink.usgovvirginia.cx.aks.containerservice.azure.us`). Either may carry a subzone prefix of up to 32 letters, digits or hyphens, and `private.` replaces `privatelink.` with API Server VNet integration. Microsoft's private-endpoint DNS table lists `privatelink.<region>.azmk8s.io` for Government too, but AKS in Government refuses that name at cluster create.

AKS uses the user-assigned identity's roles while it creates the cluster. [PERMISSIONS.md](PERMISSIONS.md#control-plane-identity-grants) lists them and the steps for a VNet whose owner grants them.

The apply host needs three things on top of the [prerequisites](#prerequisites):

- **A network path to the private endpoint.** On a private cluster, run Terraform and `make deploy` from a host in the cluster VNet or a peered one, or over a VPN, with DNS that resolves the private zone
- **`kubelogin` on `PATH`, for an Entra cluster.** The cluster issues no client certificate, so the providers and the `make` scripts fetch an Entra token through `kubelogin` as the identity `az` is signed in as
- **Cluster-admin for that identity, for an Entra cluster.** Put it in a group in `aks_entra_admin_group_object_ids`, or assign it `Azure Kubernetes Service RBAC Cluster Admin` on the cluster

Set the private settings before the first apply. Azure cannot make an existing API server private or public, or move it to another zone, so the provider would replace the cluster and everything installed on it. Terraform compares the request with the cluster at plan time and refuses either change.

Azure turns Entra integration on in place and cannot turn it off, so Terraform refuses `aks_entra_only = false` on a cluster that has it. To turn it on for an existing cluster, make that change in an apply of its own, with nothing else changing. That apply still authenticates with the certificate, which stops working once the cluster update disables local accounts, so a Helm or Kubernetes change in the same apply fails with a 401. The next plan switches to `kubelogin`.

Set the control-plane identity before the first apply too. Azure moves a control plane to another identity in place, but the roles the old identity holds do not move with it, so Terraform refuses a change to `aks_control_plane_identity` or `aks_control_plane_identity_id` on an existing cluster.

## Prerequisites

### Required tools

```bash
# Azure CLI (>= 2.50)
brew install azure-cli
az --version

# Terraform (>= 1.11.0)
brew tap hashicorp/tap && brew install hashicorp/tap/terraform
terraform version

# kubectl
brew install kubectl
kubectl version --client

# Helm (>= 3.12)
brew install helm
helm version

# kubelogin, only for an Entra cluster (aks_entra_only, or an attached cluster with Entra ID)
brew install Azure/kubelogin/kubelogin
kubelogin --version
```

### Required Azure RBAC

The identity running Terraform needs the following roles on the subscription:

| Role | Purpose |
|------|---------|
| `Contributor` | Create and manage all Azure resources |
| `Role Based Access Control Administrator` | Create role assignments for Key Vault, Blob, and cert-manager managed identities |

`Owner` covers both. `User Access Administrator` works in place of `Role Based Access Control Administrator` but grants more than the deployment needs. Contributor alone is insufficient: the deployment grants roles to its own managed identities and fails partway through without one of the role-assignment roles.

Holding the role is not the same as being able to use it. A PIM-eligible role grants nothing until it is activated, an ABAC condition on the grant can restrict which roles you may assign, and a deny assignment from a landing zone or managed application overrides every grant including Owner. `make preflight` reports all three, so run it rather than reasoning from the role list in the portal. It also prints the time remaining on an active PIM activation: a window that expires mid-apply is a distinct failure from never having activated, and both surface as a 403.

For the full permission inventory, the role assignments the deployment creates, and how to restrict which roles the deployer may assign, refer to [PERMISSIONS.md](PERMISSIONS.md).

Some subscriptions delegate `Microsoft.Authorization/roleAssignments/write` through an ABAC condition on `principalType` instead of granting UAA outright. There the apply fails with a generic 403 even though the permission is present. `terraform_principal_type` fixes the case where the condition admits the deployer's own type; where it admits only `ServicePrincipal` and the deployer is a human, no value of that variable satisfies it and the way through is `keyvault_manage_terraform_admin_assignment = false`. `make preflight` reads the condition and says which case you are in. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### Required outbound access

LangSmith needs HTTPS egress from the cluster to **`beacon.langchain.com`** for license verification and usage reporting, unless it runs in [offline mode](https://docs.langchain.com/langsmith/self-host-egress). With the default `aks_outbound_type = "loadBalancer"`, nodes reach the internet through the cluster load balancer's outbound rules, so a stock deployment works. What breaks it is a firewall or network virtual appliance in the path: a user-defined route on the AKS subnet, or `aks_outbound_type = "userDefinedRouting"` (see [Egress through your network](#egress-through-your-network)). Turning off default outbound access on the subnet does not break it on its own, because `loadBalancer` outbound is an explicit method that keeps working on a private subnet. Permit `beacon.langchain.com:443` on that firewall before the first deploy.

Beacon is not the only destination such a firewall has to allow. The cluster also pulls images: LangSmith's from `docker.io`, and the add-ons Terraform installs from their own registries. It reaches Let's Encrypt when `tls_certificate_source = "letsencrypt"`. AKS itself needs the destinations in Microsoft's [required outbound network rules](https://learn.microsoft.com/azure/aks/outbound-rules-control-egress).

With an `lcl_` license key this is a startup dependency, not only a reporting one. `platform-backend` exchanges the key with Beacon before it starts and caches the result in Redis. A first install has no cache, so when Beacon is unreachable `platform-backend` refuses to start, logging `failed to fetch license and no cached license available`, and the services behind it crash-loop. A later outage falls back to the cached license, but only until that license expires: it carries its own expiry date, after which `platform-backend` needs Beacon again.

To check the path from inside the cluster before `make deploy`:

```bash
kubectl run beacon-check --rm -i --restart=Never --image=curlimages/curl -- \
  curl -sS -o /dev/null -w '%{http_code}\n' https://beacon.langchain.com
```

Any HTTP status, such as `200` or `404`, means the cluster reached Beacon. `000` is not a status: curl made no connection at all, which means a timeout, a refused connection or a TLS failure, so something on the path is dropping or intercepting the traffic. Allow Beacon by name, with an FQDN or application rule. The IP table on LangSmith Cloud's documentation page lists LangSmith Cloud's own outbound addresses, not Beacon's, so it is no substitute.

### Authenticate

```bash
az login
az account set --subscription <your-subscription-id>
az account show   # verify correct subscription
```

To deploy as a service principal instead, from CI or from a subscription that will not grant these roles to a user, see [Run as a service principal](PERMISSIONS.md#run-as-a-service-principal).

---

## Upgrading an existing deployment

For version upgrades, follow the [official LangSmith upgrade guide](https://docs.langchain.com/langsmith/self-host-upgrades) and contact [LangChain Support](https://support.langchain.com) for assistance. The notes below cover changes to the Azure Terraform module.

The LangSmith application secrets used to be Terraform-managed, which persisted their plaintext in Terraform state. They are now written directly to Key Vault by `make seed-secrets`, and Terraform manages only the vault and its RBAC.

If you deployed before this change:

1. **Upgrade Terraform to >= 1.11.** That is the floor for every module in this repo; the keyvault module also needs the `removed` blocks it added in 1.7.
2. **Run `make apply`.** The `removed` blocks drop the seven secrets from state with `destroy = false`, so the values stay in Key Vault and running pods are unaffected. Nothing is deleted.
3. **Run `make clean`** whenever you next tear down, or delete `infra/.api_key_salt`, `infra/.jwt_secret`, `infra/.deployments_key`, `infra/.agent_builder_key`, `infra/.insights_key`, and `infra/.polly_key` by hand. `setup-env.sh` no longer writes these plaintext files, but existing ones are not removed automatically.
4. **Rotate at your discretion.** Values that were in Terraform state are still valid and nothing forces a rotation, but anyone who could read your state file has seen them. Rotate with `make keyvault set <name> <value>` followed by `make k8s-secrets`, keeping in mind that rotating the API key salt invalidates every API key, the JWT secret drops every session, and a Fernet key makes existing encrypted data unreadable.

`make seed-secrets` is a no-op on an already-populated vault, so running it on an upgraded deployment is safe.

Insights and LangSmith Chat (Polly) now deploy only when enabled. To keep them on an existing deployment, set `enable_insights = true` and `enable_polly = true` in `terraform.tfvars`, then run `make init-values` before the next `make deploy`. The frontend Service also drops its own public IP, so LangSmith is reachable only through the ingress.

Run `make apply` before `make deploy` after this change. `init-values.sh` now reads the `redis_cluster_enabled` output and the two new keys in `langsmith-redis-secret`, and on state from before this change it stops with "Run terraform apply first" rather than render the wrong Redis client. The clustering policy itself has not changed: the module has provisioned Azure Managed Redis as `OSSCluster` since it gained the service, and the chart's cluster client is what that policy needs; the standalone client the values used to render could not follow the server's `MOVED` redirects, which is the ingestion outage #212 fixed. The node URIs carry `ssl_check_hostname=false` because Managed Redis returns node addresses that are not in the endpoint certificate's SAN list; TLS stays on, hostname verification does not.

`keyvault_manage_secrets` needs a state step in either direction on a deployment that already exists: `terraform state rm` before turning it off, `terraform import` before turning it on after `make seed-secrets` wrote the two secrets. Both procedures are in PERMISSIONS.md under "Deploy without Key Vault access".

---

## Naming your deployment

One variable names the deployment. `name_prefix` is appended to every resource
name and doubles as the `environment` tag, so `name_prefix = "prod"` gives
`ls-rg-prod`, `ls-aks-prod`, `ls-kv-prod-<hash>` and tags everything
`environment = prod`. Terraform inserts the separating hyphen, so write `prod`,
not `-prod`. Keep it under about 12 characters; [Resource naming](#resource-naming)
explains the ceiling and where the hash comes from.

Set `environment` explicitly only when the tag needs to differ from the
deployment name, e.g. `name_prefix = "prod-eastus"` with `environment = "prod"`.

**Upgrading from a release that used `identifier`:** rename the variable and keep
the value. `identifier = "-prod"` becomes `name_prefix = "prod"`; the leading
hyphen is now optional, so `"-prod"` also works. Every resource name is
unchanged, so `terraform plan` should report no changes to naming. Leaving
`identifier` in `terraform.tfvars` fails the plan with a message pointing here
rather than silently renaming your resources.

The `environment` tag does change. It used to default to `dev` and accept only
`dev`, `staging`, or `prod`; it now falls back to the deployment name and takes
any value. A deployment that set `identifier = "-prod"` and never set
`environment` re-tags from `dev` to `prod` on the next apply, and one named
`myco` tags `environment = myco`. Terraform updates tags in place, so nothing is
replaced, but cost allocation and Azure Policy rules keyed on the old value stop
matching. Set `environment = "dev"` explicitly to keep the old tag.

### Tags required by Azure Policy

Every resource Terraform creates carries `environment`, `project = "langsmith"`,
and `managed_by = "terraform"`, plus `owner`, `cost_center`, and `product` when you
set them. Put any other key a tag policy requires in `tags`:

```hcl
owner       = "platform-team@example.com"
environment = "prod"
product     = "langsmith"
tags        = { team = "platform" }
```

A key in `tags` overrides the built-in tag of the same name in any case, so
`Environment` replaces `environment`, because Azure tag names are
case-insensitive. `module`, `component`, and `pool` are reserved for the tags
each sub-module sets. `make quickstart` asks for these as "Other tags" in
`team=platform` form, and keeps a `tags` map it cannot parse,
such as one with comments, exactly as written. Changing tags later updates
resources in place, except the SmithDB cache StorageClass, which is replaced.

AKS also creates resources of its own, and they get tags in different ways:

| Created by AKS | Tags it gets |
|---|---|
| Node resource group (`MC_...`), its load balancer, outbound public IP, NSG, route table, and managed identities | The cluster's tags ([AKS tags](https://learn.microsoft.com/en-us/azure/aks/use-tags)) |
| Node pool scale sets and their VMs | Each node pool's tags, which the module sets to the same set |
| SmithDB cache disks | The `tags` parameter of the SmithDB cache StorageClass, which the module sets to the same set. A tag change replaces the StorageClass, and disks already provisioned keep their old tags |
| Disks for other PersistentVolumeClaims, such as in-cluster Postgres, Redis, or ClickHouse | None. They come from the AKS built-in StorageClasses, which carry no `tags` parameter |
| Public IPs for LoadBalancer Services, such as the ingress controller | Only those in the `service.beta.kubernetes.io/azure-pip-tags` annotation, which the module does not set |

A deny policy that applies to the node resource group therefore blocks those
last two rows: PVCs stay `Pending` and the ingress Service gets no external IP.
Scope the policy to exclude the node resource group, or use `modify`/`append`
in place of `deny` there. The policy also needs to allow the `aks-managed` and
`k8s-azure` tags AKS sets itself ([AKS FAQ](https://learn.microsoft.com/en-us/azure/aks/faq)).

Private DNS zones and Key Vault secrets accept at most 15 tags, and the module uses up
to 7 of them, so keep `tags` to 8 new keys or fewer. The plan fails above that.
With SmithDB on, no tag key can hold a comma or `=`, and no tag value a comma,
because the StorageClass `tags` parameter is a `key=value,key=value` string. The
plan fails on one.

The StorageClass always carries `environment`, `project`, and `managed_by`, so the
first apply of this version replaces the SmithDB cache StorageClass on an existing
deployment, whether or not `tags` is set. The name stays the same, bound volumes
are unaffected, and disks already provisioned stay untagged.

### Keeping deployment config outside this repo

By default the scripts and `make` targets read `terraform.tfvars`,
`secrets.auto.tfvars`, and state from `infra/`, and write generated Helm values
to `helm/values/`. To keep a deployment's config in its own repo, write a
wrapper root module that sources `modules/azure/infra` and re-exports its
outputs, then point the tooling at it:

```bash
export LANGSMITH_INFRA_DIR=/path/to/deployment        # Terraform root: tfvars, secrets, state
export LANGSMITH_VALUES_DIR=/path/to/deployment/helm/values   # generated Helm values
```

The scripts and the examples in `helm/values/examples/` still come from this
repo, and `make init-values` writes the two values files into
`LANGSMITH_VALUES_DIR`, with `langsmith-values-local.yaml` read from there too.
`make apply` refuses to run under `LANGSMITH_INFRA_DIR`, because its
staged `-target` addresses gain the wrapper's module prefix; run
`terraform apply` in the wrapper directory instead.

---

## Deployment Passes

| Pass | What | Make target |
|------|------|-------------|
| **1** | AKS + Postgres + Redis + Blob + Key Vault + cert-manager + KEDA + ClusterIssuer | `make apply` |
| **1.5** | App secrets into Key Vault, then cluster credentials + K8s secrets | `make seed-secrets && make kubeconfig && make k8s-secrets` |
| **2** | LangSmith Helm (17 pods) via shell scripts | `make init-values && make deploy` |
| **3** | + LangSmith Deployments (`enable_deployments = true`) — bump `min_count` to 5 first | `make apply && make init-values && make deploy` |
| **4** | + Fleet (`enable_fleet = true`) — or the deprecated Agent Builder (`enable_agent_builder = true`) | `make init-values && make deploy` |
| **5** | + Insights + Polly (`enable_insights = true`, `enable_polly = true`) | `make init-values && make deploy` |

---

## Ingress Controllers

Set `ingress_controller` in `terraform.tfvars` before `make apply`. See [INGRESS_CONTROLLERS.md](INGRESS_CONTROLLERS.md) for the full TLS compatibility matrix and per-controller setup guide.

| Value | What Terraform installs | Best for |
|-------|------------------------|----------|
| `envoy-gateway` **(default)** | `gateway-helm` OCI chart (Envoy Gateway v1.2.0, ships the Gateway API CRDs) → Azure LB | Standard deployments. Gateway API-native. Use this for quickstart. |
| `istio-addon` | AKS Service Mesh add-on (Azure-managed Istio) | Azure-managed Istio mesh, multi-dataplane, service-to-service mTLS. |
| `istio` | `istio-base` + `istiod` + `istio-ingressgateway` Helm charts | Self-managed Istio. Full mesh + sidecar injection. |
| `agic` | Azure Application Gateway v2 + AKS `ingress-appgw` add-on | Enterprise Azure. Native L7 WAF. HTTP-only or dns01 + custom domain. |

> **Upgrading a deployment that runs ingress-nginx:** 0.18 removed `nginx`. `make plan`,
> `make apply`, `make init-values`, and `make deploy` stop while the Terraform state still holds the
> ingress-nginx release, including on a deployment created on the old `nginx` default. Move it to
> another controller on the previous release first. See [INGRESS_CONTROLLERS.md](INGRESS_CONTROLLERS.md).

---

## DNS + TLS

`dns_label` gives you a free Azure subdomain — `<label>.<region>.cloudapp.azure.com` — with no domain registration or DNS zone needed. `deploy.sh` puts the DNS label on the correct LB service automatically.

**Quickstart default (HTTP, zero setup):**
```hcl
dns_label              = "langsmith-prod"
tls_certificate_source = "none"
```

**A private address instead of a public one:** `ingress_load_balancer = "internal"` puts the ingress controller on a private IP in the cluster's VNet, with no public frontend. It can't be combined with `dns_label` or with `tls_certificate_source = "letsencrypt"`. See [INGRESS_CONTROLLERS.md, "Private ingress"](INGRESS_CONTROLLERS.md#private-ingress).

**Add HTTPS with Let's Encrypt (`envoy-gateway` or self-managed `istio`):**
```hcl
dns_label              = "langsmith-prod"
tls_certificate_source = "letsencrypt"
letsencrypt_email      = "you@example.com"
```

**Custom domain + DNS-01 (all controllers, works behind firewalls) — Validated ✅:**
```hcl
langsmith_domain       = "langsmith.mycompany.com"
tls_certificate_source = "dns01"
letsencrypt_email      = "you@example.com"
create_dns_zone        = true
# After deploy: add ingress_ip = "<lb-ip>" and re-run make apply (creates A record)
```

**dns01 flow:**
1. `make apply` → Terraform creates Azure DNS zone, outputs 4 nameservers
2. At your registrar: add NS records for the subdomain pointing to those 4 nameservers
3. Verify: `dig NS langsmith.mycompany.com @8.8.8.8`
4. `make deploy` → cert-manager issues cert via DNS-01 automatically (Workload Identity writes TXT record to Azure DNS)
5. Get LB IP → add `ingress_ip = "<ip>"` to `terraform.tfvars` → `make apply` (creates A record)
6. `make status` shows exactly what NS and A records to add at each stage

> **Why NS records, not CNAME:** cert-manager must *write* TXT records to the zone to prove ownership.
> That requires Azure DNS to be authoritative for the subdomain — NS delegation grants that authority.
> A CNAME only aliases traffic and does not transfer DNS authority; the DNS-01 challenge will fail.

**Your own certificate (`existing`, all controllers):** for a certificate from your organization's CA, or anywhere Let's Encrypt is not an option.
```hcl
langsmith_domain                = "langsmith.mycompany.com"
tls_certificate_source          = "existing"
langsmith_custom_ca_secret_name = "langsmith-ca"   # only for a private CA, see below
```

1. Put the certificate in a `kubernetes.io/tls` Secret named `langsmith-tls` in the LangSmith namespace. The PEM file holds the leaf first, then the intermediates; its SANs must include `langsmith_domain`.
   ```bash
   kubectl -n langsmith create secret tls langsmith-tls --cert=fullchain.pem --key=privkey.pem
   ```
2. `make init-values` writes the Ingress `tls:` entry for that Secret, with no cert-manager annotation. The Envoy Gateway Gateway references the same Secret, and `make deploy` copies it to the Istio gateway's namespace for `istio` and `istio-addon`. `langsmith_domain` alone is enough for every controller; `dns_label` is not needed.
3. `make deploy` checks the Secret exists and is `kubernetes.io/tls` before it runs Helm, and stops with the command above if not.
4. **Renewal is yours:** replace the Secret with the new certificate. Envoy Gateway picks it up without a restart; with `istio` or `istio-addon`, re-run `make deploy` so the gateway's copy is refreshed.

**A private CA needs one more Secret** if LangSmith's pods call anything that CA signed, such as an OIDC provider or a Postgres or ClickHouse server. Browsers trust your CA through your organization's devices; the pods do not. Give them the CA bundle (root and intermediates, PEM) as `langsmith_custom_ca_secret_name`. `init-values.sh` sets the chart's `config.customCa` from it, and `deploy.sh` checks it before Helm runs:
```bash
kubectl -n langsmith create secret generic langsmith-ca --from-file=ca.crt=ca-bundle.pem
```
The key defaults to `ca.crt` (`langsmith_custom_ca_secret_key`).

- **Which pods get it:** the chart mounts the bundle and sets `SSL_CERT_FILE` in backend, platform-backend, host-backend, queue, ingest-queue, listener and playground; in the Insights, Polly and Fleet workloads, agent-gateway, presidio-analyzer and the sandbox host when those are enabled; and in the migration and bootstrap Jobs.
- **Which pods do not:** the frontend, the operator, and the agent deployments the operator creates. If those must trust the CA, they need wiring this module does not yet do.
- **It replaces the default trust store** for those pods, so include a public CA as well if they also reach public endpoints, such as Beacon for an online license.

> ⚠️ **`letsencrypt` (HTTP-01) only works with `istio` (self-managed) and `envoy-gateway`.**
> `istio-addon` and `agic` do not create an IngressClass, so the ACME solver cannot receive traffic.
> For those controllers, use `dns01` with a custom domain, `existing` with your own certificate, or `none` for HTTP-only.
>
> See [INGRESS_CONTROLLERS.md](INGRESS_CONTROLLERS.md) for the full compatibility matrix and validated paths.

---

## Command Glossary

All commands run from `terraform/azure/`. Run `make help` to see the list at any time.

---

### `make quickstart` — Interactive setup wizard
**Script:** `infra/scripts/quickstart.sh`

Guided questionnaire that generates `infra/terraform.tfvars` from scratch. Mirrors the AWS quickstart experience.

- Quick setup is the default. It asks for the profile, cloud, subscription, deployment name, region, and an optional custom domain with its Let's Encrypt email, then takes the profile's defaults for everything else and opens the review summary. Answer `n` to walk through all 10 sections instead
- Sections: profile → subscription/naming → networking → AKS sizing → ingress controller → DNS/TLS → backend services → Key Vault → sizing profile → security add-ons
- Each section has explanatory context (`_hint` lines) to guide the right decision — cost estimates, compatibility notes, trade-offs
- Between sections: `Enter` continues, `b` goes back a section, `r` jumps to the review summary, `q` saves and quits
- After the last section, or after quick setup: shows a full summary table and lets you re-run any section by number before writing the file (no need to restart from scratch)
- Answers are checkpointed to `infra/.quickstart-state` after every section, so quitting or losing the terminal costs at most the section you were on. The next run offers to resume, and every prompt is prefilled with your previous answer. The checkpoint is deleted once `terraform.tfvars` is written
- Re-running against an existing `terraform.tfvars` offers to load its values as answers, so you can change one setting without retyping the rest
- Auto-detects Azure subscription ID from `az account show`
- Validates deployment name format (`prod`, `staging`, `myco`)
- Supports all 4 ingress options: `envoy-gateway` (default), `istio-addon`, `istio`, `agic`
- Sends you back to the TLS choice on `istio-addon + letsencrypt` or `agic + letsencrypt`, which Terraform rejects
- Prints a Next Steps summary with exact commands, including dns01 NS delegation steps when applicable
- `ARGS="--yes"` is for CI and scripts: it skips the prompts and writes the profile's defaults. Dev runs Postgres, Redis, and ClickHouse in-cluster over HTTP at `langsmith-<name>.<region>.cloudapp.azure.com`; `--profile prod` uses external Postgres and Redis with production sizing. `--subscription`, `--location`, `--name`, `--dns-label`, and `--domain` with `--email` override the defaults; `--help` lists them. It writes new deployments only and refuses to run over an existing `terraform.tfvars` or checkpoint

> **Run this first** on a new deployment. After it completes, run `source infra/scripts/setup-env.sh` to set up secrets.

---

### `make test-quickstart` — Unit tests for the wizard's resume layer, `--yes`, and quick setup
**Script:** `infra/scripts/test-quickstart-state.sh`

Exercises the checkpoint round-trip, the `_STATE_KEYS` whitelist that guards it, seeding the wizard from an existing `terraform.tfvars`, the `--yes` path's output and input validation, and quick setup driven by scripted answers. Runs in a temp directory with no Azure calls, so it is safe to run anywhere; your own `terraform.tfvars` is never read or written.

One check is worth knowing about when you rename a wizard variable: `_load_state` silently drops any key missing from `_STATE_KEYS`, so a rename that lands in `_load_tfvars` but not in the whitelist loses that answer on resume with no error. The test scrapes every variable `_load_tfvars` assigns and fails if one is not whitelisted.

---

### `make keyvault` — Key Vault secret manager
**Script:** `infra/scripts/manage-keyvault.sh`

Interactive menu and non-interactive CLI for managing LangSmith secrets in Azure Key Vault, without re-running `setup-env.sh`.

**Interactive mode (default):** `make keyvault` — presents a numbered menu.

**Non-interactive mode:**
```bash
make keyvault list                                          # list all secrets with timestamps
make keyvault get langsmith-license-key                     # read a secret
make keyvault set langsmith-admin-password 'NewP@ss!'       # update a secret
make keyvault validate                                      # check all required secrets exist
make keyvault diff                                          # compare KV vs K8s secret
make keyvault delete langsmith-deployments-encryption-key   # soft-delete (recoverable 90d)
```

Key behaviors:
- Resolves Key Vault name from `terraform output keyvault_name` → falls back to `_derive_kv_name` in `infra/scripts/_common.sh`, which mirrors the naming scheme
- `validate` — checks all 4 required secrets exist and are non-empty; validates admin password symbol requirement
- `diff` — compares Key Vault values vs `langsmith-config-secret` K8s secret key-by-key
- Warns on `langsmith-api-key-salt` and `langsmith-jwt-secret` (stable secrets — changing them invalidates all API keys / sessions)
- `delete` requires typing the full secret name for stable secrets, `y/N` for others
- After `set`, reminds to run `make k8s-secrets` to sync to K8s

---

### `make setup-env` — Bootstrap Terraform inputs
**Script:** `infra/scripts/setup-env.sh`

Collects the values Terraform itself needs and writes them to `infra/secrets.auto.tfvars` (gitignored, chmod 600). Terraform picks this file up automatically — no shell exports needed.

- Prompts for the PostgreSQL admin password, the LangSmith license key, and the admin email
- Rejects a license key that is not one, and re-asks. Two shapes pass: an `lcl_` key, or an offline three-part token. A pasted share URL is named as such, because that is the mistake that otherwise reaches the pod as a base64 error
- Skips any prompt whose env var is already set (`LANGSMITH_PG_PASSWORD`, `LANGSMITH_LICENSE_KEY`, `LANGSMITH_ADMIN_EMAIL`)
- On a re-run, offers the value already in `secrets.auto.tfvars` as each default — press Enter to keep it. Secrets are shown as their last four characters only. If the file is gone, the license key comes back from Key Vault
- Resolves the Key Vault name from `terraform output keyvault_name`, falling back before the first apply to `_derive_kv_name` (`infra/scripts/_common.sh`), which mirrors `local.keyvault_name` — e.g. `ls-kv-demo-a1b2c3` with `unique_resource_names = true`, or `langsmith-kv-demo` without. The output is what covers `create_keyvault = false`, where the name is the customer's and nothing derives it
- **Read-only against Key Vault** — never writes to it. `make seed-secrets` is the only writer

Only two secrets reach Terraform, because Terraform needs them to build something and would hold them in state either way: the Postgres password (it creates the flexible server) and the license key (the `k8s_bootstrap` module creates the `langsmith-license` K8s secret from it). Everything else is seeded by `make seed-secrets`.

> Run this before `make plan` or `make apply`.

---

### `make seed-secrets` — Write app secrets into Key Vault
**Script:** `infra/scripts/seed-keyvault-secrets.sh`

Writes the LangSmith application secrets directly into Key Vault via `az`, after `make apply` has created the vault. These never pass through Terraform, so they never land in Terraform state — the same split the AWS module uses with SSM and the GCP module uses with Secret Manager.

Seeds these secrets, which Terraform never sees:

| Secret | Source |
|---|---|
| `langsmith-admin-password` | Prompted, or `$LANGSMITH_ADMIN_PASSWORD` |
| `langsmith-api-key-salt` | Generated (`openssl rand -base64 32`) |
| `langsmith-jwt-secret` | Generated (`openssl rand -base64 32`) |
| `langsmith-deployments-encryption-key` | Generated (Fernet) |
| `langsmith-agent-builder-encryption-key` | Generated (Fernet) |
| `langsmith-insights-encryption-key` | Generated (Fernet) |
| `langsmith-polly-encryption-key` | Generated (Fernet) |
| `langsmith-sandbox-callback-signing-jwk` | Generated (Ed25519 JWK), only with `enable_sandboxes = true`. Needs OpenSSL 3, as [Sandboxes](#sandboxes) describes |

It also seeds `postgres-admin-password` and `langsmith-license-key`, from `secrets.auto.tfvars` or the environment, when the vault does not already hold them. That is what `keyvault_manage_secrets = false` relies on. On the default path Terraform wrote both and the script skips them.

- **Write-once.** An existing secret is never overwritten, so the script is safe to re-run and seeds only what is missing. Rotating any of these breaks a running deployment: a new API key salt invalidates every API key, a new JWT secret drops every session, and a new Fernet key makes existing encrypted data unreadable. Rotate deliberately with `make keyvault` instead.
- **Validates the admin password before storing it:** min 12 characters, with a lowercase letter, an uppercase letter, and a symbol from ``!#$%()+,-./:?@[\]^_{~}``. The Helm chart's auth-bootstrap job rejects a password without a symbol, and it fails ~10 minutes into the release rather than at the point you typed it.
- Requires the **Key Vault Secrets Officer** role on the vault, which `make apply` grants to the deployer identity.
- Set `LANGSMITH_ADMIN_PASSWORD` to run it non-interactively (CI); it exits with a clear error if the password is unset and stdin is not a tty.

> Run this between `make apply` and `make k8s-secrets`. `make deploy-all` includes it.

---

### `make preflight` — Pre-flight validation
**Script:** `infra/scripts/preflight.sh`

Catches the most common problems before you spend 20 minutes on a failing `terraform apply`. It is advisory: `make plan` and `make apply` are the authority. Each check ends in one of three results:

- `[✓]` passed, and `[!]` is advice.
- `[✗]` failed: preflight knows this breaks apply. Only these make `make preflight` exit non-zero.
- `[?]` could not be confirmed from outside, for example an ABAC condition preflight cannot fully read, or DNS that only resolves inside the VNet. `make plan` and `make apply` test these exactly; they do not fail the run.

- Checks `az` CLI version and confirms you are logged in
- Prints the active subscription — prompts you to verify it is correct
- Validates 11 required Azure resource providers are registered (`Microsoft.ContainerService`, `Microsoft.DBforPostgreSQL`, `Microsoft.Cache`, `Microsoft.KeyVault`, `Microsoft.Storage`, and others)
- Reports which identity Terraform will authenticate as, since `ARM_CLIENT_ID`, `ARM_USE_MSI`, and `ARM_USE_OIDC` take precedence over your `az login`, and fails if `ARM_SUBSCRIPTION_ID` or `ARM_TENANT_ID` disagrees with the active `az` account
- Checks RBAC by asking ARM for the decision rather than by matching role names. For that identity, at the subscription and the resource group the deployment creates (or only the group, when `create_resource_group = false` attaches one, which it also confirms exists), it asks whether `Microsoft.Authorization/roleAssignments/write`, its `delete` counterpart, and up to eight resource actions are permitted (`virtualNetworks/write` only when `create_vnet = true`, since a supplied VNet is joined, never written). On a supplied network it asks about role assignments alone, and only at the VNet, subnet or private DNS zone where this configuration grants a role. `roleAssignments/write` is what the role assignments in the storage, Key Vault, DNS, bastion, and AKS modules need, and preflight works out which roles this configuration assigns. One resource action is `Microsoft.Resources/subscriptions/resourceGroups/read`, which plan needs before it needs any write, because refresh reads everything already in state. Deny assignments and ABAC conditions are already applied in the answer, so a refusal names the deny assignment when there is one. checkAccess asks without naming a role, so a grant conditioned on the role definition ID (allowed to assign only listed roles) always reads as refused; preflight then reads that condition and passes when it lists every role this configuration assigns, fails naming the ones it does not, and reports `[?]` when it cannot read it. A refusal is cross-checked against PIM, so a role held but not activated reads as "activate it" rather than "you do not have it"
- When Terraform writes a supplied `aks_subnet_id` (`aks_nat_gateway = "create"` or `manage_byo_subnet_service_endpoints = true`) and that subnet has a route table, checks `Microsoft.Network/routeTables/join/action` on the route table, whose absence fails apply with `LinkedAuthorizationFailed`, and warns when the grant comes only through a group
- Checks the subscription offer type and warns when it is one Azure blocks from provisioning PostgreSQL Flexible Server in high-demand regions, which surfaces as `LocationIsOfferRestricted` well into a long apply
- Maps `postgres_sku_name` and the node pool sizes to the `Microsoft.Compute` vCPU family they draw on (from `az vm list-skus`, falling back to the size name) and fails when that family's quota in the region is 0 or has less headroom than the SKU needs. `az postgres flexible-server list-skus` reports what a region offers, not what the subscription may create, and fresh subscriptions commonly carry a limit of 0 on the v5 families. Also confirms the region carries `redisEnterprise`; Managed Redis capacity itself is not queryable ahead of an apply
- Queries PostgreSQL Flexible Server capabilities for the active subscription and configured region. An empty result fails because the service cannot be created there; a non-empty result also verifies `postgres_version` and `postgres_sku_name`. CLI, permission, stderr, or response-shape failures warn and skip instead of claiming the region is unavailable
- Verifies `terraform.tfvars` exists with `location` and `subscription_id` set, and fails on an `aks_control_plane_identity_id` pasted from `az identity show` with lower-case `/resourcegroups/`, which the provider rejects at plan
- With `keyvault_private_endpoint_enabled = true`, reports whether this machine resolves the vault's `privatelink.vaultcore` zone from a private zone
- Verifies `secrets.auto.tfvars` exists and has a non-empty `langsmith_license_key`
- Checks that `terraform`, `kubectl`, and `helm` binaries are on PATH

> Safe to run at any time with no side effects.

The RBAC verdict comes from `Microsoft.Authorization/checkAccess`, the call the portal's Access control blade makes. It is a preview API with no published specification, so if it stops answering, preflight says so and drops back to checking for Owner or User Access Administrator by name. That fallback cannot see deny assignments, ABAC conditions, or custom roles, so a clean result on it is weaker than a clean result on the primary path. The script tells you which one you got.

---

### `make init` — Terraform init
Runs `terraform init` in `infra/`. Downloads the AzureRM provider, initializes the backend, and updates module sources. Required once per fresh clone and after any provider version change.

---

### `make plan` — Terraform plan
Runs `terraform plan` in `infra/`. Auto-runs `setup-env.sh` first if `secrets.auto.tfvars` is missing. Prints every resource that will be created, changed, or destroyed — no changes are made. Review this output before `make apply`.

---

### `make apply` — Provision Azure infrastructure
Runs `terraform apply` in `infra/` in three targeted stages, each of which shows its plan and asks for confirmation. Pass `ARGS="-auto-approve"` to skip the prompts. Auto-runs `setup-env.sh` if needed. Creates all Azure resources (~15–20 min on first run):

- VNet + subnets (AKS, Postgres, Redis) + private DNS zones
- AKS cluster + node pools + OIDC issuer + managed identity + Workload Identity federated credentials
- Azure DB for PostgreSQL Flexible Server (if `postgres_source = "external"`)
- Azure Managed Redis (if `redis_source = "external"`)
- Azure Blob storage account + container + managed identity
- Azure Key Vault (RBAC mode, soft-delete) + the Postgres password and license key. The eight LangSmith app secrets are seeded separately by `make seed-secrets` so they stay out of Terraform state
- cert-manager, KEDA, ingress controller (Envoy Gateway / Istio / AGIC — based on `ingress_controller` in tfvars)
- For `agic`: Application Gateway v2 + static public IP + AGIC managed identity + Contributor/Reader/Network Contributor role assignments + the AKS `ingress-appgw` add-on
- For `envoy-gateway`: `envoyproxy/gateway-helm` v1.2.0 in the `envoy-gateway-system` namespace, which ships the Gateway API CRDs, and the `ExperimentalGatewayAPISupport=true` feature gate on cert-manager, installed after Envoy Gateway
- `langsmith` namespace + `langsmith-sa` service account

---

### `make destroy` — Destroy Azure infrastructure
Runs `terraform destroy` in `infra/`. Permanently deletes all Azure resources. **Run `make uninstall` first** — if active LoadBalancer services remain, the cluster cannot be deleted and Terraform will timeout.

---

### `make destroy-force` — Destroy without confirmation prompt
Runs `terraform destroy -auto-approve` in `infra/`. Same as `make destroy` but skips the interactive "yes" confirmation — useful in non-interactive shells or CI. **Run `make uninstall` first.**

---

### `make clean` — Remove generated local files
**Script:** `infra/scripts/clean.sh`

Prompts for confirmation, then removes all generated and sensitive local files. Safe to run after a full teardown.

- Removes `infra/terraform.tfvars` and `infra/secrets.auto.tfvars`
- Removes the legacy plaintext dot-files (`.api_key_salt`, `.jwt_secret`, `.deployments_key`, etc.). `setup-env.sh` no longer writes these, but deployments created before the Key Vault seeding change still have them on disk
- Removes `infra/terraform.tfstate` and `terraform.tfstate.backup` (only present when not using remote backend)
- Removes `helm/values/langsmith-values.yaml` and `helm/values/langsmith-values-overrides.yaml` (written by `make init-values`), your `helm/values/langsmith-values-local.yaml`, the sandbox runtime values, and a 0.17 `helm/values/values-overrides.yaml`
- Keeps `terraform.tfvars.example`, `helm/values/examples/`, `helm/values/langsmith-values-local.yaml.example`, and `.terraform/` cache

---

### `make clean-force` — Remove generated local files without confirmation prompt
Same as `make clean` but skips the interactive confirmation — useful in non-interactive shells or after `make destroy-force`.

---

### `make kubeconfig` — Fetch cluster credentials
**Script:** `helm/scripts/get-kubeconfig.sh`

- Reads `aks_cluster_name` and `aks_resource_group_name` from `terraform output`
- Runs `az aks get-credentials --overwrite-existing`, and on an Entra cluster converts the context to the `az` CLI login with `kubelogin convert-kubeconfig`
- Merges the AKS context into `~/.kube/config` and sets it as the active context
- Prints `kubectl get nodes` so you can confirm connectivity immediately

---

### `make k8s-secrets` — Push secrets into the cluster
**Script:** `infra/scripts/create-k8s-secrets.sh`

Bridges Key Vault (Terraform's output) to Kubernetes (Helm's input). Safe to re-run — uses `--dry-run=client | kubectl apply` so it updates in place without recreating the secret.

- Resolves Key Vault name from `terraform output keyvault_name`
- Reads 8 secrets from Key Vault: `api_key_salt`, `jwt_secret`, `langsmith_license_key`, `initial_org_admin_password`, `deployments_encryption_key`, `agent_builder_encryption_key`, `insights_encryption_key`, `polly_encryption_key`, plus `sandbox_callback_signing_jwk` with `enable_sandboxes = true`
- Creates or updates `langsmith-config-secret` in the `langsmith` namespace
- Verifies every key is present and prints a pass/fail for each

> Helm reads this secret via `config.existingSecretName: langsmith-config-secret`. No secrets are stored in Helm values files.

---

### `make init-values` — Generate Helm values from Terraform outputs
**Script:** `helm/scripts/init-values.sh`

Writes the two Helm values files from Terraform outputs and `terraform.tfvars`. Re-running is safe: each run writes both files again from the same inputs, and keeps the existing hostname unless an input overrides it.

- Reads from `terraform.tfvars`: `name_prefix`, `location`, `tls_certificate_source`, `ingress_controller`, `postgres_source`, `redis_source`, `sizing_profile`, `dns_label`, `langsmith_domain`, `enable_*` flags
- Reads from `terraform output`: storage account name, container name, Workload Identity client ID, namespace, admin email, cluster name, and the SmithDB and sandbox outputs
- Determines hostname in priority order: `langsmith_domain` → `dns_label` (→ `<label>.<region>.cloudapp.azure.com`) → AGIC: `terraform output agw_public_ip_fqdn` → existing value in file → interactive prompt
- Sets `ingressClassName` based on `ingress_controller`: `istio`/`istio-addon`→`"istio"`, `agic`→`"azure-application-gateway"`, `envoy-gateway`→Gateway API (`ingress.enabled: false`, `gateway.enabled: true`, `gateway.name: langsmith-gateway`)
- Copies `helm/values/examples/langsmith-values.yaml` to `helm/values/langsmith-values.yaml`
- Merges into `helm/values/langsmith-values-overrides.yaml`, in the order 0.17 layered the files: the values from the outputs (hostname, auth, Blob Workload Identity, Postgres/Redis, ingress/TLS), the example of each enabled feature (`agent-deploys` with `url` and `tlsEnabled`, `agent-builder`, `fleet`, `insights`, `polly`), the LLM Gateway, sandboxes, the `sizing_profile` example, SmithDB, then `langsmith-values-local.yaml`. See [Helm values](#helm-values)

---

### `make deploy` — Deploy LangSmith via Helm
**Script:** `helm/scripts/deploy.sh`

The main deploy command. Handles everything from pre-checks to post-deploy verification.

- Checks the two values files before it touches the cluster: it stops when one is missing or was edited by hand, when an input changed after `make init-values`, or while a 0.17 values file is left in `helm/values` (see [What `make deploy` checks](#what-make-deploy-checks))
- Refreshes kubeconfig via `az aks get-credentials`
- Annotates the correct LoadBalancer service with `service.beta.kubernetes.io/azure-dns-label-name` (read from `dns_label` in tfvars) for `istio-addon` and `istio`
- With `ingress_load_balancer = "internal"`, writes the internal load-balancer annotations into the Envoy Gateway EnvoyProxy, binds the Istio add-on Gateway to the add-on's internal gateway, and puts the subnet and IP annotations on it
- For `envoy-gateway`, creates the EnvoyProxy `langsmith-proxy`, the GatewayClass `langsmith-eg`, and the Gateway `langsmith-gateway` before helm install. The EnvoyProxy puts the DNS label on the proxy LB service when Envoy Gateway creates it. The Gateway has an HTTP listener, plus an HTTPS listener on `langsmith-tls` when TLS is on. It also applies the `langsmith-fleet-streams` HTTPRoute after the chart: the same Gateway, listener and hostname, only the long-running paths, with `timeouts.request: 0s`, because Envoy Gateway's effective 15 s response timeout on the chart's catch-all route resets them mid-response. Those paths are the playground and playground experiments, live experiment results, the prompt canvas, Fleet run streams and the Deployments proxy (`/api-host/v2`); `INGRESS_CONTROLLERS.md` lists the prefixes. Every other path keeps the default. With `enable_deployments` on, the agent-deploys values file sets the operator's `HTTPROUTE_REQUEST_TIMEOUT` to `0s` (`operator.deployment.extraEnv`), so every HTTPRoute the operator creates for an agent deployment (`/lgp/<deployment>/...`) carries `timeouts.request: 0s`, no request timeout, as on `langsmith-fleet-streams`, and agent run streams are not cut at 15 s. The operator rewrites its routes on every reconcile, so an existing install picks it up after `make init-values` and `make deploy`.
- Creates the `letsencrypt-prod` cert-manager `ClusterIssuer` if `tls_certificate_source = "letsencrypt"` (idempotent — skipped if it already exists)
- Runs `preflight-check.sh`: confirms kubectl, helm, az, terraform are on PATH; tests cluster connectivity; updates the `langchain` Helm repo
- Verifies `langsmith-config-secret` exists — auto-creates it from Key Vault if missing
- Reads `enable_*` feature flags from tfvars and validates addon dependencies (agent builder requires deployments)
- Applies exactly two values files: `langsmith-values.yaml`, then `langsmith-values-overrides.yaml`
- Guards against a stuck Helm release: auto-rolls back `pending-upgrade` state before proceeding
- Runs `helm upgrade --install langsmith langchain/langsmith --timeout 20m`
- Waits for core deployments to roll out (`frontend`, `backend`, `platform-backend`, `ingest-queue`, `queue`, and Deployments pods if enabled)
- Annotates the `langsmith-ksa` service account with the Workload Identity client ID. The operator's agent pods run as that account, but they get no Azure identity from it: the account has no federated credential and the agent template sets no Workload Identity label. A pull Secret the infra apply attached (`langsmith_image_pull_secret_name`) stays in place
- Prints the access URL, login email, and the `az keyvault` command to retrieve the admin password

---

### `make deploy-all` — Full deploy in one shot
Runs `apply → kubeconfig → k8s-secrets → init-values → deploy` in sequence. Use after `terraform.tfvars` is fully configured and `make init` has been run.

---

### `make uninstall` — Remove Helm releases
**Script:** `helm/scripts/uninstall.sh`

- Refreshes kubeconfig from Terraform outputs
- Deletes all `lgp` custom resources in the `langsmith` namespace (LangGraph Platform operator-managed deployments) before removing the operator that manages them
- Helm uninstalls `langsmith` with `--wait --timeout 5m`
- For `envoy-gateway`, deletes the Gateway (which removes the proxy LB service and its Azure LB IP), the GatewayClass, and the EnvoyProxy
- Prompts before deleting the `langsmith` namespace

> Run before `make destroy`. Follow with `make clean` to remove local secrets and generated files.

---

### `make status` / `make status-quick` — Health check
**Script:** `infra/scripts/status.sh`

Runs 9 checks and prints a pass/warn/fail for each:

1. **Terraform outputs** — reads cluster name, resource group, Key Vault name
2. **Cluster connectivity** — `kubectl cluster-info`
3. **Nodes** — Ready count vs total count
4. **Bootstrap components** — pod counts for cert-manager, KEDA, and the namespace of the configured `ingress_controller` (`agic` and `none` run no controller pods)
5. **LangSmith pods** — Running/Completed counts; flags anything not in those states
6. **Helm release** — status (deployed / failed / pending-upgrade) and chart version
7. **Ingress + TLS** — ingress hosts (`gateway,httproute` for `envoy-gateway`) and certificate Ready status
8. **Key Vault secrets** — total secret count in the vault _(skipped with `--quick`)_
9. **`langsmith-config-secret`** — key count; warns if fewer than 8 keys _(skipped with `--quick`)_

`make status-quick` skips sections 8 and 9 (no Key Vault API calls) — useful during rollouts when you just want pod counts.

---

### Addon feature flags

Addon passes (3–5) are controlled by flags in `infra/terraform.tfvars`:

```hcl
sizing_profile       = "production"   # minimum | dev | production | production-large
enable_deployments   = true           # Pass 3 — LangSmith Deployments (listener + operator + host-backend)
enable_fleet         = true           # Pass 4 — Fleet, standalone (chart v0.15+; requires enable_deployments)
enable_agent_builder = false          # Pass 4 — Agent Builder UI, LEGACY (superseded by enable_fleet; mutually exclusive)
enable_insights      = true           # Pass 5 — Insights (ClickHouse-backed analytics)
enable_polly         = true           # Pass 5 — Polly AI evaluation (requires enable_deployments)
enable_llm_gateway   = false          # LLM Gateway, private beta (chart 0.17)
enable_gateway_pii_redaction = false  # Presidio PII redaction for gateway traffic (requires enable_llm_gateway)
enable_sandboxes     = false          # Sandboxes (chart 0.17); needs make apply first, see Sandboxes below
```

**Pass 3** requires a node pool scale-up before deploying — operator-spawned pods need headroom. Set `default_node_pool_min_count = 5` and run `make apply` first, then `make init-values && make deploy`.

**Passes 4–5** only need `make init-values && make deploy` — no `terraform apply` required.

#### LLM Gateway

`enable_llm_gateway = true` deploys the chart's `agentGateway`, the
[LLM Gateway](https://docs.langchain.com/langsmith/llm-gateway) (beta; on self-hosted, chart 0.17 only). It lets one
LangSmith API key call models across the providers an organization configures, traces every call, and applies spend and
rate policies centrally. It adds one Deployment and a `/gateway/` path on the LangSmith hostname:

| Client format | Base URL |
|---|---|
| OpenAI Chat Completions, Responses | `https://<langsmith host>/gateway/v1` |
| Anthropic Messages | `https://<langsmith host>/gateway` |

After `make init-values && make deploy`, an organization admin still turns the gateway on for workspaces, adds provider
secrets and grants access, as in [Admin setup](https://docs.langchain.com/langsmith/llm-gateway-admin-setup).

- **Workload Identity.** The gateway pod carries the blob storage settings, so `init-values.sh` gives it the identity
  label and service account annotation, and Terraform federates `<release>-agent-gateway` (and
  `<release>-presidio-analyzer`) with the LangSmith identity. Those two credentials exist whether or not the flag is set,
  so turning the gateway on needs no `make apply` on a cluster applied from this version. On an older cluster, run
  `make apply` once first.
- **Timeouts.** The chart's frontend allows 900 s on `/gateway/` for long model calls, but Application Gateway cuts requests
  at 30 s. `make deploy` gives `/gateway/` an Ingress of its own,
  `<release>-llm-gateway`, copied from the chart's (same class, host, TLS and backend) and carrying a 900 s timeout: Application Gateway's request timeout with `agic`.
  Every other path keeps the controller's default, so a slow request elsewhere is not held for fifteen minutes. Istio sets
  no request timeout by default. With `envoy-gateway` or `none`, `init-values.sh` warns, and the timeout has to be raised
  there. `make uninstall` removes the extra Ingress.
- **Private registries.** The gateway runs from the LangSmith images already in use. PII redaction adds
  `mcr.microsoft.com/presidio-analyzer` (tag in the chart's `images.presidioAnalyzerImage`), which is on Microsoft's
  registry, not Docker Hub. A cluster that pulls through a mirror needs it mirrored too, laid out as the images item
  under [Egress through your network](#egress-through-your-network) says for the images from registries other than
  Docker Hub: `<registry>/presidio-analyzer` by default, `<registry>/mcr.microsoft.com/presidio-analyzer` with
  `langsmith_image_registry_keeps_source_host = true`.
- **PII redaction.** `enable_gateway_pii_redaction = true` adds the Presidio analyzer and turns redaction on for new
  organizations. It requires `enable_llm_gateway = true`; plan and `init-values.sh` both refuse it alone.

#### Sandboxes

`enable_sandboxes = true` turns on LangSmith Sandboxes (chart 0.17), which run agent code in Firecracker microVMs. A
privileged `sandbox-host` pod runs the microVMs on a dedicated `sandboxhost` node pool. The sandbox file system is
JuiceFS: its data goes to a Blob container in the LangSmith storage account, and its metadata goes to a dedicated Azure
Managed Redis.

**Requirements**

- Chart 0.17 or later.
- A LangSmith license with sandbox access. Without it, platform-backend crash-loops with `the LangSmith license does
  not include sandbox access`.
- A VM size with nested virtualization, so the node exposes `/dev/kvm`. The Dsv4, Ddsv4, Dsv5, Ddsv5, and Ddsv6
  families have it.
- Regional vCPU quota in that family for `sandbox_host_max_count` nodes. `make preflight` counts the sandbox pool in its
  quota check.
- OpenSSL 3 on the machine that runs `make seed-secrets`, which generates an Ed25519 callback signing key. The LibreSSL
  that ships with macOS has no Ed25519, so run `brew install openssl@3` and put it first on `PATH`.
- On an attached cluster (`create_cluster = false`), `existing_cluster_node_pools_managed = true`, so Terraform adds the
  `sandboxhost` pool. Otherwise, add a pool with nested virtualization yourself, with the `sandbox.langsmith.com/host=true`
  label and the `sandbox.langsmith.com/host=true:NoSchedule` taint, and set `sandbox_host_min_count` and
  `sandbox_host_max_count` to its bounds. In that setup, every plan warns that Terraform adds no pool.
- In Azure Government, `sandbox_juicefs_redis_source = "in-cluster"` or `"external"`. Government has no Azure Managed
  Redis, so the default `amr` fails the plan there.

**Enable**

1. Set `enable_sandboxes = true` in `infra/terraform.tfvars`.
2. Run `make apply`. Terraform adds the node pool, the JuiceFS Redis, the Blob container, the `sandbox-host` identity, and
   the `juicefs-csi-config` Secret.
3. Run `make seed-secrets`. The script writes `langsmith-sandbox-callback-signing-jwk` to Key Vault.
4. Run `make init-values && make deploy`. `init-values.sh` merges the sandbox values into `helm/values/langsmith-values-overrides.yaml`.
   `deploy.sh` adds the signing key to `langsmith-config-secret`, then waits for the `juicefs-format` Job and the
   `sandbox-host` rollout.

**Host size**

The VM size follows `sizing_profile` unless you set `sandbox_host_vm_size`:

| `sizing_profile` | `sandbox_host_vm_size` |
|---|---|
| `production`, `production-large` | `Standard_D32ds_v5` |
| every other profile | `Standard_D8ds_v5` |

- Set `sandbox_host_vm_size` when the region has no Dv5 quota, for example `Standard_D8ds_v4` or `Standard_D8ds_v6`.
- `sandbox_host_min_count` defaults to `0` and `sandbox_host_max_count` to `5`. `sandbox-host` scales its own
  replicas between those bounds, with a floor of 1. The cluster autoscaler adds a node for each Pending replica, and
  keeps one node for each replica.
- `sandbox-host` keeps one empty host above current demand, so the pool runs one node more than its sandboxes need, up
  to `sandbox_host_max_count`.
- To scale further, raise `sandbox_host_max_count`, then run `make apply`, `make init-values`, and `make deploy`.
- `sandbox_host_os_disk_size_gb` sets each node's OS disk, which holds the JuiceFS cache, and defaults to `200`. A
  change rotates the pool through a temporary pool.
- `sandbox-host` has the pod annotation `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`, so the autoscaler
  does not remove a node that runs sandboxes.
- The `juicefs-format` Job prefers a sandbox node but runs on any Linux node, so it does not wait for the pool to scale
  up from 0.
- For pool settings these variables do not cover, add an `additional_node_pools` entry named `sandboxhost`. It
  replaces the generated pool, so keep the `sandbox.langsmith.com/host=true` label and the
  `sandbox.langsmith.com/host=true:NoSchedule` taint.

**Identity and network**

- `sandbox-host` and the `juicefs-format` Job use their own Workload Identity, `<cluster>-sandbox-host-identity`,
  federated to the `<release>-sandbox-host` ServiceAccount. It holds `Storage Blob Data Contributor` on the JuiceFS
  container and nothing else, because sandbox nodes run untrusted code and the storage account also holds trace data.
  The JuiceFS Secret holds no storage account key.
- `sandbox_juicefs_redis_source` picks where the JuiceFS metadata Redis runs. Losing it loses every sandbox file
  system, whichever source you pick. JuiceFS uses about 300 bytes of Redis memory per file.
  - `amr` (default): a dedicated Azure Managed Redis with `NoCluster` and `NoEviction`, and with zone-redundant HA and
    AOF persistence unless `sandbox_juicefs_redis_high_availability = false`, which turns off both. Its private
    endpoint is in the AKS subnet, so it needs no Redis subnet. Size it with `sandbox_juicefs_amr_sku`.
  - `in-cluster`: a dedicated Redis StatefulSet, `sandbox-juicefs-redis`, in the LangSmith namespace. Use it where
    Azure Managed Redis is not offered, such as Azure Government. It writes an append-only file synced every second,
    runs `noeviction` with `maxmemory` at 80% of `sandbox_juicefs_redis_memory_mb` (default `1024`), and requires a
    password Terraform generates. Its volume, `sandbox_juicefs_redis_storage_gb` (default `16`), is a Premium SSD
    claim, `sandbox-juicefs-redis-data`, on the `sandbox-juicefs-redis-retain<suffix>` class (cluster-scoped, so
    suffixed per deployment like the SmithDB class). Raising the size grows the
    disk in place on the next apply; a claim cannot shrink. Deleting the claim keeps the disk. The disk is in the
    cluster's node resource group, so deleting the cluster deletes it. It runs one replica with no failover: a node
    loss stops sandboxes until the pod reschedules and reattaches its disk, which a zonal disk does only in its own
    zone. Back the disk up, for example with Azure Backup for AKS or a disk snapshot schedule.
    The image is the chart's own `redis:7`, pulled through `langsmith_image_registry` when that is set, in the same
    layout as the chart's Redis; `sandbox_juicefs_redis_image` overrides it. A new password restarts the Redis pod,
    and the next `make deploy` restarts `sandbox-host` with it, so run the apply and the deploy together.
    Traffic to it is `redis://`, not TLS, so the password and the metadata cross the node network in clear text, and
    the node rule below admits the whole AKS subnet. Where pods take their addresses from that subnet (node-subnet
    mode), any pod can open a connection to port 6379 and only the password stops it. Use `external` with a
    `rediss://` URL where that matters.
  - `external`: a Redis you run, given by `sandbox_juicefs_redis_url` (`redis://` or `rediss://`, in
    `secrets.auto.tfvars`). It must run `noeviction`, should write an append-only file, and must accept connections
    from the AKS node subnet, because `sandbox-host` connects from node IPs.
- Changing `sandbox_juicefs_redis_source` on a cluster with sandboxes points JuiceFS at an empty Redis, which loses
  every sandbox file system. Terraform does not move the metadata. Copy it first (for example with `juicefs dump` and
  `juicefs load`), or change the source only before sandboxes hold data. With
  `sandbox_juicefs_redis_prevent_destroy = true`, plan refuses a source change; set the flag to `false` in the same
  edit.
- `sandbox-host` runs on the host network and calls platform-backend on port 1986 from a node IP. platform-backend
  stays under the namespace's default-deny NetworkPolicy, and one more policy admits the nodes on port 1986 alone:
  - With Azure Network Policy Manager, Terraform creates `allow-nodes-to-platform-backend`, which admits the AKS node
    subnet. In node-subnet mode pods draw their addresses from that subnet too, so any pod can reach platform-backend
    on port 1986. Only overlay mode limits it to the nodes.
  - With Cilium, which never matches a node IP by `ipBlock`, `deploy.sh` applies a CiliumNetworkPolicy of the same
    name that admits the `host` and `remote-node` entities, and deletes it when sandboxes are off.
  - With `sandbox_juicefs_redis_source = "in-cluster"`, the same pair admits the nodes to the Redis on port 6379:
    `allow-nodes-to-sandbox-redis`, from Terraform with Network Policy Manager or from `deploy.sh` with Cilium. As
    for platform-backend, in node-subnet mode the Network Policy Manager rule also admits every pod on the subnet.
- `deploy.sh` sets `images.sandboxHostImage.tag` from the chart `appVersion` on each deploy. This replaces any tag set
  in a values file, so the image always follows the chart.
- `sandbox_service_url_base_url` sets the base URL for HTTP services that run inside sandboxes. It needs wildcard DNS
  and TLS for that host.

**Verify**

```bash
kubectl get jobs -n langsmith -l app.kubernetes.io/component=juicefs-format
kubectl rollout status deployment -n langsmith -l app=sandbox-host --timeout=10m
kubectl logs -n langsmith -l app=sandbox-host -c sandbox-host --tail=-1 | grep -i "juicefs mount ready"
```

A failed `juicefs-format` Job with a Blob `403` means the identity label or the federated credential is wrong. Run
`make apply` and `make init-values`, delete the Job, and run `make deploy` again:

```bash
kubectl delete job -n langsmith -l app.kubernetes.io/component=juicefs-format
```

`sandbox-host` builds the default snapshot only at startup. If it starts before platform-backend is running, its logs show
`system snapshot startup retries exhausted`, and every sandbox create fails with `default snapshot did not become ready`.
Restart `sandbox-host` once platform-backend is running:

```bash
kubectl rollout restart deployment -n langsmith -l app=sandbox-host
```

**Disable**

1. Set `enable_sandboxes = false`, then run `make deploy`. The chart removes `sandbox-host` while the Redis and the
   Secret still exist. If `sandbox_juicefs_redis_prevent_destroy = true`, set it to `false` too, or the plan in the
   next step refuses.
2. Run `make apply`. Terraform deletes the node pool, the JuiceFS Redis, the Blob container and its data, and the
   identity.

#### Sandboxes in a separate cluster

`sandbox_runtime_source = "external"` runs `sandbox-host` in a second AKS cluster, so untrusted sandbox code
never shares a node or a cluster with LangSmith. The LangSmith cluster runs the `langsmith` chart with
`sandboxes.external.enabled: true`, and the sandbox cluster runs the `langsmith-sandbox` chart. The JuiceFS
Redis, the Blob container and the `sandbox-host` identity are the same as with the in-cluster runtime. This Terraform is one
way to meet the requirements in the LangSmith docs for a separate sandbox cluster; the charts work without it.

This mode does not yet work in Azure Government or with customer-managed disk keys (`aks_disk_encryption_set_id`); plan
refuses both. **Not supported yet** below lists these gaps and the others.

**What Terraform creates**

- **Cluster:** `<base>-sbox-aks<suffix>` in the same resource group and VNet. It has a `system` pool for the add-ons AKS
  marks critical, and a `sandboxhost` pool sized by the same `sandbox_host_*` variables. AKS's own add-ons cannot
  tolerate the sandbox taint, so the system pool is required (`sandbox_system_node_vm_size`, default
  `Standard_D4s_v5`, and `sandbox_system_node_count`, default 1; use 2 or more in production).
- **Networking:** the cluster runs Azure CNI overlay on `aks_pod_cidr`, so only its nodes take addresses from its subnet.
- **Settings shared with the LangSmith cluster:** the Kubernetes version, tier, OS image, zones, ClusterIP range and API
  server access (private cluster, authorized ranges, Entra-only) follow it. The pod and ClusterIP ranges are private to
  each cluster.
- **Subnet:** `<vnet>-subnet-sandbox` from `sandbox_subnet_address_prefix` (default `10.0.112.0/24`), with the
  `Microsoft.Storage` endpoint. The Blob firewall allowlists it for the JuiceFS container.
- **NSG on that subnet, inbound:**
  - It admits TCP 19190 (`sandbox-host`) from the AKS node subnet only.
  - It admits all traffic from the sandbox subnet and its pod range.
  - It denies the rest of the VNet.
  - Port 19190 carries plain HTTP with sandbox secrets, commands and files, so it stays inside the VNet.
- **NSG on that subnet, outbound,** closed to the rest of the VNet apart from the LangSmith ingress and JuiceFS's Redis
  and Blob:
  - It allows the sandbox subnet and its pod range, and the platform address `168.63.129.16` (DNS and the node agent).
  - It allows TCP 80 and 443 to the LangSmith ingress: the AKS node subnet, plus `ingress_load_balancer_subnet_id`
    when an internal load balancer has a subnet of its own.
  - It allows TCP 10000 to the AKS node subnet, where the JuiceFS Redis private endpoint sits.
  - With `storage_private_endpoint_enabled = true` and a `storage_private_endpoint_subnet_id` other than the AKS node
    subnet, it allows TCP 443 to that subnet. The Blob accounts then have no public endpoint, so JuiceFS reaches its
    container through the private endpoint there. In the AKS node subnet, the default, the 443 allow above covers it.
  - It denies the rest of the VNet. Internet egress stays open: sandboxes need it.
  - The 80, 443 and 10000 allows cover whole subnets. Whatever else listens there on those ports (node-subnet pods,
    and private endpoints such as Key Vault, Blob or LangSmith's own Redis) is reachable from a sandbox node, though it
    still needs its credentials.
- **Bringing your own subnet:** with `create_vnet = false`, pass `sandbox_subnet_id`. Terraform attaches no NSG to it,
  so plan refuses a subnet without one. Give that NSG the same rules in both directions, with one change on a subnet
  whose route table sends `0.0.0.0/0` to a firewall: deny the VNet's address ranges by prefix, not with the
  `VirtualNetwork` service tag. The tag also covers the prefixes of the subnet's user-defined routes, `0.0.0.0/0`
  among them, so a deny to it would block internet egress, and with it image pulls and JuiceFS Blob traffic.
- **Egress:** the sandbox cluster takes `aks_outbound_type` from the LangSmith cluster, so its internet traffic follows
  the same path. With `userDefinedRouting` or `userAssignedNATGateway`, pass `sandbox_subnet_id`: a subnet you own
  that carries the same route table or NAT gateway as `aks_subnet_id`. Plan refuses an external sandbox runtime without it,
  and with `userDefinedRouting` checks that the subnet has a route table.
- **Workload Identity:** the `sandbox-host` identity's federated credential moves to the sandbox cluster's issuer and
  trusts `system:serviceaccount:<sandbox_namespace>:<sandbox_service_account_name>` (`langsmith-sandbox:sandbox-host`
  by default). `init-values.sh` writes the same name into the runtime chart.
- **In the sandbox cluster:** the `sandbox_namespace` namespace and the `juicefs-csi-config` Secret.
- **What the LangSmith cluster loses:** the `sandboxhost` pool, the platform-backend node policy and the JuiceFS
  Secret. `sandbox-host` reaches LangSmith through the ingress.

**Requirements**

- Everything under **Sandboxes** above, except the attached-cluster pool note.
- `langsmith_helm_chart_version` set to one exact version on 0.18 or later, for example `"0.18.0"`.
  - `deploy.sh` installs the newest `langsmith-sandbox` chart with the same appVersion, and stops before either release
    changes if none exists.
  - `deploy.sh` needs `jq` for this.
- An encrypted callback path. `sandbox-host` calls `<scheme>://<hostname>/api` with signed tokens, so the plan refuses
  `ingress_load_balancer = "public"` together with `tls_certificate_source = "none"`. Use either:
  - `ingress_load_balancer = "internal"`, with `langsmith_domain` resolving to the load balancer inside the VNet, or
  - TLS.
- `aks_private_dns_zone_id` empty, `"System"` or `"None"` on a private cluster. A supplied zone needs a user-assigned
  control-plane identity, which the sandbox cluster does not take.
- No `additional_node_pools` entry named `sandboxhost`. In this mode it would land in the LangSmith cluster.
- No `aks_disk_encryption_set_id`. The sandbox cluster takes no disk encryption set yet, so plan refuses it rather than
  encrypt the sandbox nodes' disks, which hold the JuiceFS cache and sandbox images, with platform-managed keys.
- `sandbox_juicefs_redis_source = "amr"`, the default. An in-cluster Redis runs as a ClusterIP Service in the
  LangSmith cluster, which the sandbox cluster cannot reach, and the sandbox subnet's NSG admits only Azure Managed
  Redis's private endpoint inside the VNet, so plan refuses `in-cluster` and `external` in this mode.

**Not supported yet**

- A private image mirror. `langsmith_image_registry` and `langsmith_image_pull_secret_name` reach the `langsmith`
  release only; the runtime chart pulls its images from their default registries.
- Custom CA trust. `aks_custom_ca_trust_certificate_files` reaches the LangSmith cluster only, so `sandbox-host` fails
  TLS on its calls to `https://<hostname>/api` when a private CA signs the LangSmith certificate.
- A user-assigned control-plane identity. The sandbox cluster's identity is system-assigned and exists only once the
  cluster does, so it cannot be granted beforehand on a subnet, route table or private DNS zone in another resource
  group.
- Outbound allows narrowed to the ingress load balancer's address and the JuiceFS Redis endpoint's.
- A JuiceFS Redis other than Azure Managed Redis (`sandbox_juicefs_redis_source = "in-cluster"` or `"external"`).
- Azure Government, which follows from it: Azure Managed Redis is not offered there. The in-cluster runtime works
  there with an in-cluster or external Redis.

**Enable**

1. In `infra/terraform.tfvars`, set:

   ```hcl
   enable_sandboxes             = true
   sandbox_runtime_source      = "external"
   langsmith_helm_chart_version = "0.18.0"
   ```

2. Run `make apply`. Stage 1 creates both clusters.
3. Run `make seed-secrets`. The script writes `langsmith-sandbox-service-auth-secret` to Key Vault, a dedicated secret
   for the calls between LangSmith and the sandbox hosts. The sandbox cluster never holds the API key salt.
4. Run `make k8s-secrets`. The script adds `sandbox_service_auth_secret` to `langsmith-config-secret`. It also writes
   `langsmith-sandbox-runtime` into the sandbox namespace, holding exactly the service-auth secret and the callback
   signing key.
5. Run `make init-values && make deploy`.
   - `init-values.sh` merges the separate-cluster block into `langsmith-values-overrides.yaml`, and writes
     `langsmith-sandbox-values-overrides.yaml`, the runtime chart's values.
   - `deploy.sh` upgrades `langsmith` first, then installs `langsmith-sandbox` in the sandbox cluster.
   - The scripts reach the sandbox cluster through a temporary kubeconfig, so your current context stays on the
     LangSmith cluster.

**Upgrade and uninstall**

- **Upgrades:** bump `langsmith_helm_chart_version`, then run `make init-values && make deploy`. The control plane
  upgrades first and the runtime follows in the same run.
- **Rollback:** roll back the runtime release only.
- **Uninstall:** `make uninstall` removes `langsmith-sandbox` from the sandbox cluster first, then the `langsmith`
  release.
- **One runtime per install:** run exactly one `langsmith-sandbox` release against a LangSmith install. LangSmith
  accepts host reports from one runtime at a time and refuses any other: a refused runtime's hosts never join, and its
  elected `sandbox-host` pod turns not ready.
- **Move from the in-cluster runtime:** set `sandbox_runtime_source = "external"`, then run steps 2 to 5 above. The
  JuiceFS Redis, the Blob container and the identity stay the same, so Sandboxes and snapshots carry over. Before it
  switches the `langsmith` release, `make deploy` copies the in-cluster runtime's proxy CA (`smithbox-proxy-ca`) into
  the sandbox namespace, so Sandboxes that resume from saved memory keep their auth proxy credential injection; a CA
  Secret you copied there yourself, as the LangSmith docs' move steps describe, is used as is. Running Sandboxes stop
  during the switch, and LangSmith accepts the new runtime about 6 minutes after the in-cluster hosts stop reporting.
- **Move back to the in-cluster runtime, or turn Sandboxes off:** this direction is not tested end to end yet. Before
  you change `sandbox_runtime_source` or `enable_sandboxes`, remove the two objects Terraform keeps in the sandbox
  cluster from state. Both go when the cluster is deleted:

  ```bash
  terraform -chdir=infra state rm 'kubernetes_secret_v1.sandbox_cluster_juicefs[0]' 'kubernetes_namespace_v1.sandbox[0]'
  ```

  Without this, plan fails reaching `no-sandbox-cluster.invalid`. Once the sandbox cluster leaves the configuration,
  its Kubernetes provider points there, so it never falls back to your kubeconfig, where the in-cluster runtime's
  namespace has the same name.

**Verify**

```bash
az aks get-credentials -n "$(terraform -chdir=infra output -raw sandbox_cluster_name)" \
  -g "$(terraform -chdir=infra output -raw sandbox_cluster_resource_group_name)" --file sandbox.kubeconfig
KUBECONFIG=sandbox.kubeconfig kubectl get jobs -n langsmith-sandbox -l app.kubernetes.io/component=juicefs-format
KUBECONFIG=sandbox.kubeconfig kubectl rollout status deployment -n langsmith-sandbox -l app=sandbox-host --timeout=10m
```

The kubeconfig file holds cluster credentials, so delete it when you are done.

---

## Helm values

`make deploy` applies two values files, and nothing else except the sandbox-host image tag. AWS, Azure, and GCP use the same two file names.

| File in `helm/values/` | Written by | Holds |
| --- | --- | --- |
| `langsmith-values.yaml` | `make init-values`, on every run | A copy of `examples/langsmith-values.yaml`: the Azure base (Blob Storage with Workload Identity, the secret references) |
| `langsmith-values-overrides.yaml` | `make init-values`, on every run | Everything else, merged into one file: the Terraform outputs, each enabled feature, the sizing profile, SmithDB, and your local file |
| `langsmith-values-local.yaml` | You. No script writes it | Your own changes. Optional. Start from `langsmith-values-local.yaml.example` |

The values files hold no secrets. `make k8s-secrets` and `make deploy` copy them from Key Vault into `langsmith-config-secret`, and the chart reads them from it (`config.existingSecretName`).

`make init-values` merges the overrides file in the order 0.17 layered its files, so a later source wins: the values from the Terraform outputs (hostname, admin email, Blob Storage, Workload Identity for each service account, Postgres and Redis, ClickHouse, ingress and TLS), the example of each enabled feature, the LLM Gateway, sandboxes, the `sizing_profile` example, SmithDB, then `langsmith-values-local.yaml`. The sandbox-host JuiceFS Redis digest applies after every file. The header of the file lists the sources in that order, and the inputs of the file.

### Change a value

1) Put the change in `helm/values/langsmith-values-local.yaml`. `make init-values` merges this file last, so a key in it wins over every other source, the sizing profile included.
2) Run `make init-values`, then `make deploy`.

Do not edit the two generated files. Line 1 of each holds a sha256 of the rest of the file, so `make init-values` and `make deploy` find a hand edit. `make init-values` then prints the edit and writes nothing. Turn features on or off, and pick `sizing_profile`, in `terraform.tfvars`: Terraform creates the identities, databases, and secrets that each feature needs.

### What `make deploy` checks

Before it touches the cluster, `make deploy` stops when:

- a values file is missing, or was edited after `make init-values` wrote it;
- `terraform.tfvars`, an example file, a module script, or the local file changed after `make init-values` wrote the overrides file;
- the `clickhouse_cluster` output, or the sandbox JuiceFS Redis digest, differ from the file;
- a values file from the 0.17 layout is still in `helm/values` (see [Move from the 0.17 values layout](#move-from-the-017-values-layout)).

Each message names the fix. In most cases it is `make init-values`.

### Use the rendered files in your own CI/CD

The two files are complete Helm values. A pipeline can apply them without `deploy.sh`:

1) Run `make init-values` in the pipeline, after `terraform apply`, so the files match the Terraform state. It needs `helm`, `terraform`, and read access to the state. `LANGSMITH_INFRA_DIR` and `LANGSMITH_VALUES_DIR` point it at a Terraform root and a values directory outside this repo.
2) Keep the two files as build artifacts. Do not commit them to this repository: `.gitignore` excludes them.
3) Apply them with the chart version that `deploy.sh` resolves:

```bash
helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith --version <chart-version> \
  -f helm/values/langsmith-values.yaml \
  -f helm/values/langsmith-values-overrides.yaml \
  --set-string images.sandboxHostImage.tag=<chart-appVersion>   # only with enable_sandboxes = true
```

`deploy.sh` also does work that the values do not hold: it writes `langsmith-config-secret` from Key Vault, creates the ingress and Gateway resources for the selected controller, and checks the ClickHouse Secret and the image mirror. A pipeline that skips `deploy.sh` must do those steps.

### Move from the 0.17 values layout

The 0.17 layout kept `values-overrides.yaml` and one file per feature and sizing profile in `helm/values`, and the tracked base was `helm/values/values.yaml`. From 0.18, `make init-values` and `make deploy` stop while one of those files is still there, because a deploy no longer applies them. The message lists each file and marks it:

| Mark | Meaning |
| --- | --- |
| `same as examples/<file>` | The file holds no change of yours. |
| `differs from examples/<file>` | The file can hold your changes. |
| `no example of this name` | The file can hold your changes. |
| `written by make init-values on 0.17` | The 0.17 `values-overrides.yaml`. Check it for changes you made by hand. |

1) For each file marked `differs`, `no example`, or `written by make init-values on 0.17`, compare it with its example, for example `diff -u helm/values/examples/langsmith-values-polly.yaml helm/values/langsmith-values-polly.yaml`.
2) Copy each change you made into `helm/values/langsmith-values-local.yaml`. Do not copy values that `make init-values` writes from Terraform, such as the hostname, the Workload Identity client IDs, and the storage account names.
3) If 0.17 asked you for a sizing profile at the prompt, set the same `sizing_profile` in `terraform.tfvars`. The prompt is gone, and an unset `sizing_profile` means no sizing profile.
4) Move the old files out of `helm/values`. The message prints the command, for example:

```bash
mkdir -p ~/langsmith-values-0.17
(cd helm/values && mv values-overrides.yaml langsmith-values-polly.yaml langsmith-values-sizing-production.yaml ~/langsmith-values-0.17/)
```

5) Run `make init-values`. To confirm the result, render the chart with the old files and with the new ones, and compare:

```bash
helm template langsmith langchain/langsmith --version <chart-version> \
  -f helm/values/examples/langsmith-values.yaml -f ~/langsmith-values-0.17/values-overrides.yaml \
  -f ~/langsmith-values-0.17/<each feature file> > /tmp/old.yaml
helm template langsmith langchain/langsmith --version <chart-version> \
  -f helm/values/langsmith-values.yaml -f helm/values/langsmith-values-overrides.yaml > /tmp/new.yaml
diff /tmp/old.yaml /tmp/new.yaml
```

6) Run `make deploy`.

A 0.17 `values-overrides.yaml` that kept the source host in its mirror layout (`images.registry` set) while `terraform.tfvars` leaves `langsmith_image_registry_keeps_source_host` unset stops `make init-values` first. Set the key, as the message says, then follow the steps above.

---

### Sizing files — Resource profiles

See **[helm/values/examples/SIZING.md](helm/values/examples/SIZING.md)** for total CPU and memory per profile. Each sizing file holds its per-component resources and HPA ranges.

`make init-values` merges one of these into the overrides file, after the feature examples, based on `sizing_profile` in `terraform.tfvars`.

| File | Profile | When to use |
|------|---------|-------------|
| `langsmith-values-sizing-minimum.yaml` | `minimum` | Absolute floor. Core LangSmith fits on one small node (4 vCPU / 16 Gi); with Deployments and Fleet on, plan on two D4s_v5 nodes. Rock-bottom CPU/memory requests from real `kubectl top` measurements on idle. **Expect OOM kills under any real traffic.** Use for cost parking, weekend standby, or single-user demos. |
| `langsmith-values-sizing-dev.yaml` | `dev` | Light non-production profile for local dev, CI pipelines, integration tests, and short-lived POCs. Single replica per component, no autoscaling. Will show instability under real workloads — that is expected. |
| `langsmith-values-sizing-production.yaml` | `production` | **Recommended for production.** Multi-replica deployments with HPA on all stateless components. Sensible CPU/memory starting points — tune with `kubectl top pods -n langsmith` after go-live. |
| `langsmith-values-sizing-production-large.yaml` | `production-large` | High-volume starting point based on the LangSmith scale guide (~50 concurrent users, ~1000 traces/sec). Elevated HPA minimums (e.g. 10 backend replicas). Start with `production` and move here when monitoring shows sustained pressure. |

---

### Addon files — Feature overlays

`make init-values` merges each of these from `helm/values/examples/` into the overrides file when the corresponding `enable_*` flag is set.

**`langsmith-values-agent-deploys.yaml`** — Pass 3 (`enable_deployments = true`)

Enables the LangGraph Platform: the Deployments nav item in the UI, the `listener` pod (watches for new deployment requests), and the `operator` pod (spawns and manages agent pods). Also includes the operator's deployment template — the spec used when it creates agent pods. That template runs agent pods as `langsmith-ksa`; each deployment's Redis and PostgreSQL run as the namespace's `default` account, and none of them takes the chart's `images.imagePullSecrets`, so a mirror that needs credentials also needs `langsmith_image_pull_secret_name`. `make init-values` automatically injects `config.deployment.url` (your FQDN with protocol) and `config.deployment.tlsEnabled` so the operator builds correct endpoint URLs.

> Without the correct `url` and `tlsEnabled`, agent deployments will get stuck in `DEPLOYING` state indefinitely.

**`langsmith-values-fleet.yaml`** — Pass 4 (`enable_fleet = true`)

Enables standalone Fleet, the re-architected successor to Agent Builder (chart v0.15+). Deploys as its own service via the top-level `fleet.*` values with a dedicated `langsmith_fleet` Postgres database (created by the infra pass, wired via the `langsmith-fleet-postgres` secret) and the chart's in-cluster bundled Redis. Also enables `fleetToolServer` (tool registry) and `fleetTriggerServer` (execution triggers). The `fleetToolServer` gets a relaxed startup probe — its 0.15.x image CPU-pegs on startup and can't bind its port within the chart's default 60s probe window, so it CrashLoopBackOffs without a longer window. (No resources override: the chart's default 2 CPU / 4Gi is adequate, and the namespace LimitRange sets only defaults — not a `max` — so it never reduces a chart-sized container.) The encryption key is reused from `langsmith-config-secret` (`agent_builder_encryption_key`); it is never set inline.

> Requires `enable_deployments = true`. Mutually exclusive with `enable_agent_builder`.

**`langsmith-values-agent-builder.yaml`** — Pass 4 (`enable_agent_builder = true`) — **legacy, superseded by `enable_fleet`**

Enables the visual agent builder UI and its two supporting services: `fleetToolServer` (exposes the tool registry) and `fleetTriggerServer` (handles agent execution triggers). Sets conservative agent worker pod resources (1 CPU / 1 Gi) instead of the chart's default 4 CPU / 8 Gi. Chart 0.16 removed the `backend.agentBootstrap` job that used to register Agent Builder as an LGP deployment; the standalone `fleet` deployment replaces it.

> Requires `enable_deployments = true`. Prefer `enable_fleet` for new deployments.

**`langsmith-values-insights.yaml`** — Pass 5 (`enable_insights = true`)

Enables ClickHouse-backed analytics in the Insights tab. The file is the same either way — it only sets `insights.enabled: true`.

Where ClickHouse runs is a separate decision, made by `clickhouse_source` in `terraform.tfvars` and written into `langsmith-values-overrides.yaml`, not this file:

- `in-cluster` → the chart runs ClickHouse as a StatefulSet. Dev/POC only; the PVC is a zonal Azure managed disk, so the pod is pinned to one zone for the life of the volume.
- `external` → the chart skips ClickHouse entirely and reads the connection from the `langsmith-clickhouse` secret. With `clickhouse_host` set in `terraform.tfvars` (and `clickhouse_password` in `secrets.auto.tfvars`), `make apply` writes that secret from the `clickhouse_*` variables (`clickhouse_http_port`, `clickhouse_native_port`, `clickhouse_user`, `clickhouse_database`, `clickhouse_tls`) and `init-values.sh` says so. On an install where `init-values.sh` already created that secret before `clickhouse_host` was set, the next `make apply` would stop with `secrets "langsmith-clickhouse" already exists`, because the kubernetes provider does not adopt existing objects: `make preflight` reports it and prints the import that adopts the secret (`terraform import 'module.k8s_bootstrap.kubernetes_secret_v1.clickhouse[0]' <namespace>/langsmith-clickhouse`), after which preflight passes on the imported address and the next apply adds the label and rewrites it from the variables; deleting the secret and applying also works but drops the connection until apply finishes. With `clickhouse_host` empty, `init-values.sh` prompts for host/ports/user/password/db/tls and creates the secret, as before. `deploy.sh` refuses to deploy if the secret is missing a key. For a replicated ClickHouse (several replicas on Keeper, for example under the Altinity operator), set `clickhouse_cluster` to the cluster's name before the first deploy, in any tfvars file or `TF_VAR_clickhouse_cluster`: `init-values.sh` writes it as `clickhouse.external.cluster` from the `clickhouse_cluster` output (from `terraform.tfvars` before the first apply), and the first migration then creates `Replicated*MergeTree` tables, which a standalone schema cannot be converted to afterwards. A certificate from an internal CA is trusted through `langsmith_custom_ca_secret_name`, the chart's one CA path for ClickHouse.

**`langsmith-values-polly.yaml`** — Pass 5 (`enable_polly = true`)

Enables Polly, the AI-powered evaluation and monitoring agent. On chart 0.16 Polly runs as the standalone top-level `polly` deployment (an api-server and a queue pod), not an operator-managed LGP deployment. Sets resource limits for its api-server (2 CPU / 4 Gi request, 4 CPU / 8 Gi limit).

> Requires `enable_deployments = true`.

**Sandboxes** (`enable_sandboxes = true`)

`make init-values` generates these values instead of merging an example, because they hold the `sandbox-host` Workload Identity client ID from Terraform. They point the chart at the Terraform-managed JuiceFS Secret, pin `sandbox-host` to the sandbox pool, and give `sandbox-host` and the `juicefs-format` Job the Workload Identity label. They hold no secret. Refer to [Sandboxes](#sandboxes).

---

## Repository Layout

```
azure/
├── Makefile                    # Task runner — start here
├── infra/                      # Pass 1: Terraform — Azure infrastructure
│   ├── main.tf                 # Module wiring
│   ├── variables.tf            # All input variables
│   ├── outputs.tf              # Terraform outputs (storage, identity, connection URLs)
│   ├── terraform.tfvars.example
│   ├── terraform.tfvars.minimum    # Minimal variable set (light deploy)
│   ├── terraform.tfvars.dev        # Dev/CI variable set
│   ├── terraform.tfvars.production # Production variable set
│   ├── secrets.auto.tfvars         # Generated by setup-env.sh — gitignored, never commit
│   └── scripts/
│       ├── _common.sh              # Shared helpers: _parse_tfvar, _tfvar_is_true, color output
│       ├── setup-env.sh            # Bootstrap secrets → secrets.auto.tfvars
│       ├── preflight.sh            # Pre-flight checks (az CLI, auth, providers, RBAC, quota)
│       ├── status.sh               # 9-section health check (supports --quick)
│       ├── create-k8s-secrets.sh   # Key Vault → langsmith-config-secret
│       └── clean.sh                # Remove all generated/sensitive local files after teardown
└── helm/                       # Pass 2: shell-script-based Helm deploy
    ├── scripts/
    │   ├── deploy.sh           # Helm deploy: checks and applies the two values files
    │   ├── init-values.sh      # TF outputs → langsmith-values.yaml + langsmith-values-overrides.yaml
    │   ├── _values.sh          # Merge, seal, and check the values files (same on every cloud)
    │   ├── test-values.sh      # Render each feature against the chart (make test-values)
    │   ├── get-kubeconfig.sh   # az aks get-credentials wrapper
    │   ├── preflight-check.sh  # Tools check + cluster connectivity + Helm repo
    │   └── uninstall.sh        # Clean Helm uninstall (Azure LB warning included)
    └── values/
        ├── langsmith-values.yaml                    # Base values — gitignored, written by make init-values
        ├── langsmith-values-overrides.yaml          # Everything else — gitignored, written by make init-values
        ├── langsmith-values-local.yaml              # Your own changes (optional, you write it)
        ├── langsmith-values-local.yaml.example      # Template for the file above
        └── examples/
            ├── SIZING.md                                 # Sizing guide — resource tables for all profiles
            ├── langsmith-values.yaml                     # Azure base (Blob WI, external secrets)
            ├── langsmith-values-sizing-minimum.yaml      # Absolute minimum resources
            ├── langsmith-values-sizing-dev.yaml          # Dev / CI sizing
            ├── langsmith-values-sizing-production.yaml   # Production (multi-replica + HPA)
            ├── langsmith-values-sizing-production-large.yaml  # High-volume (~1000 traces/sec)
            ├── langsmith-values-agent-deploys.yaml            # Pass 3 — LangGraph Platform
            ├── langsmith-values-agent-builder.yaml            # Pass 4 — Agent Builder (legacy)
            ├── langsmith-values-fleet.yaml                    # Pass 4 — Fleet (standalone, chart v0.15+)
            ├── langsmith-values-insights.yaml                 # Pass 5 — Insights
            ├── langsmith-values-polly.yaml                    # Pass 5 — Polly
            ├── langsmith-values-ingress-agic.yaml             # Ingress: AGIC (azure-application-gateway)
            ├── langsmith-values-ingress-istio.yaml            # Ingress: Istio / istio-addon
            ├── langsmith-values-ingress-envoy-gateway.yaml    # Ingress: Envoy Gateway (Gateway API)
            └── letsencrypt-issuer-dns01.yaml                  # cert-manager ClusterIssuer for DNS-01 TLS
```

---

## Terraform Modules

| Module | Required | Description |
|--------|----------|-------------|
| `networking` | yes | VNet, subnets (main, postgres, redis, bastion, agic). AGIC subnet (`10.0.96.0/24`) is created automatically when `ingress_controller = "agic"`. Not zonal — an Azure subnet spans every zone in its region. Can also create subnets inside a VNet you already own — see [Bring your own VNet](#bring-your-own-vnet). |
| `k8s-cluster` | yes | AKS cluster, node pools, OIDC issuer, managed identity, federated credentials (Workload Identity centralized here). Installs ingress controller via Helm: envoy-gateway (default) / istio / istio-addon / agic (App Gateway v2 + AGIC chart). |
| `k8s-bootstrap` | yes | Kubernetes namespace, ServiceAccount, cert-manager, KEDA, postgres/redis K8s secrets. |
| `storage` | yes | Azure Blob storage account + container. |
| `keyvault` | yes | Azure Key Vault (RBAC mode, soft-delete), its network ACLs and role assignments, and the two secrets Terraform needs (Postgres password, license key). The LangSmith app secrets are seeded by `make seed-secrets`, not Terraform. |
| `postgres` | optional | Azure DB for PostgreSQL Flexible Server. Enabled when `postgres_source = "external"`. Multi-AZ standby supported. |
| `redis` | optional | Azure Managed Redis. Enabled when `redis_source = "external"`. |
| `dns` | optional | Azure DNS zone + A record. Required for DNS-01 cert issuance (`tls_certificate_source = "dns01"`). |
| `waf` | optional | Azure WAF policy (OWASP 3.2 + bot protection). Use `agw_sku_tier = "WAF_v2"` with AGIC for integrated WAF — no separate module needed. |
| `diagnostics` | optional | Log Analytics workspace + diagnostic settings for AKS, Key Vault, and Blob. |
| `bastion` | optional | Azure Bastion (Standard tier) for private SSH/RDP to cluster nodes. |

> **Workload Identity** is centralized in `k8s-cluster`. Federated credentials for blob-accessing pods (backend, platform-backend, queue, ingest-queue, host-backend, listener, agent-builder-tool-server, agent-builder-trigger-server) are registered there. Adding a new pod that needs Blob access requires updating `service_accounts_for_workload_identity` in `k8s-cluster` and running `terraform apply -target=module.aks`.
>
> **AGIC Workload Identity** uses a separate managed identity (`<cluster>-agic-identity`) with Contributor on the App Gateway and Reader on the resource group. The federated credential binds to `system:serviceaccount:ingress-basic:ingress-azure`.

---

## Resource naming

Most Azure resource names only need to be unique inside your resource group. Four
do not: **PostgreSQL**, **Redis**, **Storage**, and **Key Vault** names live in a
namespace shared by every Azure tenant, as does the public-IP `dns_label`. Two
deployments that ask for the same name collide, and the second one fails partway
through `terraform apply`.

`unique_resource_names = true` (set in every `terraform.tfvars` template and by
`quickstart.sh`) appends a 6-character hash derived from your subscription ID and
`name_prefix`, and shortens the base from `langsmith-` to `ls-` to make room
inside the 24-character Storage and Key Vault limits:

| | `unique_resource_names = false` | `unique_resource_names = true` |
|---|---|---|
| Resource group | `langsmith-rg-dev` | `ls-rg-dev` |
| Postgres | `langsmith-postgres-dev` | `ls-postgres-dev-a1b2c3` |
| Redis | `langsmith-redis-dev` | `ls-redis-dev-a1b2c3` |
| Storage | `langsmithblobdev` | `lsblobdeva1b2c3` |
| Key Vault | `langsmith-kv-dev` | `ls-kv-dev-a1b2c3` |

The Storage row is the only one that looks different, and the hyphens are the
reason. Azure Storage account names accept only lowercase letters and digits, so
the module strips the hyphens from `ls-blob-dev-a1b2c3` before creating it. Every
other name, including the blob container, keeps them.

The hash is deterministic — the same subscription and `name_prefix` always produce
the same name, so repeat applies are stable and no random values are stored.
`a1b2c3` above stands in for it; yours differs.

Determinism is what makes `name_suffix_salt` necessary. If a failed apply burns
those four names — a Key Vault soft-deleted for its retention window, a Redis name
Azure still holds — retrying asks for the same names and collides again. Set
`name_suffix_salt = "2"` to rotate all four; the value only has to differ from the
last one. The resource group, VNet and AKS names do not carry the hash and are
unaffected. It carries the same warning as `unique_resource_names`: on an existing
deployment this is destroy-and-recreate, so pin the single colliding name instead.

Key Vault is what caps `name_prefix` at roughly 12 characters: it keeps its
hyphens inside the same 24-character limit Storage has, so it runs out of room
first. `terraform plan` reports the exact overage rather than letting Azure
reject the name mid-apply.

> **On an existing deployment, leave `unique_resource_names = false`.** Turning it
> on renames every resource, which Terraform carries out as destroy-and-recreate:
> Postgres and Storage would lose their data. It defaults to `false` so bumping to
> a newer tag is a no-op.

To pin one name, either to keep an existing resource or to dodge a collision
without renaming the whole deployment, set it explicitly:

```hcl
postgres_name        = "langsmith-postgres-dev"
redis_name           = "langsmith-redis-mycorp-dev"
storage_account_name = "langsmithblobdev"
keyvault_name        = "langsmith-kv-dev"
```

`make preflight` checks these four names plus `dns_label` against Azure's
availability APIs before you apply. Redis is the exception: Azure exposes no
working name-availability endpoint for Managed Redis, so a cross-tenant Redis
collision only surfaces at apply time.

### Naming standards

A corporate naming standard usually wants its own prefix on everything rather
than per-resource surgery, which is what `name_base` is for. It replaces the
`ls`/`langsmith` switch in every derived name:

```hcl
name_base = "mycorp"   # mycorp-rg-dev, mycorp-aks-dev, mycorp-kv-dev-a1b2c3, ...
```

The regional names take individual overrides too, for a standard the derivation
cannot produce:

```hcl
resource_group_name = "rg-langsmith-prod-eastus"
vnet_name           = "vnet-langsmith-prod"
cluster_name        = "aks-langsmith-prod"
```

`vnet_name` applies only when Terraform creates the network; under
[bring your own VNet](#bring-your-own-vnet) the name comes from `vnet_id`.

None of these are asked by `quickstart.sh` — set them in `terraform.tfvars`
before the first apply. Changing one afterwards renames the resource, which
Terraform carries out as destroy-and-recreate. `name_base` and `name_prefix`
draw on the same 24-character Storage and Key Vault ceiling, so a long base
leaves less for the deployment name. There is no fixed limit on either: the
plan measures each assembled name against the ceiling that applies to it and
names the one that is too long, so overriding `storage_account_name` and
`keyvault_name` lifts the constraint they impose.

---

## VNet address space

The VNet Terraform creates defaults to `10.0.0.0/17`. If your network already
uses that range, or the VNet will be peered or reached over ExpressRoute or VPN
from one that does, set `vnet_address_space` before the first apply. Azure
creates an overlapping VNet without complaint, and the collision surfaces at the
first peering.

Every subnet prefix default sits inside `10.0.0.0/17`, so move them with it:

```hcl
vnet_address_space             = ["172.16.0.0/16"]
aks_subnet_address_prefix      = ["172.16.0.0/19"]
postgres_subnet_address_prefix = ["172.16.32.0/20"]
redis_subnet_address_prefix    = ["172.16.48.0/20"]
agic_subnet_address_prefix     = ["172.16.96.0/24"] # ingress_controller = "agic" only
bastion_subnet_address_prefix  = ["172.16.80.0/27"] # create_bastion = true only
```

Plan rejects any prefix that falls outside `vnet_address_space` and names it.
It also rejects a prefix that overlaps `aks_service_cidr`, whose `10.0.64.0/20`
default fills the gap the default prefixes leave. If your space still holds
`10.0.64.0/20`, keep every subnet clear of it or set `aks_service_cidr` too.

---

## Bring your own VNet

By default Terraform creates the VNet and every subnet. To deploy into a VNet
your network team already manages, set `create_vnet = false` and name it:

```hcl
create_vnet = false
vnet_id     = "/subscriptions/<sub>/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/corp-vnet"
```

Each subnet is then independent. Supply an ID to reuse a subnet you already
have, or leave it out and Terraform creates that subnet inside your VNet from
the matching address prefix:

```hcl
# Reuse an existing Postgres subnet, let Terraform carve the other two.
postgres_subnet_id             = "/subscriptions/.../virtualNetworks/corp-vnet/subnets/pg"
aks_subnet_address_prefix      = ["10.42.0.0/19"]
redis_subnet_address_prefix    = ["10.42.32.0/20"]
```

Subnets Terraform creates land in the existing VNet's resource group, not the
LangSmith one, and get the settings each service needs:

| Subnet | What Terraform applies |
|--------|------------------------|
| AKS | `Microsoft.Storage` and `Microsoft.KeyVault` service endpoints, so the storage and Key Vault default-deny firewalls can allowlist the subnet |
| Postgres | Delegation to `Microsoft.DBforPostgreSQL/flexibleServers` — Flexible Server injects its NICs here, and no other resource may share the subnet |
| Redis | No delegation. Azure Managed Redis is reached through a private endpoint placed in this subnet; a delegated subnet would reject it |

The default prefixes above are sized against the `10.0.0.0/17` VNet Terraform
builds, so they are a starting point rather than a default that fits your
network. Plan reads your VNet and rejects a prefix that falls outside its
address space or collides with a subnet already in it, and rejects an AKS
prefix too small for the node pools whether the subnet is one you supplied or
one Terraform carves.

`aks_service_cidr` is required on this path. Kubernetes assigns ClusterIPs from
it, and AKS requires a range that nothing on or connected to your VNet uses. The
`10.0.64.0/20` default only avoids the subnets Terraform carves, and an overlap with
your own address space can be accepted when the cluster is created and break
later, so plan makes you name one and rejects one that lands inside your VNet.
Peered and on-premises ranges are still yours to keep clear of, since plan only
sees the VNet itself. `aks_dns_service_ip` follows from `aks_service_cidr`
automatically as the eleventh address unless you set one, and plan rejects a
value outside the range — worth knowing if you set both by hand, because
changing the range strands an address written against the old one.

A VNet your network team manages is also where egress tends to be locked down,
with a route table sending `0.0.0.0/0` to a firewall. Set `aks_outbound_type` to
match ([Egress through your network](#egress-through-your-network)); the cluster
must still reach `beacon.langchain.com:443`, see
[Required outbound access](#required-outbound-access).

### Network mode, data plane and tier

AKS runs Azure CNI in one of two IPAM modes, chosen at creation with
`aks_network_mode`:

| Mode | Where pod IPs come from | AKS subnet must hold | Data plane default |
|------|-------------------------|----------------------|--------------------|
| `overlay` | `aks_pod_cidr` (default `10.244.0.0/16`), a range private to the cluster | nodes only: `(max_count + 1)` per pool, so a `/24` carries 251 nodes | Cilium |
| `node-subnet` | the AKS subnet, alongside the nodes | `(max_count + 1) x (max_pods + 1)` per pool: a 10-node pool at 60 pods needs a `/22` | Azure Network Policy Manager |

Overlay is Microsoft's recommendation for most clusters and what the templates
and the quickstart write. The variable defaults to `node-subnet` so that a
deployment created before this option existed does not move on its next apply.
Overlay pod traffic leaves the node with the node's address, so the Blob
firewall, Key Vault ACLs and Postgres/Redis private endpoints see the same
source they see today, and the capacity precondition switches to counting
nodes.

The pod range never appears in the VNet, but it is routed on every node, so
plan refuses one that overlaps the VNet address space, `aks_service_cidr`, or
the ranges AKS reserves (`169.254.0.0/16`, `172.30.0.0/16`, `172.31.0.0/16`,
`192.0.2.0/24`). Check it against anything peered or reachable on-premises
yourself; Terraform cannot see those. Each node takes a `/24` from it, so plan
also refuses a range with fewer `/24`s than the pools can reach nodes.

`aks_network_dataplane` picks Cilium in overlay mode and Azure Network Policy
Manager in node-subnet mode unless you name one. Cilium (Azure CNI Powered by
Cilium) enforces NetworkPolicy with eBPF, needs overlay mode and Kubernetes
1.31 or later, and is what Microsoft now recommends; Azure Network Policy
Manager loses Linux support on 2028-09-30. The namespace rules this module
creates (default-deny, the rule that admits the ingress controller and the
namespace itself, and the rule that admits KEDA to PostgreSQL on 5432) work on
both. Cilium's documented limitation is that `ipBlock` rules cannot select node
or pod addresses; the only `ipBlock` among them admits the Application Gateway
subnet, which is neither. The sandbox rule
that admits the nodes to platform-backend does, so it takes a different form
on each engine (see [Sandboxes](#sandboxes)).

**Changing the network profile of an existing cluster is refused.** At plan
time Terraform reads the profile the cluster runs (mode, data plane, policy
engine, pod range) and a precondition fails the plan when the requested one
differs. Two changes are Azure updates applied in place, each reimaging every
node pool: the Azure data plane to Cilium (the policy engine follows), and
installing a policy engine where none runs; set `aks_allow_network_upgrade =
true` to run one of those deliberately. Everything else is refused with or
without the flag. The provider applies overlay back to node-subnet, Cilium back
to Azure, a policy engine swapped or removed, and a new `aks_pod_cidr` by
replacing the cluster and everything installed on it. Azure's node-subnet to
overlay migration is in place, but only on a cluster with no policy engine, and
this module sets one on every cluster it creates, so through Terraform the
migration and the engine's install would be a single apply, which Microsoft
does not support. For a new mode, build a new cluster in it and move the
release, which is the right answer for a production cluster in any case.

`aks_sku_tier` defaults to `Standard`, the tier with the financially backed
uptime SLA (99.95% when `availability_zones` spans zones), and is updated in
place, so an existing cluster moves tiers on its next apply. `Free` has no SLA
and suits a throwaway cluster; `Premium` adds long-term Kubernetes support,
selected with `aks_support_plan = "AKSLongTermSupport"`.

### Egress through your network

`aks_outbound_type` sets how the cluster's nodes reach the internet. It takes
effect when the cluster is created; see the end of this section for changing it.

| `aks_outbound_type` | Egress path | The AKS subnet you supply must have |
|---------------------|-------------|-------------------------------------|
| `loadBalancer` (default) | An outbound public IP that AKS creates on the cluster's Standard Load Balancer | Nothing extra |
| `userDefinedRouting` | The subnet's route table, to a firewall, a network virtual appliance or on-premises. AKS creates no outbound public IP | A route table. A `0.0.0.0/0` route in it must have next hop `VirtualAppliance` or `VirtualNetworkGateway`: AKS refuses any other next hop, `None` included, with `RouteTableInvalidNextHop` |
| `userAssignedNATGateway` | The NAT gateway on the subnet | A NAT gateway: one already attached (`aks_nat_gateway = "existing"`), or one Terraform creates (`"create"`) |

Both of the last two need `create_vnet = false` and a supplied `aks_subnet_id`.
The route table or NAT gateway belongs to whoever owns the network, and plan
refuses either type on a subnet Terraform creates or carves. Plan also reads the
supplied subnet: `userDefinedRouting` without a route table and
`userAssignedNATGateway` without a NAT gateway both fail with the
`az network vnet subnet update` command that fixes them, rather than failing
when AKS creates the cluster. With `userDefinedRouting`, plan also reads the
route table. A `0.0.0.0/0` route to any next hop but `VirtualAppliance` or
`VirtualNetworkGateway` fails the plan, since AKS would refuse it at create
with `RouteTableInvalidNextHop`. No `0.0.0.0/0` route at all is only a
warning, because a default route learned over BGP from ExpressRoute or VPN
never appears in the route table.
`aks_network_owner_checks = false` skips the route-table read, for a
deploying identity that may not read the route table. Azure then checks the
route only when it creates the cluster, and plan gives neither the missing
default route warning nor the service-tag warning below.

**A NAT gateway on the subnet** (`aks_nat_gateway`) is for
`userAssignedNATGateway`, which requires one, and for `userDefinedRouting`,
where it carries the routes whose next hop is `Internet`. Azure prefers a
route to a virtual appliance or gateway over a NAT gateway, and a NAT gateway
over the system default route, so a default route to your firewall still wins
([What is Azure NAT Gateway?](https://learn.microsoft.com/azure/nat-gateway/nat-overview)).

| `aks_nat_gateway` | What Terraform does |
|-------------------|---------------------|
| `none` (default) | Nothing. Refused with `userAssignedNATGateway` |
| `existing` | Checks at plan that the subnet already has a NAT gateway |
| `create` | Creates a Standard NAT gateway and its static public IP in this module's resource group and associates it with `aks_subnet_id`, before the cluster is created |

With `create`, the association is the only change Terraform makes to your
subnet. Route tables stay yours, and plan refuses `create` when the subnet
already has a NAT gateway other than the one this module made, because
associating a new one would replace it. A Standard NAT gateway runs in one
zone, so it and its public IP are pinned only when `availability_zones` names
exactly one zone; otherwise Azure places them. The zones are set once, at
creation: a later `availability_zones` edit leaves the NAT gateway and its
public IP where they are, and plan warns about the drift. Changing them would
replace both, changing the egress address and cutting the cluster's egress until
the new one is attached. The cluster's node pools treat a zone edit the same way.
`aks_nat_gateway_idle_timeout_minutes` (4 to 120, default 4) sets its TCP idle
timeout. Traffic that leaves through the NAT gateway comes from its public IP,
which is the address to allow in the firewall rules and
`aks_authorized_ip_ranges` below.

AKS's other outbound types are not offered. `managedNATGateway` is for a VNet
that AKS creates itself, and this module always places the cluster in a VNet.
`none` and `block` are for network-isolated clusters. All of this is from
Microsoft's
[Customize cluster egress with outbound types](https://learn.microsoft.com/azure/aks/egress-outboundtype),
[Customize cluster egress with a user-defined routing table](https://learn.microsoft.com/azure/aks/egress-udr)
and [Create a managed or user-assigned NAT gateway for your AKS cluster](https://learn.microsoft.com/azure/aks/nat-gateway).

**What the egress path must allow.** With `userDefinedRouting` the firewall
decides what the cluster can reach, and nothing works until it allows:

- **AKS itself:** the destinations in Microsoft's
  [Outbound network and FQDN rules for Azure Kubernetes Service (AKS) clusters](https://learn.microsoft.com/azure/aks/outbound-rules-control-egress)
  (updated 2026-09-16), in the section for your cloud. Azure Government has
  its own section: its API server endpoint is
  `*.hcp.<location>.cx.aks.containerservice.azure.us`, and it signs in at
  `login.microsoftonline.us` and manages through
  `management.usgovcloudapi.net`. Two features this module turns on have rows
  of their own on that page: workload identity (the Entra sign-in endpoint)
  and the Key Vault Secrets Store CSI driver (the Key Vault endpoint for your
  cloud).

  These need a path out whatever carries the rest of the traffic, and a route
  that sends only the `AzureCloud` service tag to `Internet` does not cover
  them: `packages.microsoft.com`, `mcr.microsoft.com`,
  `packages.aks.azure.com` and `acs-mirror.azureedge.net` are among the
  destinations that resolve outside `AzureCloud`. Without a path to them, AKS
  accepts the create and node bootstrap then fails with CSE exit status 99.
  Plan warns when the only routes in the table that go straight to `Internet`
  name service tags. It is a warning because a firewall or proxy behind the
  default route that does reach them is invisible to the plan.
- **LangSmith:** `beacon.langchain.com:443`, unless the license is offline; see
  [Required outbound access](#required-outbound-access).
- **Images**, from wherever the cluster pulls them: LangSmith's from
  `docker.io`, and the add-ons from their upstream registries, or your mirror
  for all of them. For Envoy Gateway, `envoy_gateway_image_registry` points the
  controller and the proxy at a mirror laid out as
  `<registry>/docker.io/envoyproxy/...`, or as `<registry>/envoyproxy/...` with
  `envoy_gateway_image_registry_keeps_source_host = false` (the layout of a
  Docker Hub proxy repository in Nexus or Artifactory), with an optional pull
  Secret in `envoy-gateway-system` (`envoy_gateway_image_pull_secret_name`). The
  machine running Terraform fetches the chart from `oci://docker.io/envoyproxy`
  unless `envoy_gateway_chart_repository` points at a mirror: an OCI registry
  (`oci://`, which includes a Docker Hub proxy that serves OCI artifacts), or
  an https hosted Helm repository holding an uploaded copy of the chart
  (`helm pull oci://docker.io/envoyproxy/gateway-helm --version
  <envoy_gateway_version>`, then upload). Envoy publishes the chart only as an
  OCI artifact, with no `index.yaml`, so a Helm proxy repository cannot serve
  it. A mirror that requires a login takes
  `envoy_gateway_chart_repository_username` and
  `envoy_gateway_chart_repository_password`.
  For KEDA, `keda_image_registry` does the same for its three images (the
  operator, the metrics API server and the admission webhooks, from
  `ghcr.io/kedacore`), laid out as `<registry>/ghcr.io/kedacore/...`, or as
  `<registry>/kedacore/...` with `keda_image_registry_keeps_source_host =
  false`. A mirror that needs credentials takes a pull Secret in `keda`
  (`keda_image_pull_secret_name`), and the Secret has to exist before the
  release is installed: the module creates the `keda` namespace with the
  release and waits for its pods, so on a cluster that does not exist yet the
  install is a two-pass apply. Apply with `install_keda = false`, create the
  namespace and the Secret (`kubectl create namespace keda`, then
  `kubectl -n keda create secret docker-registry <name> --docker-server=<registry> --docker-username=<user> --docker-password=<password>`),
  set `install_keda = true` and apply again. A mirror that allows anonymous
  pulls needs one apply. The `keda_images` output lists the composed paths.
  `keda_chart_repository` points the Helm fetch at a mirrored chart repository,
  so the machine running Terraform stays off `kedacore.github.io`; a mirror
  that requires a login takes `keda_chart_repository_username` and
  `keda_chart_repository_password` (in `secrets.auto.tfvars`), and without
  them the mirror must allow anonymous reads.
  The pods the operator creates for each deployment (the agent pod, as
  `langsmith-ksa`, and its Redis and PostgreSQL, as the namespace's `default`
  account) do not take the chart's `images.imagePullSecrets`;
  `langsmith_image_pull_secret_name` names a Secret in the LangSmith namespace
  that the module attaches to those accounts, and to the backend and SmithDB
  accounts it creates, so every apply keeps it. Create the Secret after the
  apply that creates the namespace and before the first deployment.
  LangSmith's own images take `langsmith_image_registry`. By default
  (`langsmith_image_registry_keeps_source_host = false`) the mirror serves
  each source registry's paths directly, the layout the chart's own
  `scripts/mirror_langsmith_images.sh` pushes (`<registry>/langchain/<name>:<tag>`)
  and a proxy repository in Nexus or Artifactory serves: `make init-values`
  leaves `images.registry` empty and writes `images.<name>Image.repository` as
  `<registry>/<path>` for every image of the 0.17 and 0.18 chart lines
  (`<registry>/langchain/langsmith-backend`, and `<registry>/presidio-analyzer`
  and `<registry>/sig-storage/csi-node-driver-registrar` for the two from
  `mcr.microsoft.com` and `registry.k8s.io`, which a group repository that
  proxies those registries serves the same way), and `make deploy` compares the
  chart's images with that list and stops on one the module does not know.
  A chart that writes `docker.io/redis:7` and `pgvector/pgvector:pg15` into
  the operator's per-deployment Redis and PostgreSQL templates, where
  `images.registry` does not reach (every 0.17 patch so far, and 0.18
  prereleases before 0.18.0-rc.30), gets both templates written into
  `langsmith-values-overrides.yaml` by `init-values`, after the agent-deploys
  example, with the images on the mirror when `enable_deployments` is on; a chart that reads
  `images.deploymentRedisImage` and `images.deploymentDbImage` (0.18 from
  0.18.0-rc.30) takes them from the `images:` block, and nothing is written.
  `init-values` reads the chart it will install through Helm to decide (by
  version when it cannot), and `make deploy` stops when the file was written
  for the other kind of chart. A mirror laid out with the source host kept (`<registry>/docker.io/langchain/<name>`)
  takes `langsmith_image_registry_keeps_source_host = true`: `init-values` then
  writes the value as `images.registry` and the chart composes the paths.
  `langsmith_image_pull_secret_name` is written as `images.imagePullSecrets`
  too. The three are recorded in the header of `langsmith-values-overrides.yaml`,
  so a change after `init-values` stops the deploy until the file is written
  again. A 0.17 `values-overrides.yaml` generated with the key unset while its
  default was `true` (the 0.16 line's v0.16.124 to .126) carries the host-kept
  layout; `make init-values` and `make deploy` both stop on it until the key is
  set, so the file is not regenerated under the new default for a mirror laid
  out the old way.
- **A mirror behind an internal CA** also needs that CA on the nodes, where
  containerd does the pulling and trusts only public CAs; without it every pull
  fails with `x509: certificate signed by unknown authority`.
  `aks_custom_ca_trust_certificate_files` lists the PEM files (one entry each,
  one certificate or a bundle, up to 10) that AKS installs in every Linux
  node's trust store. Set it before the
  first apply where you can: a change to the list replaces every node (AKS
  creates new nodes, drains and deletes the old). It is the nodes' trust store
  only; LangSmith's own is `langsmith_custom_ca_secret_name`. Keep the files in
  place for the life of the cluster: Terraform reads them at every plan, destroy
  included, so a missing file blocks `terraform destroy` until it is back or off
  the list. A file becomes one entry, its content trimmed of surrounding
  whitespace with one trailing newline, and may hold one certificate or a
  bundle, with `#` comment lines and blank lines at most around the blocks; a
  key, a byte-order mark, an openssl Bag Attributes preamble, a note after a
  marker or a certificate commented out line by line is refused: a block is
  the BEGIN and END markers alone on their lines with base64 between, as the
  node's PEM decoder reads it, and anything else would replace every node for
  a CA that never loads. To
  adopt an entry a cluster already holds with no node change, write the file
  from the cluster's value (`az aks show`,
  `securityProfile.customCATrustCertificates`, base64-decoded), bundle and
  comment lines included: the nodes plan no change only when that stored value
  is the file's trimmed content plus one newline. An entry stored with no
  trailing newline, or more than one, is replaced once, with every node.
- **Let's Encrypt** (`acme-v02.api.letsencrypt.org`) when
  `tls_certificate_source` is `letsencrypt` or `dns01`.

On a cluster with a public API server and `aks_authorized_ip_ranges`, add the
egress address (the firewall's, or the NAT gateway's public IP) to the list.
Microsoft's
[API server authorized IP ranges](https://learn.microsoft.com/azure/aks/api-server-authorized-ip-ranges)
recommends it, and AKS adds the cluster's outbound IP by itself only for the
load balancer.

The Helm charts are not on this list when Terraform and `make deploy` run
outside the VNet: the runner fetches them, not the cluster. From a jump host
inside the VNet, its route has to reach `charts.jetstack.io`,
`kedacore.github.io` (or `keda_chart_repository`), `langchain-ai.github.io`,
`docker.io` (the Envoy Gateway chart), and the Istio chart repository
for the controller you choose.

**A public ingress and user-defined routes.** With `userDefinedRouting`, a
public load balancer for the ingress controller receives traffic on its public
IP, but the replies leave by the route table. Microsoft's
[Limit network traffic with Azure Firewall in AKS](https://learn.microsoft.com/azure/aks/limit-egress-traffic)
says Azure Firewall, being stateful, drops those replies, which breaks ingress
through a public load balancer unless the firewall also handles the inbound
path with a DNAT rule. The usual pairing is a private ingress, reached from
inside the network.

**Changing it on an existing cluster** is refused at plan unless
`aks_allow_outbound_type_change = true`. Azure applies a change between these
three types in place on a cluster in a supplied VNet. But it moves the cluster's
egress IP and drops existing connections, so firewall rules and
`aks_authorized_ip_ranges` that name the old IP have to change first. An
attached cluster (`create_cluster = false`) keeps the outbound type it was
built with, and plan refuses a non-default value there.

### What a subnet you supply must already have

| Subnet | Requirement |
|--------|-------------|
| AKS | Both the `Microsoft.Storage` and `Microsoft.KeyVault` service endpoints, unless you let Terraform add them (below). The blob storage firewall is hardcoded to default-deny and allowlists this subnet by ID, and Azure rejects a subnet rule when the matching endpoint is missing. Required whatever `keyvault_default_action` is set to. With `keyvault_private_endpoint_enabled = true` the vault's firewall no longer allowlists the subnet, so only `Microsoft.Storage` is required. Must also be large enough for the configured node pools, since Azure CNI draws both node and pod IPs from it: `(max_count + 1) × (max_pods + 1)` addresses per pool, which is 764 at the defaults and needs a `/22` or larger |
| Postgres | Delegation to `Microsoft.DBforPostgreSQL/flexibleServers`, with the `Microsoft.Network/virtualNetworks/subnets/join/action` action, and no other resources in the subnet. Azure's floor for a delegated subnet is `/28` |
| Redis | No delegation, since it holds a private endpoint and Azure allows no other resource type in a delegated subnet |
| AGIC | The subnet to itself. Application Gateway v2 shares with nothing, and Azure recommends a `/24`. Only needed when `ingress_controller = "agic"` |
| Bastion | The name `AzureBastionSubnet`, exactly, and `/26` or larger. Azure refuses any other name. Only needed when `create_bastion = true` |

Every subnet you supply must be a different subnet. Sharing one fails during
apply, because the Postgres subnet is delegated and Azure permits nothing else
inside a delegated subnet, and because Application Gateway and Bastion each
require a subnet of their own.

#### Letting Terraform add the AKS service endpoints

The service endpoints are the one requirement on that list Terraform can satisfy
for you. Set `manage_byo_subnet_service_endpoints = true` and it patches the two
missing endpoints onto the subnet during apply, appending to whatever is already
there rather than replacing the list, and the plan-time check stands down.

It patches only that property. Address prefixes, delegations, and NSG and route
table associations stay with whoever owns the subnet — `azurerm` has no
standalone service-endpoint resource, so this goes through `azapi` rather than
adopting the subnet into state and taking the rest of it along.

Leave it off, which is the default, when the subnet belongs to a network team
that granted read and not `Microsoft.Network/virtualNetworks/subnets/write`, or
when their own tooling sets the endpoints and the two would rewrite the property
against each other on every run. Add them yourself instead, repeating any already
present since the flag replaces the whole list:

```bash
az network vnet subnet update --ids <subnet-id> \
  --service-endpoints Microsoft.Storage Microsoft.KeyVault
```

`terraform destroy` leaves the endpoints on the subnet — `azapi_update_resource`
performs no operation on delete, and the subnet was never Terraform's to revert.

### What Terraform checks before applying

These fail at plan time with an actionable message rather than partway through
an apply:

- `vnet_id` is present and is a well-formed VNet resource ID
- every supplied subnet is a subnet of `vnet_id` — one in a different VNet would
  be unreachable, since the private DNS zones are linked to `vnet_id`
- every supplied subnet ID names a different subnet
- a supplied Postgres subnet already carries the `flexibleServers` delegation
- a supplied AKS subnet carries both service endpoints, unless
  `manage_byo_subnet_service_endpoints` is on and Terraform is adding them
- a supplied bastion subnet is named `AzureBastionSubnet`, which Azure requires
  and a well-formed resource ID does not guarantee
- `agic_subnet_id` is set when AGIC is on, and `bastion_subnet_id` when the
  bastion is, since neither is carved inside a VNet you own
- the AKS subnet has enough addresses for the configured node pools, whether you
  supplied it or Terraform creates it. Undersizing is the one mistake that
  survives apply: the cluster starts, and the autoscaler later stalls short of
  `max_count` once the subnet runs dry
- every prefix Terraform is about to carve sits inside your VNet's address
  space. The defaults describe the VNet Terraform builds, so this is usually the
  first thing to change on a network of your own
- no prefix Terraform is about to carve overlaps a subnet already in your VNet
- `aks_service_cidr` is set, and does not overlap your VNet's address space, and
  `aks_dns_service_ip` sits inside it when you set one
- subnet IDs are not set while `create_vnet = true`, where they would be ignored

Whoever runs Terraform needs two kinds of access to the VNet, which normally
lives in the network team's resource group rather than the LangSmith one:

- **read** on `vnet_id` and its subnets at plan time, for the checks above
- **`Microsoft.Network/virtualNetworks/subnets/write`** on `vnet_id` for every
  subnet you leave Terraform to create. This is the larger ask of a network
  team, and it fails at apply rather than at plan, so settle it first

### AGIC and the bastion are supply-only here

`create_bastion = true` and `ingress_controller = "agic"` each need a subnet to
themselves. Terraform carves those two only out of a VNet it owns, so on this
path you name subnets that already exist:

```hcl
agic_subnet_id    = "/subscriptions/.../virtualNetworks/corp-vnet/subnets/appgw"
bastion_subnet_id = "/subscriptions/.../virtualNetworks/corp-vnet/subnets/AzureBastionSubnet"
```

Unlike the other three there is no carve fallback, so plan rejects either
feature when `create_vnet = false` and its subnet ID is empty. Application
Gateway v2 wants the subnet to itself and Azure recommends a `/24`. Azure Bastion
requires the subnet be named exactly `AzureBastionSubnet` and be `/26` or larger;
plan checks the name, and Azure enforces the size at apply.

---

## Subnet network security groups

Set `enable_subnet_nsgs = true` to put a network security group on each subnet Terraform creates, so the data tier admits only the cluster:

| Subnet | Inbound it admits |
|--------|-------------------|
| AKS | TCP 80 and 443 from the Internet, for the ingress load balancer. Everything else follows Azure's default rules |
| Postgres | TCP 5432 from the AKS subnet, and all traffic from the Postgres subnet itself, which high availability replicates over. The rest of the VNet is denied |
| Redis | TCP 10000 and 8500-8599 from the AKS subnet. The rest of the VNet is denied |

Both data-tier NSGs also admit Azure's platform probes, which arrive from the `AzureLoadBalancer` service tag. Outbound keeps Azure's defaults on all three. The NSGs land in the LangSmith resource group, even when the subnets sit in a bring-your-own VNet's group, and the Redis subnet enables private endpoint network policies so its NSG applies to the Managed Redis endpoint. A subnet you supply keeps whatever NSG you gave it, and nothing is attached to the bastion or AGIC subnets.

Anything else that reaches Postgres or Redis directly from inside the VNet, such as a jump host or a peered network, is denied once this is on. Add a rule to the NSG for it, or leave the flag off.

On an attached cluster, the plan refuses the flag when node pools run in more than one subnet, since only `aks_subnet_id` is admitted. A cluster that gives pods their own pod subnet reaches the data tier from that subnet's addresses, which these NSGs deny; attach your own NSGs for it instead.

---

## Customer-managed keys

Three resources encrypt at rest with a key the platform team holds in a Key
Vault with soft delete and purge protection on: the cluster's managed disks, the
PostgreSQL Flexible Server and the blob storage account. The module never
creates a key, so one imported into the vault works the same as one generated
there, and every variable takes the ID the platform team returns.

- **The cluster's disks.** `aks_disk_encryption_set_id` names a disk encryption
  set in the cluster's region. AKS encrypts the node OS disks with it and, by
  default, every managed disk the Azure Disk CSI driver creates, so the
  in-cluster databases' volumes take it with no storage class change. The set's
  own identity holds Key Vault Crypto Service Encryption User on its key's
  vault, and the cluster identity needs Reader on the set before the first
  persistent volume: `aks_disk_encryption_set_reader_grant = true` makes that
  grant from the module when the identity running apply holds
  roleAssignments/write on the set's scope. Otherwise the platform team makes it
  after the apply that creates the cluster. Leave the flag false when the
  platform team has already made the grant: true would create the same
  assignment again, and the apply fails with RoleAssignmentExists. Plan refuses the set with
  `create_cluster = false`, since the module does not manage an attached
  cluster's disks.
- **PostgreSQL.** `postgres_customer_managed_key_id` and
  `postgres_customer_managed_key_identity_id` give the server its key and the
  user-assigned identity that reads it. With `postgres_geo_redundant_backup` the
  geo pair (`postgres_geo_backup_customer_managed_key_id` and its identity, a
  different one in the paired region) is required, because Azure encrypts a
  customer-managed-key server's geo-redundant backups only with a key in the
  backup region, and plan refuses the primary pair without it. Plan refuses all four
  unless `postgres_source = "external"`, the only source with a server to take
  them.
- **Blob storage.** `storage_customer_managed_key_id` and
  `storage_customer_managed_key_identity_id` do the same for the blob account.
- **SmithDB.** With `enable_smithdb`, the metastore takes
  `smithdb_metastore_customer_managed_key_id` and its identity, and the SmithDB
  storage account takes `smithdb_storage_customer_managed_key_id` and its
  identity. Each pair left empty falls back to LangSmith's own pair
  (`postgres_customer_managed_key_id` for the metastore,
  `storage_customer_managed_key_id` for the account), so one key per kind still
  covers SmithDB. The metastore takes its key only at creation, like the
  LangSmith server, and plan refuses adding or removing one on an existing
  metastore. An existing metastore on the service-managed key does not take
  LangSmith's key by fallback: it keeps its key, and plan warns
  (`check.smithdb_metastore_keeps_service_managed_key`). The metastore has no
  geo-redundant backup, so it takes no geo pair.
- **A key per store.** Set the per-store pairs above, and give a StorageClass
  its own disk encryption set: `smithdb_cache_disk_encryption_set_id` for
  SmithDB's cache volumes and `sandbox_juicefs_redis_disk_encryption_set_id`
  for the in-cluster JuiceFS Redis volume. Each is written as
  `diskEncryptionSetID` on the class only when it differs from
  `aks_disk_encryption_set_id`. Empty, or the cluster's own set, leaves the
  parameter off, and new volumes take the cluster's set, which the Azure Disk
  CSI driver applies by default. Kubernetes refuses parameter changes, so a
  change replaces the class and applies to new volumes only. The cluster
  identity needs Reader on every set a class names: with
  `aks_additional_disk_encryption_set_reader_grant = true` the module grants it
  on each distinct set, on a cluster it creates or an attached one, and on each entry of
  `aks_additional_disk_encryption_set_ids`, a list for sets that StorageClasses
  outside the module name, such as the in-cluster databases'. Revoking one
  store's key then makes only that store's data unreadable. The flag is separate from
  `aks_disk_encryption_set_reader_grant`, so the cluster's set can be granted
  in Terraform while each store's owner grants Reader on its own set.

A versionless key URL follows the key's newest version. Each identity holds Key
Vault Crypto Service Encryption User on its vault before the apply. `make
preflight` reads the cluster set's region, each LangSmith vault's purge
protection and each LangSmith identity (not yet the per-store inputs), and stops on a set outside the cluster's region or a vault without
purge protection. A read it cannot make is a warning. The provider documents Key
Vault key IDs for all three resources. A Managed HSM key has no documented route
for the server and is unverified for the set and the account.

**Set the cluster's and the server's keys before the first apply.** Both take
their key only at creation, and the provider applies a change by replacing the
resource. On an existing cluster, plan reads the disk encryption set Azure
reports and refuses a different value, adding one included. To move a running
deployment, build a new cluster with the set and move the release to it. On an
existing server, plan reads whether Azure reports a customer-managed key and
refuses a plan that adds or removes one. It compares presence only, so moving
to another key or key version stays allowed. The storage account accepts its
key on an existing resource, so that pair can follow a later apply.

**Moving an existing server to a key.** The module cannot restore a server
itself, so the move is a restore by hand followed by state steps, then an
apply. Read the plan before the apply.

1. Stop writes, so the restore holds everything: scale the LangSmith
   deployments in the namespace to zero.
2. Restore to a new server created with the key. With geo-redundant backup on,
   also pass `--backup-key` and `--backup-identity`.

   ```bash
   az postgres flexible-server restore \
     --resource-group <resource group> --name <new server> \
     --source-server <current server> \
     --key <key URL> --identity <identity resource ID>
   ```

   Confirm the new server sits in the module's delegated subnet and private
   DNS zone (`az postgres flexible-server show`). `--subnet` and
   `--private-dns-zone` choose them.
3. In `terraform.tfvars`, set `postgres_name` to the new server and set the key
   variables to what the restore used.
4. Swap the server in state. Record each address with the name it imports
   under, remove them, then import each at the new server:

   ```bash
   cd infra
   ADDRS=$(terraform state list | grep -E '^module\.postgres\[0\]\.azurerm_postgresql_flexible_server(_database|_configuration)?\.')
   for a in $ADDRS; do
     printf '%s %s\n' "$a" "$(terraform state show -no-color "$a" | awk -F'"' '$1 ~ /^ *name *= *$/ {print $2; exit}')"
   done > postgres-addresses.txt
   for a in $ADDRS; do terraform state rm "$a"; done
   NEW=$(az postgres flexible-server show --resource-group <resource group> --name <new server> --query id -o tsv)
   while read -r a n; do
     case "$a" in
       *flexible_server.db) terraform import "$a" "$NEW" ;;
       *_database.*)        terraform import "$a" "$NEW/databases/$n" ;;
       *_configuration.*)   terraform import "$a" "$NEW/configurations/$n" ;;
     esac
   done < postgres-addresses.txt
   ```

5. `terraform plan` should show no replacement of the server or its databases.
   The connection Secret updates with the new host. Apply, scale the
   deployments back up and check the install.
6. Delete the old server by hand (`az postgres flexible-server delete`).
   Terraform no longer tracks it.

## Node OS

Every pool runs Ubuntu unless you choose otherwise. `aks_os_sku` sets the default
pool, and every additional pool that does not name its own `os_sku` follows it:

```hcl
aks_os_sku = "AzureLinux"

additional_node_pools = {
  large = {
    vm_size   = "Standard_D16s_v5"
    min_count = 0
    max_count = 2
    # os_sku  = "Ubuntu"   # set only to differ from aks_os_sku
  }
}
```

[Azure Linux](https://learn.microsoft.com/en-us/azure/aks/use-azure-linux) is
Microsoft's container host OS. Microsoft describes it as having a reduced attack
surface, and AKS Automatic uses it for the system pool, which is why enterprise
hardening baselines tend to ask for it. Nothing in LangSmith depends on the node
OS: every component runs in its own container image. The accepted values are
`Ubuntu` (the default), `AzureLinux`, and the version-pinned `AzureLinux3` and
`Ubuntu2204`. Windows SKUs are refused, because every pool here is Linux.
`Ubuntu2404` is not accepted yet: the azurerm provider added it in 4.67.0, and
this module still allows versions back to 4.65.0.

On an existing cluster, a change between any two accepted values is an in-place
update of the pool, for the default pool and additional pools alike. The provider
treats every change whose old and new values both start with `Ubuntu` or
`AzureLinux` that way, and Azure applies it by reimaging the pool's nodes, so
workloads on them are rescheduled as it goes. No accepted change replaces a pool or
cycles the default pool through `defaulttmp`. Because an additional pool with no
`os_sku` follows `aks_os_sku`, changing `aks_os_sku` reimages those pools too.
Plan it for a maintenance window, and read the plan before applying.

## Planned maintenance

AKS updates a cluster on two schedules of its own: node OS updates, and, if you
choose a channel, Kubernetes version upgrades. With nothing set, the module keeps
AKS's defaults: no automatic version upgrade, and the `NodeImage` node OS channel
with no maintenance window. A new node image ships about weekly, and AKS can roll
it through every pool at any hour, reimaging each node in turn.

Four variables set both schedules. All default to `null`, which keeps those
defaults, so an existing cluster plans no change until you set one:

```hcl
aks_node_os_upgrade_channel = "NodeImage" # or SecurityPatch; null keeps NodeImage
aks_maintenance_window_node_os = {
  frequency   = "Weekly"
  interval    = 1
  duration    = 4        # hours, 4 to 24
  day_of_week = "Sunday"
  start_time  = "02:00"
  utc_offset  = "-05:00" # default "+00:00"
}

# aks_automatic_upgrade_channel = "patch" # null (default) upgrades the version only when you do
# aks_maintenance_window_auto_upgrade = {
#   frequency   = "RelativeMonthly"
#   interval    = 1
#   duration    = 8
#   day_of_week = "Saturday"
#   week_index  = "First"
#   start_time  = "01:00"
# }
```

**Node OS channel** (`aks_node_os_upgrade_channel`):

| Channel | What AKS does | Window applies |
|---|---|---|
| `NodeImage` (the default) | a new node image about weekly, with security and bug fixes, applied by reimaging every node | yes |
| `SecurityPatch` | security-only patches, applied live where it can and by reimage where it must | yes |
| `Unmanaged` | nothing; the OS patches itself (about daily on Ubuntu and Azure Linux), and reboots are yours | no |
| `None` | nothing | no |

A node OS window with `None` or `Unmanaged` is refused, because AKS applies no
updates for it to govern. A change to or from `Unmanaged` reimages the nodes.

**Version channel** (`aks_automatic_upgrade_channel`): `patch` (the latest patch
of the current minor version), `stable` (the latest patch of minor N-1), `rapid`
(the latest patch of the newest minor) or `node-image`, the legacy channel that
fixes the node OS channel at `NodeImage`. The module refuses any other node OS
channel alongside it.

**The window's fields.** `frequency` is `Daily`, `Weekly`, `AbsoluteMonthly` or
`RelativeMonthly`, and `interval` counts days, weeks or months to match. `Weekly`
takes `day_of_week`; `AbsoluteMonthly` takes `day_of_month`; `RelativeMonthly`
takes `day_of_week` and `week_index` (`First` to `Fourth`, or `Last`). A field
that does not belong to the frequency is refused: AKS does not store it, so the
next plan would show a change. `duration` is at least 4 hours, the minimum AKS
needs for an upgrade to run. `start_time` is `HH:MM` in `utc_offset`. Optional
`start_date` is written `YYYY-MM-DDT00:00:00Z`, the form AKS returns, and
`not_allowed` holds date ranges in which nothing starts, each `start` and `end`
written `YYYY-MM-DDT00:00:00Z`: AKS stores only the date, so a time of day
would be dropped and show a change on every plan.

**What a window does and does not do.** AKS starts upgrade work only inside the
window. Work in progress at the end of the window runs to completion, and
anything left waits for the next window. AKS can still run urgent maintenance
outside it, and a platform-initiated upgrade of a cluster left on an unsupported
Kubernetes version ignores it.

**What a node upgrade does to stateful pods in the cluster.** Each reimaged
node is cordoned and drained, so every pod on it is rescheduled, possibly on a
node already upgraded. That matters most for whatever keeps state in the cluster:

- **An in-cluster Redis Cluster.** Each node's `nodes.conf` stores its peers by
  IP address. When every Redis pod moves in one event, all of them come back on
  new addresses, and the cluster stays in `cluster_state:fail` until the nodes
  are introduced to each other again, unless the manifest re-forms the cluster
  itself.
- **ClickHouse and Keeper.** A replica or a Keeper member that is drained loses
  quorum or replication only if its peers are drained at the same time. Spread
  them across nodes and zones, and give each a PodDisruptionBudget.
- **The core pods.** A pool already near its autoscaler maximum may have no room
  for pods evicted from the node being drained, and they wait `Pending` until it
  finishes.

**For production**, set a weekly `aks_maintenance_window_node_os` outside
business hours and choose `SecurityPatch` or `NodeImage` deliberately. Watch the
first window from start to end. Give clusters in the same subscription different
windows: Microsoft advises against one window for many clusters because of ARM
throttling.

**A window set by hand does not last.** azurerm reads both windows back from the
cluster, so a window added with `az aks maintenanceconfiguration add` and not
described in these variables is removed by the next `make apply`: the plan shows
an in-place update of the cluster that drops the block. A channel set with
`az aks update` is planned back the same way. Set them here.

**A pause between nodes for stateful pools.** A node-image roll drains one node
after another. A replica that failed over, or a store that resyncs after its pod
returns, may still be settling when AKS drains the next node, and two drains
close together can take a quorum or two primaries at once. Set
`node_soak_duration_in_minutes` (0 to 30) on that pool in `additional_node_pools`,
and AKS waits that long after each drained node before it moves on.
`max_surge` sets the extra nodes the roll adds ("1" or a percentage; unset
leaves AKS's default). Both are written when the pool is created only: this
module ignores a pool's `upgrade_settings` afterwards, because AKS changes them
during upgrades. For an existing pool, set the soak once with
`az aks nodepool update -g <resource group> --cluster-name <cluster> -n <pool> --node-soak-duration <minutes>`;
the module leaves it as set.

Sources: [Planned maintenance](https://learn.microsoft.com/en-us/azure/aks/planned-maintenance)
and [Autoupgrade node OS images](https://learn.microsoft.com/en-us/azure/aks/auto-upgrade-node-os-image).

## Multi-AZ Support

`availability_zones` defaults to `[]`, which leaves placement to Azure: the AKS
node pools are non-zonal and the PostgreSQL server lands where the region has
room. That default is the only setting that deploys a VM or database size Azure
does not offer in every zone. Pinning a zone that lacks the size fails with an
error that names the zone rather than the size, so it reads as a capacity
problem:

```
The requested VM size <size> is not available in the requested zone.
```

Zone-redundant PostgreSQL is a switch of its own and needs no zone numbers:

```hcl
postgres_high_availability = true
```

Azure puts the standby in a zone other than the primary's, so HA works under the
`[]` default and does not force you to pin anything.

A region that offers no zone-redundant capacity for the SKU, as `usgovvirginia`
does for the General Purpose sizes (`az postgres flexible-server list-skus
--location <region>` shows `supportedHaMode: ["SameZone"]` and
`zoneRedundantHaSupported: Disabled`), takes same-zone HA instead: the standby
in the primary's zone, which survives a node loss and shortens planned
maintenance but not a zone loss (Microsoft's 99.95% mode, against 99.99% for
zone-redundant and 99.9% with no standby):

```hcl
postgres_high_availability      = true
postgres_high_availability_mode = "SameZone"
```

`SameZone` takes no `postgres_standby_availability_zone`. Azure sets the mode on
the server, so a server already switched to one mode by hand (the ARM call is
`PATCH .../flexibleServers/<name>?api-version=2024-08-01` with
`{"properties":{"highAvailability":{"mode":"SameZone"}}}`; the CLI has no
flag for it) must be told the same mode here, or the next apply changes it:
with the default, the plan changes `SameZone` to `ZoneRedundant` and the apply
fails in a region without zone-redundant capacity.

Pin zones when you want to choose the placement yourself:

```hcl
# Spread AKS nodes across zones 1, 2, 3: the default pool and every additional pool
availability_zones = ["1", "2", "3"]

# A pool whose VM size is not offered in every zone sets its own
additional_node_pools = {
  large = { vm_size = "Standard_D16s_v5", min_count = 0, max_count = 2, zones = ["1", "2"] }
}

# Pin the Postgres standby as well — optional, Azure picks one otherwise
postgres_standby_availability_zone = "2"
```

Coverage differs per SKU and per region, so check the VM and database sizes you
picked before pinning:

```bash
az vm list-skus --location <region> --size <vm-size> --query "[].locationInfo[].zones" -o tsv
```

Zone-redundant PostgreSQL requires a `GeneralPurpose` or `MemoryOptimized` SKU.
Pin `postgres_standby_availability_zone` only alongside a pinned
`availability_zones`. Under the `[]` default the primary is Azure's choice and
can be the zone you pinned for the standby, which `ZoneRedundant` does not
allow. Setting the standby zone still enables HA on its own, so a configuration
written before `postgres_high_availability` keeps its standby.

Set `availability_zones` before the first apply. It covers the default node pool
and every pool in `additional_node_pools` that sets no `zones` of its own; a pool
sets `zones` for a VM size not offered in every zone, or `[]` to stay regional
(refused on a zoned cluster with SmithDB on; see [SMITHDB.md](SMITHDB.md)).
Zones are set once, at creation, and a pool keeps the ones it was created with:
`azurerm` re-zones a default node pool by cycling the system node pool, which
does not cordon and drain, and an additional pool by rotating it through a
temporary pool, which drains every node (4.5 to 6 minutes per pool on a test
cluster), so the module ignores zone changes on both rather than disrupt running
pods on a tfvars edit. Plan reports a mismatch as a `Check block assertion
failed` warning naming the live and the requested zones:
`aks_node_pool_zone_drift` for the default pool, and
`aks_additional_node_pool_zone_drift` for the others, one warning naming every
pool that differs. The `[]` default is exempt: it requests no zone, so there is
nothing to be out of sync with.

Additional pools created by an earlier version of this module are regional
whatever `availability_zones` says, because the variable reached only the
default pool then. Such a cluster plans no change after upgrading, and the
warning names those pools. The way to zoned pools is new ones: add a pool with
the zones to `additional_node_pools`, move the workloads to it, and remove the
old pool. To re-zone an existing pool in place instead, remove
`default_node_pool[0].zones` (the default pool) or `zones` on
`azurerm_kubernetes_cluster_node_pool.node_pool` (an additional pool) from the
`ignore_changes` block in `infra/modules/k8s-cluster/main.tf` and apply during a
maintenance window.

### Storage security defaults

Both storage accounts, trace blobs and SmithDB's object store, are created with the
settings that policies built on the Azure security benchmark deny or audit already
closed:

| Setting | Default | Variable |
|---|---|---|
| Shared Key (access key) authorization | Off | `storage_shared_access_key_enabled` (trace blobs), `smithdb_storage_shared_access_key_enabled` (SmithDB) |
| Anonymous blob access | Off | none (always off) |
| Copy operations | Same Entra tenant only (`AAD`) | `storage_allowed_copy_scope` (`AAD`, `PrivateLink`, or `""` for any) |

Nothing in the install uses a key or anonymous access: LangSmith and SmithDB reach
their accounts through Workload Identity, and Terraform manages the accounts, the
container and the lifecycle policy through the management plane. The provider is
configured with `features { storage { data_plane_available = false } }`, so
Terraform never calls the storage data plane. That also lets an install machine
outside the VNet create an account whose public access is off: without it, the
provider waits after creating the account for endpoints it cannot reach.

Set `smithdb_storage_shared_access_key_enabled = true` only for SmithDB's optional
static-key authentication (`smithdb.config.objectStore.azure.accessKeySecretKey`);
the trace-blob account keeps its own setting and stays closed.
On an existing deployment, upgrading to this release turns Shared Key off and sets
the copy scope in place; plan shows both as in-place updates.

### Storage redundancy

Both storage accounts are locally redundant (LRS) by default: three copies in one
datacenter. The trace-blob account holds every trace payload and attachment, so on
a deployment spread across zones it is the one component a zone loss can still take
out. The cluster and a zone-redundant database stay up, and trace pages fail to
load the payloads they point at. For a zone-redundant deployment, set:

```hcl
storage_replication_type         = "ZRS"   # trace blobs
smithdb_storage_replication_type = "ZRS"   # SmithDB's object store, when enable_smithdb = true
```

| Value | Copies | Survives |
|-------|--------|----------|
| `LRS` (default) | Three, in one datacenter | Disk and rack failures |
| `ZRS` | Three, across availability zones | The loss of a zone; the account stays readable and writable |
| `GRS`, `RAGRS` | LRS, plus an asynchronous copy in the paired region | A regional outage, after a failover |
| `GZRS`, `RAGZRS` | ZRS, plus an asynchronous copy in the paired region | Both |

The zone-redundant values need a region with availability zones, and GZRS needs a
paired region too. See Microsoft's
[Azure Storage redundancy](https://learn.microsoft.com/en-us/azure/storage/common/storage-redundancy)
page.

**Choose before the first apply.** On an existing account, the provider and Azure
handle a change differently:

- A change **within** a group (LRS, GRS, RAGRS; or ZRS, GZRS, RAGZRS) updates the
  account in place.
- A change **across** the groups adds or removes zone redundancy. Azure does this in
  place, as a conversion with no downtime, but the azurerm provider can only apply it
  by deleting the account and creating it again, and every blob would go with it.
  Plan therefore refuses it. It reads the account's current SKU and fails, naming the
  account and both values, before anything is applied.

To move an existing account to ZRS, keep the variable at its current value, run
Azure's conversion, and set the variable once it finishes:

```bash
az storage account migration start \
  --account-name <account> --resource-group <resource-group> \
  --sku Standard_ZRS --no-wait
az storage account migration show \
  --account-name <account> --resource-group <resource-group> --name default
```

A conversion usually starts within 72 hours and has no completion SLA. When the
status reads `Completed`, the live SKU matches `storage_replication_type = "ZRS"` and
the plan is clean. LRS to GZRS takes two steps: convert to ZRS, wait 24 hours, then
change to GZRS in place. Microsoft's
[Change how a storage account is replicated](https://learn.microsoft.com/en-us/azure/storage/common/redundancy-migration)
lists the limits, such as archive-tier blobs, which the zone-redundant values do not
support.

---

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md).

## Service Reference

See [SERVICES.md](SERVICES.md) — what each pod does, what it depends on, and which pass enables it.

## Troubleshooting

See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) — issues, gotchas, and fixes. Read before deploying.
