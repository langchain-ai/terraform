variable "kubeconfig_path" {
  description = "Path to the kubeconfig file for the OpenShift cluster. Defaults to the path modules/k8s-cluster writes to after the SNO install completes (apply 1) — point elsewhere only if managing the cluster's kubeconfig some other way."
  type        = string
  default     = "./generated/kubeconfig"
}

variable "kube_context" {
  description = "Kubeconfig context name for the OpenShift cluster"
  type        = string
  default     = ""
}

variable "environment" {
  description = "Deployment environment (dev, staging, prod)"
  type        = string
  default     = "dev"
}

variable "project" {
  description = "Project name used for resource naming"
  type        = string
}

variable "hostname" {
  description = "Hostname for the LangSmith Route (e.g. langsmith.apps.cluster.example.com). Used by the dns module."
  type        = string
  default     = ""
}

# ── azure-host / k8s-cluster (apply 1) ────────────────────────────────────────

variable "location" {
  description = "Azure region for the host VM, e.g. \"eastus\"."
  type        = string
}

variable "vm_size" {
  description = "Host VM size. Must support nested virtualization. Defaults to Standard_D16s_v3 (DSv3 family) rather than the originally-planned Standard_D32s_v5 — this subscription has zero Dsv5-family quota in every region checked, and no instant self-service increase path; DSv3 already has headroom. Tighter fit for SNO + 3-node ClickHouse + Postgres + Redis + MinIO than the D32s_v5 plan assumed — may need to trim replica counts."
  type        = string
  default     = "Standard_D16s_v3"
}

variable "admin_username" {
  description = "SSH admin username on the host VM."
  type        = string
  default     = "azureuser"
}

variable "ssh_public_key" {
  description = "SSH public key authorized on the host VM."
  type        = string
}

variable "ssh_private_key" {
  description = "SSH private key (contents) matching ssh_public_key — used by k8s_cluster's SSH-driven bootstrap."
  type        = string
  sensitive   = true
}

variable "admin_source_cidrs" {
  description = "CIDR ranges allowed to reach SSH (22) and the OCP API (6443). No default — must be scoped explicitly."
  type        = list(string)
}

variable "app_source_cidrs" {
  description = "CIDR ranges allowed to reach the OCP console / LangSmith ingress (443, 80). No default — must be scoped explicitly."
  type        = list(string)
}

variable "data_disk_size_gb" {
  description = "Host data disk size in GB — backs the KVM pool + in-cluster PVs."
  type        = number
  default     = 1024
}

variable "pull_secret" {
  description = "Red Hat pull secret (JSON contents) for the agent-based OCP install."
  type        = string
  sensitive   = true
}

variable "enable_dns_record" {
  description = "Create an Azure DNS A record for the host. Real DNS (not nip.io) is the chosen ingress path for this build, so this defaults to true — dns_zone_name/dns_zone_resource_group_name are required as a result."
  type        = bool
  default     = true
}

variable "dns_zone_name" {
  description = "Existing Azure DNS zone name. Also used directly as the OCP cluster's base_domain, so it must be a real domain you control — not optional in this design."
  type        = string
}

variable "dns_zone_resource_group_name" {
  description = "Resource group containing dns_zone_name."
  type        = string
}

variable "tags" {
  description = "Common Azure resource tags."
  type        = map(string)
  default     = {}
}

# ── k8s-bootstrap (apply 2) ────────────────────────────────────────────────────

variable "langsmith_namespace" {
  description = "Namespace for LangSmith application workloads."
  type        = string
  default     = "langsmith"
}

variable "tls_certificate_source" {
  description = "'letsencrypt' installs cert-manager (ClusterIssuer applied post-apply via helm/scripts/apply-cluster-issuer.sh). 'none' skips it."
  type        = string
  default     = "letsencrypt"
}

# ── LangSmith Helm deploy (manual step, outside apply 1-3) ────────────────────
# All four are supplied via secrets.auto.tfvars (gitignored), same convention as
# ssh_private_key/pull_secret. Deliberately plain variables, not random_password
# resources — a value here stays fixed by being explicit in secrets.auto.tfvars,
# rather than merely "stable until state is lost", which random_password would be.
# Written by local_sensitive_file.langsmith_license_values (see main.tf) to
# helm/values/langsmith-secrets.auto.yaml — a gitignored overlay layered on top of
# helm/values/values-v14.yaml by deploy.sh, so none of these ever land in the
# checked-in values file.

variable "langsmith_license_key" {
  description = "LangSmith license key."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_api_key_salt" {
  description = "Salt used to generate LangSmith's API keys (config.apiKeySalt). Pick any fixed random string — changing it later invalidates existing API keys."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_jwt_secret" {
  description = "Signing secret for LangSmith's basic-auth JWTs (config.basicAuth.jwtSecret). Changing it later invalidates existing sessions."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_admin_password" {
  description = "Initial org admin password (config.basicAuth.initialOrgAdminPassword). Chart requires at least one symbol from: !#$%()+,-./:?@[\\]^_{~}"
  type        = string
  sensitive   = true
  default     = ""
}

# Required starting chart 0.15.x, since insights.enabled/polly.enabled default to
# true (top-level blocks — config.insights/config.polly were removed in 0.15.1).
# Fernet keys: generate with
# python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())"
variable "langsmith_insights_encryption_key" {
  description = "Fernet encryption key for the standalone Insights (Clio) component (insights.encryptionKey). Required whenever insights.enabled is true."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_polly_encryption_key" {
  description = "Fernet encryption key for the standalone Polly component (polly.encryptionKey). Required whenever polly.enabled is true."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_fleet_encryption_key" {
  description = "Fernet encryption key for the standalone Fleet component (fleet.encryptionKey, formerly Agent Builder). Required whenever fleet.enabled is true."
  type        = string
  sensitive   = true
  default     = ""
}

# Required starting chart 0.18.x whenever engine.enabled is true. Chart default
# requires sandboxes.enabled too, unless engine.skipSandboxValidation is set —
# see values-v18.yaml's engine.skipSandboxValidation comment for why that's used
# here (Sandboxes' own nested-virt feasibility is a separate, unresolved question).
variable "langsmith_engine_encryption_key" {
  description = "Fernet key for payloads smith-go passes to Engine (engine.encryptionKey). Must match smith-go's ISSUES_AGENT_ENCRYPTION_KEY. Required whenever engine.enabled is true."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_engine_usage_signing_secret" {
  description = "Dedicated HS256 secret for Engine usage reports sent to smith-go (engine.usageSigningSecret). Use at least 32 random characters, e.g. openssl rand -base64 32. Required whenever engine.enabled is true."
  type        = string
  sensitive   = true
  default     = ""
}

# Required whenever sandboxes.enabled is true, even in the external/staged mode
# (sandboxes.external.enabled) used here — see values-v18.yaml's sandboxes block.
variable "langsmith_sandboxes_callback_signing_jwk" {
  description = "Private JWK (JSON string) for signing sandbox callbacks (sandboxes.callbackSigningJwk). Needs config.hostname set for the issuer, or signing fails closed. The chart stores this opaquely and does not validate key type/algorithm — generate any valid JWK (e.g. via `step crypto jwk create` or a short Python snippet using `jwcrypto`) rather than a plain random string."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_sandboxes_service_auth_secret" {
  description = "Secret signing calls between the control plane and sandbox hosts (sandboxes.serviceAuth.secret). Required with external.enabled as a new random value, distinct from config.apiKeySalt. Generate e.g. with openssl rand -base64 32."
  type        = string
  sensitive   = true
  default     = ""
}

# Required starting chart 0.16.0 for the LLM Auth Proxy's Step 1
# (config.signingJwks / config.llmAuthProxyIssuer map to the
# LANGSMITH_SIGNING_JWKS / LLM_AUTH_PROXY_ISSUER env vars the chart itself now
# emits on platformBackend — see docs.langchain.com/langsmith/
# llm-auth-proxy-self-hosted#set-up-the-llm-auth-proxy). Generate with:
# step crypto jwk create public.jwk private.jwk --kty OKP --crv Ed25519 --use sig --kid <kid> --no-password --insecure
# then wrap private.jwk in a {"keys": [...]} JWKS envelope for this variable.
variable "langsmith_signing_jwks" {
  description = "Private Ed25519 JWKS (JSON, {\"keys\": [...]}) signing LLM Auth Proxy tokens on platformBackend (config.signingJwks). Required whenever the LLM Auth Proxy is in use."
  type        = string
  sensitive   = true
  default     = ""
}

variable "langsmith_llm_auth_proxy_issuer" {
  description = "Issuer (iss claim) for tokens minted by the LLM Auth Proxy (config.llmAuthProxyIssuer). Must match the jwtIssuer configured in the langsmith-auth-proxy chart."
  type        = string
  default     = ""
}

