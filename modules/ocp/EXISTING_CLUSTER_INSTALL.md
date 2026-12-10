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
confirm Apply 2 onward doesn't actually *read* anything from Apply 1 beyond a
kubeconfig path (see "What's actually been verified" at the bottom) — but there is a
real wiring change required first (`infra/main.tf`'s `kubeconfig_path`, see below)
before you can actually scope the apply that way, and a genuinely independent,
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

## Run — including one module the "skip" list above does not cover

- **`module.dns`** (`infra/modules/dns`) — **do not skip this one.** Despite the name,
  its only resource is `kubernetes_manifest.langsmith_route`: the OpenShift `Route`
  that actually exposes `langsmith-frontend` at `var.hostname` with edge TLS. The
  Azure DNS A records for `api`/`api-int`/`*.apps` live in `module.azure_host`
  (`azurerm_dns_a_record.*`, in the "skip entirely" list above), not here — those two
  modules are easy to conflate by name. Run `module.dns` as-is; it only needs
  `var.hostname` and the namespace from `module.k8s_bootstrap`, nothing
  cluster-build-specific. Without it, there's no Route and the UI isn't reachable.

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
- **SCC bindings — apply as-is, no changes needed, but they're not where you'd expect.**
  `module.scc` only creates the `langsmith-scc` `SecurityContextConstraints` object
  plus its `ClusterRole`/`ClusterRoleBinding`. The actual `privileged`-SCC
  `kubernetes_cluster_role_binding`s for every bundled StatefulSet (Postgres, Redis,
  RustFS, SmithDB, sandbox-host, the standalone agent stores) are **root-level
  resources in `infra/main.tf`**, not part of `module.scc`. If you're scoping the
  apply by module with `-target`, you need those root-level bindings named
  explicitly too, or they'll silently get skipped. Follow `SCC_PATTERNS.md` for what
  each binding actually does.
- **The secrets overlay isn't `module.secrets` either.** That module declares no
  resources — it was emptied out when chart 0.14 started creating its own
  `langsmith-secrets` Secret from `config.*` values, which collided with the
  placeholder this module used to write. The file you actually need,
  `helm/values/langsmith-secrets.auto.yaml`, is written by the root-level
  `local_sensitive_file.langsmith_license_values` resource in `infra/main.tf`. Same
  `-target` caveat as above: `module.secrets` is a no-op, don't rely on targeting it.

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

## A real blocker: `-target` will try to build the Azure VM anyway

Everything above describes what `module.k8s_bootstrap`/`module.dns`/`module.scc`
actually *read* — and that part is accurate, they don't consume anything from
`module.azure_host`/`module.k8s_cluster` except a kubeconfig path string. But that is
not the same as being able to `-target` your way past them.

`infra/main.tf` wires `module.k8s_bootstrap`'s `kubeconfig_path` directly to
`module.k8s_cluster.kubeconfig_path` (not the root `var.kubeconfig_path` /
`local.kubeconfig_path` the default providers use) — deliberately, so a genuine
first-ever apply doesn't need `var.kubeconfig_path` to point at a file that doesn't
exist yet (see `CLAUDE.md`'s apply-sequence notes). `module.k8s_cluster`'s own
`kubeconfig_path` output carries `depends_on = [null_resource.fetch_kubeconfig]`,
which depends on the SSH-driven bootstrap, and `module.k8s_cluster` itself
`depends_on = [module.azure_host]`. Terraform always includes a target's
dependencies in the plan — so `-target=module.k8s_bootstrap` (or any `-target` for a
resource inside it, including the storage-class exclusion described above) also
plans `module.azure_host` (resource group, VNet, VM, DNS records) and the SSH-driven
cluster bootstrap. Against a real existing cluster, that means Terraform tries to
stand up an Azure VM and SSH into it — not what you want.

**Before running Apply 2 against an existing cluster**, change line ~108 in
`infra/main.tf` from `kubeconfig_path = module.k8s_cluster.kubeconfig_path` to
`kubeconfig_path = local.kubeconfig_path`, and point `var.kubeconfig_path` at your
real cluster's kubeconfig. (Equivalently, remove `module.azure_host`/
`module.k8s_cluster` from the config entirely if you're never going to use this
module's from-scratch path on this checkout.) This has not been tried live against a
real external cluster — treat it as the correct fix based on reading the dependency
graph, not a confirmed runbook step.

## What's actually been verified, and what isn't

Confirmed by re-checking this module's own already-running cluster: with the
`main.tf` edit above, `module.k8s_bootstrap`, `module.dns`, `module.scc`, and the
Helm install genuinely don't need anything else from `module.azure_host`/
`module.k8s_cluster`.

**Not yet confirmed:** that edit has not actually been applied against a real,
independently-provisioned OCP cluster; the StorageClass conflict behavior on a
cluster with a real pre-existing default (nothing to test it against here — this
module's own cluster has no competing StorageClass); and whether a real enterprise
OCP cluster's network policies/ingress controller need anything beyond what's
described above for the HTTP-01 challenge and the LangSmith Route to actually work
end-to-end.
