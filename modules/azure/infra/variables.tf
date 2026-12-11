# ── Deployment name ───────────────────────────────────────────────────────────

variable "name_prefix" {
  type        = string
  description = "Name of this deployment, appended to every resource name and used as the default 'environment' tag (e.g. \"prod\", \"staging\", \"dev-dz\"). Write it without a hyphen — Terraform inserts the separator, so \"prod\" gives langsmith-rg-prod. Empty means no suffix. Set in terraform.tfvars."
  default     = ""

  # Hyphens are allowed between alphanumerics only. A trailing or doubled hyphen
  # would pass here and then fail mid-apply: Key Vault names must end in a
  # letter or digit and reject consecutive hyphens, and AKS names must start and
  # end alphanumeric. Cheaper to reject at plan than to read an Azure name error.
  validation {
    condition     = var.name_prefix == "" || can(regex("^-?[a-z0-9](-?[a-z0-9])*$", var.name_prefix))
    error_message = "name_prefix must be empty, or lowercase letters and numbers separated by single hyphens (e.g. \"prod\", \"dev-dz\"). No trailing or doubled hyphen — Azure rejects the resulting Key Vault and AKS names. A leading hyphen is accepted and ignored."
  }
}

# Replaced by name_prefix. Kept declared purely so an un-migrated
# terraform.tfvars fails the plan with an explanation, rather than being
# ignored as an undeclared variable — which would drop name_prefix to its
# empty default and rename (destroy and recreate) every resource.
# tflint-ignore: terraform_unused_declarations
variable "identifier" {
  type        = string
  description = "Removed — use name_prefix instead."
  default     = ""

  validation {
    condition     = var.identifier == ""
    error_message = "identifier has been replaced by name_prefix — rename the variable and keep the value: identifier = \"-prod\" becomes name_prefix = \"prod\" (the leading hyphen is now optional, so \"-prod\" also works). Resource names are unchanged by this migration."
  }
}

# ── Resource naming scheme ────────────────────────────────────────────────────
# Redis, Postgres, Storage, and Key Vault names live in a GLOBAL Azure namespace
# shared by every tenant. The legacy scheme ("langsmith-<resource><name_suffix>")
# produces the same name for every deployment of this module, so two customers
# both running name_prefix = "dev" collide and the second one fails mid-apply.
#
# unique_resource_names switches to "ls-<resource><name_suffix>-<hash>", where the
# hash is derived from subscription + name_suffix: deterministic (stable across
# applies, no random provider) and unique per subscription. The shorter "ls"
# base is what buys back the characters the hash needs inside the 24-char
# Storage and Key Vault limits.
variable "unique_resource_names" {
  type        = bool
  description = "Use the collision-resistant naming scheme (ls- base + per-subscription hash on globally-unique names). Enabled in every terraform.tfvars template. Leave false on an existing deployment: turning it on renames every resource, which Terraform executes as destroy-and-recreate, losing Postgres and Storage data. Pin current names via postgres_name/redis_name/storage_account_name/keyvault_name instead."
  default     = false
}

variable "name_suffix_salt" {
  type        = string
  description = "Rotation counter mixed into the per-subscription hash on the globally-unique names. Bump it (\"\" → \"2\" → \"3\") when a previous deployment burned those names: a soft-deleted Key Vault holds its name for the whole retention window, and Managed Redis exposes no way to check availability before applying. All four names rotate together; the resource group, VNet and AKS names are unaffected. DESTRUCTIVE on an existing deployment — changing it renames Postgres, Redis, Storage and Key Vault, which Terraform executes as destroy-and-recreate, losing Postgres and Storage data. To dodge a single collision instead, pin that one name below. No effect when unique_resource_names = false."
  default     = ""

  # Hashed, never appended, so the length costs nothing against the
  # 24-character name cap. Bounded only to keep it recognizable as a counter.
  validation {
    condition     = can(regex("^[a-zA-Z0-9]{0,8}$", var.name_suffix_salt))
    error_message = "name_suffix_salt must be 0-8 alphanumeric characters (e.g. \"2\")."
  }
}

# ── Explicit name overrides ───────────────────────────────────────────────────
# Each defaults to "" meaning "derive it". Set one to pin an existing resource's
# name, to work around a collision without renaming the whole deployment, or to
# meet a naming standard the derivation does not produce.
#
# Changing any of these after an apply renames the resource, which Terraform
# executes as destroy-and-recreate. Set them on a first deployment.

variable "name_base" {
  type        = string
  description = "First segment of every derived resource name, before the resource word (\"ls-rg-prod\", \"langsmith-rg-prod\"). Empty uses \"ls\" when unique_resource_names is true and \"langsmith\" when it is false. A corporate prefix set here reaches every resource at once, which is usually what a naming standard asks for; the per-resource overrides below are for pinning one name."
  default     = ""

  # Same rule as name_prefix, and for the same reason: this segment leads every
  # name, so Key Vault's "must start with a letter" is the binding constraint.
  validation {
    condition     = var.name_base == "" || can(regex("^[a-z][a-z0-9]*(-[a-z0-9]+)*$", var.name_base))
    error_message = "name_base must start with a lowercase letter and contain only lowercase letters, digits, and non-repeating internal hyphens."
  }

  # No length rule here. A cap on this variable alone can only guess: it cannot
  # see name_prefix, which counts against the same limit, and it cannot see the
  # per-resource overrides that make the limit moot. The preconditions in main.tf
  # measure the assembled name against the ceiling that actually applies to it.
}

variable "resource_group_name" {
  type        = string
  description = "Name for the resource group every LangSmith resource lands in. Unique within the subscription, 1-90 chars. Empty derives from the naming scheme."
  default     = ""

  validation {
    condition     = var.resource_group_name == "" || var.create_resource_group
    error_message = "resource_group_name applies only when this module creates the resource group, and create_resource_group is false. Set existing_resource_group_name to name the group to deploy into, and leave resource_group_name empty."
  }
}

variable "create_resource_group" {
  type        = bool
  description = "Whether to create the resource group. Set false to deploy into one that already exists, named by existing_resource_group_name, so the deployer needs rights on that group only. Terraform creates everything inside it and changes nothing about the group itself: its tags, locks, and policy assignments stay as its owner set them, and terraform destroy leaves it in place."
  default     = true
}

variable "existing_resource_group_name" {
  type        = string
  description = "Name of the pre-existing resource group to deploy into. Required when create_resource_group = false; leaving it empty fails the plan rather than falling back to a derived name."
  default     = ""

  validation {
    condition     = var.existing_resource_group_name == "" || !var.create_resource_group
    error_message = "existing_resource_group_name applies only when deploying into a resource group you already own, and create_resource_group is true. Set create_resource_group = false to use it, or use resource_group_name to pin the name of the group this module creates."
  }

  validation {
    condition     = var.create_resource_group || var.existing_resource_group_name != ""
    error_message = "create_resource_group = false requires existing_resource_group_name. Set it to the resource group LangSmith should deploy into."
  }

  # The same grammar preflight.sh holds this name to before it goes into a
  # request URL.
  validation {
    condition     = var.existing_resource_group_name == "" || can(regex("^[A-Za-z0-9._()-]{1,90}$", var.existing_resource_group_name))
    error_message = "existing_resource_group_name must be 1-90 characters of letters, digits, periods, underscores, hyphens, and parentheses."
  }
}

variable "vnet_name" {
  type        = string
  description = "Name for the VNet Terraform creates. Unique within the resource group, 2-64 chars. Ignored when create_vnet = false, where vnet_id names the network instead. Empty derives from the naming scheme."
  default     = ""
}

variable "cluster_name" {
  type        = string
  description = "Name for the AKS cluster this module creates. Unique within the resource group, 1-63 chars. Empty derives from the naming scheme. To attach to a cluster you already own, set create_cluster = false and existing_cluster_name instead."
  default     = ""

  # Both variables name a cluster, and main.tf can only honor one: cluster_name
  # names the cluster this module creates, existing_cluster_name identifies one
  # it looks up. Setting the wrong one for the mode is a config an operator can
  # write and Terraform would otherwise accept, discarding it without a word.
  validation {
    condition     = var.cluster_name == "" || var.create_cluster
    error_message = "cluster_name applies only when this module creates the cluster, and create_cluster is false. Set existing_cluster_name to name the cluster to attach to, and leave cluster_name empty."
  }
}

variable "postgres_name" {
  type        = string
  description = "Name for the PostgreSQL Flexible Server. Globally unique (becomes <name>.postgres.database.azure.com), 3-63 chars. Empty derives from the naming scheme."
  default     = ""
}

variable "redis_name" {
  type        = string
  description = "Name for the Azure Managed Redis cluster. Globally unique (becomes <name>.<region>.redisenterprise.cache.azure.net), 1-60 chars. Empty derives from the naming scheme."
  default     = ""
}

variable "storage_account_name" {
  type        = string
  description = "Name for the blob Storage Account. Globally unique, 3-24 chars, lowercase alphanumeric only — hyphens are stripped before use. Empty derives from the naming scheme."
  default     = ""
}

# ── Resource tagging ──────────────────────────────────────────────────────────
# Tags are applied to every Azure resource for cost allocation, compliance,
# and incident response. Required by most enterprise Azure policies.

variable "environment" {
  type        = string
  description = "Value of the 'environment' tag on all resources. Defaults to name_prefix — set this only when the tag needs to differ from the deployment name (e.g. name_prefix = \"prod-eastus\", environment = \"prod\")."
  default     = ""
}

variable "owner" {
  type        = string
  description = "Email or team name of the resource owner. Used as the 'owner' tag on all resources."
  default     = ""
}

variable "cost_center" {
  type        = string
  description = "Cost center or billing code for charge-back. Used as the 'cost_center' tag on all resources."
  default     = ""
}

variable "product" {
  type        = string
  description = "Product label. Used as the 'product' tag on all resources when non-empty."
  default     = ""
}

variable "tags" {
  type        = map(string)
  description = "Extra tags on all resources, for keys a tag policy requires beyond environment, owner, cost_center, and product (e.g. { team = \"platform\" }). A key here overrides environment, owner, cost_center, product, project, or managed_by of the same name in any case, since Azure tag names are case-insensitive. module, component, and pool are reserved: each sub-module sets them."
  default     = {}

  # Azure stores Team and team as one tag, so the map can hold only one of them.
  validation {
    condition     = length(distinct([for k in keys(var.tags) : lower(k)])) == length(var.tags)
    error_message = "tags: Azure tag names are case-insensitive, so keys that differ only in case are one tag. Keep one of each."
  }

  # The sub-modules merge these over tags, so a value here would never apply.
  validation {
    condition     = length(setintersection([for k in keys(var.tags) : lower(k)], ["module", "component", "pool"])) == 0
    error_message = "tags: module, component, and pool are reserved; each sub-module sets them on its own resources. Remove them from tags."
  }

  # Private DNS zones and Key Vault secrets take at most 15 tags. The secrets
  # carry the most: these keys, the built-in ones, and module and component.
  validation {
    condition = length(setunion(
      [for k in keys(var.tags) : lower(k)],
      ["environment", "project", "managed_by", "module", "component"],
      var.owner != "" ? ["owner"] : [],
      var.cost_center != "" ? ["cost_center"] : [],
      var.product != "" ? ["product"] : [],
    )) <= 15
    error_message = "tags: private DNS zones and Key Vault secrets accept at most 15 tags, and these keys plus environment, project, managed_by, module, component, and owner, cost_center, and product when set come to ${length(setunion([for k in keys(var.tags) : lower(k)], ["environment", "project", "managed_by", "module", "component"], var.owner != "" ? ["owner"] : [], var.cost_center != "" ? ["cost_center"] : [], var.product != "" ? ["product"] : []))}. Drop keys from tags until the total is 15 or fewer."
  }
}

# ── Key Vault ─────────────────────────────────────────────────────────────────

variable "keyvault_name" {
  type        = string
  description = "Name for the Azure Key Vault. Globally unique, 3-24 chars. Empty derives it from the naming scheme. Only used when create_keyvault = true."
  default     = ""
  # When empty, main.tf computes: "${local.name_base}-kv${local.name_suffix}${local.uniq_suffix}"

  # "Only used when create_keyvault = true" was already the rule, in prose. This
  # enforces it, so the ignored setting fails at plan instead of at whatever
  # point the operator notices the vault is not the one they named.
  validation {
    condition     = var.keyvault_name == "" || var.create_keyvault
    error_message = "keyvault_name applies only when this module creates the Key Vault, and create_keyvault is false. Set existing_keyvault_name to name the vault to attach to, and leave keyvault_name empty."
  }
}

variable "create_keyvault" {
  type        = bool
  description = "Whether to create a new Key Vault. Set false to attach to a pre-existing one — provide existing_keyvault_name and existing_keyvault_resource_group_name. Terraform then writes its secrets into that vault and changes nothing else about it: the vault's auth mode, network rules, and retention settings stay as its owner configured them, and keyvault_default_action, keyvault_allowed_ips, and keyvault_purge_protection are ignored."
  default     = true
}

variable "existing_keyvault_name" {
  type        = string
  description = "Name of the pre-existing Key Vault to attach to. Required when create_keyvault = false; leaving it empty fails the plan rather than falling back to a derived name."
  default     = ""

  validation {
    condition     = var.existing_keyvault_name == "" || !var.create_keyvault
    error_message = "existing_keyvault_name applies only when attaching to a Key Vault you already own, and create_keyvault is true. Set create_keyvault = false to attach, or use keyvault_name to pin the name of the vault this module creates."
  }
}

variable "existing_keyvault_resource_group_name" {
  type        = string
  description = "Resource group containing the pre-existing Key Vault. Required when create_keyvault = false. No default is derived: the only name this module could guess is langsmith-rg<identifier>, the resource group it creates, which is not where a vault the customer's platform team owns lives."
  default     = ""
}

variable "keyvault_manage_terraform_admin_assignment" {
  type        = bool
  description = "Whether Terraform creates the deployer's 'Key Vault Secrets Officer' grant. Leave null to follow create_keyvault, so a vault Terraform creates gets the grant and a customer-owned vault does not. Creating it on someone else's vault means calling Microsoft.Authorization/roleAssignments/write against a resource their platform team owns, which is the call such a team most often denies. Set false on a vault Terraform creates when the grant already exists, or when the subscription delegates roleAssignments/write through an ABAC condition that permits only principalType ServicePrincipal and apply runs as a user — that request is rejected either way. A tenant admin must then grant the deployer Key Vault Secrets Officer on the vault or its resource group before apply, or the secret writes fail with 403."
  default     = null
}

variable "keyvault_manage_managed_identity_assignment" {
  type        = bool
  description = "Whether Terraform creates the pod managed identity's 'Key Vault Secrets User' grant. Leave null to follow create_keyvault, so a vault Terraform creates gets the grant and a customer-owned vault does not. Separate from keyvault_manage_terraform_admin_assignment because this principal is always a service principal, so an ABAC condition on principalType that rejects a user deployer still permits this one. Nobody can pre-grant it, because the identity is created partway through the same apply, so leave it null or true unless the vault's owner has agreed to add it by hand."
  default     = null
}

variable "keyvault_manage_secrets" {
  type        = bool
  description = "Whether Terraform writes postgres-admin-password and langsmith-license-key into the vault. False writes neither, so apply needs no Key Vault data-plane access at all and `make seed-secrets` writes all nine secrets afterwards under your own credentials. Set it where the deployer cannot hold Key Vault Secrets Officer, or where keyvault_default_action = \"Deny\" blocks the machine running apply. Flipping it to false on a deployment that already applied deletes both secrets from the vault, so drop them from state first. See PERMISSIONS.md."
  default     = true
}

variable "keyvault_purge_protection" {
  type        = bool
  description = "Enable purge protection on Key Vault. Set false for dev environments where you need to destroy and recreate. Always true for production."
  default     = true
}

variable "keyvault_default_action" {
  type        = string
  description = "Default action for the Key Vault data-plane firewall. \"Allow\" (default) keeps the starter UX working — apply and `make seed-secrets` write nine secrets via the data plane, and \"Deny\" without operator IP allowlisting blocks that. Production deployments set \"Deny\" and populate keyvault_allowed_ips."
  default     = "Allow"

  validation {
    condition     = contains(["Allow", "Deny"], var.keyvault_default_action)
    error_message = "keyvault_default_action must be 'Allow' or 'Deny'."
  }
}

variable "keyvault_allowed_ips" {
  type        = list(string)
  description = "Public IPs / CIDRs allowed through the Key Vault firewall when keyvault_default_action = \"Deny\". The AKS subnet is allowlisted automatically via the Microsoft.KeyVault service endpoint."
  default     = []
}

variable "terraform_principal_type" {
  type        = string
  description = "Principal type of the identity running `terraform apply`, applied to its \"Key Vault Secrets Officer\" grant. Null (default) omits the field and lets Azure infer it, which is correct everywhere except subscriptions that delegate Microsoft.Authorization/roleAssignments/write through an ABAC condition on principalType — those reject requests that omit it with a generic 403. Set \"User\" for an interactive `az login` or \"ServicePrincipal\" for a CI pipeline. Managed-identity grants elsewhere in this module hardcode \"ServicePrincipal\" and need no toggle."
  default     = null

  validation {
    condition     = var.terraform_principal_type == null ? true : contains(["User", "Group", "ServicePrincipal"], var.terraform_principal_type)
    error_message = "terraform_principal_type must be 'User', 'Group', or 'ServicePrincipal'. Omit it entirely (or set null) to let Azure infer the type — an empty string is not a valid opt-out."
  }
}

variable "aks_authorized_ip_ranges" {
  type        = list(string)
  description = "External CIDRs permitted to reach the AKS API server. Empty list (default) omits the api_server_access_profile block, leaving the master publicly reachable so Terraform-driven Helm/kubectl steps work from any apply host. Production deployments populate this with operator/CI egress CIDRs."
  default     = []
}

# Private API server, Entra-only access, and a user-assigned control-plane
# identity, for landing zones whose Azure Policy requires them. All off by
# default and ignored when create_cluster = false. private_cluster_enabled and
# private_dns_zone_id are fixed at creation: Azure has no in-place update, so
# terraform_data.aks_access_guard refuses either edit on an existing cluster
# rather than letting the provider replace it. It refuses an identity change
# too, which Azure does make in place, because grants held by the old identity
# do not follow the control plane to the new one.
variable "aks_private_cluster_enabled" {
  type        = bool
  description = "Give the AKS API server a private endpoint in the cluster VNet and no public address. The apply host needs a network path to it (a jumpbox, VPN, or a runner in a peered VNet) and DNS that resolves the private zone. Set before the first apply."
  default     = false

  validation {
    # Authorized IP ranges filter the public endpoint, which a private cluster
    # does not have; Azure rejects the pair.
    condition     = !var.aks_private_cluster_enabled || length(var.aks_authorized_ip_ranges) == 0
    error_message = "aks_authorized_ip_ranges filters the public API server endpoint, which a private cluster does not have. Clear aks_authorized_ip_ranges, or set aks_private_cluster_enabled = false."
  }
}

variable "aks_private_dns_zone_id" {
  type        = string
  description = "Private DNS zone for a private API server. Empty (default) or \"System\": AKS creates the zone in the node resource group. \"None\": AKS creates no private zone, and the module turns on the public FQDN, which Azure requires with None: the API server's name then resolves through public DNS to its private IP, so the nodes' and operators' DNS must resolve public names. A zone resource ID: AKS registers the API server there, which requires aks_control_plane_identity = \"user\" with Private DNS Zone Contributor on the zone. Set before the first apply."
  default     = ""

  validation {
    condition     = contains(["", "System", "None"], var.aks_private_dns_zone_id) || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+$", var.aks_private_dns_zone_id))
    error_message = "aks_private_dns_zone_id must be empty, \"System\", \"None\", or a private DNS zone resource ID (/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/privateDnsZones/<zone>)."
  }

  validation {
    condition     = var.aks_private_dns_zone_id == "" || var.aks_private_cluster_enabled
    error_message = "aks_private_dns_zone_id only applies to a private API server. Set aks_private_cluster_enabled = true, or leave aks_private_dns_zone_id empty."
  }

  validation {
    # AKS names the private API server under its own domain per cloud, and a
    # zone can only hold names under its own name, so AKS refuses any other zone
    # at create, after the rest of stage 1 has run. Azure Government's domain is
    # cx.aks.containerservice.azure.us, not the azmk8s.io that Microsoft's
    # private-endpoint DNS table lists for it. The four forms are the ones AKS's
    # own error message accepts; "private." is for API Server VNet integration.
    condition = contains(["", "System", "None"], var.aks_private_dns_zone_id) || can(regex(
      format("(?i)/privateDnsZones/(?:[a-z0-9-]{1,32}\\.)?(?:private|privatelink)\\.%s\\.%s$",
        replace(lower(var.location), " ", ""),
      var.azure_environment == "usgovernment" ? "cx\\.aks\\.containerservice\\.azure\\.us" : "azmk8s\\.io"),
      var.aks_private_dns_zone_id
    ))
    error_message = "aks_private_dns_zone_id names a zone AKS will not use for a cluster in this location and cloud. The zone must be privatelink.<location>.cx.aks.containerservice.azure.us in Azure Government (azure_environment = \"usgovernment\") or privatelink.<location>.azmk8s.io in commercial Azure, optionally with a subzone prefix of up to 32 letters, digits or hyphens (<subzone>.privatelink...), or private.<location>... for API Server VNet integration. <location> is var.location, for example usgovvirginia."
  }

  validation {
    # A system-assigned identity does not exist until the cluster does, so
    # nothing can grant it rights on the zone before AKS needs them.
    condition     = contains(["", "System", "None"], var.aks_private_dns_zone_id) || var.aks_control_plane_identity == "user"
    error_message = "A custom aks_private_dns_zone_id requires aks_control_plane_identity = \"user\": AKS registers the API server in the zone as the control-plane identity, which needs Private DNS Zone Contributor on it before the cluster is created."
  }
}

variable "aks_entra_only" {
  type        = bool
  description = "Entra-only access to AKS: Entra ID integration with Azure RBAC for Kubernetes authorization, and local accounts disabled. Terraform's Helm and Kubernetes providers then authenticate through kubelogin, which must be on the apply host's PATH, as the az CLI identity, which needs cluster-admin through aks_entra_admin_group_object_ids or the Azure Kubernetes Service RBAC Cluster Admin role. Azure cannot turn Entra integration off once it is on."
  default     = false
}

variable "aks_entra_admin_group_object_ids" {
  type        = list(string)
  description = "Object IDs of Entra groups granted cluster-admin on an Entra-only cluster. Requires aks_entra_only = true."
  default     = []

  validation {
    condition     = alltrue([for id in var.aks_entra_admin_group_object_ids : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", id))])
    error_message = "Each aks_entra_admin_group_object_ids entry must be an Entra group object ID (a GUID)."
  }

  validation {
    condition     = length(var.aks_entra_admin_group_object_ids) == 0 || var.aks_entra_only
    error_message = "aks_entra_admin_group_object_ids only applies to an Entra-only cluster. Set aks_entra_only = true, or leave the list empty."
  }
}

variable "aks_control_plane_identity" {
  type        = string
  description = "Identity the AKS control plane runs as. \"system\" (default): a system-assigned identity, which exists only once the cluster does, so its grants on a VNet you supply can only be made after creation. \"user\": a user-assigned identity, aks_control_plane_identity_id or, when that is empty, <cluster_name>-control-plane created in the deployment resource group before the cluster. Set before the first apply: a change on an existing cluster is refused."
  default     = "system"

  validation {
    condition     = contains(["system", "user"], var.aks_control_plane_identity)
    error_message = "aks_control_plane_identity must be \"system\" or \"user\"."
  }
}

variable "aks_control_plane_identity_id" {
  type        = string
  description = "Resource ID of an existing user-assigned identity for the AKS control plane, with aks_control_plane_identity = \"user\". Empty (default): the module creates one, which requires aks_control_plane_identity_manage_grants to resolve to true. Set before the first apply."
  default     = ""

  validation {
    condition     = var.aks_control_plane_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.aks_control_plane_identity_id))
    error_message = "aks_control_plane_identity_id must be a user-assigned identity resource ID (/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>)."
  }

  validation {
    condition     = var.aks_control_plane_identity_id == "" || var.aks_control_plane_identity == "user"
    error_message = "aks_control_plane_identity_id only applies to a user-assigned control plane. Set aks_control_plane_identity = \"user\", or leave aks_control_plane_identity_id empty."
  }

  # An identity created in the same apply has no principal ID at plan, so the
  # grant check could only fail partway through the apply. A supplied one is
  # checked at plan, before anything is created.
  validation {
    condition     = !var.create_cluster || var.aks_control_plane_identity != "user" || coalesce(var.aks_control_plane_identity_manage_grants, var.create_vnet) || var.aks_control_plane_identity_id != ""
    error_message = "With aks_control_plane_identity = \"user\" and aks_control_plane_identity_manage_grants = false, the default when create_vnet = false, set aks_control_plane_identity_id. Create the identity and have the network's owner grant it first, so the plan can check its grants. If Terraform can make the grants, set aks_control_plane_identity_manage_grants = true instead."
  }
}

variable "aks_control_plane_identity_manage_grants" {
  type        = bool
  description = "Whether Terraform grants the user-assigned control-plane identity Network Contributor on the AKS subnet and, with a custom aks_private_dns_zone_id, Network Contributor on the VNet and Private DNS Zone Contributor on the zone. Null (default) follows create_vnet, so a VNet Terraform creates gets the grants and a VNet you supply does not. With false, whoever owns the network makes the grants before the first apply, on an identity supplied in aks_control_plane_identity_id: the plan checks the identity holds a role, built-in or custom, on the subnet, its route table if it has one, and the zone (not the VNet, which a zone already linked to it does not need), and fails naming the principal ID and the az commands to run when it does not. Set before the first apply: a change on an existing cluster is refused, and the refusal names the state moves that make it."
  default     = null

  validation {
    condition     = var.aks_control_plane_identity_manage_grants == null || var.aks_control_plane_identity == "user"
    error_message = "aks_control_plane_identity_manage_grants only applies to a user-assigned control plane. Set aks_control_plane_identity = \"user\", or leave aks_control_plane_identity_manage_grants unset."
  }
}

variable "aks_network_owner_checks" {
  type        = bool
  description = "Whether plan reads two things on a network you supply, to catch at plan what Azure would otherwise refuse at cluster create: the node subnet's route table (with aks_outbound_type = \"userDefinedRouting\", to check its 0.0.0.0/0 next hop, and to warn on a missing default route or service-tag-only egress; needs read on the route table), and, with aks_control_plane_identity_manage_grants = false, the control-plane identity's direct role assignments on the subnet, route table and private DNS zone. Set false where the deploying identity cannot read the route table, or where the network owner grants the control-plane identity its roles through group membership, which the direct-assignment check cannot see. Azure still checks the grants and the next hop when it creates the cluster; the two warnings have no counterpart there."
  default     = true
}

variable "location" {
  type        = string
  description = "The location of the LangSmith deployment"
  default     = "eastus"
}

# Not `environment`, which is already the tag value above. The two accepted
# values are the azurerm and azapi provider names for the clouds this module is
# tested against; the provider blocks in versions.tf take it verbatim, and
# local.azure_cloud maps it to the DNS names that differ between the clouds.
variable "azure_environment" {
  type        = string
  description = "Azure cloud to deploy into: 'public' (commercial Azure) or 'usgovernment' (Azure Government). Sets the azurerm and azapi provider environment and the private DNS zone, public IP DNS and Blob endpoint names that differ between the two. Overrides ARM_ENVIRONMENT."
  default     = "public"

  validation {
    condition     = contains(["public", "usgovernment"], var.azure_environment)
    error_message = "azure_environment must be 'public' or 'usgovernment'."
  }
}

variable "subscription_id" {
  type        = string
  description = "The subscription id of the LangSmith deployment"

  # A non-GUID value (e.g. the row number from `az account list -o table`) is
  # only rejected once azurerm builds its authorizer, which reports it as an
  # opaque auth failure. Catch the shape here instead.
  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.subscription_id))
    error_message = "subscription_id must be a GUID, not a subscription name or list index. Get it with: az account show --query id -o tsv"
  }
}

variable "create_vnet" {
  type        = bool
  description = "Whether to create a new VNet. If false, vnet_id is required and each subnet is either supplied via its *_subnet_id variable or carved out of that VNet by Terraform."
  default     = true
}

variable "vnet_address_space" {
  type        = list(string)
  description = "Address space of the VNet Terraform creates. Ignored when create_vnet = false, where vnet_id's own address space applies. Pick a range that does not overlap any network this VNet will be peered with or reach over ExpressRoute or VPN: Azure creates an overlapping VNet without complaint, and the collision surfaces at the first peering. Moving it means moving the subnet prefixes too (aks_subnet_address_prefix, postgres_subnet_address_prefix, redis_subnet_address_prefix, and agic_subnet_address_prefix and bastion_subnet_address_prefix when those features are on), since their defaults sit inside 10.0.0.0/17. Plan rejects a prefix outside this space. Fixed on the VNet in practice: Azure refuses to remove a range that subnets still use."
  default     = ["10.0.0.0/17"]

  # Parsed here for the reason aks_service_cidr is: the containment math in
  # main.tf splits each range on "." and would fail on an IPv6 range or a
  # non-CIDR as a function error that names neither the variable nor the fix.
  validation {
    condition     = length(var.vnet_address_space) > 0 && alltrue([for cidr in var.vnet_address_space : can(cidrnetmask(cidr))])
    error_message = "vnet_address_space must list at least one IPv4 CIDR range, such as [\"10.0.0.0/17\"]."
  }

  # try(..., true) so a value that is not a CIDR fails only the check above.
  validation {
    condition     = alltrue([for cidr in var.vnet_address_space : try(cidr == cidrsubnet(cidr, 0, 0), true)])
    error_message = "vnet_address_space has a range with host bits set. Use the network address of each range, for example 10.0.0.0/17 rather than 10.0.0.5/17: plan checks subnet containment against the masked range, while Azure is sent the value as written."
  }
}

# ── Bring-your-own AKS cluster ────────────────────────────────────────────────
# Set create_cluster = false to deploy onto a cluster the customer already runs.
# Terraform still provisions Key Vault, Storage, Managed Identities, and
# federated credentials — it just reads the cluster instead of creating it.
# create_vnet = false is required: the cluster's nodes already run in an existing
# subnet, and a subnet Terraform carves could never be one of them, so supply
# vnet_id and the subnet ids. Prerequisites on the existing cluster:
#   • OIDC issuer + Workload Identity enabled (az aks update --enable-oidc-issuer
#     --enable-workload-identity) — required for the federated credentials below.
#   • Reachable API server from the apply host (k8s-bootstrap installs cert-manager/KEDA).
#   • On a cluster with Entra ID integration (local accounts on or off), the
#     kubernetes/helm providers sign in through kubelogin with the caller's az
#     session (aks_kube_auth): kubelogin on the PATH, and cluster-admin rights for
#     whoever runs the apply. With Azure RBAC on the cluster that is an Azure role
#     (Azure Kubernetes Service RBAC Cluster Admin); with Kubernetes RBAC it is
#     membership in one of the cluster's admin_group_object_ids or a
#     ClusterRoleBinding to cluster-admin, since Azure roles grant nothing there.

variable "aks_kube_auth" {
  type        = string
  description = "How Terraform's Kubernetes and Helm providers sign in to the cluster. 'auto' (default) uses Entra ID through kubelogin when the cluster has Entra ID integration, where azurerm returns no client certificate, and the kube_config certificate otherwise. Entra sign-in needs kubelogin on the PATH and an az login with cluster-admin rights: an Azure role such as Azure Kubernetes Service RBAC Cluster Admin when the cluster uses Azure RBAC, or membership in one of the cluster's admin_group_object_ids or a ClusterRoleBinding to cluster-admin when it uses Kubernetes RBAC (azure_rbac_enabled = false), where Azure roles grant nothing."
  default     = "auto"

  validation {
    condition     = contains(["auto", "entra", "certificate"], var.aks_kube_auth)
    error_message = "aks_kube_auth must be 'auto', 'entra', or 'certificate'."
  }

  validation {
    condition     = !var.create_cluster || !var.aks_entra_only || var.aks_kube_auth != "certificate"
    error_message = "aks_kube_auth = 'certificate' cannot sign in to a cluster with aks_entra_only = true, which disables local accounts. Use 'auto' or 'entra'."
  }
}

variable "create_cluster" {
  type        = bool
  description = "Whether to create a new AKS cluster. Set false to attach to a pre-existing cluster — provide existing_cluster_name (and existing_cluster_resource_group_name if it lives outside the resource group this module creates)."
  default     = true
}

variable "existing_cluster_name" {
  type        = string
  description = "Name of the pre-existing AKS cluster to attach to. Required when create_cluster = false, leaving it empty fails the plan rather than falling back to a derived name."
  default     = ""

  validation {
    condition     = var.existing_cluster_name == "" || !var.create_cluster
    error_message = "existing_cluster_name applies only when attaching to a cluster you already own, and create_cluster is true. Set create_cluster = false to attach, or use cluster_name to pin the name of the cluster this module creates."
  }
}

variable "existing_cluster_resource_group_name" {
  type        = string
  description = "Resource group containing the pre-existing AKS cluster. Required when create_cluster = false. No default is derived: the only name this module could guess is langsmith-rg<identifier>, the resource group it creates for Key Vault and Storage, which is not where a cluster the customer's platform team owns lives."
  default     = ""
}

variable "existing_cluster_node_pools_managed" {
  type        = bool
  description = "Whether Terraform should add the additional node pools (e.g. the 'large' pool for ClickHouse) to a pre-existing cluster. Defaults to false, so attaching to a customer's cluster changes nothing about it: the cluster's own pools run every workload, and you must confirm they have capacity for ClickHouse and LangGraph. Terraform never adopts existing pools, it only ever adds new ones, so setting this true adds a pool alongside the customer's rather than taking over theirs. Only used when create_cluster = false."
  default     = false
}

variable "vnet_id" {
  type        = string
  description = "The id of the existing VNet to use. Required when create_vnet is false. Any subnet Terraform creates is placed in this VNet's resource group."
  default     = ""

  validation {
    condition     = var.vnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+$", var.vnet_id))
    error_message = "vnet_id must be a full VNet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<name>"
  }
}

# ── Bring-your-own subnets (optional, only when create_vnet = false) ──────────
# Each subnet is independent. Supply an ID to reuse an existing subnet; leave it
# empty and Terraform creates that subnet inside vnet_id using the matching
# *_subnet_address_prefix, with the correct delegation applied.
#
# The IDs are matched against the full 11-segment shape, case-insensitively.
# Anchoring both ends is what lets main.tf index the segments positionally to
# locate a supplied subnet, and Azure treats resource IDs as case-insensitive.

variable "aks_subnet_id" {
  type        = string
  description = "The id of an existing subnet to use for the AKS cluster. Leave empty to have Terraform create one in vnet_id using aks_subnet_address_prefix. An existing subnet must carry the Microsoft.Storage and Microsoft.KeyVault service endpoints: the blob storage firewall is always default-deny and allowlists this subnet by ID, and Azure rejects a subnet rule when the matching endpoint is absent. Terraform checks this at plan time, or adds them itself when manage_byo_subnet_service_endpoints is set."
  default     = ""

  validation {
    condition     = var.aks_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.aks_subnet_id))
    error_message = "aks_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "postgres_subnet_id" {
  type        = string
  description = "The id of an existing subnet to use for the Postgres server. Leave empty to have Terraform create one in vnet_id using postgres_subnet_address_prefix. An existing subnet must already be delegated to Microsoft.DBforPostgreSQL/flexibleServers and hold no other resources. Terraform checks the delegation at plan time."
  default     = ""

  validation {
    condition     = var.postgres_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.postgres_subnet_id))
    error_message = "postgres_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "redis_subnet_id" {
  type        = string
  description = "The id of an existing subnet to use for the Redis private endpoint. Leave empty to have Terraform create one in vnet_id using redis_subnet_address_prefix. This subnet must NOT be delegated — Azure Managed Redis is reached through a private endpoint, and a delegated subnet would reject it."
  default     = ""

  validation {
    condition     = var.redis_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.redis_subnet_id))
    error_message = "redis_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "agic_subnet_id" {
  type        = string
  description = "The id of an existing subnet for the Application Gateway, required when ingress_controller = \"agic\" and create_vnet = false. Unlike the three above there is no carve path: Terraform will not create an Application Gateway subnet inside a VNet it does not own. Application Gateway v2 needs the subnet to itself, and Azure recommends a /24. It must also be delegated to Microsoft.Network/applicationGateways, or Azure rejects the gateway during apply; Terraform reads the delegation at plan time and warns when it is missing."
  default     = ""

  validation {
    condition     = var.agic_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.agic_subnet_id))
    error_message = "agic_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "bastion_subnet_id" {
  type        = string
  description = "The id of an existing subnet for Azure Bastion, required when create_bastion = true and create_vnet = false. Azure requires the subnet be named exactly AzureBastionSubnet and be /26 or larger; Terraform checks the name at plan time. There is no carve path, for the same reason as agic_subnet_id."
  default     = ""

  validation {
    condition     = var.bastion_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.bastion_subnet_id))
    error_message = "bastion_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "manage_byo_subnet_service_endpoints" {
  type        = bool
  description = "Add the Microsoft.Storage and Microsoft.KeyVault service endpoints to the subnet given as aks_subnet_id, instead of failing the plan when they are missing. Terraform patches only that one property and leaves the rest of the subnet — address prefixes, delegations, NSG and route table associations — to whoever owns it. Needs Microsoft.Network/virtualNetworks/subnets/write on the subnet, so leave this false when it belongs to a network team that only granted read, or when their own tooling manages its endpoints and both would rewrite the property on every run."
  default     = false
}

variable "aks_subnet_address_prefix" {
  type        = list(string)
  description = "Prefix for the AKS subnet, used when Terraform creates it. In node-subnet mode (the aks_network_mode default) Azure CNI puts node and pod IPs in this range, so it needs (max_count + 1) * (max_pods + 1) addresses per node pool, which is 764 at the default sizing. Terraform checks this at plan time, because an undersized subnet applies cleanly and then stalls the autoscaler. The default is sized for the VNet Terraform builds; under create_vnet = false it must fall inside your VNet's address space, which plan also checks. In overlay mode only nodes draw from it, so a /24 holds a pool total of 251 nodes and the default is far larger than needed."
  default     = ["10.0.0.0/19"] # 8k IP addresses
}

variable "postgres_database_name" {
  type        = string
  description = "Name of the PostgreSQL database LangSmith connects to. Must match the database that exists on the server."
  default     = "langsmith"
}

variable "postgres_source" {
  type        = string
  description = "PostgreSQL deployment type. 'external' provisions Azure Database for PostgreSQL Flexible Server (private VNet). 'in-cluster' uses the chart-managed in-cluster Postgres pod (dev/demo only)."
  default     = "external"

  validation {
    condition     = contains(["external", "in-cluster"], var.postgres_source)
    error_message = "postgres_source must be 'external' or 'in-cluster'."
  }
}

variable "postgres_sku_name" {
  type        = string
  description = "SKU for the PostgreSQL Flexible Server. Exposed because LocationIsOfferRestricted is sometimes scoped to a SKU family, so switching tiers can clear it without changing region."
  default     = "GP_Standard_D2ds_v4"
}

variable "postgres_version" {
  type        = string
  description = "Major PostgreSQL version for the Flexible Server, 11 through 18. Raising this on an existing server runs an in-place major upgrade: irreversible, with downtime scaled to the instance size. Lowering it destroys and recreates the server. Run 'az postgres flexible-server list-skus -l <region>' to see what the subscription is offered."
  default     = "16"
}

variable "postgres_storage_mb" {
  type        = number
  description = "Data disk size in MB. Auto-grow is off, so size upfront: 32768 = 32 GB, 65536 = 64 GB, 131072 = 128 GB."
  default     = 32768
}

variable "postgres_storage_tier" {
  type        = string
  description = "Premium SSD tier for the data disk. The default tier tracks the disk size (32768 MB puts it at P4, 120 IOPS); raise it for more IOPS at the same size."
  default     = "P4"
}

variable "postgres_backup_retention_days" {
  type        = number
  description = "Days of automated backups to retain, 7 through 35. Changing this applies in place with no downtime."
  default     = 7
}

variable "redis_source" {
  type        = string
  description = "Redis deployment type. 'external' provisions Azure Managed Redis (private endpoint). 'in-cluster' uses the chart-managed in-cluster Redis pod (dev/demo only)."
  default     = "external"

  validation {
    condition     = contains(["external", "in-cluster"], var.redis_source)
    error_message = "redis_source must be 'external' or 'in-cluster'."
  }

  # Azure Managed Redis is not offered in Azure Government: Microsoft's private
  # endpoint DNS reference lists no redisEnterprise zone for it, and Azure Cache
  # for Redis there is 6.0, below LangSmith's 6.2 floor. Refused at plan rather
  # than left to fail mid-apply on a resource type the cloud does not have.
  validation {
    condition     = !(var.redis_source == "external" && var.azure_environment == "usgovernment")
    error_message = "redis_source = \"external\" provisions Azure Managed Redis, which Azure Government does not offer. Set redis_source = \"in-cluster\", or point the chart at a Redis you run yourself."
  }
}

# No Terraform resource reads this — where ClickHouse runs is a Helm-values
# decision, and helm/scripts/init-values.sh parses it out of terraform.tfvars.
# The declaration earns its place through the validation block: init-values.sh
# tests only for "external" and treats everything else as in-cluster, so without
# a plan-time check a typo would quietly deploy the chart's dev-grade ClickHouse
# StatefulSet on a deployment that asked for a managed one.
# tflint-ignore: terraform_unused_declarations
variable "clickhouse_source" {
  type        = string
  description = "ClickHouse deployment type. 'in-cluster' deploys ClickHouse as a pod via Helm (dev/POC only). 'external' for LangChain Managed ClickHouse (recommended for production) — see https://docs.langchain.com/langsmith/langsmith-managed-clickhouse"
  default     = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "external"], var.clickhouse_source)
    error_message = "clickhouse_source must be 'in-cluster' or 'external'."
  }
}

# ── External ClickHouse connection ────────────────────────────────────────────
# With clickhouse_source = "external" and clickhouse_host set, the k8s-bootstrap
# module writes the langsmith-clickhouse Secret the chart reads (host, ports,
# user, password, database, tls, the chart's own key names) and init-values.sh
# skips its prompt for them. With clickhouse_host empty, init-values.sh prompts
# as before and creates the Secret itself. A custom CA for the server goes
# through langsmith_custom_ca_secret_name: the chart validates ClickHouse's
# certificate against config.customCa, not a ClickHouse-specific secret.
variable "clickhouse_host" {
  type        = string
  description = "Host of an external ClickHouse, with clickhouse_source = \"external\": a self-hosted cluster (for example the Altinity operator's service, <chi>-<cluster>.<namespace>.svc) or a managed endpoint. Set, Terraform writes the langsmith-clickhouse Secret from the clickhouse_* variables and make init-values skips its prompt; empty (default), init-values prompts for the connection and creates the Secret itself. A host without a port; the ports are clickhouse_http_port and clickhouse_native_port."
  default     = ""

  validation {
    condition     = var.clickhouse_host == "" || var.clickhouse_source == "external"
    error_message = "clickhouse_host only applies with clickhouse_source = \"external\". Set clickhouse_source = \"external\", or leave clickhouse_host empty."
  }

  validation {
    condition     = var.clickhouse_host == "" || can(regex("^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$", var.clickhouse_host))
    error_message = "clickhouse_host must be a host name or address with no scheme, port or path (e.g. 'ch-repl-replicated.langsmith-data.svc' or 'abc.clickhouse.cloud')."
  }
}

variable "clickhouse_http_port" {
  type        = number
  description = "HTTP port of the external ClickHouse (the chart's clickhouse_port): 8123 plain, 8443 with TLS. Applies with clickhouse_host."
  default     = 8443

  validation {
    condition     = var.clickhouse_http_port >= 1 && var.clickhouse_http_port <= 65535
    error_message = "clickhouse_http_port must be a port number from 1 to 65535."
  }
}

variable "clickhouse_native_port" {
  type        = number
  description = "Native protocol port of the external ClickHouse (the chart's clickhouse_native_port): 9000 plain, 9440 with TLS. Applies with clickhouse_host."
  default     = 9440

  validation {
    condition     = var.clickhouse_native_port >= 1 && var.clickhouse_native_port <= 65535
    error_message = "clickhouse_native_port must be a port number from 1 to 65535."
  }
}

variable "clickhouse_user" {
  type        = string
  description = "User LangSmith connects to the external ClickHouse as. Applies with clickhouse_host."
  default     = "default"
}

variable "clickhouse_password" {
  type        = string
  description = "Password of clickhouse_user. Required with clickhouse_host. Sensitive: put it in secrets.auto.tfvars, not terraform.tfvars; it is written to the langsmith-clickhouse Secret and held in state, as the Postgres password is."
  default     = ""
  sensitive   = true

  validation {
    condition     = var.clickhouse_host == "" || var.clickhouse_password != ""
    error_message = "clickhouse_password is required with clickhouse_host: the chart reads every connection field from the Secret, and a missing key leaves every LangSmith pod in CreateContainerConfigError."
  }
}

variable "clickhouse_database" {
  type        = string
  description = "Database LangSmith uses on the external ClickHouse. Applies with clickhouse_host."
  default     = "default"
}

variable "clickhouse_tls" {
  type        = bool
  description = "Whether LangSmith connects to the external ClickHouse over TLS. The certificate is validated against the system CAs, plus the bundle in langsmith_custom_ca_secret_name when set. Applies with clickhouse_host."
  default     = true
}

variable "clickhouse_cluster" {
  type        = string
  description = "Name of the ClickHouse cluster (the cluster in the server's remote_servers, for example the Altinity operator's cluster name) that LangSmith's migrations create tables ON CLUSTER in, written as clickhouse.external.cluster. Set it before the first deploy against a replicated ClickHouse: the first migration decides whether tables are Replicated*MergeTree, and a standalone schema cannot be converted later. Empty (default) creates standalone tables. Applies with clickhouse_source = \"external\", whether or not Terraform writes the Secret."
  default     = ""

  validation {
    condition     = var.clickhouse_cluster == "" || var.clickhouse_source == "external"
    error_message = "clickhouse_cluster only applies with clickhouse_source = \"external\": the chart's own ClickHouse is a single server with no cluster."
  }

  validation {
    condition     = var.clickhouse_cluster == "" || can(regex("^[A-Za-z0-9_.-]+$", var.clickhouse_cluster))
    error_message = "clickhouse_cluster must match ^[A-Za-z0-9_.-]+$: init-values.sh writes it into langsmith-values-overrides.yaml inside double quotes with no escaping."
  }
}

variable "redis_subnet_address_prefix" {
  type        = list(string)
  description = "Prefix for the Redis subnet. Can be disjoint IP ranges. Under create_vnet = false it must fall inside your VNet's address space, which plan checks."
  default     = ["10.0.48.0/20"] # 4k IP addresses
}

variable "postgres_subnet_address_prefix" {
  type        = list(string)
  description = "Prefix for the Postgres subnet. Can be disjoint IP ranges. Under create_vnet = false it must fall inside your VNet's address space, which plan checks."
  default     = ["10.0.32.0/20"] # 4k IP addresses
}

variable "enable_subnet_nsgs" {
  type        = bool
  description = "Attach a network security group to each subnet Terraform creates. The Postgres and Redis subnets then admit only the AKS subnet (5432; 10000 and 8500-8599), and the AKS subnet admits Internet traffic on 80 and 443 for the ingress load balancer. Outbound keeps Azure's defaults. A subnet you supply keeps whatever NSG you gave it."
  default     = false
}

variable "amr_sku" {
  type        = string
  description = "Azure Managed Redis SKU. Balanced_B1 (1 GB) is the default — Balanced_B0 (0.5 GB) exists but sits on the most capacity-constrained pool and intermittently fails to allocate, and it can't run high availability. Bump (Balanced_B3/B5/...) for more memory. A larger SKU does not cure InsufficientCapacity: that shortage is regional and reaches every Balanced size, so use redis_location for it. (Replaces the classic redis_capacity.)"
  default     = "Balanced_B1"
}

variable "redis_clustering_policy" {
  type        = string
  description = "AMR clustering policy. OSSCluster selects the LangSmith cluster client; EnterpriseCluster the standalone client with clusterSafeMode. Change it only for an AMR instance that is already on EnterpriseCluster."
  default     = "OSSCluster"

  # The child module validates the same two values, but with redis_source =
  # in-cluster it has count 0 and a typo would pass unremarked; the root says so
  # on the variable the operator set.
  validation {
    condition     = contains(["OSSCluster", "EnterpriseCluster"], var.redis_clustering_policy)
    error_message = "redis_clustering_policy must be \"OSSCluster\" or \"EnterpriseCluster\"."
  }
}

variable "redis_high_availability" {
  type        = bool
  description = "Zone-redundant HA for Azure Managed Redis (primary + replica across nodes). Required for the AMR SLA, so set true for production. Unsupported on Balanced_B0."
  default     = false
}

variable "redis_location" {
  type        = string
  description = "Region for the AMR cluster. Defaults to var.location. Set this only when AMR reports InsufficientCapacity in your region — the private endpoint and every other resource stay in var.location, so the change is a cross-region private link, not a second deployment. Retrying after a failed create also needs a new redis_name: the failed attempt keeps the old name reserved, and ARM rejects it even when no resource is visible."
  default     = null
}

variable "blob_ttl_enabled" {
  type        = bool
  description = "Enable TTL for the blob container: lifecycle rules for trace blobs (ttl_s/, ttl_l/) and the raw values kept for redaction rules (ttl_1d/). When false, the module creates no management policy: you manage all lifecycle rules yourself, including a 1-day expiry on ttl_1d/."
  default     = true
}

variable "blob_ttl_short_days" {
  type        = number
  description = "The number of days to keep short-lived blobs"
  default     = 14

  # The wizard asks for this now, so it takes whatever an operator types. Azure
  # wants a whole number of days and rejects anything else when the lifecycle
  # policy is written — after the storage account already exists.
  validation {
    condition     = var.blob_ttl_short_days >= 1 && floor(var.blob_ttl_short_days) == var.blob_ttl_short_days
    error_message = "blob_ttl_short_days must be a whole number of days, 1 or greater."
  }
}

variable "blob_ttl_long_days" {
  type        = number
  description = "The number of days to keep long-lived blobs"
  default     = 400

  validation {
    condition     = var.blob_ttl_long_days >= 1 && floor(var.blob_ttl_long_days) == var.blob_ttl_long_days
    error_message = "blob_ttl_long_days must be a whole number of days, 1 or greater."
  }

  # Separate lifecycle rules on separate blob prefixes, so Azure accepts the
  # inverted pair and silently deletes the data meant to be kept longest first.
  validation {
    condition     = var.blob_ttl_long_days >= var.blob_ttl_short_days
    error_message = "blob_ttl_long_days must be greater than or equal to blob_ttl_short_days — long-lived blobs cannot be deleted sooner than short-lived ones."
  }
}

variable "storage_allowed_ips" {
  type        = list(string)
  description = "Public IPs / CIDRs allowed through the storage account default-deny firewall. AKS pod traffic is allowlisted automatically via the Microsoft.Storage service endpoint on the AKS subnet — only add operator workstations, CI runners, or other external clients that need to reach the blob data plane."
  default     = []
}

variable "storage_shared_access_key_enabled" {
  type        = bool
  description = "Whether the LangSmith trace-blob account accepts Shared Key (access key) authorization. Off by default: LangSmith reaches it through Workload Identity, and Terraform manages it through the management plane, so nothing uses a key. Policies built on the Azure security benchmark deny accounts that allow it. SmithDB's account has its own setting, smithdb_storage_shared_access_key_enabled. Changing it updates the account in place."
  default     = false
}

variable "smithdb_storage_shared_access_key_enabled" {
  type        = bool
  description = "Whether SmithDB's storage account accepts Shared Key (access key) authorization. Off by default: SmithDB reaches it through Workload Identity. Set true only for SmithDB's optional static-key authentication (smithdb.config.objectStore.azure.accessKeySecretKey); the trace-blob account stays as storage_shared_access_key_enabled sets it. Changing it updates the account in place."
  default     = false
}

variable "storage_allowed_copy_scope" {
  type        = string
  description = "Which storage accounts a copy into the LangSmith or SmithDB account may come from: \"AAD\" (the default: accounts in the same Entra tenant), \"PrivateLink\" (accounts with a private link to the same virtual network), or \"\" for any account, Azure's own default, which security-benchmark policies audit. LangSmith never copies between accounts, so either restriction changes nothing it does."
  default     = "AAD"

  validation {
    condition     = contains(["", "AAD", "PrivateLink"], var.storage_allowed_copy_scope)
    error_message = "storage_allowed_copy_scope must be \"AAD\", \"PrivateLink\" or \"\" (any account)."
  }
}

variable "storage_replication_type" {
  type        = string
  description = "Redundancy of the LangSmith trace-blob account, which holds every trace payload and attachment. LRS (the default, so no existing account moves) keeps three copies in one datacenter. ZRS spreads them across availability zones and keeps the account readable and writable through a zone loss; Microsoft recommends it for high availability, and it matches a cluster spread by availability_zones. GZRS adds a copy in the paired region. ZRS, GZRS and RAGZRS need a region with availability zones. Changing between LRS, GRS and RAGRS, or between ZRS, GZRS and RAGZRS, updates the account in place. A change across those two groups adds or removes zone redundancy, which the azurerm provider can only apply by deleting and recreating the account, so plan refuses it on an existing account: run Azure's conversion first (az storage account migration start), then set this to match. See README \"Storage redundancy\"."
  default     = "LRS"

  validation {
    condition     = contains(["LRS", "GRS", "RAGRS", "ZRS", "GZRS", "RAGZRS"], var.storage_replication_type)
    error_message = "storage_replication_type must be one of LRS, GRS, RAGRS, ZRS, GZRS or RAGZRS."
  }
}

# ── Blob storage private endpoints ────────────────────────────────────────────
# Without this, both storage accounts keep a public endpoint that a default-deny
# firewall filters down to the AKS subnet. That posture depends on the firewall
# staying correct; a wrong default_action or a stray ip_rules entry exposes the
# account. A Private Endpoint removes the internet-facing listener instead of
# filtering it, which is what a customer security review normally asks for.

variable "storage_private_endpoint_enabled" {
  type        = bool
  description = "Reach Blob Storage over Private Endpoints and turn off the public endpoint. Applies to both the LangSmith trace-blob account and the SmithDB object store, so the two never diverge. Leaving this false keeps the service-endpoint firewall. Each endpoint bills hourly and consumes one address in its subnet."
  default     = false
}

variable "storage_private_endpoint_subnet_id" {
  type        = string
  description = "Subnet that holds the blob Private Endpoints. Empty uses the AKS subnet, which needs no extra address space beyond one IP per endpoint. Supply a dedicated subnet when policy separates endpoints from nodes."
  default     = ""

  validation {
    condition     = var.storage_private_endpoint_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.storage_private_endpoint_subnet_id))
    error_message = "storage_private_endpoint_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "storage_private_dns_zone_id" {
  type        = string
  description = "Existing Blob private DNS zone to attach the endpoints to: privatelink.blob.core.windows.net, or privatelink.blob.core.usgovcloudapi.net in Azure Government. Empty creates one and links it to the VNet. Azure allows a zone name to be linked to a VNet once, so supply the central zone when the VNet already resolves that name — creating a second one fails the link."
  default     = ""

  validation {
    condition     = var.storage_private_dns_zone_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/privatelink\\.blob\\.core\\.${var.azure_environment == "usgovernment" ? "usgovcloudapi" : "windows"}\\.net$", var.storage_private_dns_zone_id))
    error_message = "storage_private_dns_zone_id must be the full resource ID of the Blob private DNS zone for azure_environment: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net (public) or .../privatelink.blob.core.usgovcloudapi.net (usgovernment)"
  }
}

# ── Central private DNS zones: PostgreSQL ─────────────────────────────────────
# In hub-and-spoke networks the network team owns every privatelink zone and
# links it to the hub's resolvers. A second zone of the same name in the
# deployment group either fails its VNet link or splits resolution, so a
# supplied zone replaces the one the module would create, and its VNet links
# stay the zone owner's.

variable "postgres_private_dns_zone_id" {
  type        = string
  description = "Existing private DNS zone for the PostgreSQL Flexible Servers (LangSmith's and, with enable_smithdb, the SmithDB metastore): typically privatelink.postgres.database.azure.com, or privatelink.postgres.database.usgovcloudapi.net in Azure Government. Empty creates one in the deployment resource group and links it to the VNet. When set, Terraform creates no zone and no VNet link: the zone's owner links it to the networks that must resolve the servers. A zone in another subscription needs the Microsoft.DBforPostgreSQL resource provider registered in that subscription, or the server create does not complete."
  default     = ""

  validation {
    condition     = var.postgres_private_dns_zone_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+\\.postgres\\.database\\.${var.azure_environment == "usgovernment" ? "usgovcloudapi\\.net" : "azure\\.com"}$", var.postgres_private_dns_zone_id))
    error_message = "postgres_private_dns_zone_id must be the full resource ID of a private DNS zone whose name ends in .postgres.database.azure.com (public) or .postgres.database.usgovcloudapi.net (usgovernment), for example /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com. Flexible Server in VNet-integration mode accepts only zones with that suffix."
  }

  validation {
    condition     = var.postgres_private_dns_zone_id == "" || var.postgres_source == "external" || var.enable_smithdb
    error_message = "postgres_private_dns_zone_id is set, but nothing would use it: the module creates a PostgreSQL Flexible Server only with postgres_source = \"external\" or enable_smithdb = true. Clear it, or enable one of those."
  }
}

# ── Key Vault Private Endpoint ────────────────────────────────────────────────
# The vault's data plane otherwise stays on a public endpoint, filtered by the
# firewall to the AKS subnet and keyvault_allowed_ips. With the endpoint, public
# network access is off and the vault is reachable only from networks that
# resolve its privatelink zone — which includes whatever runs terraform apply
# and `make seed-secrets`.

variable "keyvault_private_endpoint_enabled" {
  type        = bool
  description = "Reach the Key Vault the module creates over a Private Endpoint and turn off its public network access. Terraform writes two secrets into the vault on every apply and reads them on every plan, and `make seed-secrets` writes the rest, so with this on all three must run from a machine that reaches the endpoint (a jump host or self-hosted runner in the VNet or a peered network). The endpoint bills hourly and uses one address in its subnet. Requires create_keyvault = true: a vault you supply keeps the network settings its owner gave it."
  default     = false

  validation {
    condition     = !var.keyvault_private_endpoint_enabled || var.create_keyvault
    error_message = "keyvault_private_endpoint_enabled = true requires create_keyvault = true. The module never changes the network settings of a Key Vault you supply (create_keyvault = false); give that vault its private endpoint where it is managed."
  }

  validation {
    condition     = !var.keyvault_private_endpoint_enabled || length(var.keyvault_allowed_ips) == 0
    error_message = "keyvault_allowed_ips cannot be combined with keyvault_private_endpoint_enabled = true: the vault has no public endpoint for those rules to apply to. Clear keyvault_allowed_ips and reach the vault from inside the network, or leave the private endpoint off."
  }
}

variable "keyvault_private_endpoint_subnet_id" {
  type        = string
  description = "Subnet that holds the Key Vault Private Endpoint. Empty uses the blob endpoints' subnet (storage_private_endpoint_subnet_id, itself defaulting to the AKS subnet)."
  default     = ""

  validation {
    condition     = var.keyvault_private_endpoint_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.keyvault_private_endpoint_subnet_id))
    error_message = "keyvault_private_endpoint_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }

  validation {
    condition     = var.keyvault_private_endpoint_subnet_id == "" || var.keyvault_private_endpoint_enabled
    error_message = "keyvault_private_endpoint_subnet_id applies only with keyvault_private_endpoint_enabled = true."
  }
}

variable "keyvault_private_dns_zone_id" {
  type        = string
  description = "Existing Key Vault private DNS zone for the endpoint: privatelink.vaultcore.azure.net, or privatelink.vaultcore.usgovcloudapi.net in Azure Government. Empty creates one in the deployment resource group and links it to the VNet. When set, Terraform creates no zone and no VNet link; the endpoint registers its record in the supplied zone, which needs Microsoft.Network/privateDnsZones/join/action on that zone (see PERMISSIONS.md)."
  default     = ""

  validation {
    condition     = var.keyvault_private_dns_zone_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/privatelink\\.vaultcore\\.${var.azure_environment == "usgovernment" ? "usgovcloudapi\\.net" : "azure\\.net"}$", var.keyvault_private_dns_zone_id))
    error_message = "keyvault_private_dns_zone_id must be the full resource ID of the Key Vault private DNS zone for azure_environment: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net (public) or .../privatelink.vaultcore.usgovcloudapi.net (usgovernment). A private endpoint registers its record automatically only in a zone with exactly that name."
  }

  validation {
    condition     = var.keyvault_private_dns_zone_id == "" || var.keyvault_private_endpoint_enabled
    error_message = "keyvault_private_dns_zone_id applies only with keyvault_private_endpoint_enabled = true."
  }
}

# ── AKS node pool sizing guidance ─────────────────────────────────────────────
# Pass 2 (core LangSmith): ~13 vCPU / 24 GiB scheduled across default pool nodes.
#   backend×3 (3 vCPU/6Gi) + platformBackend (1 vCPU/2Gi) + queue×3 (3 vCPU/6Gi)
#   + ingestQueue×3 (3 vCPU/6Gi) + frontend + playground + aceBackend + system pods
#   → Standard_D8s_v5 × 3 nodes (24 vCPU / 96 GiB) comfortably fits Pass 2.
#
# Pass 3–5 (LangGraph Platform, Agent Builder, Insights): add ~3 vCPU / 5 GiB.
#   Total with autoscale headroom: max_count = 12 (Standard_D8s_v5).
#
# ClickHouse: 3.5 vCPU / 15 GiB request — always scheduled to the large pool
#   (Standard_D16s_v5, 16 vCPU / 64 GiB) via node affinity set in the chart.
#   Production recommendation from upstream: 8 vCPU / 32 GiB for heavy tracing load.
#
# Official LangSmith minimum: 16 vCPU / 64 GiB cluster-wide.
# See: https://docs.langchain.com/langsmith/kubernetes

variable "aks_kubernetes_version" {
  type        = string
  description = "Kubernetes version for the AKS cluster"
  default     = "1.35"
}

variable "default_node_pool_vm_size" {
  type        = string
  description = "VM size for the default AKS node pool. Standard_D8s_v5 (8 vCPU / 32 GiB) is the recommended baseline for Pass 2+ (external Postgres + Redis). Use Standard_D4s_v5 (4 vCPU / 16 GiB) only for light/demo deployments (in-cluster DBs). See sizing comment above."
  default     = "Standard_D8s_v5" # 8 vCPU, 32 GiB
}

variable "default_node_pool_min_count" {
  type        = number
  description = "Min node count for the default pool. Autoscaler never scales below this floor. Set to 3 for production — Pass 2 needs ~14.4 vCPU and 3× Standard_D8s_v5 provides 18,870m allocatable (76% CPU). Set to 1 for minimum/dev deployments."
  default     = 1
}

variable "default_node_pool_max_count" {
  type        = number
  description = "Max node count for the default pool. Pass 2: 4–6 nodes. Pass 3 (LangGraph Platform): 6. Pass 4 (Agent Builder): 8. Pass 5 (Insights): 10–12. Autoscaler scales within this limit — increasing max_count takes effect immediately with no node restarts."
  default     = 10
}

variable "default_node_pool_max_pods" {
  type        = number
  description = "Max pods per node in the default pool. AKS Azure CNI default is 30 — too low for LangSmith. Pass 2 alone needs ~32 pods (17 LangSmith + 15 system). Set to 60 to fit full multi-pass deployments on a single node. Immutable — changing requires node pool recreation. In overlay mode this no longer sizes the AKS subnet: every node takes a /24 of aks_pod_cidr whatever its max_pods, up to the overlay ceiling of 250."
  default     = 60
}

variable "aks_os_sku" {
  type        = string
  description = "Node OS image for the default pool, and for every additional pool that does not set its own os_sku. Ubuntu (the default, so that no existing pool changes) or AzureLinux, which Microsoft describes as having a reduced attack surface and uses as the system pool OS in AKS Automatic. AzureLinux3 and Ubuntu2204 pin a version; Ubuntu2404 needs azurerm 4.67.0, above this module's floor, so it is not accepted yet. The provider applies a change between any two of these values as an in-place update of the pool, which Azure carries out by reimaging its nodes. Windows SKUs are not accepted: every pool here is Linux."
  default     = "Ubuntu"

  validation {
    condition     = contains(["AzureLinux", "AzureLinux3", "Ubuntu", "Ubuntu2204"], var.aks_os_sku)
    error_message = "aks_os_sku must be one of AzureLinux, AzureLinux3, Ubuntu or Ubuntu2204."
  }
}

variable "aks_custom_ca_trust_certificate_files" {
  type        = list(string)
  description = "Paths to PEM files, one entry each, that AKS installs in the trust store of every Linux node: for example the internal CA that signs an image mirror's certificate. containerd on the node does the pulling and trusts only public CAs, so a mirror behind an internal CA fails every pull with 'x509: certificate signed by unknown authority' until its CA is here. Up to 10. Paths are relative to the directory Terraform runs in (infra/) or absolute, and the files are read at plan. Empty (default) leaves the cluster's custom CA trust unset. A change replaces every node: AKS creates new nodes, drains and deletes the old ones. The module owns the setting because the provider reads it back from the cluster, so a CA added by hand with az aks update is removed by the next apply. Nodes only: pods keep their own trust store, and LangSmith's is langsmith_custom_ca_secret_name. Each file becomes one entry, its content trimmed of surrounding whitespace with one trailing newline, and an entry may hold one certificate or a bundle of several. A cluster that already holds an entry keeps it, and the nodes plan no change, only when that stored value equals the file's trimmed content plus one newline, so to adopt an existing entry write the file from the cluster's value (az aks show, securityProfile.customCATrustCertificates, base64-decoded), bundle and comment lines included; an entry stored with no trailing newline, or more than one, cannot be matched by any file and is replaced once, with every node. A file holds certificate blocks (the BEGIN and END markers alone on their lines, base64 between, as the node's PEM decoder reads them), with comment lines starting with # and blank lines around them at most; a key, a byte-order mark, an openssl Bag Attributes preamble, a note after a marker or a commented-out certificate is refused. A bundle file is one entry toward the limit of 10. Ignored when create_cluster = false, and the file checks are skipped then. The files must stay in place for the life of the cluster: Terraform reads them at every plan, including the one for destroy, so a file that has gone blocks destroy until it is restored or removed from the list."
  default     = []

  validation {
    condition     = length(var.aks_custom_ca_trust_certificate_files) <= 10
    error_message = "aks_custom_ca_trust_certificate_files lists ${length(var.aks_custom_ca_trust_certificate_files)} files, and AKS installs at most 10 custom CA certificates on a node. List only the CAs the nodes need to reach the image mirror: the root of each chain is enough when the mirror serves its intermediates."
  }

  validation {
    condition     = length(distinct(var.aks_custom_ca_trust_certificate_files)) == length(var.aks_custom_ca_trust_certificate_files)
    error_message = "aks_custom_ca_trust_certificate_files lists the same file more than once: ${join(", ", distinct([for i, f in var.aks_custom_ca_trust_certificate_files : f if contains(slice(var.aks_custom_ca_trust_certificate_files, 0, i), f)]))}. List each CA once."
  }

  # The file checks below run only for a cluster this module creates: an
  # attached cluster ignores the list, and a missing file must not block it.
  # A ternary rather than || : Terraform 1.11 evaluates both operands.
  validation {
    condition     = var.create_cluster ? alltrue([for f in var.aks_custom_ca_trust_certificate_files : can(file(f))]) : true
    error_message = "aks_custom_ca_trust_certificate_files names files Terraform cannot read: ${join(", ", [for f in var.aks_custom_ca_trust_certificate_files : f if !can(file(f))])}. Each must exist, as an absolute path or one relative to the directory Terraform runs in (infra/), and be UTF-8 text. A UTF-16 file, the default of Out-File in Windows PowerShell 5.1, is not: re-save it as UTF-8. A DER certificate converts with openssl x509 -inform der -in <file> -out <file>.pem."
  }

  validation {
    # At least one certificate per file, counted by BEGIN markers that stand
    # alone on their line, as the node's PEM decoder reads them: a commented-out
    # certificate counts for nothing. AKS takes each list element as one
    # entry and the node's trust store loads every certificate in it, so a
    # bundle is one entry; the module never splits a file, it sends the file's
    # trimmed content plus one newline as one entry, which is what lets a
    # file reproduce an entry a cluster already holds. (az aks update may
    # split a file at blank lines into several entries; the module does not.)
    # try() rather than || : Terraform 1.11 evaluates both operands, so an
    # unreadable file would error here instead of failing the check above.
    condition     = var.create_cluster ? alltrue([for f in var.aks_custom_ca_trust_certificate_files : try(length(regexall("(?m)^-----BEGIN CERTIFICATE-----$", file(f))), 1) >= 1]) : true
    error_message = "aks_custom_ca_trust_certificate_files names files that hold no certificate: ${join(", ", [for f in var.aks_custom_ca_trust_certificate_files : f if try(length(regexall("(?m)^-----BEGIN CERTIFICATE-----$", file(f))), 1) < 1])}. Each file holds one or more PEM certificates (-----BEGIN CERTIFICATE----- blocks); a private key, a CSR or an empty file is not a certificate."
  }

  validation {
    # AKS fails to decode a certificate whose lines end in CRLF; the Microsoft
    # page on custom CA trust names it as a cause of the unknown-authority error.
    condition     = var.create_cluster ? alltrue([for f in var.aks_custom_ca_trust_certificate_files : !can(file(f)) || !can(regex("\r", file(f)))]) : true
    error_message = "aks_custom_ca_trust_certificate_files names files with CRLF line endings: ${join(", ", [for f in var.aks_custom_ca_trust_certificate_files : f if can(file(f)) && can(regex("\r", file(f)))])}. AKS cannot decode a certificate with them. Convert with: tr -d '\\r' < <file> > <file>.lf, then list the new file."
  }

  validation {
    # Certificate blocks, comment lines (#) and blank lines, and nothing else,
    # anywhere in the file. A block is what the node's PEM decoder takes: the
    # BEGIN and END markers alone on their lines and base64 lines between, so
    # a marker with a note after it, a body that is not base64, or a block
    # commented out line by line is not a block, and the file is refused
    # rather than replace every node for a CA that never loads. With the
    # blocks and the comment lines removed, only whitespace may remain. A server PEM that also holds the key passes
    # the count above, and the cluster module would then put the key in plan
    # output, in state and in the request to AKS; the key block remains here, so it
    # is refused, before or after the certificate. A byte-order mark remains
    # too: it stops the node's PEM decoder finding the first block, so the CA
    # would be silently not loaded. An openssl pkcs12 "Bag Attributes"
    # preamble is export cruft. Comment lines stay allowed, as do bundles:
    # AKS keeps an entry verbatim, so a cluster can already hold one written
    # from such a file, and stripping it would change the encoded value and
    # replace every node once. try() so a missing file is reported by the
    # check above.
    condition     = var.create_cluster ? alltrue([for f in var.aks_custom_ca_trust_certificate_files : try(trimspace(replace(replace(file(f), "/(?m)^-----BEGIN CERTIFICATE-----\\n([A-Za-z0-9+/=]+\\n)+-----END CERTIFICATE-----$/", ""), "/(?m)^[ \\t]*#[^\\n]*$/", "")) == "", true)]) : true
    error_message = "aks_custom_ca_trust_certificate_files names files with content outside the certificate blocks, or a block that is not whole lines (the BEGIN and END markers alone on theirs, base64 between): ${join(", ", [for f in var.aks_custom_ca_trust_certificate_files : f if !try(trimspace(replace(replace(file(f), "/(?m)^-----BEGIN CERTIFICATE-----\\n([A-Za-z0-9+/=]+\\n)+-----END CERTIFICATE-----$/", ""), "/(?m)^[ \\t]*#[^\\n]*$/", "")) == "", true)])}. A private key, a byte-order mark, an openssl Bag Attributes preamble, a note after an END marker, or a certificate commented out line by line all count; other comment lines starting with # and blank lines are fine. On a cluster that already holds the entry with that extra content, a stripped file encodes to a different value, and the next apply replaces every node once. Otherwise keep every block and drop the rest: sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' <file> > <file>.crt keeps every certificate of a bundle, where openssl x509 -in <file> -out <file>.crt writes only the first."
  }

  # A PEM block commented out line by line passes the check above, which strips
  # every # line before looking for leftover content, and AKS keeps the file as
  # given: a private key kept that way would reach plan output, state and every
  # node. Refuse a comment line that is a BEGIN marker in any spelling (any run
  # of dashes, spaces, any case), and a comment line that is one long run of
  # base64, which is what a commented-out body with its markers deleted leaves.
  # A commented-out certificate is refused the same way, so a bundle holds only
  # live certificates. Prose that names the markers (a line that does not start
  # with them) and a hex fingerprint on its own line stay allowed.
  validation {
    condition     = var.create_cluster ? alltrue([for f in var.aks_custom_ca_trust_certificate_files : try(length([for l in split("\n", file(f)) : l if can(regex("(?i)^[ \\t]*#[# \\t]*-+[ \\t]*BEGIN\\b", l)) || (can(regex("^[ \\t]*#[# \\t]*[A-Za-z0-9+/]{40,}={0,2}[ \\t]*$", l)) && !can(regex("^[ \\t]*#[# \\t]*[0-9A-Fa-f]+[ \\t]*$", l)))]) == 0, true)]) : true
    error_message = "aks_custom_ca_trust_certificate_files names files with a PEM block commented out line by line (a '#' line that is a BEGIN marker, or one long run of base64): ${join(", ", [for f in var.aks_custom_ca_trust_certificate_files : f if try(length([for l in split("\n", file(f)) : l if can(regex("(?i)^[ \\t]*#[# \\t]*-+[ \\t]*BEGIN\\b", l)) || (can(regex("^[ \\t]*#[# \\t]*[A-Za-z0-9+/]{40,}={0,2}[ \\t]*$", l)) && !can(regex("^[ \\t]*#[# \\t]*[0-9A-Fa-f]+[ \\t]*$", l)))]) > 0, false)])}. AKS keeps the file as given, so a commented-out private key would reach plan output, state and every node; remove the block, a commented-out certificate included. On a cluster that already holds the entry with that block, the edited file encodes to a different value, and the next apply replaces every node once."
  }
}

# Both of these are empty by default rather than carrying the create-path value,
# because 10.0.64.0/20 is only safe against the subnets Terraform carves. main.tf
# fills them in for create_vnet = true and requires aks_service_cidr under
# bring-your-own, where the operator's address space is unknown here.
variable "aks_service_cidr" {
  type        = string
  description = "Kubernetes ClusterIP range for the AKS cluster. Defaults to 10.0.64.0/20, the gap the default subnet prefixes leave inside the 10.0.0.0/17 VNet Terraform builds; plan rejects a range that overlaps a subnet Terraform carves there. Required when create_vnet = false: AKS needs a range that nothing on or connected to your VNet uses, and an overlap can be accepted at create time and break later. Plan rejects a range that overlaps your VNet's address space, but cannot see peered or on-premises networks. Size it /20: the range is virtual, so a large one costs no address space, and /24 (Azure's floor) caps the cluster at 251 Services, which a Pass 4 deployment can reach because LangGraph Platform adds Services per deployment. Fixed on the cluster at creation — outgrowing it means rebuilding the cluster."
  default     = ""

  # Empty is the not-set sentinel main.tf falls back on, so it has to pass. Any
  # other value is parsed here rather than in the locals: cidrhost() derives the
  # CoreDNS address and the overlap bounds from it, and locals evaluate before
  # preconditions, so a bad value fails as a function error that names neither
  # the variable nor the fix.
  #
  # cidrnetmask() rather than cidrhost() because it is the CIDR function that
  # rejects IPv6, which cidrhost() accepts and the overlap math cannot use — it
  # splits the network address on "." and subtracts the prefix from 32, so an
  # IPv6 range reaches tonumber() whole and fails as the same unattributable
  # function error. Every other verdict is identical between the two.
  validation {
    condition     = var.aks_service_cidr == "" || can(cidrnetmask(var.aks_service_cidr))
    error_message = "aks_service_cidr must be an IPv4 CIDR range such as 10.128.0.0/20, not a subnet resource ID. No subnet is created for this range — Kubernetes allocates ClusterIPs from it, so it must sit outside your VNet's address space."
  }

  # Host bits set is the value that parses and still sends Azure something other
  # than what plan checked. Every CIDR function masks them off, so the overlap
  # precondition and the derived CoreDNS address are computed against the network
  # address while main.tf hands the cluster the literal string. Azure then either
  # rejects it partway through apply or stores the masked form, and service_cidr
  # forces replacement, so a stored mismatch reads as drift and proposes
  # rebuilding the cluster on every later plan.
  #
  # try(..., true) rather than can(): a value that is not a CIDR at all already
  # fails the check above, and failing both reports two errors for one typo.
  validation {
    condition     = var.aks_service_cidr == "" || try(var.aks_service_cidr == cidrsubnet(var.aks_service_cidr, 0, 0), true)
    error_message = "aks_service_cidr (${var.aks_service_cidr}) has host bits set. Use ${try(cidrsubnet(var.aks_service_cidr, 0, 0), "the network address")}, the network address of that range. Terraform masks the host bits when it checks the range against your VNet, but sends the value as written to Azure, so the range checked and the range created are not the same one."
  }
}

variable "aks_dns_service_ip" {
  type        = string
  description = "CoreDNS ClusterIP. Must sit inside aks_service_cidr, which plan checks. Defaults to the eleventh address of aks_service_cidr, which is the Azure convention (10.0.64.10 for the default range)."
  default     = ""

  # Shape only, for the ordering reason aks_service_cidr is checked here: the
  # containment precondition reduces this to a number in the locals, locals
  # evaluate first, and anything that is not four dotted octets fails there as a
  # tonumber() error naming neither the variable nor the fix. Appending /32 is
  # what makes cidrnetmask() a bare-address check — a value that already carries
  # a prefix produces two and fails to parse. Containment itself needs
  # aks_service_cidr, which a validation block cannot reach under this module's
  # >= 1.5 floor, so it lives on validate_network instead.
  validation {
    condition     = var.aks_dns_service_ip == "" || can(cidrnetmask("${var.aks_dns_service_ip}/32"))
    error_message = "aks_dns_service_ip must be a bare IPv4 address such as 10.128.0.10, with no prefix length. It is one ClusterIP taken out of aks_service_cidr, not a range."
  }
}

variable "additional_node_pools" {
  type = map(object({
    vm_size           = string
    min_count         = number
    max_count         = number
    node_labels       = optional(map(string), {})
    node_taints       = optional(list(string), [])
    kubelet_disk_type = optional(string, "OS")
    os_sku            = optional(string)
    zones             = optional(list(string))
    os_disk_size_gb   = optional(number)
    # Upgrade settings, applied when the pool is created (see the description).
    node_soak_duration_in_minutes = optional(number)
    max_surge                     = optional(string)
  }))
  description = "Additional node pools. The 'large' pool (Standard_D16s_v5, 16 vCPU / 64 GiB) is required for ClickHouse (requests 3.5 vCPU / 15 GiB) and LangGraph Platform agent pods. min_count = 0 means it scales to zero when idle. Increase max_count to 3+ for Pass 4 (Agent Builder) with multiple simultaneous deployments. os_sku takes the same values as aks_os_sku and falls back to it when unset; a change between those values updates the pool in place. zones is the pool's availability zones, each \"1\", \"2\" or \"3\"; unset (default) means availability_zones. Set it for a pool whose VM size is not offered in every zone, or [] for a regional pool under a zoned availability_zones. Zones apply at creation only: an existing pool keeps the zones it was created with, and plan warns when they differ from the request. A pool with zones of its own satisfies the SmithDB zone requirement on a cluster whose default pool is nonzonal (see SMITHDB.md). os_disk_size_gb sets the OS disk in GB; unset means the AKS default for the VM size, and a change rotates the pool through a temporary pool. node_soak_duration_in_minutes (0 to 30) makes AKS wait that long after draining each node of the pool during an upgrade, before it reimages the node and moves on, so workloads that recover in place (a Redis or ClickHouse replica resyncing) settle before the next node drains; max_surge is the extra nodes an upgrade adds (\"1\", or a percentage such as \"33%\"; unset leaves AKS's default). Both apply when the pool is created only: this module ignores a pool's upgrade_settings afterwards, because AKS changes them during upgrades. For an existing pool, run once: az aks nodepool update -g <resource group> --cluster-name <cluster> -n <pool> --node-soak-duration <minutes>. Unset (default), no upgrade_settings are written and an existing pool plans no change."
  default = {
    large = {
      vm_size   = "Standard_D16s_v5" # 16 vCPU, 64 GiB — ClickHouse (3.5 vCPU/15Gi request) + dataplane agent pods
      min_count = 0
      max_count = 2
    }
  }

  # A ternary, not ||: Terraform before 1.12 evaluates both operands, so contains()
  # would get the null os_sku of a pool that sets none, and versions.tf allows 1.11.
  validation {
    condition     = alltrue([for pool in values(var.additional_node_pools) : pool.node_soak_duration_in_minutes == null ? true : (floor(pool.node_soak_duration_in_minutes) == pool.node_soak_duration_in_minutes && pool.node_soak_duration_in_minutes >= 0 && pool.node_soak_duration_in_minutes <= 30)])
    error_message = "additional_node_pools: node_soak_duration_in_minutes must be a whole number of minutes from 0 to 30, the range AKS accepts."
  }

  validation {
    condition     = alltrue([for pool in values(var.additional_node_pools) : pool.max_surge == null ? true : can(regex("^[1-9][0-9]*%?$", pool.max_surge))])
    error_message = "additional_node_pools: max_surge must be a whole number of nodes such as \"1\", or a percentage such as \"33%\"."
  }

  validation {
    condition     = alltrue([for pool in values(var.additional_node_pools) : pool.os_sku == null ? true : contains(["AzureLinux", "AzureLinux3", "Ubuntu", "Ubuntu2204"], pool.os_sku)])
    error_message = "additional_node_pools: os_sku must be one of AzureLinux, AzureLinux3, Ubuntu or Ubuntu2204, or left unset to follow aks_os_sku."
  }

  # The same ternary: [for z in pool.zones] on a pool that sets none would fail
  # on the null before 1.12. The message names each pool with a bad value.
  validation {
    condition     = alltrue([for pool in values(var.additional_node_pools) : pool.zones == null ? true : alltrue([for z in pool.zones : contains(["1", "2", "3"], z)])])
    error_message = "additional_node_pools: zones must list only \"1\", \"2\" or \"3\", the names Azure gives availability zones in every region that has them (${join(", ", [for name, pool in var.additional_node_pools : "${name} = [${join(",", pool.zones)}]" if(pool.zones == null ? false : !alltrue([for z in pool.zones : contains(["1", "2", "3"], z)]))])}). Leave zones unset to follow availability_zones."
  }
}

# ── AKS network mode, data plane and tier ────────────────────────────────────
# The mode, the pod range and the data plane are decided at creation: Azure
# migrates a cluster in place only from node-subnet to overlay and from the
# Azure data plane to Cilium, and the provider replaces the cluster for any
# other change. The tier and support plan update in place. The mode default is
# node-subnet so that no existing deployment moves on upgrade; the templates
# and the quickstart write overlay for new ones.

variable "aks_network_mode" {
  type        = string
  description = "Azure CNI IPAM mode. overlay is Microsoft's recommendation for most clusters: pods take addresses from aks_pod_cidr, a range private to the cluster, and the AKS subnet holds nodes only, so a /24 carries a pool total of 251 nodes. node-subnet (the default, so that existing deployments do not move) gives pods VNet addresses and needs a subnet of (max_count + 1) x (max_pods + 1) addresses per pool. The mode is fixed at creation: Azure's one-way migration to overlay requires no network policy engine on the cluster, which this module always installs, so a mode change on an existing cluster is refused at plan; see aks_allow_network_upgrade."
  default     = "node-subnet"

  validation {
    condition     = contains(["node-subnet", "overlay"], var.aks_network_mode)
    error_message = "aks_network_mode must be \"node-subnet\" or \"overlay\"."
  }
}

variable "aks_pod_cidr" {
  type        = string
  description = "Pod address range in overlay mode; ignored in node-subnet mode. It never appears in the VNet, but it must not overlap the VNet's address space, anything peered or reachable on-premises, aks_service_cidr, or the ranges AKS reserves (169.254.0.0/16, 172.30.0.0/16, 172.31.0.0/16, 192.0.2.0/24). Every node takes a /24 from it, so it needs one /24 per (max_count + 1) across all pools: the /16 default carries 256 nodes."
  default     = "10.244.0.0/16"

  # Same three checks as aks_service_cidr, for the same reasons: the overlap
  # math splits on "." and subtracts the prefix from 32, so anything that is not
  # an IPv4 network address has to be refused here where the message can name
  # the variable. The prefix bound is the overlay's own: a node draws a /24.
  validation {
    condition     = can(cidrnetmask(var.aks_pod_cidr))
    error_message = "aks_pod_cidr must be an IPv4 CIDR range such as 10.244.0.0/16."
  }

  validation {
    condition     = try(var.aks_pod_cidr == cidrsubnet(var.aks_pod_cidr, 0, 0), true)
    error_message = "aks_pod_cidr (${var.aks_pod_cidr}) has host bits set. Use ${try(cidrsubnet(var.aks_pod_cidr, 0, 0), "the network address")}."
  }

  validation {
    condition     = try(tonumber(split("/", var.aks_pod_cidr)[1]) <= 24, true)
    error_message = "aks_pod_cidr (${var.aks_pod_cidr}) is smaller than a /24. Azure CNI Overlay assigns each node a /24 from this range, so the range itself has to be a /24 or larger; a /16 carries 256 nodes."
  }
}

variable "aks_network_dataplane" {
  type        = string
  description = "Network data plane: cilium (Azure CNI Powered by Cilium) or azure (Azure Network Policy Manager). Empty picks cilium in overlay mode and azure in node-subnet mode. Cilium is Microsoft's recommendation, enforces NetworkPolicy with eBPF and needs overlay mode and Kubernetes 1.31 or later; its one documented limitation is that ipBlock rules cannot select node or pod addresses, which the policies this module creates do not do. Azure Network Policy Manager loses Linux support on 2028-09-30. Choose at creation: moving to Cilium later is a second node reimage, and moving off it recreates the cluster."
  default     = ""

  # Cilium's dependency on overlay mode is checked as a precondition in main.tf,
  # not here: a validation that reads aks_network_mode cannot be evaluated while
  # that variable is itself invalid, which would hide this variable's own errors.
  validation {
    condition     = contains(["", "azure", "cilium"], var.aks_network_dataplane)
    error_message = "aks_network_dataplane must be \"cilium\", \"azure\" or empty (pick by mode)."
  }
}

variable "aks_allow_network_upgrade" {
  type        = bool
  description = "Permit the two network changes Azure applies in place on a cluster that already exists: the azure data plane to cilium (the policy engine follows), and installing a network policy engine where none runs. Each reimages every node pool at once, and both are in-place updates only on azurerm 4.59.0 or later, which versions.tf requires. Off, any change to the mode, the data plane, the policy engine or aks_pod_cidr on an existing cluster is refused at plan. The mode never changes through this module: Azure's node-subnet to overlay migration requires no policy engine on the cluster and the module sets one on every cluster it creates. For a new mode, data plane direction or pod range, build a new cluster."
  default     = false
}

variable "aks_outbound_type" {
  type        = string
  description = "How the cluster's nodes reach the internet. loadBalancer (the default, so no existing cluster moves) is an AKS-managed outbound public IP. userDefinedRouting sends egress by the route table on aks_subnet_id, to a firewall, a network virtual appliance or on-premises, and AKS creates no outbound IP. userAssignedNATGateway leaves through the NAT gateway on aks_subnet_id, which aks_nat_gateway checks or creates. Both need create_vnet = false and a supplied aks_subnet_id, because the route table or NAT gateway belongs to whoever owns the network; plan checks the subnet for it. Only for clusters this module creates: an attached cluster keeps its own. See \"Egress through your network\" in the README for what the route must allow."
  default     = "loadBalancer"

  validation {
    condition     = contains(["loadBalancer", "userDefinedRouting", "userAssignedNATGateway"], var.aks_outbound_type)
    error_message = "aks_outbound_type must be \"loadBalancer\", \"userDefinedRouting\" or \"userAssignedNATGateway\". AKS's managedNATGateway type is for VNets AKS creates itself, and this module always places the cluster in a VNet; none and block are for network-isolated clusters."
  }
}

variable "aks_nat_gateway" {
  type        = string
  description = "A NAT gateway on aks_subnet_id for the cluster's egress. none (the default) neither creates nor checks one. existing checks at plan that the network owner has already attached one. create makes a Standard NAT gateway and its public IP in this module's resource group and associates them with aks_subnet_id, the only change Terraform makes to that subnet; route tables stay the network owner's. Needs aks_outbound_type userAssignedNATGateway, which requires one, or userDefinedRouting, where the NAT gateway carries the routes whose next hop is Internet. Clusters this module creates only."
  default     = "none"

  validation {
    condition     = contains(["none", "existing", "create"], var.aks_nat_gateway)
    error_message = "aks_nat_gateway must be \"none\", \"existing\" or \"create\"."
  }
}

variable "aks_nat_gateway_idle_timeout_minutes" {
  type        = number
  description = "TCP idle timeout of the NAT gateway Terraform creates (aks_nat_gateway = \"create\"), 4 to 120 minutes. Ignored otherwise."
  default     = 4

  validation {
    condition     = var.aks_nat_gateway_idle_timeout_minutes >= 4 && var.aks_nat_gateway_idle_timeout_minutes <= 120
    error_message = "aks_nat_gateway_idle_timeout_minutes must be between 4 and 120."
  }
}

variable "aks_allow_outbound_type_change" {
  type        = bool
  description = "Permit changing aks_outbound_type on a cluster that already exists. Azure applies the change in place between all three values in a supplied VNet, but it moves the cluster's egress IP and drops existing connections, so firewall rules and aks_authorized_ip_ranges that name the old IP must change too. Off, the change is refused at plan."
  default     = false
}

variable "aks_sku_tier" {
  type        = string
  description = "AKS pricing tier for the control plane. Free has no SLA and suits throwaway clusters. Standard (the default) carries the financially backed uptime SLA, 99.95% when availability_zones spans zones and 99.9% otherwise, and unlocks larger clusters. Premium adds long-term support for Kubernetes versions (see aks_support_plan). Updated in place, so an existing cluster changes tier without a rebuild."
  default     = "Standard"

  validation {
    condition     = contains(["Free", "Standard", "Premium"], var.aks_sku_tier)
    error_message = "aks_sku_tier must be \"Free\", \"Standard\" or \"Premium\"."
  }
}

variable "aks_support_plan" {
  type        = string
  description = "KubernetesOfficial (the default) or AKSLongTermSupport, which keeps a Kubernetes version supported for two years and requires aks_sku_tier = \"Premium\"."
  default     = "KubernetesOfficial"

  # The Premium dependency is a precondition in main.tf, for the same reason as
  # aks_network_dataplane's.
  validation {
    condition     = contains(["KubernetesOfficial", "AKSLongTermSupport"], var.aks_support_plan)
    error_message = "aks_support_plan must be \"KubernetesOfficial\" or \"AKSLongTermSupport\"."
  }
}

# ── Upgrade channels and planned maintenance ─────────────────────────────────
# Unset, these keep AKS's defaults: no Kubernetes version auto-upgrade, and the
# NodeImage node OS channel with no window, so a new node image can roll
# through every pool at any hour. See README "Planned maintenance".

variable "aks_automatic_upgrade_channel" {
  type        = string
  description = "Kubernetes version auto-upgrade channel. null (default) sets none: AKS upgrades the Kubernetes version only when you do. \"patch\" takes the latest patch of the current minor version; \"stable\" the latest patch of minor N-1; \"rapid\" the latest patch of the newest minor; \"node-image\" upgrades only node images and fixes the node OS channel at NodeImage. Upgrades run in aks_maintenance_window_auto_upgrade when it is set. Updated in place."
  default     = null

  validation {
    condition     = var.aks_automatic_upgrade_channel == null ? true : contains(["patch", "rapid", "stable", "node-image"], var.aks_automatic_upgrade_channel)
    error_message = "aks_automatic_upgrade_channel must be null, \"patch\", \"rapid\", \"stable\" or \"node-image\"."
  }
}

variable "aks_node_os_upgrade_channel" {
  type        = string
  description = "Node OS upgrade channel. null (default) keeps the provider's default, \"NodeImage\": a new node image each week, applied by reimaging every node, so pods are drained and rescheduled. \"SecurityPatch\" applies security-only patches, live where it can and by reimage where it must. \"Unmanaged\" leaves patching to the OS, and \"None\" applies nothing; aks_maintenance_window_node_os governs neither of those two. Updated in place; a change to or from Unmanaged reimages the nodes."
  default     = null

  validation {
    condition     = var.aks_node_os_upgrade_channel == null ? true : contains(["None", "Unmanaged", "SecurityPatch", "NodeImage"], var.aks_node_os_upgrade_channel)
    error_message = "aks_node_os_upgrade_channel must be null, \"None\", \"Unmanaged\", \"SecurityPatch\" or \"NodeImage\"."
  }

  validation {
    condition     = var.aks_automatic_upgrade_channel == "node-image" ? (var.aks_node_os_upgrade_channel == null ? true : var.aks_node_os_upgrade_channel == "NodeImage") : true
    error_message = "aks_automatic_upgrade_channel = \"node-image\" fixes the node OS channel at NodeImage, so aks_node_os_upgrade_channel must be null or \"NodeImage\"."
  }
}

variable "aks_maintenance_window_node_os" {
  type = object({
    frequency    = string
    interval     = number
    duration     = number
    start_time   = string
    utc_offset   = optional(string, "+00:00")
    day_of_week  = optional(string)
    day_of_month = optional(number)
    week_index   = optional(string)
    start_date   = optional(string)
    not_allowed = optional(list(object({
      start = string
      end   = string
    })), [])
  })
  description = "When AKS may apply node OS updates (the aksManagedNodeOSUpgradeSchedule maintenance configuration). null (default) sets no window, and AKS applies them at any hour. frequency is \"Daily\", \"Weekly\", \"AbsoluteMonthly\" or \"RelativeMonthly\"; interval counts days, weeks or months; duration is 4 to 24 hours; start_time is HH:MM in utc_offset (default \"+00:00\"). day_of_week for Weekly and RelativeMonthly, day_of_month for AbsoluteMonthly, week_index for RelativeMonthly. start_date (\"YYYY-MM-DDT00:00:00Z\") and not_allowed (start and end dates, \"YYYY-MM-DDT00:00:00Z\"; AKS keeps only the date) are optional. A window set with az aks and not here is removed by the next apply."
  default     = null

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : contains(["Daily", "Weekly", "AbsoluteMonthly", "RelativeMonthly"], var.aks_maintenance_window_node_os.frequency)
    error_message = "aks_maintenance_window_node_os.frequency must be \"Daily\", \"Weekly\", \"AbsoluteMonthly\" or \"RelativeMonthly\"."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (var.aks_maintenance_window_node_os.interval >= 1 && floor(var.aks_maintenance_window_node_os.interval) == var.aks_maintenance_window_node_os.interval)
    error_message = "aks_maintenance_window_node_os.interval must be a whole number of at least 1: days for Daily, weeks for Weekly, months for the two monthly frequencies."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (var.aks_maintenance_window_node_os.duration >= 4 && var.aks_maintenance_window_node_os.duration <= 24 && floor(var.aks_maintenance_window_node_os.duration) == var.aks_maintenance_window_node_os.duration)
    error_message = "aks_maintenance_window_node_os.duration must be a whole number of hours from 4 to 24. AKS needs at least four hours for an upgrade to run in the window."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.aks_maintenance_window_node_os.start_time))
    error_message = "aks_maintenance_window_node_os.start_time must be HH:MM on a 24-hour clock, such as \"02:00\", in the time zone utc_offset gives."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : can(regex("^[+-](0[0-9]|1[0-4]):[0-5][0-9]$", var.aks_maintenance_window_node_os.utc_offset))
    error_message = "aks_maintenance_window_node_os.utc_offset must be a signed offset such as \"+00:00\", \"-05:00\" or \"+05:30\"."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (contains(["Weekly", "RelativeMonthly"], var.aks_maintenance_window_node_os.frequency) ? try(contains(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"], var.aks_maintenance_window_node_os.day_of_week), false) : var.aks_maintenance_window_node_os.day_of_week == null)
    error_message = "aks_maintenance_window_node_os.day_of_week is required for Weekly and RelativeMonthly, as a day name such as \"Sunday\", and must be unset for Daily and AbsoluteMonthly: AKS does not store it there, so the next plan would show a change."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (var.aks_maintenance_window_node_os.frequency == "AbsoluteMonthly" ? try(var.aks_maintenance_window_node_os.day_of_month >= 1 && var.aks_maintenance_window_node_os.day_of_month <= 31 && floor(var.aks_maintenance_window_node_os.day_of_month) == var.aks_maintenance_window_node_os.day_of_month, false) : var.aks_maintenance_window_node_os.day_of_month == null)
    error_message = "aks_maintenance_window_node_os.day_of_month is required for AbsoluteMonthly, a whole number from 1 to 31, and must be unset for the other frequencies, where AKS does not store it."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (var.aks_maintenance_window_node_os.frequency == "RelativeMonthly" ? try(contains(["First", "Second", "Third", "Fourth", "Last"], var.aks_maintenance_window_node_os.week_index), false) : var.aks_maintenance_window_node_os.week_index == null)
    error_message = "aks_maintenance_window_node_os.week_index is required for RelativeMonthly (\"First\", \"Second\", \"Third\", \"Fourth\" or \"Last\") and must be unset for the other frequencies, where AKS does not store it."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : (var.aks_maintenance_window_node_os.start_date == null ? true : can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", var.aks_maintenance_window_node_os.start_date)))
    error_message = "aks_maintenance_window_node_os.start_date must be a date written as \"YYYY-MM-DDT00:00:00Z\", the form AKS returns, so the next plan shows no change. Leave it unset to start from the day the window is created."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : alltrue([for d in var.aks_maintenance_window_node_os.not_allowed : can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", d.start)) && can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", d.end))])
    error_message = "Each aks_maintenance_window_node_os.not_allowed entry needs start and end as dates written \"YYYY-MM-DDT00:00:00Z\", such as \"2026-12-24T00:00:00Z\": AKS stores only the date, so a time or another offset would be dropped and show a change on every plan."
  }

  validation {
    condition     = var.aks_maintenance_window_node_os == null ? true : !contains(["None", "Unmanaged"], coalesce(var.aks_node_os_upgrade_channel, "NodeImage"))
    error_message = "aks_maintenance_window_node_os governs only the SecurityPatch and NodeImage channels. With aks_node_os_upgrade_channel = \"None\" or \"Unmanaged\" AKS applies no node OS updates of its own, so the window would do nothing: remove it, or choose SecurityPatch or NodeImage."
  }
}

variable "aks_maintenance_window_auto_upgrade" {
  type = object({
    frequency    = string
    interval     = number
    duration     = number
    start_time   = string
    utc_offset   = optional(string, "+00:00")
    day_of_week  = optional(string)
    day_of_month = optional(number)
    week_index   = optional(string)
    start_date   = optional(string)
    not_allowed = optional(list(object({
      start = string
      end   = string
    })), [])
  })
  description = "When AKS may run Kubernetes version auto-upgrades from aks_automatic_upgrade_channel (the aksManagedAutoUpgradeSchedule maintenance configuration). null (default) sets no window. Same fields and rules as aks_maintenance_window_node_os. A window set with az aks and not here is removed by the next apply."
  default     = null

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : contains(["Daily", "Weekly", "AbsoluteMonthly", "RelativeMonthly"], var.aks_maintenance_window_auto_upgrade.frequency)
    error_message = "aks_maintenance_window_auto_upgrade.frequency must be \"Daily\", \"Weekly\", \"AbsoluteMonthly\" or \"RelativeMonthly\"."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (var.aks_maintenance_window_auto_upgrade.interval >= 1 && floor(var.aks_maintenance_window_auto_upgrade.interval) == var.aks_maintenance_window_auto_upgrade.interval)
    error_message = "aks_maintenance_window_auto_upgrade.interval must be a whole number of at least 1: days for Daily, weeks for Weekly, months for the two monthly frequencies."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (var.aks_maintenance_window_auto_upgrade.duration >= 4 && var.aks_maintenance_window_auto_upgrade.duration <= 24 && floor(var.aks_maintenance_window_auto_upgrade.duration) == var.aks_maintenance_window_auto_upgrade.duration)
    error_message = "aks_maintenance_window_auto_upgrade.duration must be a whole number of hours from 4 to 24. AKS needs at least four hours for an upgrade to run in the window."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.aks_maintenance_window_auto_upgrade.start_time))
    error_message = "aks_maintenance_window_auto_upgrade.start_time must be HH:MM on a 24-hour clock, such as \"02:00\", in the time zone utc_offset gives."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : can(regex("^[+-](0[0-9]|1[0-4]):[0-5][0-9]$", var.aks_maintenance_window_auto_upgrade.utc_offset))
    error_message = "aks_maintenance_window_auto_upgrade.utc_offset must be a signed offset such as \"+00:00\", \"-05:00\" or \"+05:30\"."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (contains(["Weekly", "RelativeMonthly"], var.aks_maintenance_window_auto_upgrade.frequency) ? try(contains(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"], var.aks_maintenance_window_auto_upgrade.day_of_week), false) : var.aks_maintenance_window_auto_upgrade.day_of_week == null)
    error_message = "aks_maintenance_window_auto_upgrade.day_of_week is required for Weekly and RelativeMonthly, as a day name such as \"Sunday\", and must be unset for Daily and AbsoluteMonthly: AKS does not store it there, so the next plan would show a change."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (var.aks_maintenance_window_auto_upgrade.frequency == "AbsoluteMonthly" ? try(var.aks_maintenance_window_auto_upgrade.day_of_month >= 1 && var.aks_maintenance_window_auto_upgrade.day_of_month <= 31 && floor(var.aks_maintenance_window_auto_upgrade.day_of_month) == var.aks_maintenance_window_auto_upgrade.day_of_month, false) : var.aks_maintenance_window_auto_upgrade.day_of_month == null)
    error_message = "aks_maintenance_window_auto_upgrade.day_of_month is required for AbsoluteMonthly, a whole number from 1 to 31, and must be unset for the other frequencies, where AKS does not store it."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (var.aks_maintenance_window_auto_upgrade.frequency == "RelativeMonthly" ? try(contains(["First", "Second", "Third", "Fourth", "Last"], var.aks_maintenance_window_auto_upgrade.week_index), false) : var.aks_maintenance_window_auto_upgrade.week_index == null)
    error_message = "aks_maintenance_window_auto_upgrade.week_index is required for RelativeMonthly (\"First\", \"Second\", \"Third\", \"Fourth\" or \"Last\") and must be unset for the other frequencies, where AKS does not store it."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : (var.aks_maintenance_window_auto_upgrade.start_date == null ? true : can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", var.aks_maintenance_window_auto_upgrade.start_date)))
    error_message = "aks_maintenance_window_auto_upgrade.start_date must be a date written as \"YYYY-MM-DDT00:00:00Z\", the form AKS returns, so the next plan shows no change. Leave it unset to start from the day the window is created."
  }

  validation {
    condition     = var.aks_maintenance_window_auto_upgrade == null ? true : alltrue([for d in var.aks_maintenance_window_auto_upgrade.not_allowed : can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", d.start)) && can(regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z$", d.end))])
    error_message = "Each aks_maintenance_window_auto_upgrade.not_allowed entry needs start and end as dates written \"YYYY-MM-DDT00:00:00Z\", such as \"2026-12-24T00:00:00Z\": AKS stores only the date, so a time or another offset would be dropped and show a change on every plan."
  }
}

# ── SmithDB (optional) ───────────────────────────────────────────────────────
# SmithDB requires a specific LangSmith chart line. See SMITHDB.md,
# "Version requirements", and set langsmith_helm_chart_version accordingly.

variable "enable_smithdb" {
  type        = bool
  description = "Provision Azure infrastructure required by SmithDB: a dedicated PostgreSQL 18 metastore, Blob container, Workload Identity, and Premium SSD v2 cache volumes."
  default     = false
}

variable "smithdb_ingestion_enabled" {
  type        = bool
  description = "Enable LangSmith writes to SmithDB after the infrastructure-only stage is healthy."
  default     = false
}

variable "smithdb_query_enabled" {
  type        = bool
  description = "Enable SmithDB-backed queries. Requires smithdb_ingestion_enabled."
  default     = false
}

variable "smithdb_sizing" {
  type        = string
  description = "SmithDB size: minimal, small, medium, or large. small, medium, and large select the chart resource tier and its replicas; minimal runs the small tier with explicit resources of 1 to 2 vCPU per pod. Also sets the default metastore SKU. Null follows sizing_profile: minimum gives minimal, dev and default give small, production gives medium, and production-large gives large."
  default     = null
  nullable    = true

  validation {
    condition     = contains(["minimal", "small", "medium", "large"], coalesce(var.smithdb_sizing, "small"))
    error_message = "smithdb_sizing must be minimal, small, medium, or large."
  }
}

variable "smithdb_metastore_admin_username" {
  type        = string
  description = "Administrator username for the SmithDB PostgreSQL metastore."
  default     = "smithdb"
}

variable "smithdb_metastore_admin_password" {
  type        = string
  description = "Optional administrator password for the SmithDB metastore. When null, SmithDB authenticates through Microsoft Entra Workload Identity; when set, password authentication is used. Required when enable_smithdb = true and azure_environment = \"usgovernment\", where SmithDB's Entra token scope is the commercial one (LG-913). With SmithDB off, it can stay null in any cloud."
  sensitive   = true
  default     = null
  nullable    = true
}

variable "smithdb_metastore_sku_name" {
  type        = string
  description = "Azure Database for PostgreSQL Flexible Server SKU for the SmithDB metastore. Null follows smithdb_sizing: GP_Standard_D2ds_v5 for minimal, then MO_Standard_E2ds_v5, E4ds_v5, and E8ds_v5 for small, medium, and large."
  default     = null
  nullable    = true
}

variable "smithdb_metastore_storage_mb" {
  type        = number
  description = "Allocated storage for the SmithDB metastore in MiB."
  default     = 32768
}

variable "smithdb_metastore_backup_retention_days" {
  type        = number
  description = "Automated backup retention for the SmithDB metastore."
  default     = 7
}

variable "smithdb_storage_account_name" {
  type        = string
  description = "Optional globally unique Storage Account name for SmithDB. Empty derives one from the deployment name."
  default     = ""
}

variable "smithdb_storage_replication_type" {
  type        = string
  description = "Redundancy of the SmithDB object store, which holds SmithDB's durable data. Separate from storage_replication_type because the two accounts can warrant different durability. Same values and rules: LRS by default, ZRS for a zone-redundant deployment. Changing between LRS, GRS and RAGRS, or between ZRS, GZRS and RAGZRS, updates the account in place. A change across those two groups adds or removes zone redundancy, which the azurerm provider can only apply by deleting and recreating the account, so plan refuses it on an existing account: run Azure's conversion first (az storage account migration start), then set this to match. See README \"Storage redundancy\"."
  default     = "LRS"

  validation {
    condition     = contains(["LRS", "GRS", "RAGRS", "ZRS", "GZRS", "RAGZRS"], var.smithdb_storage_replication_type)
    error_message = "smithdb_storage_replication_type must be one of LRS, GRS, RAGRS, ZRS, GZRS or RAGZRS."
  }
}

variable "smithdb_storage_container_name" {
  type        = string
  description = "Dedicated Blob container for SmithDB durable data."
  default     = "smithdb"
}

variable "smithdb_cache_storage_class_name" {
  type        = string
  description = "Name of the Premium SSD v2 StorageClass created for SmithDB per-pod cache volumes. A StorageClass is cluster-scoped, so the default empty value derives a per-deployment name from name_prefix and unique_resource_names. Set it only to adopt a specific name."
  default     = ""
}

variable "smithdb_cache_disk_iops" {
  type        = number
  description = "Provisioned IOPS for each SmithDB Premium SSD v2 cache volume. Azure also caps this by volume size: 3000 IOPS is free, and above 6 GiB the ceiling rises 500 IOPS per GiB, so the default needs a cache volume of at least 14 GiB. Cache size is a chart value, so Terraform cannot check it here."
  default     = 7000

  validation {
    condition     = var.smithdb_cache_disk_iops >= 3000 && var.smithdb_cache_disk_iops <= 80000
    error_message = "smithdb_cache_disk_iops must be between 3000 and 80000."
  }
}

variable "smithdb_cache_disk_throughput_mbps" {
  type        = number
  description = "Provisioned throughput in MB/s for each SmithDB Premium SSD v2 cache volume. Azure allows 0.25 MB/s per provisioned IOPS, so raising this past 0.25 * smithdb_cache_disk_iops requires raising the IOPS too."
  default     = 1000

  # The ratio against smithdb_cache_disk_iops is checked on
  # terraform_data.validate_network, not here. A validation block that reads
  # another variable cannot be evaluated while that variable is itself invalid,
  # which would suppress this range error whenever the IOPS value is also wrong.
  validation {
    condition     = var.smithdb_cache_disk_throughput_mbps >= 125 && var.smithdb_cache_disk_throughput_mbps <= 1200
    error_message = "smithdb_cache_disk_throughput_mbps must be between 125 and 1200."
  }
}

# ── Sandboxes (optional) ─────────────────────────────────────────────────────
# LangSmith Sandboxes run Firecracker microVMs in a privileged sandbox-host pod,
# one per node, on a dedicated pool whose VMs expose /dev/kvm. Requires chart
# 0.17 or later; see the README, "Sandboxes".

variable "enable_sandboxes" {
  type        = bool
  description = "Provision the infrastructure LangSmith Sandboxes need: a tainted sandbox-host node pool, a dedicated Redis for JuiceFS metadata (Azure Managed Redis by default; see sandbox_juicefs_redis_source), a Blob container for JuiceFS data, a Workload Identity scoped to that container, and the JuiceFS config Secret. Also read by init-values.sh and deploy.sh, which enable the chart's sandboxes block."
  default     = false
}

variable "sandbox_host_vm_size" {
  type        = string
  description = "VM size for sandbox-host nodes. The size must support nested virtualization so the node exposes /dev/kvm; the Dsv4, Ddsv4, Dsv5, Ddsv5 and Ddsv6 families do. null follows sizing_profile: production and production-large use Standard_D32ds_v5, every other profile uses Standard_D8ds_v5. Confirm the family's regional vCPU quota covers sandbox_host_max_count nodes."
  default     = null
}

variable "sandbox_host_min_count" {
  type        = number
  description = "Minimum sandbox-host node count. The default of 0 lets the autoscaler keep only the nodes sandbox-host replicas need; a Pending replica adds one."
  default     = 0

  validation {
    condition     = var.sandbox_host_min_count >= 0
    error_message = "sandbox_host_min_count must be 0 or greater."
  }
}

variable "sandbox_host_max_count" {
  type        = number
  description = "Maximum sandbox-host node count. Must be at least 1 and at least sandbox_host_min_count."
  default     = 5

  validation {
    condition     = var.sandbox_host_max_count >= 1
    error_message = "sandbox_host_max_count must be 1 or greater."
  }
}

variable "sandbox_host_os_disk_size_gb" {
  type        = number
  description = "OS disk size in GB for sandbox-host nodes. The JuiceFS cache and sandbox images live on this disk. A change rotates the pool through a temporary pool, so the region needs vCPU quota for one more node, or drain the pool to 0 nodes first."
  default     = 200

  validation {
    condition     = var.sandbox_host_os_disk_size_gb >= 30 && var.sandbox_host_os_disk_size_gb <= 2048
    error_message = "sandbox_host_os_disk_size_gb must be between 30 and 2048."
  }
}

variable "sandbox_juicefs_name" {
  type        = string
  description = "JuiceFS volume name used for sandbox snapshots and filesystem state. Also the name of the Blob container that holds the volume's data."
  default     = "sandbox-juicefs"

  # Blob container naming rules, since the container takes this name.
  validation {
    condition     = length(var.sandbox_juicefs_name) <= 63 && can(regex("^[a-z0-9]([a-z0-9]|-[a-z0-9]){2,62}$", var.sandbox_juicefs_name))
    error_message = "sandbox_juicefs_name must be 3-63 lowercase letters, digits and single hyphens, starting and ending with a letter or digit."
  }
}

variable "sandbox_juicefs_redis_name" {
  type        = string
  description = "Name for the JuiceFS metadata Azure Managed Redis (sandbox_juicefs_redis_source = amr). Globally unique, 1-60 chars. Empty derives from the naming scheme. Retrying after a failed AMR create needs a new name, as with redis_name."
  default     = ""
}

variable "sandbox_juicefs_amr_sku" {
  type        = string
  description = "Azure Managed Redis SKU for the dedicated JuiceFS metadata Redis (sandbox_juicefs_redis_source = amr). JuiceFS needs about 300 bytes per file, so Balanced_B1 (1 GB) holds a few million. Use Balanced_B5 or larger for production-scale sandbox fleets. On 409 CacheCapacityUnavailable, the region is out of this SKU: try another SKU, or another region through redis_location. On InsufficientCapacity, the whole Balanced family is short in the region, so use redis_location."
  default     = "Balanced_B1"
}

variable "sandbox_juicefs_redis_high_availability" {
  type        = bool
  description = "Zone-redundant HA for the JuiceFS metadata Azure Managed Redis (sandbox_juicefs_redis_source = amr), plus AOF persistence, which Azure supports only with HA. Losing this Redis loses every sandbox filesystem, so keep it on outside of throwaway environments. Unsupported on Balanced_B0."
  default     = true
}

variable "sandbox_juicefs_redis_prevent_destroy" {
  type        = bool
  description = "While true, plan refuses enable_sandboxes = false and any change of sandbox_juicefs_redis_source, both of which delete the JuiceFS metadata Redis in use and with it every sandbox filesystem. Set it to false in the same edit that disables sandboxes or changes the source. It does not stop terraform destroy."
  default     = false
}

variable "sandbox_juicefs_redis_source" {
  type        = string
  description = "Where the JuiceFS metadata Redis runs. amr (default): a dedicated Azure Managed Redis, configured by the sandbox_juicefs_amr_sku, _redis_name and _redis_high_availability variables. in-cluster: a dedicated single-replica Redis StatefulSet in the LangSmith namespace, with an append-only file on a Premium SSD volume whose disk is retained when the claim is deleted. Use it where Azure Managed Redis is not offered, such as Azure Government. external: a Redis you run, given by sandbox_juicefs_redis_url. Losing this Redis loses every sandbox filesystem whichever source you pick, so in-cluster and external need their own backups."
  default     = "amr"

  validation {
    condition     = contains(["amr", "in-cluster", "external"], var.sandbox_juicefs_redis_source)
    error_message = "sandbox_juicefs_redis_source must be amr, in-cluster or external."
  }
}

variable "sandbox_juicefs_redis_url" {
  type        = string
  description = "JuiceFS metadata URL when sandbox_juicefs_redis_source = external, written into the JuiceFS config Secret as is: redis://[:<password>@]<host>:<port>/<db>, or rediss:// for TLS. The Redis must run with maxmemory-policy noeviction and should persist with an append-only file. sandbox-host connects from node IPs, so the Redis must accept the node subnet. Set it in secrets.auto.tfvars or TF_VAR_sandbox_juicefs_redis_url. Ignored for the other sources."
  default     = null
  sensitive   = true

  validation {
    condition     = var.sandbox_juicefs_redis_url == null || can(regex("^rediss?://[^/]+(/[0-9]+)?$", var.sandbox_juicefs_redis_url))
    error_message = "sandbox_juicefs_redis_url must be redis://[:<password>@]<host>:<port>[/<db>] or the rediss:// form."
  }
}

variable "sandbox_juicefs_redis_storage_gb" {
  type        = number
  description = "Size in GB of the in-cluster JuiceFS Redis volume, which holds the append-only file and the snapshots it is rewritten from. Used only with sandbox_juicefs_redis_source = in-cluster. JuiceFS needs about 300 bytes of memory per file, and the files on disk run to a few times the memory in use. Raising it grows the claim and its disk in place on the next apply; Kubernetes cannot shrink a claim, so a lower value fails the apply."
  default     = 16

  validation {
    condition     = var.sandbox_juicefs_redis_storage_gb >= 4 && var.sandbox_juicefs_redis_storage_gb <= 1024
    error_message = "sandbox_juicefs_redis_storage_gb must be between 4 and 1024."
  }
}

variable "sandbox_juicefs_redis_memory_mb" {
  type        = number
  description = "Memory limit in MiB of the in-cluster JuiceFS Redis container. Redis's maxmemory is set to 80% of it, and with noeviction a full Redis refuses writes rather than dropping metadata, so size it for the file count (about 300 bytes per file: 1024 MiB holds roughly 2.5 million). Used only with sandbox_juicefs_redis_source = in-cluster."
  default     = 1024

  validation {
    condition     = var.sandbox_juicefs_redis_memory_mb >= 256
    error_message = "sandbox_juicefs_redis_memory_mb must be at least 256."
  }
}

variable "sandbox_juicefs_redis_image" {
  type        = string
  description = "Image of the in-cluster JuiceFS Redis. Empty (default) uses the chart's own Redis image, docker.io/redis:7, through langsmith_image_registry when that is set, in the layout init-values.sh writes for images.redisImage: <registry>/redis:7, or <registry>/docker.io/redis:7 with langsmith_image_registry_keeps_source_host = true. Set it to override. The pod runs as the namespace's default service account, which carries langsmith_image_pull_secret_name when that is set. Used only with sandbox_juicefs_redis_source = in-cluster."
  default     = ""
}

variable "sandbox_juicefs_csi_config_secret_name" {
  type        = string
  description = "Kubernetes Secret name holding the sandbox JuiceFS config (name, metaurl, storage, bucket, access-key). Created in the LangSmith namespace when enable_sandboxes = true and passed to the chart as sandboxes.juicefs.existingSecretName."
  default     = "juicefs-csi-config"
}

variable "sandbox_juicefs_csi_config_secret_revision" {
  type        = number
  description = "Revision for the sandbox JuiceFS config Secret, which is written write-only so the Redis access key stays out of that resource's state. The key is still in state through the JuiceFS Redis outputs, as the LangSmith Redis key is. Increment to rewrite the Secret after the access key is regenerated. A replaced Redis, from a new sandbox_juicefs_redis_name or redis_location, rewrites the Secret on its own. The chart does not restart sandbox-host for a rewrite, so restart it after the apply."
  default     = 1
}

# tflint-ignore: terraform_unused_declarations
variable "sandbox_service_url_base_url" {
  type        = string
  description = "Optional base URL init-values.sh uses to generate browser and programmatic service URLs for HTTP services running inside sandboxes. Needs wildcard DNS and TLS for the host when set. Read by helm/scripts/; Terraform ignores this value."
  default     = ""
}

# ── Sandboxes in a dedicated cluster ─────────────────────────────────────────
# An external runtime runs sandbox-host from its own langsmith-sandbox release in a
# second AKS cluster, so untrusted sandbox code never shares nodes or a cluster
# with LangSmith. Requires an exact langsmith chart of 0.18 or later; see the
# README, "Sandboxes in a separate cluster".

variable "sandbox_runtime_source" {
  type        = string
  description = "Sandbox runtime location: 'in-cluster' (default, sandbox-host in the LangSmith AKS cluster) or 'external' (a dedicated sandbox AKS cluster in the same VNet, running the langsmith-sandbox chart)."
  default     = "in-cluster"

  validation {
    condition     = contains(["in-cluster", "external"], var.sandbox_runtime_source)
    error_message = "sandbox_runtime_source must be 'in-cluster' or 'external'."
  }
}

variable "sandbox_namespace" {
  type        = string
  description = "Kubernetes namespace for the standalone langsmith-sandbox release when sandbox_runtime_source is external."
  default     = "langsmith-sandbox"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.sandbox_namespace))
    error_message = "sandbox_namespace must be a valid Kubernetes namespace name."
  }
}

variable "sandbox_service_account_name" {
  type        = string
  description = <<-EOT
    ServiceAccount that sandbox-host runs as in the dedicated sandbox cluster.
    This name is the Workload Identity contract: it is written into the
    federated credential's subject AND into sandboxHost.serviceAccount.name in
    the generated langsmith-sandbox values, so both sides always agree. The
    langsmith-sandbox chart otherwise defaults this to
    <release>-langsmith-sandbox-sandbox-host, which the credential would not
    trust. Only change it if you also install the chart with the same
    sandboxHost.serviceAccount.name.
  EOT
  default     = "sandbox-host"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", var.sandbox_service_account_name)) && length(var.sandbox_service_account_name) <= 63
    error_message = "sandbox_service_account_name must be a valid DNS-1123 label: up to 63 lowercase alphanumeric characters or '-', starting and ending with an alphanumeric character."
  }
}

variable "sandbox_runtime_secret_name" {
  type        = string
  description = "Name of the minimal Secret shared with the standalone sandbox runtime: keys sandbox_service_auth_secret and sandbox_callback_signing_jwk, never a copy of langsmith-config-secret. create-k8s-secrets.sh writes it into sandbox_namespace from Key Vault, so neither value enters Terraform state."
  default     = "langsmith-sandbox-runtime"
}

variable "sandbox_subnet_address_prefix" {
  type        = list(string)
  description = "Prefix for the sandbox cluster subnet, carved when sandbox_runtime_source = \"external\" and sandbox_subnet_id is empty. Only nodes take addresses from it (the sandbox cluster runs Azure CNI overlay), so a /24 holds about 250 nodes. Must sit inside the VNet and clear of every other subnet."
  default     = ["10.0.112.0/24"]
}

variable "sandbox_subnet_id" {
  type        = string
  description = "The id of an existing subnet for the sandbox cluster's nodes, used when create_vnet = false and sandbox_runtime_source = \"external\". Leave empty to have Terraform carve one from sandbox_subnet_address_prefix. An existing subnet must carry the Microsoft.Storage service endpoint for the Blob firewall, and its NSG is yours: admit TCP 19190 from the AKS node subnet and the sandbox subnet only (see the README)."
  default     = ""

  validation {
    condition     = var.sandbox_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.sandbox_subnet_id))
    error_message = "sandbox_subnet_id must be a full subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<name>"
  }
}

variable "sandbox_system_node_vm_size" {
  type        = string
  description = "VM size of the sandbox cluster's system pool, which runs only the add-ons AKS marks critical (CoreDNS, konnectivity, the Workload Identity webhook). AKS needs at least 2 vCPU and 4 GiB there."
  default     = "Standard_D4s_v5"
}

variable "sandbox_system_node_count" {
  type        = number
  description = "Node count of the sandbox cluster's system pool. 1 keeps a test install cheap; Microsoft recommends at least 2 for production so CoreDNS survives a node upgrade."
  default     = 1

  validation {
    condition     = var.sandbox_system_node_count >= 1
    error_message = "sandbox_system_node_count must be 1 or greater."
  }
}

variable "langsmith_namespace" {
  type        = string
  description = "Namespace of the LangSmith deployment. Used to set up workload identity in a specific namespace for blob storage."
  default     = "langsmith"
}

variable "ingress_controller" {
  type        = string
  description = "Ingress controller to install. 'envoy-gateway' = Envoy Gateway via Helm (Gateway API), the default. 'istio' = Istio via Helm (self-managed). 'istio-addon' = Azure managed Istio (AKS service mesh add-on); use for mTLS or multi-dataplane. 'agic' = Application Gateway Ingress Controller. 'none' = skip. See INGRESS_CONTROLLERS.md for the TLS compatibility matrix."
  default     = "envoy-gateway"

  validation {
    condition     = contains(["istio", "istio-addon", "agic", "envoy-gateway", "none"], var.ingress_controller)
    error_message = "ingress_controller must be 'istio', 'istio-addon', 'agic', 'envoy-gateway', or 'none'."
  }
}

variable "istio_version" {
  type        = string
  description = "Istio helm chart version. Only used when ingress_controller = 'istio'."
  default     = "1.29.1"
}

variable "istio_addon_revision" {
  type        = string
  description = "Azure Service Mesh revision. Format: 'asm-1-<minor>'. To list available revisions after cluster exists: az aks mesh get-upgrades -g <rg> -n <cluster>"
  default     = "asm-1-27"
}

# No Terraform resource reads this. helm/scripts/deploy.sh parses it out of
# terraform.tfvars for the ClusterIssuer it applies, so the declaration has to stay.
# tflint-ignore: terraform_unused_declarations
variable "letsencrypt_email" {
  type        = string
  description = "Email address for Let's Encrypt certificate notifications. Required when tls_certificate_source is 'letsencrypt' or 'dns01'."
  default     = ""
}

variable "langsmith_domain" {
  type        = string
  description = "Hostname for the LangSmith deployment (e.g. langsmith.example.com). Used in Helm values and ingress TLS configuration. Required for DNS-01."
  default     = ""

  # DNS-01 proves ownership through TXT records in a zone Terraform creates, so
  # there is nothing to prove without a domain: the DNS module takes an empty
  # zone name and the certificate never issues. The dns_label path produces an
  # Azure-owned cloudapp.azure.com name, which is HTTP-01 only.
  validation {
    condition     = var.langsmith_domain != "" || !(var.tls_certificate_source == "dns01" || var.create_dns_zone)
    error_message = "langsmith_domain is required when tls_certificate_source = \"dns01\" or create_dns_zone = true. dns_label cannot stand in for it — Azure owns that zone, so cert-manager cannot write the challenge record."
  }
}

# helm/scripts/deploy.sh parses it out of terraform.tfvars for the --version it
# passes to helm upgrade. Terraform reads it only to check the
# sandbox_runtime_source = "external" requirement below.
variable "langsmith_helm_chart_version" {
  type        = string
  description = "Pin a LangSmith chart version. Empty uses the chart line deploy.sh pins, ~0.18.0 (the newest stable 0.18 patch). deploy.sh accepts only 0.18.x; see SMITHDB.md, 'Version requirements'. sandbox_runtime_source = \"external\" needs one exact version on 0.18 or later, because deploy.sh picks the langsmith-sandbox chart by that chart's appVersion."
  default     = ""
}

variable "tls_certificate_source" {
  type        = string
  description = "TLS certificate source. 'letsencrypt' = HTTP-01 via cert-manager. 'dns01' = DNS-01 via cert-manager. 'existing' = your own certificate, in a kubernetes.io/tls Secret named langsmith-tls in the LangSmith namespace (deploy.sh checks it; see the README). 'none' = HTTP only (demo/dev)."
  default     = "letsencrypt"

  validation {
    condition     = contains(["none", "letsencrypt", "dns01", "existing"], var.tls_certificate_source)
    error_message = "tls_certificate_source must be 'none', 'letsencrypt', 'dns01', or 'existing'."
  }

  validation {
    condition     = var.tls_certificate_source != "dns01" || var.install_cert_manager
    error_message = "tls_certificate_source = \"dns01\" requires install_cert_manager = true. DNS-01 works through a workload-identity annotation Terraform adds to the cert-manager service account it installs, so it cannot drive a cert-manager already running in the cluster. Use tls_certificate_source = \"letsencrypt\" (HTTP-01, no Azure DNS credential needed) or \"none\" and issue certificates with your own ClusterIssuer."
  }

  validation {
    condition     = var.tls_certificate_source != "letsencrypt" || !contains(["istio-addon", "agic"], var.ingress_controller)
    error_message = "tls_certificate_source = \"letsencrypt\" does not work with ingress_controller = \"${var.ingress_controller}\": the HTTP-01 challenge never reaches cert-manager (istio-addon registers no IngressClass, and Application Gateway rewrites the challenge path). Use \"dns01\" with langsmith_domain set, \"existing\", or \"none\". See INGRESS_CONTROLLERS.md."
  }
}

# Both default true, which is what this module did before the flags existed. Set
# them false when attaching to a cluster (create_cluster = false) that already
# runs either component: Helm will not adopt a release it does not own, so the
# install fails on the CRDs that are already there.
variable "install_cert_manager" {
  type        = bool
  description = "Install cert-manager into the cluster. Set false when the cluster already runs it. tls_certificate_source = 'dns01' requires this to be true: the DNS-01 solver needs a workload-identity annotation Terraform only adds to a cert-manager it installs itself."
  default     = true
}

variable "install_keda" {
  type        = bool
  description = "Install KEDA into the cluster. Set false when the cluster already runs it. The LangSmith Deployments operator scales agent deployments through KEDA, so something has to provide it when Deployments are enabled."
  default     = true
}

variable "keda_image_registry" {
  type        = string
  description = "Registry that mirrors ghcr.io for KEDA's three images (the operator, the metrics API server and the admission webhooks), as a host with an optional port and path and no scheme (e.g. 'nexus.example.com'). They are pulled as <registry>/ghcr.io/kedacore/<name>:<keda chart version> when the mirror keeps the source host, the layout LangSmith's images.registry expects, or as <registry>/kedacore/<name>:<version> with keda_image_registry_keeps_source_host = false. Empty (default) pulls from ghcr.io. Applies when install_keda is true."
  default     = ""

  validation {
    condition     = var.keda_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.keda_image_registry))
    error_message = "keda_image_registry must be a registry host with an optional port and a lowercase path, with no scheme and no trailing slash (e.g. 'nexus.example.com' or 'nexus.example.com:8443/mirror'). A bare name such as 'nexus' needs a dot or a port, or to be 'localhost': containerd reads any other bare first segment as a Docker Hub namespace, so the pull would bypass the mirror."
  }
}

variable "keda_image_registry_keeps_source_host" {
  type        = bool
  description = "Whether keda_image_registry keeps ghcr.io as the first path segment under the registry. true (default): the images are pulled as <registry>/ghcr.io/kedacore/<name>, the layout LangSmith's images.registry expects. false: the mirror serves ghcr.io's paths directly, as a proxy repository for ghcr.io in Nexus or Artifactory does, and the images are pulled as <registry>/kedacore/<name>."
  default     = true
}

variable "keda_image_pull_secret_name" {
  type        = string
  description = "Name of a kubernetes.io/dockerconfigjson Secret in the keda namespace that KEDA's pods pull with. The Secret has to exist before the release is installed, and the module creates the keda namespace with the release, so on a new cluster the install is two applies: apply with install_keda = false, create the namespace and the Secret, set install_keda = true and apply again (the README's mirror section has the commands). Empty (default) pulls without credentials. Requires keda_image_registry."
  default     = ""

  validation {
    condition     = var.keda_image_pull_secret_name == "" || var.keda_image_registry != ""
    error_message = "keda_image_pull_secret_name only applies with a mirror. Set keda_image_registry, or leave keda_image_pull_secret_name empty."
  }
}

variable "keda_chart_repository" {
  type        = string
  description = "Helm repository the KEDA chart is fetched from, by the machine running Terraform. The default is KEDA's own; a mirrored repository (a Helm proxy in Nexus or Artifactory, or an OCI registry as oci://<host>/<path>) keeps that machine off kedacore.github.io. The chart name and version do not change."
  default     = "https://kedacore.github.io/charts"

  validation {
    condition     = can(regex("^(https?|oci)://[^/]+(/[^/]+)*$", var.keda_chart_repository))
    error_message = "keda_chart_repository must be an https:// or oci:// URL with no trailing slash (e.g. 'https://kedacore.github.io/charts' or 'oci://nexus.example.com/helm-kedacore')."
  }
}

variable "keda_chart_repository_username" {
  type        = string
  description = "Username for keda_chart_repository when the mirror requires a login to read charts, as a Nexus or Artifactory Helm proxy behind authentication does; the machine running Terraform sends it with the chart fetch. Empty (default) fetches anonymously, which KEDA's own repository and an open mirror allow. Set with keda_chart_repository_password."
  default     = ""

  validation {
    condition     = (var.keda_chart_repository_username == "") == (var.keda_chart_repository_password == "")
    error_message = "keda_chart_repository_username and keda_chart_repository_password go together: set both for a chart mirror that requires a login, or neither."
  }
}

variable "keda_chart_repository_password" {
  type        = string
  description = "Password or token for keda_chart_repository_username. Sensitive: put it in secrets.auto.tfvars, not terraform.tfvars."
  default     = ""
  sensitive   = true
}

variable "postgres_admin_username" {
  type        = string
  description = "The username of the Postgres administrator"
  default     = "langsmith"
}

variable "postgres_admin_password" {
  type        = string
  description = "The password of the Postgres administrator. Set via: source setup-env.sh"
  sensitive   = true
  default     = ""

  # setup-env.sh rejects values that cannot be written raw inside an HCL
  # double-quoted string. This matching validation protects TF_VAR and other
  # direct input paths. URL-reserved characters are encoded in connection URLs.
  validation {
    condition = var.postgres_admin_password == "" || (
      !strcontains(var.postgres_admin_password, "\"") &&
      !strcontains(var.postgres_admin_password, "\\") &&
      !strcontains(var.postgres_admin_password, "\n") &&
      !strcontains(var.postgres_admin_password, "$${") &&
      !strcontains(var.postgres_admin_password, "%%{")
    )
    error_message = "postgres_admin_password must not contain double quotes, backslashes, newlines, or HCL template markers ($${ or %%{)."
  }
}

variable "langsmith_image_pull_secret_name" {
  type        = string
  description = "Name of a kubernetes.io/dockerconfigjson Secret in langsmith_namespace that LangSmith's pods pull with. init-values.sh writes it as images.imagePullSecrets, so the chart's own pods use it; the pods the operator creates for each deployment take no chart value (the agent pod runs as the langsmith-ksa service account, the deployment's Redis and PostgreSQL pods as the namespace's default account), so the module also attaches the Secret to those two accounts, and to the backend and SmithDB accounts it creates, and every apply keeps it. Create the Secret in the namespace after the apply that creates the namespace and before make deploy; the accounts reference it by name. Empty (default) attaches nothing."
  default     = ""

  validation {
    condition     = var.langsmith_image_pull_secret_name == "" || (length(var.langsmith_image_pull_secret_name) <= 253 && can(regex("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$", var.langsmith_image_pull_secret_name)))
    error_message = "langsmith_image_pull_secret_name must be a Secret name: lowercase letters, digits, '-' and '.', starting and ending with a letter or digit, at most 253 characters."
  }
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_image_registry" {
  type        = string
  description = "Registry that mirrors LangSmith's images, as a host with an optional port and path and no scheme (e.g. 'nexus.example.com'). Read by init-values.sh and deploy.sh, not by Terraform. By default (langsmith_image_registry_keeps_source_host = false) the mirror serves each source registry's paths directly, the layout the chart's own scripts/mirror_langsmith_images.sh pushes (<registry>/langchain/<name>:<tag>) and a proxy repository in Nexus or Artifactory serves: init-values.sh leaves images.registry empty and writes images.<name>Image.repository as <registry>/<path> for every image of the 0.17 and 0.18 chart lines, and deploy.sh refuses a chart with an image the module does not know. A mirror laid out with the source host kept as the first path segment (<registry>/docker.io/langchain/<name>:<tag>) takes langsmith_image_registry_keeps_source_host = true: the value then becomes images.registry in langsmith-values-overrides.yaml and the chart composes the paths. Empty (default) pulls from docker.io. The chart itself still comes from the Helm repository deploy.sh uses, on the machine that runs it."
  default     = ""

  validation {
    condition     = var.langsmith_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.langsmith_image_registry))
    error_message = "langsmith_image_registry must be a registry host with an optional port and a lowercase path, with no scheme and no trailing slash (e.g. 'nexus.example.com' or 'nexus.example.com:8443/mirror'). A bare name such as 'nexus' needs a dot or a port, or to be 'localhost': containerd reads any other bare first segment as a Docker Hub namespace, so the pull would bypass the mirror."
  }
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_image_registry_keeps_source_host" {
  type        = bool
  description = "Whether langsmith_image_registry keeps each image's source registry as the first path segment under the mirror. false (default): the mirror serves the source registries' paths directly, which is what the chart's scripts/mirror_langsmith_images.sh pushes (<registry>/langchain/<name>:<tag>) and what a proxy repository in Nexus or Artifactory serves, so init-values.sh writes each image's repository as <registry>/langchain/<name> (and <registry>/<path> for the images from mcr.microsoft.com and registry.k8s.io, which a group repository that proxies those registries serves the same way). true: images.registry is set and the chart composes <registry>/docker.io/langchain/<name>, for a mirror laid out with the source host kept. Ignored without langsmith_image_registry."
  default     = false
}

# ── LangSmith secrets ─────────────────────────────────────────────────────────
# Only the license key is a Terraform variable: the k8s_bootstrap module needs
# it to create the langsmith-license K8s secret.
#
# The admin password, API key salt, JWT secret and Fernet encryption keys are
# NOT Terraform variables by design — Terraform would persist them in plaintext
# in state. scripts/seed-keyvault-secrets.sh writes them directly to Key Vault
# after apply, and scripts/create-k8s-secrets.sh reads them back from KV.

variable "langsmith_release_name" {
  type        = string
  description = "Helm release name for LangSmith (used for Workload Identity federated credential subjects in the blob module)"
  default     = "langsmith"
}

variable "langsmith_license_key" {
  type        = string
  description = "LangSmith enterprise license key. Stored in Key Vault and in K8s secret langsmith-license."
  sensitive   = true
  default     = ""
}

variable "langsmith_admin_email" {
  type        = string
  description = "Initial LangSmith organization admin email. Set via setup-env.sh — used as initialOrgAdminEmail in Helm values."
  default     = ""
}

# ── WAF ───────────────────────────────────────────────────────────────────────

variable "create_waf" {
  type        = bool
  description = "Deploy an Azure WAF policy (OWASP 3.2 + bot protection). With ingress_controller = 'agic' the policy is attached to the Application Gateway and forces its WAF_v2 tier. Any other ingress controller leaves the policy unattached, for an Application Gateway you own to reference. Front Door cannot use this policy type."
  default     = false
}

variable "waf_mode" {
  type        = string
  description = "WAF enforcement mode: Detection (log only) or Prevention (block). Detection by default because OWASP CRS matches SQL and script fragments that appear legitimately in LangSmith prompts and traces. Review the firewall log for false positives, add exclusions, then switch to Prevention."
  default     = "Detection"
}

# ── Diagnostics ───────────────────────────────────────────────────────────────

variable "create_diagnostics" {
  type        = bool
  description = "Deploy Azure Monitor Log Analytics workspace and diagnostic settings for AKS, Key Vault, and PostgreSQL."
  default     = false
}

variable "log_retention_days" {
  type        = number
  description = "Log Analytics workspace retention in days."
  default     = 90
}

# ── Bastion ───────────────────────────────────────────────────────────────────

variable "create_bastion" {
  type        = bool
  description = "Deploy a jump VM for private AKS cluster access via az ssh vm."
  default     = false
}

variable "bastion_subnet_address_prefix" {
  type        = list(string)
  description = "CIDR prefix for the jump VM subnet Terraform carves when create_bastion = true and create_vnet = true. A /27 is enough for the single VM. Must fall inside vnet_address_space, which plan checks. Under create_vnet = false supply bastion_subnet_id instead."
  default     = ["10.0.80.0/27"]
}

variable "bastion_vm_size" {
  type        = string
  description = "VM SKU for the bastion host."
  default     = "Standard_B2s"
}

variable "bastion_admin_ssh_public_key" {
  type        = string
  description = "SSH public key for emergency admin access to the bastion VM."
  default     = ""
}

variable "bastion_allowed_ssh_cidrs" {
  type        = list(string)
  description = "CIDR ranges allowed inbound SSH to the bastion. Restrict to VPN/corporate ranges in production."
  default     = ["0.0.0.0/0"]
}

# ── DNS ───────────────────────────────────────────────────────────────────────

variable "create_dns_zone" {
  type        = bool
  description = "Create an Azure DNS zone and A record for the LangSmith domain."
  default     = false
}

variable "ingress_ip" {
  type        = string
  description = "Public IP of the ingress controller's Load Balancer. Used by the DNS module for the A record. For envoy-gateway, get it from: kubectl get svc -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=langsmith-gateway."
  default     = ""
}

# ── Multi-AZ ─────────────────────────────────────────────────────────────────

variable "availability_zones" {
  type        = list(string)
  description = "Availability zones to deploy into. The default [] lets Azure place the AKS node pools and the PostgreSQL server, the only setting that works when a VM or database SKU is not offered in every zone of the region. Set [\"1\",\"2\",\"3\"] for zone-redundant HA, or a single zone to pin placement. Covers the default node pool and every additional pool, unless a pool sets its own zones in additional_node_pools. Applies at creation only: a pool keeps the zones it was created with, and plan warns when they differ from the request."
  default     = []
}

variable "postgres_high_availability" {
  type        = bool
  description = "Zone-redundant HA for PostgreSQL (primary + standby in different zones). Azure picks the standby zone unless postgres_standby_availability_zone names one. Requires a GeneralPurpose or MemoryOptimized SKU."
  default     = false
}

variable "postgres_standby_availability_zone" {
  type        = string
  description = "Pin the Postgres HA standby to a zone. Leave empty to let Azure choose. Setting this also turns HA on, for compatibility with configurations written before postgres_high_availability existed. Only pin the standby alongside a pinned availability_zones, so the primary cannot land in the same zone."
  default     = ""
}

variable "postgres_high_availability_mode" {
  type        = string
  description = "How PostgreSQL high availability places the standby when postgres_high_availability is true or postgres_standby_availability_zone is set. \"ZoneRedundant\" (default): the standby in a zone other than the primary's; survives a zone loss; the 99.99% SLA mode. \"SameZone\": the standby in the primary's zone; survives a node loss and shortens planned maintenance, not a zone loss; the 99.95% SLA mode, and the only one a region offers when it has no zone-redundant capacity for the SKU, as usgovvirginia does for the General Purpose SKUs. Azure sets the mode at the server, so a server already set to one mode by hand must be told the same mode here, or the next apply changes it. SameZone takes no postgres_standby_availability_zone: the standby shares the primary's zone."
  default     = "ZoneRedundant"

  validation {
    condition     = contains(["ZoneRedundant", "SameZone"], var.postgres_high_availability_mode)
    error_message = "postgres_high_availability_mode must be \"ZoneRedundant\" or \"SameZone\"."
  }

  validation {
    condition     = var.postgres_high_availability_mode != "SameZone" || var.postgres_standby_availability_zone == ""
    error_message = "postgres_high_availability_mode = \"SameZone\" places the standby in the primary's zone, so postgres_standby_availability_zone cannot pin it elsewhere. Leave postgres_standby_availability_zone empty, or use \"ZoneRedundant\"."
  }
}

variable "postgres_geo_redundant_backup" {
  type        = bool
  description = "Enable geo-redundant backups for PostgreSQL."
  default     = false
}

# ── Customer-managed keys ────────────────────────────────────────────────────
# Three resources encrypt at rest with a key the customer holds: the cluster's
# managed disks through a disk encryption set, the PostgreSQL Flexible Server
# and the blob storage account. Each takes an ID the platform team returns; the
# module never creates a key, so a key imported into the vault works the same
# as one generated there. The set and the server take theirs only at creation,
# so these are set before the first apply where they can be. The provider
# documents Key Vault key IDs for all three; a Managed HSM key has no
# documented route for the server and is unverified for the set and the
# storage account.

variable "aks_disk_encryption_set_id" {
  type        = string
  description = "Resource ID of a disk encryption set (/subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>) in the cluster's region. AKS encrypts the node OS disks with it and, by default, every managed disk the Azure Disk CSI driver creates for the cluster's persistent volumes, so the in-cluster databases' volumes take it with no storage class change. Set only when the cluster is created: the set is fixed at creation, so on an existing cluster plan compares it with the one Azure reports and refuses a change, adding one included. Ignored, and refused, with create_cluster = false. The set's own identity needs Key Vault Crypto Service Encryption User on its key's vault, and the cluster identity needs Reader on the set for the data disks (aks_disk_encryption_set_reader_grant, or a grant made after the apply). Empty (default) keeps platform-managed keys."
  default     = ""

  validation {
    condition     = var.aks_disk_encryption_set_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/diskEncryptionSets/[^/]+$", var.aks_disk_encryption_set_id))
    error_message = "aks_disk_encryption_set_id must be a disk encryption set's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>."
  }

  # Attach mode never touches the cluster, so a set given there would do nothing.
  validation {
    condition     = var.aks_disk_encryption_set_id == "" || var.create_cluster
    error_message = "aks_disk_encryption_set_id is set with create_cluster = false. The module does not manage an attached cluster's disks, so the set would never apply: the cluster's OS disks and volumes keep whatever key they were created with. Remove it, and encrypt the existing cluster's disks where it was created."
  }
}

variable "aks_disk_encryption_set_reader_grant" {
  type        = bool
  description = "Whether the module assigns the Reader role on aks_disk_encryption_set_id to the cluster identity, which the Azure Disk CSI driver needs before it can create an encrypted data disk. true needs the identity running apply to hold roleAssignments/write on the set's scope, usually the platform team's resource group, so the default is false and the platform team grants Reader after the apply that creates the cluster and before the first persistent volume. Leave it false when that grant already exists: true would create the same assignment again, and the apply fails with RoleAssignmentExists. Requires aks_disk_encryption_set_id."
  default     = false

  validation {
    condition     = !var.aks_disk_encryption_set_reader_grant || var.aks_disk_encryption_set_id != ""
    error_message = "aks_disk_encryption_set_reader_grant = true needs aks_disk_encryption_set_id: there is no set to grant Reader on."
  }
}

variable "aks_additional_disk_encryption_set_reader_grant" {
  type        = bool
  description = "Whether the module assigns the Reader role to the cluster identity on each distinct further disk encryption set: smithdb_cache_disk_encryption_set_id, sandbox_juicefs_redis_disk_encryption_set_id and aks_additional_disk_encryption_set_ids, excluding aks_disk_encryption_set_id (which aks_disk_encryption_set_reader_grant covers). Works on an attached cluster too (create_cluster = false), granting the identity the cluster reports. Separate from that flag so a deployment can grant the cluster's set in Terraform and leave per-store sets to their owners, or the reverse. true needs roleAssignments/write on each set's scope; leave it false when the owners grant Reader themselves, or the apply fails with RoleAssignmentExists. Requires at least one further set."
  default     = false

  validation {
    condition     = !var.aks_additional_disk_encryption_set_reader_grant || var.smithdb_cache_disk_encryption_set_id != "" || var.sandbox_juicefs_redis_disk_encryption_set_id != "" || length(var.aks_additional_disk_encryption_set_ids) > 0
    error_message = "aks_additional_disk_encryption_set_reader_grant = true needs a further disk encryption set to grant Reader on: smithdb_cache_disk_encryption_set_id, sandbox_juicefs_redis_disk_encryption_set_id or aks_additional_disk_encryption_set_ids."
  }
}

variable "postgres_customer_managed_key_id" {
  type        = string
  description = "URL of the key the PostgreSQL Flexible Server encrypts with (https://<vault host>/keys/<name>, with or without a version; a versionless URL follows the key's newest version). The key's vault has soft delete and purge protection on, and postgres_customer_managed_key_identity_id holds Key Vault Crypto Service Encryption User on it. Set only when the server is created: the provider would apply a change by replacing the server and destroying its data, so on an existing server plan refuses adding or removing the key (moving to another key or version is allowed). Move an existing server by a point-in-time restore to a new server created with the key and the state steps in README \"Customer-managed keys\". Refused unless postgres_source = \"external\". Empty (default) keeps the service-managed key."
  default     = ""

  validation {
    condition     = var.postgres_customer_managed_key_id == "" || can(regex("^https://[^/]+/keys/[^/]+(/[^/]+)?$", var.postgres_customer_managed_key_id))
    error_message = "postgres_customer_managed_key_id must be a key URL: https://<vault host>/keys/<name>, optionally followed by /<version>."
  }

  # The server exists only with postgres_source = "external"; the key would do nothing otherwise.
  validation {
    condition     = var.postgres_customer_managed_key_id == "" || var.postgres_source == "external"
    error_message = "postgres_customer_managed_key_id is set with postgres_source = \"${var.postgres_source}\". Only the Flexible Server the module creates with postgres_source = \"external\" takes the key, so the database would not be under it. Remove the key, or set postgres_source = \"external\"; an in-cluster PostgreSQL's volume is encrypted by aks_disk_encryption_set_id."
  }

  validation {
    condition     = (var.postgres_customer_managed_key_id == "") == (var.postgres_customer_managed_key_identity_id == "")
    error_message = "postgres_customer_managed_key_id and postgres_customer_managed_key_identity_id are set together or not at all: the server reads the key as that identity."
  }
}

variable "postgres_customer_managed_key_identity_id" {
  type        = string
  description = "Resource ID of the user-assigned identity (/subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>) the PostgreSQL Flexible Server reads postgres_customer_managed_key_id with. It is assigned to the server and must hold Key Vault Crypto Service Encryption User on the key's vault before the apply. Required with postgres_customer_managed_key_id and empty (default) without it."
  default     = ""

  validation {
    condition     = var.postgres_customer_managed_key_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.postgres_customer_managed_key_identity_id))
    error_message = "postgres_customer_managed_key_identity_id must be a user-assigned identity's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "postgres_geo_backup_customer_managed_key_id" {
  type        = string
  description = "URL of the key that encrypts the server's geo-redundant backups, in a vault in the paired region. Takes effect with postgres_geo_redundant_backup = true and the primary pair set; postgres_geo_backup_customer_managed_key_identity_id reads it. Set only when the server is created. Required when postgres_customer_managed_key_id is set and postgres_geo_redundant_backup = true: Azure encrypts the geo-redundant backups of a customer-managed-key server only with a key in the backup region, never with the service-managed key. Empty (default) without geo-redundant backup."
  default     = ""

  validation {
    condition     = var.postgres_geo_backup_customer_managed_key_id == "" || can(regex("^https://[^/]+/keys/[^/]+(/[^/]+)?$", var.postgres_geo_backup_customer_managed_key_id))
    error_message = "postgres_geo_backup_customer_managed_key_id must be a key URL: https://<vault host>/keys/<name>, optionally followed by /<version>."
  }

  validation {
    condition     = var.postgres_geo_backup_customer_managed_key_id == "" || var.postgres_source == "external"
    error_message = "postgres_geo_backup_customer_managed_key_id is set with postgres_source = \"${var.postgres_source}\". Only the Flexible Server the module creates with postgres_source = \"external\" takes the key. Remove it, or set postgres_source = \"external\"."
  }

  validation {
    condition     = (var.postgres_geo_backup_customer_managed_key_id == "") == (var.postgres_geo_backup_customer_managed_key_identity_id == "")
    error_message = "postgres_geo_backup_customer_managed_key_id and postgres_geo_backup_customer_managed_key_identity_id are set together or not at all: the geo-backup key is read as that identity."
  }

  validation {
    condition     = var.postgres_geo_backup_customer_managed_key_id == "" || (var.postgres_customer_managed_key_id != "" && var.postgres_geo_redundant_backup)
    error_message = "postgres_geo_backup_customer_managed_key_id needs the primary postgres_customer_managed_key_id and postgres_geo_redundant_backup = true: the geo-backup key encrypts a copy that only a geo-redundant server keeps."
  }

  validation {
    condition     = var.postgres_customer_managed_key_id == "" || !var.postgres_geo_redundant_backup || var.postgres_geo_backup_customer_managed_key_id != ""
    error_message = "postgres_customer_managed_key_id with postgres_geo_redundant_backup = true needs postgres_geo_backup_customer_managed_key_id and its identity: Azure encrypts a customer-managed-key server's geo-redundant backups only with a key in a vault in the backup region, and the server create fails without it. Set the geo pair, or turn geo-redundant backup off."
  }
}

variable "postgres_geo_backup_customer_managed_key_identity_id" {
  type        = string
  description = "Resource ID of the user-assigned identity, in the paired region, that reads postgres_geo_backup_customer_managed_key_id. Azure requires an identity other than postgres_customer_managed_key_identity_id, holding Key Vault Crypto Service Encryption User on the paired region's vault. Required with postgres_geo_backup_customer_managed_key_id and empty (default) without it."
  default     = ""

  validation {
    condition     = var.postgres_geo_backup_customer_managed_key_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.postgres_geo_backup_customer_managed_key_identity_id))
    error_message = "postgres_geo_backup_customer_managed_key_identity_id must be a user-assigned identity's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }

  validation {
    condition     = var.postgres_geo_backup_customer_managed_key_identity_id == "" || lower(var.postgres_geo_backup_customer_managed_key_identity_id) != lower(var.postgres_customer_managed_key_identity_id)
    error_message = "postgres_geo_backup_customer_managed_key_identity_id must differ from postgres_customer_managed_key_identity_id: Azure reads the geo-backup key with a second identity in the paired region."
  }
}

variable "storage_customer_managed_key_id" {
  type        = string
  description = "URL of the key the blob storage account encrypts with (https://<vault host>/keys/<name>, with or without a version; a versionless URL enables automatic rotation to the key's newest version). The key's vault has soft delete and purge protection on, and storage_customer_managed_key_identity_id holds Key Vault Crypto Service Encryption User on it. Azure accepts the switch on an existing account, so this one can follow a later apply. Empty (default) keeps the service-managed key."
  default     = ""

  validation {
    condition     = var.storage_customer_managed_key_id == "" || can(regex("^https://[^/]+/keys/[^/]+(/[^/]+)?$", var.storage_customer_managed_key_id))
    error_message = "storage_customer_managed_key_id must be a key URL: https://<vault host>/keys/<name>, optionally followed by /<version>."
  }

  validation {
    condition     = (var.storage_customer_managed_key_id == "") == (var.storage_customer_managed_key_identity_id == "")
    error_message = "storage_customer_managed_key_id and storage_customer_managed_key_identity_id are set together or not at all: the account reads the key as that identity."
  }
}

variable "storage_customer_managed_key_identity_id" {
  type        = string
  description = "Resource ID of the user-assigned identity (/subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>) the blob storage account reads storage_customer_managed_key_id with. It is assigned to the account and must hold Key Vault Crypto Service Encryption User on the key's vault before the apply. Required with storage_customer_managed_key_id and empty (default) without it."
  default     = ""

  validation {
    condition     = var.storage_customer_managed_key_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.storage_customer_managed_key_identity_id))
    error_message = "storage_customer_managed_key_identity_id must be a user-assigned identity's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

# ── SmithDB and per-store keys (PRO-190) ─────────────────────────────────────
# Each store can take its own key, so one store's data can be made unreadable by
# revoking its key without touching the others. Empty inputs fall back to
# LangSmith's own keys and the cluster's disk encryption set.

variable "smithdb_metastore_customer_managed_key_id" {
  type        = string
  description = "URL of the key the SmithDB metastore (PostgreSQL Flexible Server) encrypts with (https://<vault host>/keys/<name>, with or without a version). Empty (default) uses postgres_customer_managed_key_id and its identity, else the service-managed key. Set only when the metastore is created: the provider would apply a change by replacing the server and destroying SmithDB's catalog, so on an existing metastore plan refuses adding or removing the key (moving to another key or version is allowed). The key's vault has soft delete and purge protection on, and smithdb_metastore_customer_managed_key_identity_id holds Key Vault Crypto Service Encryption User on it. Needs enable_smithdb."
  default     = ""

  validation {
    condition     = var.smithdb_metastore_customer_managed_key_id == "" || can(regex("^https://[^/]+/keys/[^/]+(/[^/]+)?$", var.smithdb_metastore_customer_managed_key_id))
    error_message = "smithdb_metastore_customer_managed_key_id must be a key URL: https://<vault host>/keys/<name>, optionally followed by /<version>."
  }

  validation {
    condition     = (var.smithdb_metastore_customer_managed_key_id == "") == (var.smithdb_metastore_customer_managed_key_identity_id == "")
    error_message = "smithdb_metastore_customer_managed_key_id and smithdb_metastore_customer_managed_key_identity_id are set together or not at all: the metastore reads the key as that identity."
  }

  validation {
    condition     = var.smithdb_metastore_customer_managed_key_id == "" || var.enable_smithdb
    error_message = "smithdb_metastore_customer_managed_key_id is set with enable_smithdb = false, so there is no metastore to encrypt. Remove it, or set enable_smithdb = true."
  }
}

variable "smithdb_metastore_customer_managed_key_identity_id" {
  type        = string
  description = "Resource ID of the user-assigned identity (/subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>) the SmithDB metastore reads smithdb_metastore_customer_managed_key_id with. It must hold Key Vault Crypto Service Encryption User on the key's vault before the apply. Required with smithdb_metastore_customer_managed_key_id and empty (default) without it."
  default     = ""

  validation {
    condition     = var.smithdb_metastore_customer_managed_key_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.smithdb_metastore_customer_managed_key_identity_id))
    error_message = "smithdb_metastore_customer_managed_key_identity_id must be a user-assigned identity's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "smithdb_storage_customer_managed_key_id" {
  type        = string
  description = "URL of the key the SmithDB storage account encrypts with (https://<vault host>/keys/<name>, with or without a version; a versionless URL enables automatic rotation). Empty (default) uses storage_customer_managed_key_id and its identity, else the service-managed key. Azure accepts the switch on an existing account. The key's vault has soft delete and purge protection on, and smithdb_storage_customer_managed_key_identity_id holds Key Vault Crypto Service Encryption User on it. Needs enable_smithdb."
  default     = ""

  validation {
    condition     = var.smithdb_storage_customer_managed_key_id == "" || can(regex("^https://[^/]+/keys/[^/]+(/[^/]+)?$", var.smithdb_storage_customer_managed_key_id))
    error_message = "smithdb_storage_customer_managed_key_id must be a key URL: https://<vault host>/keys/<name>, optionally followed by /<version>."
  }

  validation {
    condition     = (var.smithdb_storage_customer_managed_key_id == "") == (var.smithdb_storage_customer_managed_key_identity_id == "")
    error_message = "smithdb_storage_customer_managed_key_id and smithdb_storage_customer_managed_key_identity_id are set together or not at all: the account reads the key as that identity."
  }

  validation {
    condition     = var.smithdb_storage_customer_managed_key_id == "" || var.enable_smithdb
    error_message = "smithdb_storage_customer_managed_key_id is set with enable_smithdb = false, so there is no SmithDB storage account to encrypt. Remove it, or set enable_smithdb = true."
  }
}

variable "smithdb_storage_customer_managed_key_identity_id" {
  type        = string
  description = "Resource ID of the user-assigned identity the SmithDB storage account reads smithdb_storage_customer_managed_key_id with. It must hold Key Vault Crypto Service Encryption User on the key's vault before the apply. Required with smithdb_storage_customer_managed_key_id and empty (default) without it."
  default     = ""

  validation {
    condition     = var.smithdb_storage_customer_managed_key_identity_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.smithdb_storage_customer_managed_key_identity_id))
    error_message = "smithdb_storage_customer_managed_key_identity_id must be a user-assigned identity's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "smithdb_cache_disk_encryption_set_id" {
  type        = string
  description = "Resource ID of the disk encryption set for SmithDB's cache volumes, written as diskEncryptionSetID on the SmithDB cache StorageClass. Empty (default), or the same set as aks_disk_encryption_set_id, writes no parameter: new volumes then take the cluster's set, which the Azure Disk CSI driver applies by default, else platform-managed keys. A StorageClass's parameters are fixed, so a change replaces the class and applies to new volumes only; existing cache volumes keep their key until their pods are recreated. The cluster identity needs Reader on the set (aks_additional_disk_encryption_set_reader_grant, or a grant made by the set's owner), and the set's own identity needs Key Vault Crypto Service Encryption User on its key's vault."
  default     = ""

  validation {
    condition     = var.smithdb_cache_disk_encryption_set_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/diskEncryptionSets/[^/]+$", var.smithdb_cache_disk_encryption_set_id))
    error_message = "smithdb_cache_disk_encryption_set_id must be a disk encryption set's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>."
  }

  validation {
    condition     = var.smithdb_cache_disk_encryption_set_id == "" || var.enable_smithdb
    error_message = "smithdb_cache_disk_encryption_set_id is set with enable_smithdb = false, so there is no SmithDB cache StorageClass. Remove it, or set enable_smithdb = true."
  }
}

variable "sandbox_juicefs_redis_disk_encryption_set_id" {
  type        = string
  description = "Resource ID of the disk encryption set for the in-cluster JuiceFS Redis volume, written as diskEncryptionSetID on its StorageClass. Empty (default), or the same set as aks_disk_encryption_set_id, writes no parameter: new volumes then take the cluster's set, which the Azure Disk CSI driver applies by default, else platform-managed keys. A StorageClass's parameters are fixed, so a change replaces the class and applies to new volumes only; the existing volume keeps its key. The cluster identity needs Reader on the set, and the set's own identity needs Key Vault Crypto Service Encryption User on its key's vault. Takes effect with sandbox_juicefs_redis_source = \"in-cluster\"."
  default     = ""

  validation {
    condition     = var.sandbox_juicefs_redis_disk_encryption_set_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/diskEncryptionSets/[^/]+$", var.sandbox_juicefs_redis_disk_encryption_set_id))
    error_message = "sandbox_juicefs_redis_disk_encryption_set_id must be a disk encryption set's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>."
  }

  validation {
    condition     = var.sandbox_juicefs_redis_disk_encryption_set_id == "" || (var.enable_sandboxes && var.sandbox_juicefs_redis_source == "in-cluster")
    error_message = "sandbox_juicefs_redis_disk_encryption_set_id is set, but the module runs no JuiceFS Redis in the cluster (it needs enable_sandboxes = true and sandbox_juicefs_redis_source = \"in-cluster\"). Remove it."
  }
}

variable "aks_additional_disk_encryption_set_ids" {
  type        = list(string)
  description = "Resource IDs of further disk encryption sets that StorageClasses outside this module name (for example in-cluster databases or agent deployment databases, one key per store). The module only grants the cluster identity Reader on each, with aks_additional_disk_encryption_set_reader_grant = true, so the Azure Disk CSI driver can create their volumes; it sets no StorageClass for them. Empty (default) grants nothing more."
  default     = []

  validation {
    condition     = alltrue([for id in var.aks_additional_disk_encryption_set_ids : can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/diskEncryptionSets/[^/]+$", id))])
    error_message = "Each entry of aks_additional_disk_encryption_set_ids must be a disk encryption set's resource ID: /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>."
  }
}

# ── Helm / deployment flags (read by bash scripts, not by Terraform) ──────────
# Declared so terraform.tfvars can carry them; read by helm/scripts/, not Terraform.

# tflint-ignore: terraform_unused_declarations
variable "langsmith_custom_ca_secret_name" {
  type        = string
  description = "Optional. A Secret in the LangSmith namespace holding a CA bundle (the chart's config.customCa), for endpoints a private CA signed. The chart mounts it in backend, platform-backend, host-backend, the queues, listener, playground and the agent features, not in the operator or the agent deployments it creates. Read by helm/scripts/init-values.sh and deploy.sh; Terraform ignores this value."
  default     = ""
}

# tflint-ignore: terraform_unused_declarations
variable "langsmith_custom_ca_secret_key" {
  type        = string
  description = "The key in langsmith_custom_ca_secret_name that holds the PEM bundle. Read by helm/scripts/; Terraform ignores this value."
  default     = "ca.crt"
}

variable "sizing_profile" {
  type        = string
  description = "Helm sizing overlay. One of: minimum | dev | production | production-large. Read by helm/scripts/init-values.sh and deploy.sh. Terraform reads it only for the default smithdb_sizing and the default sandbox_host_vm_size."
  default     = "production"

  # "default" is the scripts' value for the chart's base values with no overlay.
  validation {
    condition     = contains(["default", "minimum", "dev", "production", "production-large"], var.sizing_profile)
    error_message = "sizing_profile must be 'default', 'minimum', 'dev', 'production', or 'production-large'."
  }
}

# tflint-ignore: terraform_unused_declarations
variable "enable_deployments" {
  type        = bool
  description = "Pass 3 — enable LangGraph Platform (hostBackend, listener, operator). Read by deploy.sh — Terraform ignores this value."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_agent_builder" {
  type        = bool
  description = "Pass 4 — enable Agent Builder UI. Read by deploy.sh — Terraform ignores this value."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_insights" {
  type        = bool
  description = "Pass 5 — enable Insights. Read by deploy.sh — Terraform ignores this value."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_polly" {
  type        = bool
  description = "Pass 5 — enable Polly AI eval agent. Read by deploy.sh — Terraform ignores this value."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_sso_oidc" {
  type        = bool
  description = "Enable SSO login via any standard OIDC provider (config.oauth.enabled) — Entra ID, Okta, Auth0, Google Workspace, etc. all work through the same generic client_id/secret/issuer_url. Client ID/secret/issuer URL are read by create-k8s-secrets.sh from Key Vault (langsmith-oauth-client-id, langsmith-oauth-client-secret, langsmith-oauth-issuer-url), not from this variable. Parsed by init-values.sh. Requires authType 'mixed' (already the default in the base values). WARNING: enable only after the initial install has completed with basic auth and you've confirmed org-admin access — this disables config.basicAuth, and flipping it on before an admin account exists locks you out of the UI. Set up SCIM (if you're using it) after this, since SCIM's user matching depends on the OIDC provider this creates."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_llm_gateway" {
  type        = bool
  description = "Enable the LLM Gateway (chart agentGateway, private beta): one LangSmith API key calls models across the configured providers, every call is traced, and spend and rate policies apply centrally. Requires chart 0.17, which deploy.sh enforces. Clients use https://<langsmith host>/gateway/v1 (OpenAI formats) or /gateway (Anthropic Messages). An organization admin still enables providers and grants access in the UI. Read by init-values.sh and deploy.sh; Terraform reads it only in enable_gateway_pii_redaction's validation."
  default     = false
}

# tflint-ignore: terraform_unused_declarations
variable "enable_gateway_pii_redaction" {
  type        = bool
  description = "Run the Presidio analyzer beside the LLM Gateway so it can redact PII (named entities) from gateway traffic, and turn the redaction feature on for new organizations. Requires enable_llm_gateway = true, which the validation below checks. Read by init-values.sh."
  default     = false

  validation {
    condition     = !var.enable_gateway_pii_redaction || var.enable_llm_gateway
    error_message = "enable_gateway_pii_redaction = true requires enable_llm_gateway = true: Presidio only serves the gateway."
  }
}

variable "enable_fleet" {
  type        = bool
  description = <<-EOT
    Pass 4 — enable standalone Fleet (chart v0.15+), the re-architected successor to
    Agent Builder. Unlike the other enable_* flags, this one BOTH drives Terraform
    resources (a dedicated langsmith_fleet Postgres database and the langsmith-fleet-postgres
    K8s secret) AND is read by deploy.sh/init-values.sh. Requires enable_deployments = true
    (host-backend serves Fleet's OAuth provider/token endpoints) and postgres_source = "external".
    Reuses langsmith_agent_builder_encryption_key. Mutually exclusive with enable_agent_builder
    (the legacy config.agentBuilder path). Fleet's Redis is the chart's in-cluster bundled pod.
  EOT
  default     = false
}

variable "dns_label" {
  type        = string
  description = "Azure Public IP DNS label for the ingress LoadBalancer. Results in <label>.<region>.cloudapp.azure.com (cloudapp.usgovcloudapi.net in Azure Government). Works with envoy-gateway, istio, istio-addon; for envoy-gateway, deploy.sh sets it through the EnvoyProxy. Leave empty to skip."
  default     = ""
}

variable "ingress_load_balancer" {
  type        = string
  description = "Whether the ingress controller's Azure load balancer is 'public' (the default: a public IP) or 'internal' (a private IP in the cluster's VNet, on the AKS-managed kubernetes-internal load balancer, with no public frontend). Applies to envoy-gateway, istio and istio-addon. 'internal' cannot be combined with dns_label, which needs a public IP; put the hostname in your own DNS or a private DNS zone instead. See INGRESS_CONTROLLERS.md, \"Private ingress\"."
  default     = "public"

  validation {
    condition     = contains(["public", "internal"], var.ingress_load_balancer)
    error_message = "ingress_load_balancer must be 'public' or 'internal'."
  }

  validation {
    # AGIC's frontend belongs to the Application Gateway, and with 'none' the
    # module installs no controller, so neither has a Service to annotate.
    # Refused rather than ignored, so a set value is never silently dropped.
    condition     = var.ingress_load_balancer == "public" || !contains(["agic", "none"], var.ingress_controller)
    error_message = "ingress_load_balancer = \"internal\" applies to envoy-gateway, istio and istio-addon. With agic, give the Application Gateway a private frontend instead; with none, configure your own controller's Service."
  }

  validation {
    # HTTP-01 has Let's Encrypt fetch a token from the load balancer over the
    # internet, which a private address never answers. DNS-01, your own
    # certificate and HTTP-only all work behind an internal load balancer.
    condition     = var.ingress_load_balancer == "public" || var.tls_certificate_source != "letsencrypt"
    error_message = "ingress_load_balancer = \"internal\" cannot use tls_certificate_source = \"letsencrypt\": the HTTP-01 challenge reaches the load balancer from the internet, and a private address never answers it. Use \"dns01\" (with langsmith_domain and an Azure DNS zone), \"existing\" (your own certificate) or \"none\"."
  }

  validation {
    condition     = var.ingress_load_balancer == "public" || var.dns_label == ""
    error_message = "ingress_load_balancer = \"internal\" cannot be combined with dns_label: a cloudapp DNS label needs a public IP. Leave dns_label empty and resolve the hostname through your own DNS or a private DNS zone."
  }
}

variable "ingress_load_balancer_subnet_id" {
  type        = string
  description = "With ingress_load_balancer = \"internal\": the resource ID of a subnet in the cluster's VNet to take the load balancer's private IP from. Empty uses the AKS node subnet. The cluster identity needs subnets/join/action and subnets/read on whichever subnet the load balancer uses (a user-assigned control plane holds them on the node subnet already); see ingress_load_balancer_manage_subnet_assignment."
  default     = ""

  validation {
    condition     = var.ingress_load_balancer_subnet_id == "" || can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.ingress_load_balancer_subnet_id))
    error_message = "ingress_load_balancer_subnet_id must be a subnet resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>."
  }

  validation {
    condition     = var.ingress_load_balancer_subnet_id == "" || var.ingress_load_balancer == "internal"
    error_message = "ingress_load_balancer_subnet_id is only used with ingress_load_balancer = \"internal\"."
  }

  validation {
    # Microsoft: "The subnet specified must be in the same virtual network as
    # your AKS cluster." Checkable whenever the VNet is supplied; a VNet the
    # module creates has no ID until apply.
    condition     = var.ingress_load_balancer_subnet_id == "" || var.create_vnet || var.vnet_id == "" || startswith(lower(var.ingress_load_balancer_subnet_id), "${lower(var.vnet_id)}/subnets/")
    error_message = "ingress_load_balancer_subnet_id must be a subnet of vnet_id: Azure places an internal load balancer only in a subnet of the cluster's own virtual network."
  }

}

variable "ingress_load_balancer_ip" {
  type        = string
  description = "With ingress_load_balancer = \"internal\": a static private IPv4 address for the load balancer, free in its subnet (ingress_load_balancer_subnet_id, or the node subnet). Not an Azure-reserved address or one in the Kubernetes service CIDR. Empty lets Azure pick one."
  default     = ""

  validation {
    # cidrnetmask, unlike cidrhost, refuses IPv6.
    condition     = var.ingress_load_balancer_ip == "" || can(cidrnetmask("${var.ingress_load_balancer_ip}/32"))
    error_message = "ingress_load_balancer_ip must be an IPv4 address, for example 10.0.2.10."
  }

  validation {
    condition     = var.ingress_load_balancer_ip == "" || var.ingress_load_balancer == "internal"
    error_message = "ingress_load_balancer_ip is only used with ingress_load_balancer = \"internal\"."
  }
}

variable "ingress_load_balancer_manage_subnet_assignment" {
  type        = bool
  description = "With ingress_load_balancer = \"internal\": whether Terraform grants the cluster identity Network Contributor, which carries the subnets/join/action and subnets/read the load balancer needs, on its subnet. That is ingress_load_balancer_subnet_id when it is a subnet other than the node subnet, and the node subnet when the module creates the cluster with aks_control_plane_identity = \"system\", after the cluster and its identity exist (a user-assigned identity holds the grant already). Set false when the network owner makes that grant; the ingress_load_balancer_subnet_grant output names the role, scope and principal."
  default     = true
}

# ── AGIC (Application Gateway Ingress Controller) ─────────────────────────────

variable "agic_subnet_address_prefix" {
  type        = list(string)
  description = "CIDR prefix for the Application Gateway dedicated subnet. Must be /24 or larger. Only used when ingress_controller = 'agic'. Must fall inside vnet_address_space, which plan checks."
  default     = ["10.0.96.0/24"]
}

variable "agw_sku_tier" {
  type        = string
  description = "Application Gateway SKU tier. Only used when ingress_controller = 'agic'. To turn WAF on, set create_waf = true rather than setting this to 'WAF_v2': create_waf selects the tier and creates the policy, and Azure rejects a WAF_v2 gateway that has no policy attached."
  default     = "Standard_v2"

  validation {
    condition     = contains(["Standard_v2", "WAF_v2"], var.agw_sku_tier)
    error_message = "agw_sku_tier must be 'Standard_v2' or 'WAF_v2'."
  }
}

variable "agic_network_contributor_scope" {
  type        = string
  description = "Where AGIC's identity gets Network Contributor. 'vnet' grants it on the whole virtual network, which is the default and what existing deployments have. 'subnet' grants it only on the Application Gateway subnet, which is all AGIC needs and the right choice for a VNet you do not own. 'none' skips the assignment for an operator who creates it themselves. Only used when ingress_controller = 'agic'."
  default     = "vnet"

  validation {
    condition     = contains(["vnet", "subnet", "none"], var.agic_network_contributor_scope)
    error_message = "agic_network_contributor_scope must be 'vnet', 'subnet' or 'none'."
  }
}

# ── Envoy Gateway ─────────────────────────────────────────────────────────────

variable "envoy_gateway_version" {
  type        = string
  description = "Envoy Gateway Helm chart version. Only used when ingress_controller = 'envoy-gateway'."
  default     = "v1.2.0"
}

variable "envoy_gateway_image_registry" {
  type        = string
  description = "Registry that mirrors Docker Hub for Envoy Gateway's images, as a host with an optional port and path and no scheme (e.g. 'nexus.example.com'). The controller is pulled as <registry>/docker.io/envoyproxy/gateway:<envoy_gateway_version> and the proxy as <registry>/docker.io/envoyproxy/envoy:<tag>, the layout LangSmith's images.registry expects, when the mirror keeps the source host as the first path segment (envoy_gateway_image_registry_keeps_source_host = true, the default). A mirror that drops it, as a Docker Hub proxy repository in Nexus or Artifactory does, takes envoy_gateway_image_registry_keeps_source_host = false and is pulled as <registry>/envoyproxy/gateway:<envoy_gateway_version>. Empty (default) pulls from docker.io. The Helm chart itself still comes from oci://docker.io/envoyproxy/gateway-helm, on the machine that runs Terraform."
  default     = ""

  validation {
    condition     = var.envoy_gateway_image_registry == "" || can(regex("^((localhost|[A-Za-z0-9][A-Za-z0-9-]*(\\.[A-Za-z0-9][A-Za-z0-9-]*)+)(:[0-9]+)?|[A-Za-z0-9][A-Za-z0-9-]*:[0-9]+)(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$", var.envoy_gateway_image_registry))
    error_message = "envoy_gateway_image_registry must be a registry host with an optional port and a lowercase path, with no scheme and no trailing slash (e.g. 'nexus.example.com' or 'nexus.example.com:8443/mirror'). A bare name such as 'nexus' needs a dot or a port, or to be 'localhost': containerd reads any other bare first segment as a Docker Hub namespace, so the pull would bypass the mirror."
  }

  # A version missing from local.envoy_proxy_default_images would leave the
  # proxy pulling from docker.io.
  validation {
    condition     = var.envoy_gateway_image_registry == "" || contains(keys(local.envoy_proxy_default_images), var.envoy_gateway_version)
    error_message = "envoy_gateway_image_registry needs the Envoy proxy image that Envoy Gateway uses by default, and the module knows it only for envoy_gateway_version v1.2.0. Set envoy_gateway_version = \"v1.2.0\", or leave envoy_gateway_image_registry empty."
  }
}

variable "envoy_gateway_image_registry_keeps_source_host" {
  type        = bool
  description = "Whether envoy_gateway_image_registry keeps docker.io as the first path segment under the registry. true (default): the controller is pulled as <registry>/docker.io/envoyproxy/gateway:<envoy_gateway_version>, the layout LangSmith's images.registry expects. false: the mirror serves Docker Hub's paths directly, as a Docker Hub proxy repository in Nexus or Artifactory does, and the controller is pulled as <registry>/envoyproxy/gateway:<envoy_gateway_version>. The proxy image follows the same rule. Ignored without envoy_gateway_image_registry."
  default     = true
}

variable "envoy_gateway_chart_repository" {
  type        = string
  description = "Repository the Envoy Gateway chart (gateway-helm) is fetched from, by the machine running Terraform. The default is Envoy's own OCI registry on Docker Hub. A mirror keeps that machine off docker.io: an OCI registry as oci://<host>/<path> serves the chart as <path>/gateway-helm (a Docker Hub proxy in Nexus or Artifactory that serves OCI artifacts is this form). Envoy publishes the chart only as an OCI artifact, with no index.yaml, so a Helm proxy repository cannot serve it; https://<host>/<path> is for a hosted Helm repository holding an uploaded copy (helm pull oci://docker.io/envoyproxy/gateway-helm --version <envoy_gateway_version>, then upload). The chart name and version (envoy_gateway_version) do not change. envoy_gateway_image_registry is the separate setting for the images the cluster pulls."
  default     = "oci://docker.io/envoyproxy"

  validation {
    condition     = can(regex("^(https|oci)://[^/]+(/[^/]+)*$", var.envoy_gateway_chart_repository))
    error_message = "envoy_gateway_chart_repository must be an https:// or oci:// URL with no trailing slash (e.g. 'oci://docker.io/envoyproxy' or 'oci://nexus.example.com/docker-hub/envoyproxy')."
  }
}

variable "envoy_gateway_chart_repository_username" {
  type        = string
  description = "Username for envoy_gateway_chart_repository when the mirror requires a login to read charts; the machine running Terraform sends it with the chart fetch. Empty (default) fetches anonymously, which Docker Hub and an open mirror allow. Set with envoy_gateway_chart_repository_password."
  default     = ""

  validation {
    condition     = (var.envoy_gateway_chart_repository_username == "") == (var.envoy_gateway_chart_repository_password == "")
    error_message = "envoy_gateway_chart_repository_username and envoy_gateway_chart_repository_password go together: set both for a chart mirror that requires a login, or neither."
  }
}

variable "envoy_gateway_chart_repository_password" {
  type        = string
  description = "Password or token for envoy_gateway_chart_repository_username. Sensitive: put it in secrets.auto.tfvars, not terraform.tfvars."
  default     = ""
  sensitive   = true
}

variable "envoy_gateway_image_pull_secret_name" {
  type        = string
  description = "Name of a kubernetes.io/dockerconfigjson Secret in the envoy-gateway-system namespace that the Envoy Gateway controller and proxy pods pull with. Create the namespace and the Secret before the apply that installs Envoy Gateway. Empty (default) pulls without credentials. Requires envoy_gateway_image_registry."
  default     = ""

  validation {
    condition     = var.envoy_gateway_image_pull_secret_name == "" || var.envoy_gateway_image_registry != ""
    error_message = "envoy_gateway_image_pull_secret_name only applies with a mirror. Set envoy_gateway_image_registry, or leave envoy_gateway_image_pull_secret_name empty."
  }
}
