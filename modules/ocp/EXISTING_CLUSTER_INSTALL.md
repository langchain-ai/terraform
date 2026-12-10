---
title: "Installing Onto an Existing OCP Cluster"
description: "What to skip, what to keep, and what needs manual care when you already have an OpenShift cluster and just want LangSmith on it — not the full simulated-baremetal build."
provider: "ocp"
type: "guide"
---

# Installing Onto an Existing OCP Cluster

This module's default path (`E2E_WALKTHROUGH.md`) provisions an entire 3-node compact
OCP cluster from scratch on a nested-virt Azure VM. **Most of that is irrelevant if you
already have a reachable OpenShift cluster** — this guide is the scoping for that case:
what to skip outright, what to run as-is, and what needs manual attention because this
module was never built to be reused this way.

**Status: scoped, not yet live-tested end-to-end against a real external cluster.**
The module's own cluster (built by this module's own Apply 1) was re-verified to
confirm Apply 2 onward doesn't actually depend on Apply 1 having just run (see
"What's actually been verified" at the bottom) — but a genuinely independent,
differently-provisioned OCP cluster (different StorageClass, different ingress, a real
enterprise customer's own cluster) has not been tried. Treat this as a confident
scoping based on reading the actual module code, not a confirmed runbook.

---

## Skip entirely

- **`module.azure_host`** (`infra/modules/azure-host`) — Azure resource group, VNet,
  NSG, public IP, data disk, DNS A records for the simulated-baremetal VM. None of this
  applies to a real cluster you didn't build with this module.
- **`module.k8s_cluster`** (`infra/modules/k8s-cluster`) — the SSH-driven
  agent-based-installer bootstrap, floating VIPs, kubeconfig/kubeadmin scp. Your
  cluster already exists; this is how *this module's* cluster gets created.
- **`module.dns`** (`infra/modules/dns`) — Azure DNS A records for `api`/`api-int`/
  `*.apps`. Skip if your cluster already has working DNS/ingress. Only relevant if
  you're *also* reusing this module's Azure DNS zone, which would be unusual.

## Run, with one real caveat

- **`module.k8s_bootstrap`** (`infra/modules/k8s-bootstrap`) — namespaces,
  `ResourceQuota`/`LimitRange`, default-deny `NetworkPolicy`, and cert-manager. Run
  these as-is.

  **The Altinity ClickHouse operator has been removed from this module entirely**
  (removed 2026-12-10 — confirmed dead weight even on this module's own cluster: idle
  operator, no `ClickHouseInstallation`/Keeper CR ever created, since the permanent
  decision here is SmithDB, not ClickHouse; see `ARCHITECTURE.md` §4/§5b). Nothing in
  `module.k8s_bootstrap` installs it any more, so there's nothing to skip here for
  ClickHouse specifically — just run the module as-is on that front.

  **The other real problem: this module hardcodes a `local-path` `StorageClass` with
  `storageclass.kubernetes.io/is-default-class: "true"` and no variable to turn it
  off** (`infra/modules/k8s-bootstrap/main.tf`, `kubernetes_storage_class_v1.local_path`).
  It exists because *this module's own* simulated-baremetal cluster ships with no
  default StorageClass at all. A real OCP cluster almost always already has one (ODF,
  a cloud-provider CSI driver, whatever the platform team set up) — applying this
  resource as-is would create a **second** "default" StorageClass, which Kubernetes
  does not handle gracefully (behavior is provider-dependent and not something to
  find out live). Before applying this module:
  - `oc get storageclass` on the target cluster first. If a default already exists,
    **exclude `kubernetes_storage_class_v1.local_path` and its provisioner
    (`kubernetes_namespace_v1.local_path_storage`, the
    `kubernetes_service_account_v1`/`kubernetes_cluster_role_v1`/
    `kubernetes_cluster_role_binding_v1`/`kubernetes_config_map_v1`/
    `kubernetes_deployment_v1` resources in that same file) from the apply** — either
    with repeated `-target` flags naming everything else, or by commenting the block
    out locally before running. There's no clean variable for this today; it would be
    worth adding one (`enable_local_path_provisioner`, say) if this path gets used more
    than once.
  - Then set `storage.storageClassName` in `values-v18.yaml` to whatever the real
    cluster's existing default StorageClass is actually called, instead of
    `local-path`.
- **SCC bindings — apply as-is, no changes needed.** The `privileged`-SCC pattern for
  every bundled StatefulSet (Postgres/Redis/RustFS/SmithDB/sandbox-host) is an
  OpenShift admission requirement, not something specific to this module's
  provisioning path. Follow `SCC_PATTERNS.md` exactly as written.
- **`module.secrets`** (`infra/modules/secrets`) — just writes the
  `langsmith-secrets.auto.yaml` overlay from Terraform variables. Fine as-is on any
  cluster; it doesn't touch cluster-level resources.
- **`module.scc`** — applies cluster-wide SCC objects this module's other resources
  reference. Fine as-is.

## Cert-manager / TLS

- If the target cluster already runs cert-manager (common on a real enterprise OCP
  cluster), set `tls_certificate_source = "none"` on `module.k8s_bootstrap` to skip
  this module's own cert-manager install, and point `values-v18.yaml`'s
  `ingress.tls`/`cert-manager.io/cluster-issuer` annotation at whatever
  `ClusterIssuer` already exists there instead of `letsencrypt-prod`.
- If it doesn't, `tls_certificate_source = "letsencrypt"` (the default) works as-is,
  but you still need to run `helm/scripts/apply-cluster-issuer.sh` manually afterward
  (same reason as the from-scratch path — `kubernetes_manifest` needs cert-manager's
  CRDs to exist at plan time) **and** confirm the target cluster's own ingress actually
  exposes port 80 for HTTP-01 challenge traffic, which this module's own NSG rules
  handle automatically and a real cluster's network policy might not.

## The Helm install itself

Identical regardless of what provisioned the cluster — `LANGSMITH_INSTALL.md` §6's v18
command, chart `0.18.23`, `values-v18.yaml` (minus the `storageClassName` override
above), your own `langsmith-secrets.auto.yaml`. Nothing about the install step cares
how the underlying cluster was built.

---

## What's actually been verified

Confirmed by re-checking this module's own already-running cluster: `module.k8s_bootstrap`,
`module.scc`, `module.secrets`, and the Helm install genuinely don't read anything from
`module.azure_host`/`module.k8s_cluster` except the kubeconfig path itself
(`module.k8s_cluster.kubeconfig_path`, which is just a file path string — swapping in a
path to any other cluster's kubeconfig works identically in the Terraform graph). That
confirms the *dependency scoping* above is accurate.

**Not yet confirmed:** the StorageClass conflict behavior on a cluster with a real
pre-existing default (nothing to test it against here — this module's own cluster has
no competing StorageClass), and whether a real enterprise OCP cluster's network
policies/ingress controller need anything beyond what's described above for the HTTP-01
challenge and the LangSmith Route to actually work end-to-end.
