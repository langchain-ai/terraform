terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.0"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
      # Pinned exactly to 2.38.0 (not a downgrade — reverted an earlier attempt to
      # pin below 2.38.0; that broke instead, because by the time the bug below was
      # found, most of this run's state (namespaces, local_path_provisioner
      # deployment, etc.) had already been written under 2.38.0's newer resource
      # schema, and reading THAT back with an older provider fails outright
      # ("managed by newer provider version"). So downgrading is not viable
      # mid-run; 2.38.0 is a hard requirement now. Its "resource identity" feature
      # threw "Unexpected Identity Change" specifically for
      # kubernetes_stateful_set_v1.postgres, whose state entry predates identity
      # support — fixed per-resource via `terraform state rm` + `terraform import`
      # (see SESSION_LOG.md), not by changing this constraint. Pinned exactly
      # (not `~> 2.38.0`) so a future patch release doesn't reintroduce a variant
      # of the same surprise mid-run.
      version = "2.38.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "azurerm" {
  features {}
}

# Default (root-level) kubernetes/helm providers — used only by the modules below
# that don't declare their own (scc/secrets/dns). k8s_bootstrap and every apply-3
# datastore module configure their own provider directly from
# module.k8s_cluster.kubeconfig_path instead of this one, since on a first-ever
# apply this kubeconfig_path variable/file won't exist yet — see the apply-sequence
# notes below and in QUICK_REFERENCE.md.
provider "kubernetes" {
  config_path    = local.kubeconfig_path
  config_context = local.kube_context
}

provider "helm" {
  kubernetes {
    config_path    = local.kubeconfig_path
    config_context = local.kube_context
  }
}

# ── Apply 1: host + cluster ────────────────────────────────────────────────────
# `terraform apply -target=module.azure_host -target=module.k8s_cluster`
# Provisions the Azure VM and drives the nested-virt SNO install over SSH.
# When this finishes, module.k8s_cluster.kubeconfig_path exists on disk.

module "azure_host" {
  source = "./azure-host"

  resource_group_name          = "${var.project}-rg"
  location                     = var.location
  project                      = var.project
  admin_username               = var.admin_username
  ssh_public_key               = var.ssh_public_key
  admin_source_cidrs           = var.admin_source_cidrs
  app_source_cidrs             = var.app_source_cidrs
  vm_size                      = var.vm_size
  data_disk_size_gb            = var.data_disk_size_gb
  enable_dns_record            = var.enable_dns_record
  dns_zone_name                = var.dns_zone_name
  dns_zone_resource_group_name = var.dns_zone_resource_group_name
  dns_record_name              = var.project
  tags                         = var.tags
}

module "k8s_cluster" {
  source = "./modules/k8s-cluster"

  host_public_ip  = module.azure_host.public_ip_address
  admin_username  = var.admin_username
  ssh_private_key = var.ssh_private_key
  pull_secret     = var.pull_secret
  cluster_name    = var.project
  base_domain     = var.dns_zone_name

  # Explicit, not just the implicit dependency via host_public_ip above: that output
  # is available as soon as the public IP resource exists, well before the NSG rules
  # that actually let SSH through — learned this the hard way (see azure-host/main.tf's
  # NSG comment) when the bootstrap tried to connect before the network was ready.
  depends_on = [module.azure_host]
}

# ── Apply 2: everything downstream of a running cluster ────────────────────────
# `terraform apply` (full, no -target) once module.k8s_cluster's kubeconfig file
# exists. Provider configuration is resolved before any resource runs, so a
# provider reading a file this same apply is still producing can't work — this
# is a hard boundary from SNO not being a native Terraform-managed resource the
# way AKS is, not a shortcut taken here. See ARCHITECTURE.md.

module "k8s_bootstrap" {
  source = "./modules/k8s-bootstrap"

  kubeconfig_path        = module.k8s_cluster.kubeconfig_path
  langsmith_namespace    = var.langsmith_namespace
  tls_certificate_source = var.tls_certificate_source

  # Module default (8/16Gi requests, 16/32Gi limits) assumed Postgres/Redis/
  # ClickHouse would run externally (their own namespaces, own datastore_quota —
  # see modules/postgres etc.), with only the LangSmith app tier sharing this
  # quota. That's not what's actually running: chart 0.14's "all bundled services"
  # install puts its OWN Postgres/Redis/ClickHouse StatefulSets inside the
  # langsmith namespace too, on top of the app tier. Confirmed live 2026-09-24:
  # the default limits.memory=32Gi was already fully consumed by just the app-tier
  # pods before the bundled Postgres StatefulSet could even get a pod admitted
  # ("exceeded quota: langsmith-quota ... limited: limits.memory=32Gi"). First
  # bump (limits_cpu=24) still wasn't enough once Redis/ClickHouse joined Postgres
  # in the same quota — needed 23 (app tier + postgres) + 4 (redis) + 8
  # (clickhouse) = ~35 just for limits.cpu. limits.cpu is safe to overcommit
  # (compressible resource, throttles rather than OOMs), so raised well past that
  # rather than precision-tuning; limits.memory's real total (~72Gi) already fit
  # comfortably under the prior 96Gi. Node's actual allocatable is ~27.5 vCPU/
  # ~109GiB (the D32s_v3 resize) — real requests (not limits) stay well under that.
  langsmith_quota = {
    requests_cpu    = "24"
    requests_memory = "80Gi"
    limits_cpu      = "64"
    limits_memory   = "160Gi"
    pods            = "80"
  }

  # Adds a dedicated namespace for SmithDB's metastore Postgres (SmithDB POC,
  # 2026-09-29) on top of the module's own default three — gets the same
  # default-deny + allow-from-langsmith-and-self NetworkPolicy and
  # ResourceQuota/LimitRange treatment as postgres/redis/minio, for free, via
  # the module's existing for_each. `clickhouse` removed 2026-12-10 (ClickHouse
  # permanently off in favor of SmithDB — see ARCHITECTURE.md §4/§5c).
  datastore_namespaces = ["postgres", "redis", "minio", "smithdb-metastore"]
}

module "scc" {
  source = "./modules/scc"
}

module "secrets" {
  source = "./modules/secrets"

  namespace = module.k8s_bootstrap.langsmith_namespace
}

module "dns" {
  source = "./modules/dns"

  namespace = module.k8s_bootstrap.langsmith_namespace
  hostname  = var.hostname
}

# ── Apply 3: datastores — Tier 1 DECISION (2026-12-09), now permanent ───────────
# The Tier 1 vs Tier 2/3 question ARCHITECTURE.md §4 used to flag as "real,
# currently-unresolved" is resolved: Tier 1. The chart (values-v18.yaml) manages and
# owns its own Postgres/Redis/RustFS inside the `langsmith` namespace (ClickHouse
# itself later disabled outright in favor of SmithDB — see values-v18.yaml and
# ARCHITECTURE.md §5b/§5c), with `config.blobStorage` left unset — nothing extra to
# wire here. The standalone Postgres/Postgres(smithdb-metastore)/Redis/ClickHouse/
# MinIO modules that Tier 2/3 would have used were torn down
# (`terraform destroy -target=module.postgres -target=module.postgres_smithdb_metastore
# -target=module.redis -target=module.clickhouse -target=module.minio
# -target=kubernetes_secret_v1.smithdb_config`) and their module directories
# (`infra/modules/{postgres,redis,minio,clickhouse}`) deleted outright on
# 2026-12-10 — this is now a confirmed permanent decision, not a maybe; see
# SESSION_LOG.md for the full narrative and E2E_WALKTHROUGH.md/DEPLOY_GUIDE.md
# (historical references to this decision's documentation trail; DEPLOY_GUIDE.md
# itself was retired and merged into E2E_WALKTHROUGH.md 2026-12-10) for what these
# modules used to do. SmithDB's metastore instead lives in the
# chart-bundled Postgres (carved out as a separate database/role there, not a
# dedicated module) — see values-v18.yaml's smithdb.config block. k8s_bootstrap's
# remaining namespaces (postgres/redis/minio/smithdb-metastore) and SCC bindings
# from Apply 2 are deliberately left in place (cost nothing idle; removing them
# would just mean reinstalling if a future Tier 2/3 test is ever explicitly
# requested). The `clickhouse` namespace and its Altinity operator Helm release
# were the one exception — removed outright 2026-12-10, not left idle, since
# ClickHouse itself is a permanent "never coming back" decision (unlike
# postgres/redis/minio, which are a live, deliberate option for a future Tier 2/3
# test). See this module's `main.tf`/`variables.tf` header comments and
# SESSION_LOG.md for the removal record.

# ── LangSmith Helm chart's OWN bundled Postgres/Redis — privileged SCC
# Same local-path-provisioner/SELinux root cause as the standalone datastore
# modules (see postgres/main.tf's comment), just recurring on the chart's own
# StatefulSets in "all bundled services" mode. Setting podSecurityContext.runAsUser
# / securityContext.privileged in the chart's own values (values-v14.yaml) only
# works if the pod's service account is actually ALLOWED to use the privileged
# SCC — these bindings are that grant, for the chart's own per-component service
# accounts (named "<release-name>-<component>", so "langsmith-postgres" and
# "langsmith-redis" for the "langsmith" release).
#
# A third binding for "langsmith-clickhouse" existed here too — removed
# 2026-12-10 along with every other ClickHouse reference in this module.
# clickhouse.enabled stays false permanently (SmithDB replaced it — see
# ARCHITECTURE.md §4/§5c), so the chart never creates that ServiceAccount in
# the first place; the binding was dead weight pointing at a SA that will
# never exist. See SESSION_LOG.md for the dated removal record.
resource "kubernetes_cluster_role_binding" "langsmith_bundled_postgres_privileged" {
  metadata {
    name = "langsmith-bundled-postgres-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "langsmith-postgres"
    namespace = var.langsmith_namespace
  }
}

# Redis initially looked fine without this (its startup doesn't chmod/chown its
# data dir the way postgres/clickhouse's entrypoints do), but hit the identical
# root cause once it actually tried to background-save to disk. See
# values-v14.yaml's comment for the exact error.
resource "kubernetes_cluster_role_binding" "langsmith_bundled_redis_privileged" {
  metadata {
    name = "langsmith-bundled-redis-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "langsmith-redis"
    namespace = var.langsmith_namespace
  }
}

# RustFS (2026-12-09, chart 0.18's own bundled blob storage, Tier 1 clean-install
# decision — see ARCHITECTURE.md §4). Same root cause as postgres/clickhouse/redis
# above, confirmed live: "langsmith-rustfs-0 is forbidden: unable to validate
# against any security context constraint" — the chart's own default
# podSecurityContext (runAsUser 10001/runAsNonRoot true, see values.yaml's own
# comment about OpenShift) isn't enough by itself; local-path-provisioner's PV
# directories are root-owned regardless of the container's declared UID, same
# as every other in-cluster datastore on this node. values-v18.yaml overrides
# rustfs.statefulSet.podSecurityContext/securityContext to root+privileged,
# matching postgres/clickhouse/redis; this binding is the grant that makes that
# override admissible.
resource "kubernetes_cluster_role_binding" "langsmith_bundled_rustfs_privileged" {
  metadata {
    name = "langsmith-bundled-rustfs-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "langsmith-rustfs"
    namespace = var.langsmith_namespace
  }
}

# Sandboxes POC (2026-12-10): sandbox-host's container securityContext is
# chart-hardcoded `privileged: true` (templates/sandboxes/sandbox-host-deployment.yaml;
# the chart's own values.yaml comment: "Must stay privileged ... the host needs
# netns, iptables and mount propagation, and unpacks the guest tools image"),
# needed regardless of this node's local-path-provisioner quirk, because
# sandbox-host also needs real hardware /dev/kvm to run Firecracker microVMs
# (confirmed present on all 3 guest nodes via `oc debug node` -- see
# ARCHITECTURE.md's Sandboxes/nested-virt section). Same SCC grant pattern as
# every other privileged workload in this cluster; the JuiceFS formatter Job
# runs as this same ServiceAccount (langsmith.sandboxes.sandboxHostServiceAccountName
# helper default: "<fullname>-sandbox-host").
resource "kubernetes_cluster_role_binding" "langsmith_bundled_sandbox_host_privileged" {
  metadata {
    name = "langsmith-bundled-sandbox-host-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "langsmith-sandbox-host"
    namespace = var.langsmith_namespace
  }
}

# SmithDB POC (2026-09-29): all SmithDB workloads share one ServiceAccount
# (smithdb.serviceAccount, chart default "langsmith-smithdb") — only the
# taskdb Postgres (historical-backfill sub-feature) actually needs privileged
# SCC, since it's the only SmithDB component writing to a local-path PVC
# (query/ingestion/compaction-worker use emptyDir for cache, which doesn't hit
# the cross-namespace local-path-provisioner SELinux mismatch).
#
# Real, confirmed chart-template bug, not a config mistake on our end: every
# other SmithDB sub-resource's pod (confirmed live: the `query` Deployment)
# actually runs as `langsmith-smithdb`, but `smithdb.migration.taskdb.postgres`'s
# own StatefulSet template never references `.Values.smithdb.serviceAccount`
# at all — its pod's `serviceAccountName` renders empty and it silently falls
# back to the namespace's `default` ServiceAccount instead. First bound
# `langsmith-smithdb` here (matching every other component) and the pod still
# got rejected identically at admission — confirmed via
# `kubectl get statefulset ... -o json` that `spec.template.spec.serviceAccountName`
# is genuinely unset, not `langsmith-smithdb`. Binding `default` instead, since
# that's what this one specific StatefulSet actually runs as.
resource "kubernetes_cluster_role_binding" "langsmith_smithdb_privileged" {
  metadata {
    name = "langsmith-smithdb-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "default"
    namespace = var.langsmith_namespace
  }
}

# SmithDB unified topology (enabled 2026-12-10, see ARCHITECTURE.md §5b/§5c):
# a SEPARATE, newly-confirmed gap from the taskdb-postgres one above — the
# `langsmith-smithdb` Deployment itself (confirmed live via
# `kubectl get deploy langsmith-smithdb -o jsonpath='{.spec.template.spec.serviceAccountName}'`
# -> "langsmith-smithdb", so this one IS using its own SA, unlike taskdb
# postgres) was rejected at admission with "unable to validate against any
# security context constraint ... restricted-v2: .spec.securityContext.fsGroup:
# Invalid value: []int64{1001}: 1001 is not an allowed group" — the chart's
# own `smithdb.unified.deployment.podSecurityContext.fsGroup: 1001` default
# isn't in this namespace's allocated UID/GID range, and no other bound SCC
# accepts an explicit out-of-range fsGroup. Same fix as every other
# chart-bundled component this module runs (postgres/clickhouse/redis/rustfs/
# sandbox-host): bind its ServiceAccount to the privileged SCC.
resource "kubernetes_cluster_role_binding" "langsmith_smithdb_deployment_privileged" {
  metadata {
    name = "langsmith-smithdb-deployment-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "langsmith-smithdb"
    namespace = var.langsmith_namespace
  }
}


# each brings its own postgres+redis pair, hitting the identical root cause the
# first time they were enabled (v14->v15 hop, 2026-09-24). Service account names
# confirmed live: "langsmith-standalone-<component>-<store>".
resource "kubernetes_cluster_role_binding" "langsmith_standalone_agent_stores_privileged" {
  for_each = toset([
    "langsmith-standalone-insights-postgres",
    "langsmith-standalone-insights-redis",
    "langsmith-standalone-polly-postgres",
    "langsmith-standalone-polly-redis",
    "langsmith-standalone-fleet-postgres",
    "langsmith-standalone-fleet-redis",
  ])

  metadata {
    name = "${each.key}-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = each.key
    namespace = var.langsmith_namespace
  }
}

# ── LangSmith Helm deploy secret overlay ───────────────────────────────────────
# Not part of any numbered apply — the LangSmith install itself is a manual Helm
# step (see E2E_WALKTHROUGH.md/LANGSMITH_INSTALL.md — not literally
# `helm/scripts/deploy.sh`, which predates this file and isn't the command actually
# used). Gets every secret-backed
# field the chart itself exposes under config.*/config.basicAuth.* (same field
# names/paths as the chart's own values.yaml, all sourced from plain variables in
# secrets.auto.tfvars — see variables.tf for why these aren't random_password
# resources) into one gitignored overlay file, layered on top of the checked-in
# helm/values/values-v14.yaml by deploy.sh — so values-v14.yaml stays safe to
# commit with no real secrets in it.

resource "local_sensitive_file" "langsmith_license_values" {
  content = yamlencode({
    config = {
      langsmithLicenseKey = var.langsmith_license_key
      apiKeySalt          = var.langsmith_api_key_salt
      basicAuth = {
        jwtSecret               = var.langsmith_jwt_secret
        initialOrgAdminPassword = var.langsmith_admin_password
      }
      # LLM Auth Proxy Step 1 — native as of chart 0.16.0 (config.signingJwks /
      # config.llmAuthProxyIssuer map directly to the LANGSMITH_SIGNING_JWKS /
      # LLM_AUTH_PROXY_ISSUER env vars the chart itself now emits on
      # platformBackend; the v15-era extraEnv + manually-created k8s Secret
      # workaround is obsolete on 0.16+ and actually breaks rendering
      # ("Duplicate keys detected: [LANGSMITH_SIGNING_JWKS]") if both are set.
      # Harmless top-level keys on chart 0.15.x (simply ignored, same
      # reasoning as insights/polly/fleet below).
      signingJwks        = var.langsmith_signing_jwks
      llmAuthProxyIssuer = var.langsmith_llm_auth_proxy_issuer
    }
    # Top-level as of chart 0.15.x (config.insights/config.polly were removed in
    # 0.15.1) — harmless on chart 0.14.x too, since an unknown top-level key in a
    # values file that a chart doesn't reference is simply ignored, not an error.
    insights = {
      encryptionKey = var.langsmith_insights_encryption_key
    }
    polly = {
      encryptionKey = var.langsmith_polly_encryption_key
    }
    fleet = {
      encryptionKey = var.langsmith_fleet_encryption_key
    }
    # Engine/Sandboxes secrets — enabled flags/skipSandboxValidation/external.enabled
    # live in values-v18.yaml (not secret, safe to commit); only the actual secret
    # values go here, same pattern as everything else in this file.
    engine = {
      encryptionKey      = var.langsmith_engine_encryption_key
      usageSigningSecret = var.langsmith_engine_usage_signing_secret
    }
    sandboxes = {
      callbackSigningJwk = var.langsmith_sandboxes_callback_signing_jwk
      serviceAuth = {
        secret = var.langsmith_sandboxes_service_auth_secret
      }
    }
  })
  filename        = "${path.module}/../helm/values/langsmith-secrets.auto.yaml"
  file_permission = "0600"
}
