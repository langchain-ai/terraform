# Providers configured directly from the kubeconfig this module is handed —
# same self-contained-module pattern as azure/infra/modules/k8s-bootstrap (which
# configures from AKS's live kube_config attributes instead, since AKS has no
# kubeconfig file to hand around).
provider "kubernetes" {
  config_path    = var.kubeconfig_path
  config_context = var.kube_context != "" ? var.kube_context : null
}

provider "helm" {
  kubernetes {
    config_path    = var.kubeconfig_path
    config_context = var.kube_context != "" ? var.kube_context : null
  }
}

locals {
  all_namespaces = concat(var.datastore_namespaces, [var.langsmith_namespace])
}

# ── Namespaces ────────────────────────────────────────────────────────────────

resource "kubernetes_namespace_v1" "datastore" {
  for_each = toset(var.datastore_namespaces)

  metadata {
    name   = each.value
    labels = { app = "langsmith", tier = "datastore" }
  }

  # OpenShift injects openshift.io/sa.scc.* annotations (UID range assignment)
  # onto every namespace right after creation. Without this, every subsequent
  # plan shows a spurious diff wanting to remove them, and applying that diff
  # just makes OpenShift regenerate them again — pure churn, not real drift.
  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "kubernetes_namespace_v1" "langsmith" {
  metadata {
    name   = var.langsmith_namespace
    labels = { app = "langsmith", tier = "application" }
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

# ── Resource Quota + Limit Range ──────────────────────────────────────────────
# Same pairing azure/k8s-bootstrap uses: LimitRange supplies defaults so pods that
# ship without resource stanzas (several bundled datastore charts do) still satisfy
# the namespace's ResourceQuota instead of failing to schedule.

resource "kubernetes_resource_quota_v1" "datastore" {
  for_each = kubernetes_namespace_v1.datastore

  metadata {
    name      = "${each.key}-quota"
    namespace = each.value.metadata[0].name
  }

  spec {
    hard = {
      "requests.cpu"    = var.datastore_quota.requests_cpu
      "requests.memory" = var.datastore_quota.requests_memory
      "limits.cpu"      = var.datastore_quota.limits_cpu
      "limits.memory"   = var.datastore_quota.limits_memory
      pods              = var.datastore_quota.pods
    }
  }
}

resource "kubernetes_limit_range_v1" "datastore" {
  for_each = kubernetes_namespace_v1.datastore

  metadata {
    name      = "${each.key}-defaults"
    namespace = each.value.metadata[0].name
  }

  spec {
    limit {
      type            = "Container"
      default         = { cpu = "500m", memory = "512Mi" }
      default_request = { cpu = "100m", memory = "256Mi" }
    }
  }
}

resource "kubernetes_resource_quota_v1" "langsmith" {
  metadata {
    name      = "langsmith-quota"
    namespace = kubernetes_namespace_v1.langsmith.metadata[0].name
  }

  spec {
    hard = {
      "requests.cpu"    = var.langsmith_quota.requests_cpu
      "requests.memory" = var.langsmith_quota.requests_memory
      "limits.cpu"      = var.langsmith_quota.limits_cpu
      "limits.memory"   = var.langsmith_quota.limits_memory
      pods              = var.langsmith_quota.pods
    }
  }
}

resource "kubernetes_limit_range_v1" "langsmith" {
  metadata {
    name      = "langsmith-defaults"
    namespace = kubernetes_namespace_v1.langsmith.metadata[0].name
  }

  spec {
    limit {
      type            = "Container"
      default         = { cpu = "1", memory = "1Gi" }
      default_request = { cpu = "100m", memory = "256Mi" }
    }
  }
}

# ── Network Policy ────────────────────────────────────────────────────────────
# Default-deny per datastore namespace, opened only to the langsmith namespace
# (the sole consumer) and intra-namespace traffic (operator <-> replicas, e.g.
# ClickHouse Keeper <-> CHI pods). Same shape as azure's default-deny + allow-from-ingress
# pair, generalized from "one app namespace" to "N datastore namespaces + one app namespace".

resource "kubernetes_network_policy_v1" "datastore_default_deny" {
  for_each = kubernetes_namespace_v1.datastore

  metadata {
    name      = "default-deny-ingress"
    namespace = each.value.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]
  }
}

resource "kubernetes_network_policy_v1" "datastore_allow_from_langsmith" {
  for_each = kubernetes_namespace_v1.datastore

  metadata {
    name      = "allow-from-langsmith-and-self"
    namespace = each.value.metadata[0].name
  }

  spec {
    pod_selector {}

    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = kubernetes_namespace_v1.langsmith.metadata[0].name }
        }
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = each.value.metadata[0].name }
        }
      }
    }

    policy_types = ["Ingress"]
  }
}

# ── Local-path storage provisioner ────────────────────────────────────────────
# Real, previously-undiscovered gap: this bare SNO cluster has NO storage
# provisioner at all — every PVC (postgres/minio/clickhouse) just sat forever in
# "FailedScheduling: pod has unbound immediate PersistentVolumeClaims" with no
# default StorageClass to satisfy them. Node resources themselves were fine
# (11.5 vCPU / 48Gi allocatable, mostly free) — this is a missing-storage-class
# problem, not a capacity one. Rancher's local-path-provisioner is the standard
# fit for a single-node test cluster: dynamically creates a hostPath-backed PV
# under a directory on the node itself, no extra block device needed (unlike
# OpenShift's own LVM Storage operator, which needs a raw block device we don't
# have inside the guest). Written as plain Terraform resources, not a Helm chart
# or kubectl-applied manifest, matching how postgres/redis/minio are already done
# (same reasoning: avoid another chart-availability chase after today's
# Bitnami/MinIO lessons) — consistent with "everything via terraform" throughout
# this build.

resource "kubernetes_namespace_v1" "local_path_storage" {
  metadata {
    name = "local-path-storage"
  }

  lifecycle {
    ignore_changes = [metadata[0].annotations]
  }
}

resource "kubernetes_service_account_v1" "local_path_provisioner" {
  metadata {
    name      = "local-path-provisioner-service-account"
    namespace = kubernetes_namespace_v1.local_path_storage.metadata[0].name
  }
}

# hostPath volumes need real host access — OpenShift's default restricted-v2 SCC
# disallows hostPath entirely. Granting the built-in "privileged" SCC to this one
# service account (not cluster-wide) is the standard, documented pattern for
# running local-path-provisioner on OpenShift.
resource "kubernetes_cluster_role_binding" "local_path_provisioner_scc" {
  metadata {
    name = "local-path-provisioner-privileged-scc"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "system:openshift:scc:privileged"
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.local_path_provisioner.metadata[0].name
    namespace = kubernetes_namespace_v1.local_path_storage.metadata[0].name
  }
}

resource "kubernetes_cluster_role_v1" "local_path_provisioner" {
  metadata {
    name = "local-path-provisioner-role"
  }

  rule {
    api_groups = [""]
    resources  = ["nodes", "persistentvolumeclaims", "configmaps", "pods", "pods/log"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["endpoints", "persistentvolumes", "events"]
    verbs      = ["*"]
  }
  rule {
    api_groups = ["storage.k8s.io"]
    resources  = ["storageclasses"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["create", "delete"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "local_path_provisioner" {
  metadata {
    name = "local-path-provisioner-bind"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.local_path_provisioner.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.local_path_provisioner.metadata[0].name
    namespace = kubernetes_namespace_v1.local_path_storage.metadata[0].name
  }
}

resource "kubernetes_config_map_v1" "local_path_config" {
  metadata {
    name      = "local-path-config"
    namespace = kubernetes_namespace_v1.local_path_storage.metadata[0].name
  }

  data = {
    "config.json" = jsonencode({
      nodePathMap = [{
        node  = "DEFAULT_PATH_FOR_NON_LISTED_NODES"
        paths = ["/opt/local-path-provisioner"]
      }]
    })
    "setup"    = <<-EOT
      #!/bin/sh
      set -eu
      mkdir -m 0777 -p "$VOL_DIR"
    EOT
    "teardown" = <<-EOT
      #!/bin/sh
      set -eu
      rm -rf "$VOL_DIR"
    EOT
    # serviceAccountName matters: without it, helper pods run under the namespace's
    # default SA (not the privileged one granted above) and fail with "mkdir:
    # Permission denied" against the hostPath — confirmed directly via the failed
    # helper pod's own logs. Access to the privileged SCC alone wasn't enough, though:
    # the SA being ALLOWED to use it doesn't mean OpenShift's SCC admission actually
    # picks it — since this pod spec didn't request anything special, it kept
    # matching to a restrictive SCC that assigns a random non-root UID, which then
    # can't write to the root-owned host directory. Explicitly requesting runAsUser 0
    # forces admission to pick the privileged SCC (only one that allows it).
    #
    # runAsUser 0 alone still isn't sufficient on RHCOS: SCC admission is a DAC/policy
    # concept, separate from SELinux. Without the container itself requesting
    # `privileged: true`, it doesn't get an unconfined SELinux context (spc_t), so
    # mkdir against the hostPath hits an SELinux AVC denial that surfaces identically
    # to a generic "Permission denied" — confirmed via stuck helper pods retrying
    # indefinitely against all datastore PVCs.
    "helperPod.yaml" = yamlencode({
      apiVersion = "v1"
      kind       = "Pod"
      metadata   = { name = "helper-pod" }
      spec = {
        serviceAccountName = kubernetes_service_account_v1.local_path_provisioner.metadata[0].name
        securityContext    = { runAsUser = 0, runAsGroup = 0 }
        containers = [{
          name            = "helper-pod"
          image           = "busybox"
          securityContext = { privileged = true }
        }]
      }
    })
  }
}

resource "kubernetes_deployment_v1" "local_path_provisioner" {
  metadata {
    name      = "local-path-provisioner"
    namespace = kubernetes_namespace_v1.local_path_storage.metadata[0].name
  }

  spec {
    replicas = 1

    selector {
      match_labels = { app = "local-path-provisioner" }
    }

    template {
      metadata {
        labels = { app = "local-path-provisioner" }
      }

      spec {
        service_account_name = kubernetes_service_account_v1.local_path_provisioner.metadata[0].name

        container {
          name    = "local-path-provisioner"
          image   = "rancher/local-path-provisioner:v0.0.30"
          command = ["local-path-provisioner", "--debug", "start", "--config", "/etc/config/config.json"]

          volume_mount {
            name       = "config-volume"
            mount_path = "/etc/config/"
          }

          env {
            name = "POD_NAMESPACE"
            value_from {
              field_ref {
                field_path = "metadata.namespace"
              }
            }
          }
        }

        volume {
          name = "config-volume"
          config_map {
            name = kubernetes_config_map_v1.local_path_config.metadata[0].name
          }
        }
      }
    }
  }

  depends_on = [kubernetes_cluster_role_binding.local_path_provisioner_scc]
}

resource "kubernetes_storage_class_v1" "local_path" {
  metadata {
    name = "local-path"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }

  storage_provisioner = "rancher.io/local-path"
  volume_binding_mode = "WaitForFirstConsumer"
  reclaim_policy      = "Delete"
}

# ── Altinity ClickHouse Operator — REMOVED 2026-12-10 ─────────────────────────
# ClickHouse itself has been permanently off since 2026-12-09 (SmithDB replaced
# it — see ARCHITECTURE.md §4/§5c), and this operator install sat idle the
# whole time: confirmed via `oc get all -n clickhouse` showing nothing but the
# operator pod itself, no ClickHouseInstallation/Keeper CRs ever created. The
# `helm_release.clickhouse_operator` resource and `altinity_operator_version`
# variable were removed outright, the live Helm release uninstalled from the
# cluster, and the `clickhouse` namespace itself torn down (removed from
# `datastore_namespaces` in variables.tf — see SESSION_LOG.md for the dated
# removal record). This is a permanent decision, not a maybe — don't re-add a
# ClickHouse operator/namespace here if a Tier 2/3 test is ever revisited
# without first confirming SmithDB is no longer the chosen path.

# ── cert-manager ──────────────────────────────────────────────────────────────
# ClusterIssuer (HTTP-01, since app_source_cidrs already opens 80/443 on the
# azure-host NSG) is intentionally NOT created here — same reason azure's
# k8s-bootstrap defers its ClusterIssuer to a script: kubernetes_manifest needs
# cert-manager's CRDs to exist at *plan* time, which they can't on a fresh apply.
# Applied post-apply by helm/scripts/apply-cluster-issuer.sh instead.

resource "helm_release" "cert_manager" {
  count            = var.tls_certificate_source == "letsencrypt" ? 1 : 0
  name             = "cert-manager"
  namespace        = "cert-manager"
  create_namespace = true
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = var.cert_manager_version
  wait             = true
  wait_for_jobs    = true

  set {
    name  = "installCRDs"
    value = "true"
  }
  set {
    name  = "resources.requests.cpu"
    value = "100m"
  }
  set {
    name  = "resources.requests.memory"
    value = "128Mi"
  }
}
