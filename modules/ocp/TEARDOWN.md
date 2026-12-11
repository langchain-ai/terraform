---
title: "Teardown Guide"
description: "Real, verified destroy order for this module's LangSmith-on-OCP deployment."
provider: "ocp"
type: "teardown"
---

# LangSmith on OCP — Teardown Guide

Reverses this module's actual apply order (see `E2E_WALKTHROUGH.md`/`CLAUDE.md` for
what each step built). `lgps.apps.langchain.ai` below is a real CRD this module
installs (`templates/operator/crds.yaml` in the LangSmith chart, for the LangGraph
Platform / Deployments feature, enabled 2026-12-09) — not a stale forward-reference.

**With make:** `make uninstall` runs steps 1-4 below (plus the add-ons the Makefile
installs: the `langsmith-auth-proxy`, `grafana` and `keda` releases, the Grafana
namespace/ClusterRoleBinding and the observability PrometheusRule, if present; set
`KEEP_CERT_MANAGER=1` to skip step 3), then `make destroy` runs step 5 and
`make clean` removes the generated kubeconfig, kubeadmin password and Helm overlays.

```bash
# 1. If LangGraph Platform Deployments (Engine/Fleet) are in use, remove them first —
#    their CRs should be cleaned up before the operator/CRD that manages them goes away.
kubectl delete lgp --all -n langsmith
kubectl delete crd lgps.apps.langchain.ai

# 2. Uninstall the LangSmith Helm release itself (app tier + chart-bundled
#    Postgres/Redis/RustFS + SmithDB + Fleet, all in the `langsmith` namespace).
helm uninstall langsmith -n langsmith

# 3. Uninstall the remaining Apply-2 operator release (cert-manager) from its own
#    namespace if you want a fully clean cluster — leaving it is harmless (it costs
#    nothing idle) if you expect to reinstall. (The Altinity ClickHouse operator used
#    to be a second release here, but it — and the clickhouse namespace — were removed
#    outright on 2026-12-10, not just left idle; there's nothing left to uninstall for
#    it. See CLAUDE.md's module-layout note / ARCHITECTURE.md §5c.)
helm uninstall cert-manager -n cert-manager

# 4. Delete the langsmith namespace (and the postgres/redis/minio datastore namespaces
#    k8s_bootstrap created, if you want them gone too — they're currently unused idle
#    placeholders, see CLAUDE.md's module-layout note).
oc delete namespace langsmith --wait=true --timeout=120s
# If a namespace sticks in Terminating: check for a pod/PVC still holding a
# kubernetes.io/pvc-protection finalizer and force-delete it, or finalize the
# namespace directly via the /finalize subresource.

# 5. Terraform destroy the cluster + host VM itself.
cd infra
terraform destroy
```

CRDs that Helm installs (the operator's own `lgps.apps.langchain.ai`) are **not**
removed by `helm uninstall` — that's universal Helm `crds/`-directory behavior, not a
bug, and harmless to leave for a future reinstall; step 1 above is the one exception
specific to this module's `lgp` CRs, worth cleaning up explicitly before the operator
goes away. (The Altinity operator's own ClickHouse CRDs no longer apply here — they
were explicitly `oc delete crd`'d as part of the 2026-12-10 removal, not left behind;
see `SESSION_LOG.md`.)

**After a failed/aborted build**, `terraform destroy -target=module.k8s_cluster` only
removes the two Terraform-tracked resources (an SSH key file, a `null_resource`) — it
does not touch the actual KVM guests on the host VM. Manually `virsh destroy`/
`undefine` each domain, remove the qcow2 disks + shared ISO, and remove the install
workdir (`~/sno-install`) on the host VM before assuming a clean slate.

See the [LangSmith Self-Hosted Changelog](https://docs.langchain.com/langsmith/self-hosted-changelog)
for any version-specific teardown notes.
