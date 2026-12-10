# OpenShift SCC patterns for bundled storage-backed components

This module runs every datastore and storage-backed workload as a chart-bundled
in-cluster `StatefulSet`/`Deployment` (Tier 1 — see `ARCHITECTURE.md` §4), backed by
Rancher's `local-path-provisioner` as the default `StorageClass` (no block storage on
this nested-virt 3-node compact cluster — see `infra/modules/k8s-bootstrap/main.tf`'s "Local-path
storage provisioner" section). Every one of those components has hit the same family
of OpenShift admission failures, over several months of this module's history. This
doc consolidates all of them in one place — the symptom, the real root cause, and the
exact copy-pasteable fix — so the next person adding a bundled component doesn't have
to rediscover any of this from scratch.

If you only read one section, read **"The recipe"** below, then go straight to
whichever specific component's section matches your symptom.

---

## The recipe (do this for any new bundled component)

A new in-cluster `StatefulSet`/`Deployment` that persists to a PVC on this cluster's
`local-path-provisioner` `StorageClass`, or that otherwise needs `runAsUser: 0` /
`fsGroup` outside this namespace's allocated UID/GID range, will hit one or both of
the failures below. Work through them in order:

1. **First, try the chart's own suggested override, if it has one** (e.g. RustFS's
   `values.yaml` suggests nulling out `podSecurityContext`). On this cluster, that
   alone has never actually been enough (see RustFS's section below) — but it's worth
   trying first since it's the chart author's documented escape hatch and costs
   nothing to attempt.

2. **Deploy once with the chart defaults and read the real error.** Don't guess ahead
   of time which of the two failure modes below you'll hit — `oc get events -n
   langsmith` or `oc describe pod`/`oc describe replicaset` after a failed rollout
   tells you directly:
   - `"unable to validate against any security context constraint"` (an SCC/admission
     rejection, naming SCCs like `restricted-v2`, `anyuid`, `nonroot-v2`, etc., each
     with a `Forbidden`/`Invalid value` reason) → go to **Fix A** below.
   - Pod schedules and starts, but the container itself fails at runtime with a
     filesystem `Permission denied` / `mkdir: Permission denied` trying to write to
     its data directory → you've hit the **local-path-provisioner root-owned-directory**
     problem (see that component's note) — this needs **Fix A** too, since the
     container needs to actually run as `root` (or at minimum match the host
     directory's ownership) to write there, and a non-privileged SCC won't allow
     `runAsUser: 0`.

3. **Fix A — grant the component's own ServiceAccount the `privileged` SCC**, via a
   dedicated `kubernetes_cluster_role_binding` in `infra/main.tf` (never a cluster-wide
   grant — always scoped to one `ServiceAccount` in one namespace):

   ```hcl
   resource "kubernetes_cluster_role_binding" "langsmith_bundled_<component>_privileged" {
     metadata {
       name = "langsmith-bundled-<component>-privileged-scc"
     }

     role_ref {
       api_group = "rbac.authorization.k8s.io"
       kind      = "ClusterRole"
       name      = "system:openshift:scc:privileged"
     }

     subject {
       kind      = "ServiceAccount"
       name      = "<the component's actual ServiceAccount name>"
       namespace = var.langsmith_namespace
     }
   }
   ```

   **Confirm the ServiceAccount name by reading it off the actual rendered pod, not by
   assuming the chart's naming convention** — `oc get <deploy|statefulset> <name> -n
   langsmith -o jsonpath='{.spec.template.spec.serviceAccountName}'`. This module has
   been burned twice by a chart template silently rendering an *empty*
   `serviceAccountName` (falling back to the namespace's `default` SA) despite the
   values file correctly setting a dedicated service account elsewhere — see SmithDB's
   taskdb-Postgres case below. Don't assume; check.

4. **Fix B — set `podSecurityContext`/`securityContext` in the component's
   `values-v18.yaml` block so it actually *uses* the grant from Fix A.** Being
   *allowed* to use the `privileged` SCC isn't enough by itself — OpenShift's SCC
   admission controller still has to actually *pick* the privileged SCC for the pod
   over whatever more restrictive SCC it would otherwise match, and it only does that
   if the pod spec asks for something the restrictive SCCs can't satisfy. The reliable
   way to force that: explicitly request `runAsUser: 0` (as root) **and**
   `securityContext.privileged: true` together — both, not just one (see the "why
   both" explanation in the recipe's final point below). The general shape:

   ```yaml
   <component>:
     <statefulSet|deployment>:
       podSecurityContext:
         runAsUser: 0
         runAsGroup: 0       # include if the chart's own default sets one — see RustFS
       securityContext:
         privileged: true
         # If the chart's own base securityContext default already sets
         # allowPrivilegeEscalation: false or capabilities.drop: [ALL] explicitly
         # (not an empty {}), you must override those too — see RustFS's note on
         # Helm's deep-merge behavior.
   ```

5. **Why both `runAsUser: 0` and `privileged: true` are needed, not just one** (this
   bit everyone building this module at least once): SCC admission is a DAC/RBAC
   policy decision — *which* UID/GID a pod is allowed to request. SELinux is a
   completely separate, orthogonal enforcement layer on the actual running container.
   `runAsUser: 0` alone gets you admitted as root, but a root process in a normally
   SELinux-confined container still can't write to a `local-path-provisioner`
   `hostPath` directory owned at the host level — that write hits an SELinux AVC
   denial that *looks identical* to a generic permission error in the container's own
   logs (not obviously "SELinux" at a glance). `privileged: true` is what actually
   grants the unconfined `spc_t` SELinux context needed for that host directory write
   to succeed. Skipping either one reproduces a `Permission denied` that looks the
   same either way — don't stop at just adding `runAsUser: 0` and declare victory if
   the write still fails.

6. **Mind Helm's map-merge semantics on `securityContext`.** If the chart's own base
   values already set `securityContext: { allowPrivilegeEscalation: false,
   capabilities: { drop: [ALL] } }` (not an empty `{}`), Helm deep-merges your override
   on top rather than replacing the whole map — so just adding `privileged: true`
   leaves the chart's `allowPrivilegeEscalation: false` in place underneath it, and
   the API server rejects the contradictory combination outright. You must explicitly
   override every key the chart's own default sets, not just the one you're adding
   (see RustFS's section for the exact failure this produced).

---

## Per-component reference

### Postgres (chart-bundled)

- **Symptom:** PVC stuck `FailedScheduling`/pod stuck in `CrashLoopBackOff` or
  init-failure writing to its data directory — the chart's entrypoint `chown`/`chmod`s
  its data dir, which fails against the `local-path-provisioner`-backed PV.
- **Root cause:** `local-path-provisioner`'s PVs are root-owned `hostPath` directories
  on the node regardless of the pod's own declared UID — this module's universal
  storage root cause (see `infra/modules/k8s-bootstrap/main.tf`'s local-path section).
- **Terraform fix** (`infra/main.tf`):
  ```hcl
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
  ```
- **`values-v18.yaml` fix:**
  ```yaml
  postgres:
    statefulSet:
      podSecurityContext:
        runAsUser: 0
      securityContext:
        privileged: true
  ```

### Redis (chart-bundled)

- **Symptom:** Looked fine at first boot (no chown/chmod on first start, unlike
  Postgres/ClickHouse), then failed identically the first time it actually tried to
  background-save (`BGSAVE`) to disk.
- **Root cause:** same `local-path-provisioner` root-owned-directory cause as
  Postgres — just not hit until the first real disk write.
- **Terraform fix:**
  ```hcl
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
  ```
- **`values-v18.yaml` fix:**
  ```yaml
  redis:
    statefulSet:
      podSecurityContext:
        runAsUser: 0
      securityContext:
        privileged: true
  ```

**ClickHouse's own SCC fix — historical, not applicable today.** While the Altinity
ClickHouse operator and the standalone `clickhouse` namespace still existed, chart-
bundled ClickHouse would have hit the identical root cause as Postgres above (same
`local-path-provisioner` root-owned-directory problem) and needed its own
`langsmith_bundled_clickhouse_privileged` `ClusterRoleBinding`, same shape as Redis's
above. That `ClusterRoleBinding` — along with the Altinity operator and the
`clickhouse` namespace itself — was removed outright from `infra/main.tf` on
2026-12-10 (see `ARCHITECTURE.md` §5c, `SESSION_LOG.md`); there is no live Terraform
resource for it any more, and this entry is kept only so the pattern (and why it
doesn't apply here) isn't lost. **`clickhouse: enabled: false` still stays in every
`values-vNN.yaml`** — that's unrelated to the operator/namespace removal and remains
load-bearing, since the chart's own default for `clickhouse.enabled` is `true`
(confirmed from the chart's own `values.yaml`) and no ClickHouse StatefulSet is ever
created with it set to `false`, so no privileged-SCC binding is needed for it either.

### RustFS (chart's own bundled blob storage, chart 0.18+ — replaced the standalone MinIO module)

- **Symptom:** `langsmith-rustfs-0 is forbidden: unable to validate against any
  security context constraint` even after trying the chart's own *suggested*
  mitigation (nulling out `podSecurityContext`, which its own `values.yaml` documents
  as the fix for "a platform that assigns UIDs itself"). That alone wasn't enough on
  this cluster — same `local-path-provisioner` root-owned-directory cause as every
  other datastore here, which the chart's generic "null it out" suggestion doesn't
  anticipate.
- **A second, distinct failure surfaced while fixing the first:** after adding
  `privileged: true`, the StatefulSet still failed to admit with `"cannot set
  allowPrivilegeEscalation to false and privileged to true"`. RustFS's chart default
  `securityContext` (unlike Postgres/ClickHouse/Redis's empty `{}` defaults)
  explicitly sets `allowPrivilegeEscalation: false` and `capabilities.drop: [ALL]`.
  Helm deep-merges maps rather than replacing them, so adding only `privileged: true`
  left the chart's `allowPrivilegeEscalation: false` in place underneath it — a
  contradiction the API server rejects outright. Fix: override **all** of
  `allowPrivilegeEscalation`/`capabilities` together with `privileged`, not just the
  one key you're adding.
- **Terraform fix:**
  ```hcl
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
  ```
- **`values-v18.yaml` fix:**
  ```yaml
  rustfs:
    statefulSet:
      podSecurityContext:
        runAsUser: 0
        runAsGroup: 0
        runAsNonRoot: false   # must be explicit false, not left null/true —
                              # runAsUser: 0 + runAsNonRoot: true is a contradiction
                              # the pod admission rejects outright.
        fsGroup: 0
      securityContext:
        privileged: true
        allowPrivilegeEscalation: true   # chart default sets this false explicitly;
        capabilities: {}                 # and drops ALL capabilities explicitly —
                                          # both must be overridden together with
                                          # privileged: true, not just added on top.
  ```

### sandbox-host (Sandboxes / Firecracker — `sandboxes.enabled: true`)

- **Symptom/context:** different from the storage components above — sandbox-host's
  container `securityContext` is **chart-hardcoded** `privileged: true`
  (`templates/sandboxes/sandbox-host-deployment.yaml`; the chart's own `values.yaml`
  comment: "Must stay privileged ... the host needs netns, iptables and mount
  propagation, and unpacks the guest tools image"). This isn't a storage-driver
  problem at all — it needs real hardware `/dev/kvm` access to run Firecracker
  microVMs (confirmed present on all 3 guest nodes via `oc debug node` — see
  `ARCHITECTURE.md`'s Sandboxes/nested-virt section) — but the *admission* failure
  mode is identical to the storage components: the ServiceAccount simply isn't
  granted the `privileged` SCC the chart's hardcoded setting needs.
- **Terraform fix:**
  ```hcl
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
  ```
- **`values-v18.yaml`** — no `securityContext` override needed here (it's chart-hardcoded
  already); this component's values entry is about node placement + resource sizing,
  not SCC:
  ```yaml
  sandboxes:
    enabled: true
    external:
      enabled: false
    sandboxHost:
      deployment:
        nodeSelector:
          sandbox.langsmith.com/kvm-capable: "true"
        resources:
          requests:
            cpu: 500m
            memory: 1Gi
          limits:
            cpu: "2"
            memory: 4Gi
  ```
- The JuiceFS formatter Job runs as this **same** ServiceAccount
  (`langsmith.sandboxes.sandboxHostServiceAccountName` helper default:
  `<fullname>-sandbox-host`) — one binding covers both.

### SmithDB — two SEPARATE gaps, found at two different times

SmithDB is the one component in this module that has hit **two distinct** SCC/
ServiceAccount problems, for two different reasons — don't assume fixing one fixes
the other.

**Gap 1 — the migration `taskdb` Postgres StatefulSet, a real chart template bug
(found 2026-09-29, currently inert since `smithdb.langsmith.migration.enabled:
false`):**
- **Symptom:** rejected at admission identically to the other datastores, even after
  binding the SmithDB ServiceAccount (`langsmith-smithdb`, matching every other
  SmithDB sub-resource).
- **Root cause, confirmed, not a config mistake:** every other SmithDB workload's pod
  (confirmed live on the `query` Deployment under the old cluster topology) actually
  runs as `langsmith-smithdb`. But `smithdb.migration.taskdb.postgres`'s own
  StatefulSet template never references `.Values.smithdb.serviceAccount` at all — its
  pod's `serviceAccountName` renders **empty** and it silently falls back to the
  namespace's `default` ServiceAccount instead. Confirmed via `kubectl get statefulset
  ... -o json` showing `spec.template.spec.serviceAccountName` genuinely unset.
- **Terraform fix** (binds `default`, not `langsmith-smithdb`, deliberately):
  ```hcl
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
  ```

**Gap 2 — the `unified` topology Deployment itself, a separate issue (found
2026-12-10, enabling SmithDB for real — see `ARCHITECTURE.md` §5b/§5c):**
- **Symptom:** `oc describe replicaset` showed `0/1 replicas created`,
  `FailedCreate`: `"unable to validate against any security context constraint ...
  restricted-v2: .spec.securityContext.fsGroup: Invalid value: []int64{1001}: 1001 is
  not an allowed group"` — **zero pods were ever even attempted**, not a scheduling or
  runtime failure.
- **Root cause:** the chart's own `smithdb.unified.deployment.podSecurityContext`
  default sets `fsGroup: 1001`, outside this namespace's allocated UID/GID range, and
  no bound SCC accepts an explicit out-of-range `fsGroup`. This is a **different**
  mechanism than the `local-path-provisioner` root-owned-hostPath problem the other
  components hit (SmithDB's unified pod uses a generic ephemeral volume, not a
  pre-provisioned PVC) — it's a plain admission-time rejection on the pod spec's
  declared `fsGroup`, independent of any runtime filesystem write. Confirmed this
  pod's `serviceAccountName` genuinely is `langsmith-smithdb` (unlike Gap 1 above) via
  `oc get deploy langsmith-smithdb -o jsonpath='{.spec.template.spec.serviceAccountName}'`
  — so this needed its **own**, separate binding; the Gap 1 binding above (`default`)
  doesn't cover it.
- **Terraform fix:**
  ```hcl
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
  ```
- **`values-v18.yaml` fix:**
  ```yaml
  smithdb:
    enabled: true
    topology: "unified"
    resourceTier: "small"
    unified:
      deployment:
        podSecurityContext:
          runAsUser: 0
          runAsGroup: 0
          fsGroup: 0
        securityContext:
          privileged: true
  ```

### Standalone agent-store pairs (Insights / Polly / Fleet — each brings its own Postgres+Redis)

- **Symptom/root cause:** identical `local-path-provisioner` cause as the main
  Postgres/Redis, just recurring once each standalone feature's *own* dedicated
  datastore pair is enabled (first hit on the v14→v15 chart hop, 2026-09-24, when
  Insights/Polly were enabled; recurred again 2026-12-10 enabling Fleet).
- **Terraform fix** — one `for_each` binding covers every one of these pairs, current
  and future, by ServiceAccount name (pattern: `langsmith-standalone-<component>-<store>`):
  ```hcl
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
  ```
  **Adding a future standalone feature's own datastore pair is just adding its two
  ServiceAccount names to this `for_each` set** — no new `kubernetes_cluster_role_binding`
  resource block needed, unlike every other component above.
- **`values-v18.yaml` fix** (same shape for each — shown for Insights; Polly/Fleet
  follow the identical pattern under their own top-level keys):
  ```yaml
  engineInsightsAgent:
    postgres:
      statefulSet:
        podSecurityContext:
          runAsUser: 0
        securityContext:
          privileged: true
    redis:
      statefulSet:
        podSecurityContext:
          runAsUser: 0
        securityContext:
          privileged: true
  ```

### `local-path-provisioner` itself (the helper pod, not a datastore)

This is the odd one out — it isn't a LangSmith component at all, it's the
`StorageClass` provisioner every component above actually depends on
(`infra/modules/k8s-bootstrap/main.tf`). Its own controller pod needs the grant below
to provision PVs at all, but it ALSO dynamically spawns a short-lived **helper pod**
per PVC (to `mkdir`/`rm -rf` the backing host directory) that needs the identical
`runAsUser: 0` + `privileged: true` combination, independently configured via the
provisioner's own `helperPod.yaml` template, not a Helm values override.

- **Symptom:** every PVC in the cluster (Postgres/MinIO/ClickHouse at the time this
  was found) sat forever in `FailedScheduling: pod has unbound immediate
  PersistentVolumeClaims` — no default `StorageClass` existed at all on this bare SNO
  cluster. Node resources were fine; this was a missing-provisioner problem, not a
  capacity one.
- **Root cause (two layers, found in sequence):**
  1. OpenShift's default `restricted-v2` SCC disallows `hostPath` volumes entirely —
     `local-path-provisioner`'s whole mechanism is `hostPath`-backed dynamic PVs, so
     its own ServiceAccount needs the `privileged` SCC grant, same pattern as every
     component above.
  2. Even with that grant, **the dynamically-spawned helper pod** that actually does
     the `mkdir`/`chmod` on each new PV's directory kept failing with `mkdir:
     Permission denied` — the grant alone doesn't make OpenShift's SCC admission
     *pick* the privileged SCC unless the pod spec explicitly asks for it.
     `runAsUser: 0` on the helper pod's own template is what forces that pick; and
     even `runAsUser: 0` alone wasn't sufficient on RHCOS — without the helper
     container *also* requesting `privileged: true`, it doesn't get the unconfined
     `spc_t` SELinux context, and the `mkdir` hits an SELinux AVC denial that
     surfaces as an identical-looking `Permission denied` (confirmed via stuck helper
     pods retrying indefinitely against every datastore's PVC). This is the exact
     "why both, not just one" lesson generalized in **the recipe** at the top of this
     doc.
- **Terraform fix** (`infra/modules/k8s-bootstrap/main.tf`) — the controller's own
  grant:
  ```hcl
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
  ```
- **The helper pod's own spec** (set in the provisioner's `config.json`
  `helperPod.yaml` key, a `kubernetes_config_map_v1`, not a Helm values file — this is
  infra tooling, not the LangSmith chart):
  ```hcl
  "helperPod.yaml" = yamlencode({
    apiVersion = "v1"
    kind       = "Pod"
    metadata   = { name = "helper-pod" }
    spec = {
      serviceAccountName = kubernetes_service_account_v1.local_path_provisioner.metadata[0].name
      securityContext     = { runAsUser = 0, runAsGroup = 0 }
      containers = [{
        name            = "helper-pod"
        image           = "busybox"
        securityContext = { privileged = true }
      }]
    }
  })
  ```
  Note `serviceAccountName` is also set explicitly here, for the same reason as
  everywhere else in this doc: without it, the helper pod runs as the namespace's
  `default` ServiceAccount (not the privileged one granted above) and fails with the
  same `mkdir: Permission denied`.

---

## Quick index: which Terraform resource grants which ServiceAccount

| ServiceAccount | Namespace | Binding (`infra/main.tf` unless noted) |
|---|---|---|
| `langsmith-postgres` | `langsmith` | `kubernetes_cluster_role_binding.langsmith_bundled_postgres_privileged` |
| `langsmith-redis` | `langsmith` | `kubernetes_cluster_role_binding.langsmith_bundled_redis_privileged` |
| `langsmith-rustfs` | `langsmith` | `kubernetes_cluster_role_binding.langsmith_bundled_rustfs_privileged` |
| `langsmith-sandbox-host` | `langsmith` | `kubernetes_cluster_role_binding.langsmith_bundled_sandbox_host_privileged` |
| `default` (SmithDB taskdb Postgres only) | `langsmith` | `kubernetes_cluster_role_binding.langsmith_smithdb_privileged` |
| `langsmith-smithdb` (unified Deployment) | `langsmith` | `kubernetes_cluster_role_binding.langsmith_smithdb_deployment_privileged` |
| `langsmith-standalone-{insights,polly,fleet}-{postgres,redis}` | `langsmith` | `kubernetes_cluster_role_binding.langsmith_standalone_agent_stores_privileged` (`for_each`) |
| `local-path-provisioner-service-account` | `local-path-storage` | `kubernetes_cluster_role_binding.local_path_provisioner_scc` (`infra/modules/k8s-bootstrap/main.tf`) |

(`langsmith-clickhouse`'s binding, `kubernetes_cluster_role_binding.langsmith_bundled_clickhouse_privileged`, was removed from `infra/main.tf` on 2026-12-10 along with the Altinity operator and `clickhouse` namespace — see the ClickHouse note above. Not listed here since it no longer exists.)

See `ARCHITECTURE.md` for the broader module architecture and `SESSION_LOG.md` for
the dated, narrative account of when each of these was found and fixed live.
