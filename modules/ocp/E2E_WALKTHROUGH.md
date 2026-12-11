---
title: "End-to-End Walkthrough"
description: "What this module builds, the real command sequence, and what happens at each stage — grounded in the current infra/ code, not stale docs. Merged with the former DEPLOY_GUIDE.md 2026-12-10."
provider: "ocp"
type: "guide"
---

# OCP module — end-to-end walkthrough

This document describes the module as it exists on disk today, verified against
`infra/main.tf`, `infra/modules/*`, `infra/scripts/*.sh`, and `helm/scripts/*.sh` —
not against what any other doc claims it does. (`DEPLOY_GUIDE.md` used to be a
separate file covering mostly the same ground under a "three-agent operational
pattern" framing; it was merged in here 2026-12-10 since the two had become
substantially redundant — see "Operating model" below for what survived from it.)

## What this builds

A compact OpenShift cluster for LangSmith POC/lab testing, not production:

1. One Azure VM ("Simulated Baremetal Host," nested virtualization) hosts **three** KVM
   guests, each running as an OpenShift control-plane+worker node — despite the module's
   internal naming still calling this "SNO" (Single Node OpenShift) in several places,
   it has not been single-node since the 2026-10-23 rebuild. `infra/modules/k8s-cluster/variables.tf`'s
   `guest_nodes` default is three entries (`master-0/1/2`), and the live cluster
   (confirmed directly: `oc get nodes`) shows exactly that. There's no real
   API/Ingress load balancer across the three — `guest_nodes[0]` is the sole external
   access point by design (distinct schedulable nodes, not HA, is the actual goal).
2. Terraform then bootstraps namespaces, SCC grants, and cert-manager into that
   cluster (`k8s-bootstrap`, Apply 2). There is no CNPG or Spotahome-Redis operator in
   this module — Postgres/Redis are plain `Deployment`/`StatefulSet` resources, per
   `CLAUDE.md`'s module-layout notes. (The Altinity ClickHouse operator used to be
   part of this Apply 2 bootstrap too — removed outright 2026-12-10, see §5c below and
   `ARCHITECTURE.md`.)
3. **Apply 3 is now a no-op for datastores** (Tier 1 decision, 2026-12-09, made
   permanent 2026-12-10): the standalone `postgres`/`redis`/`minio`/`clickhouse`
   modules this step used to apply were deleted outright — the chart manages its own
   bundled Postgres/Redis/RustFS instead, and ClickHouse itself is disabled in favor
   of SmithDB. See `ARCHITECTURE.md` §5b/§5c and `SESSION_LOG.md` for the decision
   record.
4. LangSmith itself goes in last, via a manual Helm install — not a Terraform resource.

Single-VM, no real HA, accepted "fails rarely, recovers via snapshot/redeploy" — this is
a lab pattern, don't present it as a production reference architecture.

## Operating model

This module can be built by one person driving Terraform/Helm by hand (the command
sequence below), or by an agent (with a human coordinator reviewing/directing, as in
this session's actual build) — not literally by three separate cooperating agents
with named roles, despite how the former `DEPLOY_GUIDE.md` framed it. One rule from
that framing is genuinely load-bearing and worth keeping regardless of who's driving:

**Hard stop condition:** if the same step fails 3 times in a row with the *same* root
cause after a fix attempt, stop and escalate instead of continuing to retry — this
catches an environment problem (quota, credentials, network) no code fix will solve,
distinct from the kind of code bug a retry-with-fix loop is meant to self-heal. This
session operated under exactly this rule.

**What "stable deployment" means here** — not just "an apply succeeded once":
- A **from-scratch** `terraform destroy` → re-run of the full sequence below completes
  with no further fixes needed — i.e. it converges to a fixed point, not just
  "eventually got through it once with N patches along the way."
- `oc get clusterversion` → `AVAILABLE=True`; all ClusterOperators
  `Available=True/Progressing=False/Degraded=False`.
- `oc get route langsmith -n langsmith` resolves publicly (real DNS, not `/etc/hosts`)
  and serves the LangSmith UI over HTTPS with a valid Let's Encrypt cert.
- `SESSION_LOG.md`'s entries for the run show no unresolved "workaround in progress"
  items — anything still open at that point means the run isn't stable yet, even if
  the cluster is technically up. (As of 2026-12-10: SmithDB's memory sizing is exactly
  such an open item, explicitly deferred to the next full rebuild rather than treated
  as done — see "Known gotchas" below and `ARCHITECTURE.md`.)

## Prerequisites

- An Azure subscription with real `Dsv3`-family quota. The module defaults
  `vm_size` to `Standard_D32s_v3` in the live `.tfvars` (D16s_v3 is the code default in
  `variables.tf`, but was resized up — see that variable's own description) because the
  originally-planned `Standard_D32s_v5` has **zero quota** in this subscription with no
  instant self-service increase; the D32s_v3 generation of the same shape does have quota.
  Check your own subscription's quota before assuming either size is available.
- An Azure DNS zone you actually control — `dns_zone_name` doubles as the cluster's
  `base_domain`, not optional in this design (real DNS, not `nip.io`).
- A Red Hat pull secret (`pull_secret` variable) for the agent-based OCP install.
- `admin_source_cidrs` / `app_source_cidrs` scoped to your real IP — no default, the NSG
  rejects a wide-open rule.
- Internet egress from the VM — this build dropped the air-gapped path; LangSmith's
  license/billing check needs to reach `beacon.langchain.com` regardless.
- `TF_VAR_ssh_public_key` / `TF_VAR_ssh_private_key` exported in your shell, or set via
  a gitignored `secrets.auto.tfvars` — not present in `terraform.auto.tfvars` by
  default.
- A real backend configured from `infra/backend.tf.example` (local state is fine for a
  single supervised run, but confirm deliberately rather than by default).
- `infra/generated/` not already existing, if this is meant to be a from-scratch build
  — if it exists on a later run, treat it as in-progress state to inspect, not
  overwrite.

## The real command sequence

### With make (primary path)

From the module root (`make help` lists every target, `make status` shows where a
build stands):

```bash
make setup-env        # terraform.auto.tfvars checked; secrets.auto.tfvars completed (mode 600)
make preflight        # SSH key, pull secret, tools, az login
make init
make apply-cluster    # Apply 1 (30-60+ min)
make apply            # Apply 2
make cluster-issuer   # manual Let's Encrypt step, email from letsencrypt_email
make apply            # Apply 3
make deploy           # KEDA if missing, then LangSmith 0.18.23
make test-e2e         # post-install checklist below, automated
make observability    # optional, OBSERVABILITY_SETUP.md
```

`make deploy-all` runs `setup-env → preflight → init → apply-cluster → apply →
cluster-issuer → apply → deploy → test-e2e` in that order (`test-e2e` waits up to
10 minutes for pods and PVCs). `make quickdeploy` is the same with
`ARGS=-auto-approve` and confirmations skipped. Extra terraform flags go through
`ARGS` (`make apply ARGS="-auto-approve"`, `make tf ARGS="state list"`).

`make apply` refuses to run a full apply until Apply 1 has written
`generated/kubeconfig`, so the sequence below can't be collapsed by accident.

### What those targets run

```bash
cd infra
terraform init                                                          # make init

# Apply 1 — host + cluster (SSH-drives infra/scripts/00-05-*.sh on the VM;
# 30-60+ minutes, mostly the OCP agent-based install itself per 04-deploy-sno.sh)
terraform apply -target=module.azure_host -target=module.k8s_cluster   # make apply-cluster

# Apply 2 — namespaces, SCC, cert-manager
terraform apply                                                         # make apply

# Manual — Let's Encrypt ClusterIssuer (deliberately NOT Terraform: a
# kubernetes_manifest resource needs cert-manager's CRDs at *plan* time, which
# only exist after Apply 2 has actually run). The kubeconfig lives at the module
# root's generated/, i.e. ../generated/kubeconfig from infra/.
KUBECONFIG=../generated/kubeconfig LETSENCRYPT_EMAIL=you@example.com \
  ../helm/scripts/apply-cluster-issuer.sh                                # make cluster-issuer

# Apply 3 — no-op for datastores now (see "What this builds" above); run anyway for
# any other Apply-3-scoped resources and to keep the sequence consistent
terraform apply                                                         # make apply

# LangSmith itself — see "The real Helm install command" below.     # make deploy
```

Never run a bare `terraform apply` on a fresh environment expecting one-shot
convergence — provider configuration resolves before any resource in the same apply
runs, and the kubeconfig `k8s_cluster` produces is a file an SSH-driven
`null_resource` writes, not a provider-native attribute, so `kubernetes`/`helm`
providers can't consume it until a later apply. Same reasoning applied to the
ClusterIssuer, and used to apply to the ClickHouse CRs too back when the Altinity
operator was still installed here (removed 2026-12-10).

## What happens at each stage

- **Apply 1**: Provisions the resource group/VNet/NSG/public IP/DNS record
  (`azure-host`), then SSH-drives `infra/scripts/00-05-*.sh` on the VM: checks/fixes
  nested-virt prerequisites, sets up the KVM NAT bridge, installs `openshift-install`/
  `oc`/`helm`, renders a 3-node agent-based install config and ISO, boots the three
  guests off it (the long step), then verifies reachability and stages the kubeconfig
  for Terraform to fetch. When this finishes, `module.k8s_cluster.kubeconfig_path`
  exists on disk and `oc get nodes` shows three `Ready` nodes.
- **Apply 2**: Namespaces (`langsmith`, plus the idle `postgres`/`redis`/`minio`
  placeholder namespaces k8s_bootstrap still creates — see `CLAUDE.md`) with
  ResourceQuota/LimitRange and default-deny NetworkPolicy; the Rancher
  local-path-provisioner as default StorageClass; and cert-manager (Helm, CRDs only —
  ClusterIssuer is the manual step above). The `clickhouse` namespace and the Altinity
  ClickHouse operator used to be part of this apply too — both were removed outright
  on 2026-12-10, not just left idle (see `ARCHITECTURE.md` §5c).
- **Apply 3**: No-op for datastores (Tier 1, permanent). Kept in the sequence for
  consistency and in case other Apply-3-scoped resources are ever added.
- **LangSmith Helm install**: installs the chart itself, including its own bundled
  Postgres/Redis/RustFS StatefulSets inside the `langsmith` namespace (ClickHouse is
  disabled; SmithDB + Fleet are enabled — see `ARCHITECTURE.md`).

## The real Helm install command

`make deploy` runs `helm/scripts/deploy.sh`, which was rewritten on 2026-12-10 to run
the `LANGSMITH_INSTALL.md` §2-3 command (the old script layered
`values-overrides.yaml` for external Postgres/Redis and never matched this cluster).
It refuses a `~`/`^` chart version, installs KEDA first if the `ScaledObject` CRD is
missing (values-v18.yaml's queue/ingestQueue ScaledObjects need it — the install
fails with `no matches for kind "ScaledObject"` otherwise), warns when the
`letsencrypt-prod` ClusterIssuer isn't Ready, and logs to `infra/logs/`. What it runs:

```bash
helm upgrade --install keda kedacore/keda --namespace keda --create-namespace \
  --version 2.20.1 --wait --timeout 10m            # only when KEDA is missing (make keda)

helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith --create-namespace \
  --version 0.18.23 \
  -f helm/values/values.yaml \
  -f helm/values/values-v18.yaml \
  -f helm/values/langsmith-cluster.auto.yaml \
  -f helm/values/langsmith-secrets.auto.yaml \
  --wait --timeout 15m
```

`langsmith-cluster.auto.yaml` is gitignored and written by `deploy.sh` from
`hostname` in `infra/terraform.auto.tfvars`: `config.hostname` and the ingress TLS
host, so a cluster with a different name doesn't need `values-v18.yaml` edited. It
can also set `config.initialOrgAdminEmail` from `LANGSMITH_ADMIN_EMAIL`. When the
tfvars host matches `values-v18.yaml`, the overlay changes nothing.

**Always pin the exact chart patch** (`0.18.23` above), never a `~`/`^` range — doing
so silently resolved to a newer patch than intended on 2026-12-10, causing more
rollout churn than a values-only change would have. See `CLAUDE.md`'s "Chart
versioning" section.

`langsmith-secrets.auto.yaml` is gitignored and rendered by `infra/main.tf`'s
`local_sensitive_file.langsmith_license_values` resource — it carries the real
license key, JWT secret, admin password, and (if using the LLM auth proxy)
`signingJwks`/`llmAuthProxyIssuer`, all sourced from `secrets.auto.tfvars` rather than
`random_password` resources. It only exists after Apply 2/3 have run Terraform at
least once. Chart 0.18 deploys its own bundled **RustFS** StatefulSet as default blob
storage (replacing "payloads land in ClickHouse," the older behavior) — confirm the
RustFS pod and its bucket-creation Job both come up healthy as part of verification
below.

### Deployment tier — Tier 1, permanent decision

`values-v18.yaml` runs **Tier 1** per `ps-control-plane/CLAUDE.md`'s Deployment Tiers
table: Postgres/Redis/RustFS all use the chart's own bundled in-cluster StatefulSets
(`external.enabled` left at the chart default of `false`). This used to be a live,
explicitly-flagged "real, currently-unresolved" decision point — it no longer is.
**ClickHouse is disabled outright** in favor of SmithDB (`unified` topology) as the
sole trace store, and the standalone `postgres`/`redis`/`minio`/`clickhouse` Terraform
modules a Tier 2/3 test would have used were deleted 2026-12-10. If a future Tier 2/3
test is explicitly requested, those modules would need to be rewritten from scratch
(plain `Deployment`/`StatefulSet`, not a Bitnami/community chart — see `CLAUDE.md`),
not just re-enabled.

Verify per `LANGSMITH_INSTALL.md` §4: all pods Running/Ready (including the chart's
own bundled datastore pods, not just backend/frontend/queue), all PVCs Bound (Pending
is the single most common failure mode on this cluster), the Route resolving over
HTTPS with a valid cert, and the RustFS StatefulSet + its bucket Job both healthy.
`--wait` returning success is confirmed **not** sufficient on its own — see
`LANGSMITH_INSTALL.md` §5 for the known-issues list this check exists to catch.

## Post-install verification checklist

`make test-e2e` runs these checks (plus the `langsmith-tls` Certificate, a curl
without `-k` so an untrusted cert fails, `/api/v1/info`, and an optional trace
ingest when `LANGSMITH_API_KEY` is set). The manual equivalents:

```bash
# Pods: everything in the langsmith namespace Running/Ready — including the chart's
# own bundled postgres/redis/rustfs pods, not just the app-tier pods.
kubectl get pods -n langsmith

# PVCs: every bundled datastore's PVC Bound, not Pending (the single most common
# failure mode on this cluster — local-path-provisioner/SCC issue, see gotchas table).
kubectl get pvc -n langsmith

# RustFS: bucket-creation Job completed, not stuck.
kubectl get job -n langsmith -l app.kubernetes.io/name=rustfs

# Route: OpenShift-specific (route.enabled: true in values-v18.yaml).
kubectl get route -n langsmith

# End-to-end: Route resolves over HTTPS with a valid cert.
curl -sk -o /dev/null -w "%{http_code}\n" "https://$(kubectl get route langsmith -n langsmith -o jsonpath='{.spec.host}')"

# SmithDB (enabled): ingestion/query pods (unified topology = one combined pod).
kubectl get pods -n langsmith -l app.kubernetes.io/component=langsmith-smithdb

# Fleet (enabled): apiServer/queue.
kubectl get pods -n langsmith -l app.kubernetes.io/name=fleet
```

## Known gotchas

| Symptom | Root cause | Fix |
|---|---|---|
| PVC stuck `Pending` / pod can't write to its data dir | local-path-provisioner's helper pod needs `system:openshift:scc:privileged` plus `runAsUser: 0` to get admission to pick that SCC at all | Granted in `k8s-bootstrap`; the chart's own bundled Postgres/RustFS and SmithDB need the same grant per-service-account — see `SCC_PATTERNS.md` |
| SmithDB pod stuck `Pending` with `Insufficient cpu`/`Insufficient memory` | Genuine capacity shortfall, not an SCC issue — SmithDB's smallest (`small`/`unified`) tier needs 4000m CPU / **16Gi memory** per pod, and this cluster's 3 nodes don't reliably have that much free simultaneously | **Margin is thin, not resolved by sizing.** On 2026-12-10 the pod scheduled on its own once other components' memory usage settled (now `Running` on master-1, stable) — nothing was trimmed to force it. If it recurs, see `ARCHITECTURE.md`'s SmithDB section for real per-node numbers; proper headroom sizing is still a next-full-rebuild item, not something this cluster's current VM size guarantees |
| `langsmith-queue`/`langsmith-listener` crash-looping (`0/1 Running`, restart count climbing), `oc describe pod` showing `Liveness probe failed: command timed out` | **Not OOMKilled — CPU-throttling under node-wide saturation** (all 3 nodes at 88-99% real CPU, only 8.5 allocatable vCPU/node). Both run an exec-based liveness probe (`saq ... --check`, forks a Python interpreter, 60s timeout) that can't complete fast enough under heavy CFS throttling, so kubelet kills the container (`exitCode: 0`/`"Completed"`, a graceful SIGTERM restart — confirm via `oc logs`, not just pod status) | `requests.cpu`/`limits.cpu` raised explicitly (1500m/3000m, `values-v18.yaml`) plus a loosened `livenessProbe` (`timeoutSeconds: 90`, `failureThreshold: 8`). **Substantially mitigated, not fully resolved** — verified via a ~73 min watch: one replica/node combo ran clean the whole time, the other (busier node) still restarted every ~18 min vs. the pre-fix ~8-10 min. Don't chase a per-replica override to close the gap; it's a real node-capacity limit, same next-full-rebuild sizing bucket as the SmithDB row above — see `ARCHITECTURE.md`'s SmithDB section |
| `terraform apply` fails with mixed-address-family NSG error | Azure rejects one `security_rule` whose `source_address_prefixes` mixes IPv4 and IPv6 | Split into separate rules per family (`azure-host/main.tf`) |
| SSH connection refused to a brand-new private key file | OpenSSH rejects a key file with no trailing newline; shell `$(cat ...)` substitution silently strips it | Key is `trimspace()`'d and re-terminated with exactly one newline before being written via `local_sensitive_file` |
| `kubernetes_stateful_set_v1.postgres` throws "Unexpected Identity Change" | The provider is pinned to exactly `2.38.0` (not `~>`) because downgrading mid-run breaks reading state already written under 2.38.0's schema | Fixed per-resource via `terraform state rm` + `terraform import` when it recurs; don't change the version pin as a shortcut |
| SmithDB's taskdb Postgres pod rejected at admission despite binding `langsmith-smithdb`'s ClusterRoleBinding | Real chart-template bug: that one StatefulSet's `serviceAccountName` never renders — falls back to the namespace's `default` ServiceAccount | Bind the privileged SCC ClusterRoleBinding to `default` in the `langsmith` namespace, not to `langsmith-smithdb` (only relevant if `smithdb.langsmith.migration.enabled: true` — this cluster runs with migration disabled) |
| Fleet's apiServer/queue crash-loop on startup-probe timeouts despite being well under their CPU *limit* | Setting `resources.limits.cpu` without also setting `resources.requests.cpu` makes Kubernetes default the request to equal the limit — silently consuming far more scheduling headroom than intended, and under real load the pod was also genuinely CPU-starved relative to its limit | Set both explicitly: a modest `requests.cpu` plus a generous `limits.cpu`, and bump `startupProbe.failureThreshold` — see `values-v18.yaml`'s `fleet.*` block |
| A chart `helm upgrade` causes much more simultaneous rollout churn than expected | An unpinned `~`/`^` chart version resolved to a newer patch than the one actually running | Always pin the exact patch — see `CLAUDE.md`'s "Chart versioning" section |
| Install never starts; all three hosts sit `insufficient`/un-polled for a long time right after assisted-service comes up | Transient Postgres connection failure (`role "admin" does not exist`) during assisted-service startup orphans the agents' host registrations — they keep polling for host IDs the fresh DB never heard of | `sudo systemctl restart agent.service` on the affected hosts to force re-registration |
| `terraform apply`'s `remote-exec` dies mid-wait with `wait: remote command exited without exit status or exit signal`, and a host is later found `shut off` with its install cdrom already detached | A dropped SSH session kills the remote script's background `reconcile_pending_reboots` loop before it can restart the host assisted-service told to reboot | Confirm via `sudo virsh domblklist <host>` (cdrom gone, `sda -`) and `virsh domstate <host>` (`shut off`); run `sudo virsh start <host>` to resume, then just re-run `terraform apply` (idempotent). For long waits, poll assisted-service's REST API (`/api/assisted-install/v2/clusters/<id>`) directly over short-lived SSH instead of trusting one long-lived Terraform session |
| Install permanently stalls at `Waiting for bootkube` or `Waiting for controller`, never progressing | `api-int` had no VIP and resolved to master-0's own address — a circular dependency between master-0's bootstrap teardown and its own permanent apiserver coming up (see `SESSION_LOG.md` §8, `CLAUDE.md`'s design-decisions section) | Fixed via `platform: baremetal` + `apiVIPs`/`ingressVIPs` in `install-config.yaml`; if seen again, confirm the VIP config wasn't accidentally dropped from `03-generate-sno-iso.sh` |
| A rebuild after a failed/aborted attempt leaves stale guests behind, or the next `terraform apply` behaves as if guests already exist when they shouldn't | `terraform destroy -target=module.k8s_cluster` only removes the two Terraform-tracked resources (an SSH key file, a `null_resource`) — it does not touch the actual KVM guests on the host VM | Manually `virsh destroy`/`undefine` each domain, remove the qcow2 disks + shared ISO, and remove the install workdir (`~/sno-install`) on the host VM before assuming a clean slate |
| A change to `install-config.yaml`/`agent-config.yaml` (e.g. a VIP, network config) doesn't take effect on an already-running guest | Those files are baked into the discovery ISO at creation time; `03-generate-sno-iso.sh` skips regeneration once the guest already exists | Any install-config/agent-config change needs a full teardown and ISO regeneration — there is no live-patch path |

## Teardown

`make uninstall` → `make destroy` → `make clean`. See `TEARDOWN.md` for the steps
those run — it is current and accurate as of 2026-12-10, not a stale stub.

## What's current vs. what's in flux

`infra/modules/` has no `networking` or `storage` module (folded into `azure-host` and
never split out) and, as of 2026-12-10, no `postgres`/`redis`/`minio`/`clickhouse`
modules either (deleted outright once the Tier 1 decision became permanent — see
`infra/main.tf`'s Apply-3 comment and `SESSION_LOG.md`). What remains —
`azure-host`, `k8s-cluster`, `k8s-bootstrap`, `scc`, `secrets`, `dns` — all exist on
disk, are wired up in `main.tf`, and match `CLAUDE.md`'s module-layout description
exactly. The one open item that's a genuine, acknowledged gap rather than a doc
inaccuracy: SmithDB's memory sizing (see "Known gotchas" above) — explicitly deferred
to the next full teardown+rebuild, not forgotten.
