---
title: "LangSmith Install Guide"
description: "Standalone runbook for the LangSmith Helm install itself (chart v0.18.x, Tier 1 all-bundled) on this module's 3-node compact OCP cluster."
provider: "ocp"
type: "guide"
---

# LangSmith Install Guide — OCP, Tier 1 All-Bundled

This is a standalone how-to for the LangSmith Helm install step specifically — not a
chronological log (that's `SESSION_LOG.md`) and not the full cluster build sequence
(that's `E2E_WALKTHROUGH.md`, Steps 1–4). Start here once the cluster is up and Step 2's
bootstrap has applied; this covers getting LangSmith itself installed, verified, and the
known OCP-specific failure modes that recur on its **own** bundled Postgres/Redis/RustFS/
SmithDB resources.

**Note on "SNO" references below:** some of §4–5's historical findings (dated
2026-09-23/24) were recorded against this module's original single-node (SNO) design,
before the 2026-10-23 rebuild to a 3-node compact cluster (see `CLAUDE.md`). Where a
finding's root cause specifically depends on there being only one node (the "Node CPU
exhaustion" entry in §5), that framing no longer describes this cluster's real capacity
math — the general failure *class* can still recur, but don't read "single node" as
still literally true. Everything else in §4–5 (ResourceQuota sizing, stuck Helm locks,
PVC/SELinux, the `kubectl patch` footgun, hook deadlocks) is topology-independent and
still applies as-is.

**Note on `values-v14.yaml`/`values-v15.yaml`/`values-v16.yaml`:** these files have
been deleted from the repo — only `values-v17.yaml` and `values-v18.yaml` are kept on
disk now. Every mention of `values-v14`/`v15`/`v16` in §6's multi-hop upgrade history
below is narrative describing what that file *contained at the time*, not a pointer to
something you can still open and diff. Don't go looking for them.

---

## 1. Prerequisites

- Cluster reachable: `KUBECONFIG=./generated/kubeconfig oc get nodes` (from the module
  root — Apply 1 writes `generated/`, not `infra/generated/`) returns
  `master-0`/`master-1`/`master-2`, all `Ready`.
- `module.k8s_bootstrap` has applied (namespaces, SCC, cert-manager) and the
  `letsencrypt-prod` `ClusterIssuer` is `READY=True` (`E2E_WALKTHROUGH.md` Steps 2–3).
  (The Altinity ClickHouse operator used to be part of this apply too — removed
  outright on 2026-12-10, see `ARCHITECTURE.md` §5c.)
- **This install runs in Tier 1, all-bundled mode** (the permanent decision as of
  2026-12-09 — see `CLAUDE.md`'s Apply-3 note and `ARCHITECTURE.md` §4): the chart
  deploys and owns its **own** Postgres/Redis/RustFS/SmithDB resources inside the
  `langsmith` namespace. ClickHouse is explicitly disabled (`clickhouse.enabled: false`)
  in favor of SmithDB — see `ARCHITECTURE.md` §5b/§5c for that decision. The standalone
  `infra/modules/postgres|redis|minio|clickhouse` datastore modules this install used to
  optionally wire against were deleted outright on 2026-12-10; don't look for them.
- SCC/SELinux prerequisites for every bundled StatefulSet (the `privileged`
  `ClusterRoleBinding` + matching `securityContext` pattern) are documented once, in
  `SCC_PATTERNS.md` — follow that instead of the per-component detail that used to live
  in §5 of this file.
- Pull the chart locally so you can inspect its actual default `values.yaml` before
  layering overrides on top:
  ```bash
  helm repo add langchain https://langchain-ai.github.io/helm/  # if not already added
  helm repo update
  helm pull langchain/langsmith --version 0.18.23 --untar \
    --untardir helm/values/langsmith-chart-v18
  ```
  Diff this against the checked-in `values-v18.yaml` any time the chart line changes —
  that's the whole point of keeping it on disk instead of trusting memory of what the
  chart's defaults are. **Pin the exact patch** (`0.18.23`), never a `~`/`^` range — see
  `CLAUDE.md`'s "Chart versioning" section for why.

---

## 2. The three-layer values file convention

```
helm/values/values-v18.yaml          # checked in — chart-line-specific, no secrets
        ↓ layered with
helm/values/langsmith-secrets.auto.yaml   # gitignored — Terraform-generated overlay
        ↓
helm upgrade --install ...
```

Why it's split this way:

- **One consolidated file per chart line, not base + generic overrides.**
  `values-v18.yaml` carries every non-secret setting for this specific chart version —
  OpenShift Route/SCC settings, `storage.storageClassName: local-path`, the real
  `config.hostname`/`orgName`/`authType`. When the chart line moves (v14 → v15, say),
  the convention is: copy this file to a new `values-v<NN>.yaml` and diff it against
  the new chart's own default `values.yaml` for anything that changed upstream,
  rather than trying to maintain one file that has to work across chart versions.
  This file is safe to commit — it deliberately holds **no** secret fields.
- **Secrets never touch a checked-in file.** `langsmithLicenseKey`, `apiKeySalt`,
  `basicAuth.jwtSecret`, and `basicAuth.initialOrgAdminPassword` are the four secret
  fields the chart itself exposes under `config.*`/`config.basicAuth.*`. Terraform's
  `local_sensitive_file.langsmith_license_values` resource
  (`infra/main.tf`) renders exactly those four fields, using the same field names/paths
  as the chart's own `values.yaml`, from four plain Terraform variables
  (`langsmith_license_key`, `langsmith_api_key_salt`, `langsmith_jwt_secret`,
  `langsmith_admin_password` — see `infra/variables.tf`), sourced from a gitignored
  `secrets.auto.tfvars`. It writes the result to
  `helm/values/langsmith-secrets.auto.yaml` with `file_permission = "0600"`. This file
  is itself gitignored (per `CLAUDE.md`'s Secrets and state section) — it exists only
  on disk, regenerated by `terraform apply` whenever those four variables are set.
  Note this resource isn't gated behind any of the three numbered applies — it's a
  standalone `terraform apply` (or `apply -target=local_sensitive_file.langsmith_license_values`)
  you run once the four secret tfvars are populated, independent of cluster state.
- **Helm layers both `-f` files at install time**, later files overriding earlier ones
  field-by-field — so the secrets overlay only needs to carry the four fields above,
  not a full copy of `values-v14.yaml`.

---

## 3. The install command

**The current, live-verified install/upgrade command is in the "v18 upgrade"
subsection further below** (under §6, but after §7/§8 in document order — keep
scrolling past Autoscaling and LangGraph Platform to find it) — it's the one actually
running on this cluster (chart `0.18.23`, `values-v18.yaml`), and keeping a single copy
there avoids this section silently going stale again the way its old `0.14.6` command
did. This section used to duplicate that command against chart 0.14.6/
`values-v14.yaml`; don't copy that version, it's long superseded.

**`make deploy` (`helm/scripts/deploy.sh`) runs that command** — rewritten 2026-12-10;
it used to layer `values-overrides.yaml` for Tier 2/3 external Postgres/Redis and never
matched this install. It adds one gitignored overlay between `values-v18.yaml` and the
secrets file, `langsmith-cluster.auto.yaml`, carrying `config.hostname` and the ingress
TLS host from `hostname` in `infra/terraform.auto.tfvars` (a no-op when they match
`values-v18.yaml`), installs KEDA first when its CRDs are missing (§7), and refuses a
`~`/`^` chart version. Running Helm by hand per §6 still works.

**Historical note (2026-09-23 install, chart 0.14.6, original single-node cluster):**
app-tier pods reached `ContainerCreating` within ~10s of the install starting; bundled
datastore pods (postgres/redis/clickhouse, as they were at the time) lagged behind —
expected, StatefulSets typically trail stateless Deployments, not itself a symptom of
§5's PVC issue unless still missing well after app pods go `Running`.

---

## 4. Verification

```bash
# Pods: everything in the langsmith namespace should reach Running/Ready.
# On a bundled install this includes the chart's own postgres/redis/RustFS/SmithDB
# pods, not just the langsmith backend/frontend/queue pods. ClickHouse is disabled
# on this cluster (SmithDB replaces it) — don't expect a clickhouse pod here.
kubectl get pods -n langsmith

# PVCs: every bundled datastore's PVC must be Bound, not Pending — Pending here is
# the single most common failure mode on this cluster (see §5).
kubectl get pvc -n langsmith

# Route: OpenShift-specific — the chart's `route.enabled: true` (values-v14.yaml)
# creates this instead of a plain Ingress (ingress.enabled: false).
kubectl get route -n langsmith

# End-to-end: resolve the Route hostname and confirm the UI serves over HTTPS with a
# valid cert (the letsencrypt-prod ClusterIssuer from Step 3 of E2E_WALKTHROUGH.md).
curl -sk -o /dev/null -w "%{http_code}\n" "https://$(kubectl get route langsmith -n langsmith -o jsonpath='{.spec.host}')"
```

`helm upgrade --install ... --wait` returning success is **not** sufficient
verification by itself — `SESSION_LOG.md`'s Step 4 entries found `--wait`-style
rollout checks passing/failing independently of whether PVCs were actually `Bound`;
always check `kubectl get pods` / `kubectl get pvc` directly.

**Historical — confirmed final state, v14 (chart 0.14.6), 2026-09-24, original
single-node cluster (predates the 2026-10-23 3-node rebuild):** every pod in `langsmith`
Running/Ready simultaneously — Postgres, Redis, ClickHouse, `langsmith-backend` (x2),
`langsmith-platform-backend` (x3), `langsmith-ingest-queue` (x3), `langsmith-ace-backend`,
`langsmith-queue`, `langsmith-frontend`, `langsmith-playground` — plus both migration
hook jobs and a fresh `auth-bootstrap` hook job all `Completed`. This is the first time
all night everything was green at once, after the ResourceQuota fix (§5), the
privileged-SCC fix applied to all three bundled datastores (§5), and the pre-upgrade
hook deadlock recovery (§5). Reached by way of one more instance of a pattern already
noted twice in §5 — **a StatefulSet/pod spec change alone does not make Kubernetes
recreate an already-running pod**: after Redis's own privileged-SCC fix landed, `redis-0`
itself needed a forced pod delete to actually pick it up (a `kubectl rollout restart`
did not, in this instance) — and, downstream of that, `langsmith-backend` (x2) and
`langsmith-ingest-queue` (x3) had already crashed on Redis's stale `MISCONF` error and
needed their **own** forced pod deletes afterward to get a fresh connection attempt
once Redis was actually healthy. A component's own dependents don't automatically
retry just because the thing they depend on recovered — check for anything that
crashed on the same root cause and cycle it explicitly, not just the component you
directly fixed.

---

## 5. Known issues to check for

These were originally carried over from the now-deleted standalone
`infra/modules/postgres|clickhouse` datastores (see `SESSION_LOG.md`'s Step 4 history)
— expect the **same** failure classes on the chart's bundled StatefulSets (Postgres/
RustFS/SmithDB today; ClickHouse is disabled on this cluster), since they sit on the
same `local-path` StorageClass and SCC/SELinux environment regardless of which specific
component is running.

**ResourceQuota too small for bundled mode — recurring, not a one-off (namespace
quota, not SELinux/SCC). Expect to revisit this every time a new standalone component
gets enabled, not just once at first install:**
- Symptom: bundled Postgres/Redis/ClickHouse (or, later, any standalone component's
  own postgres/redis pair) StatefulSets exist (`kubectl get statefulset -n langsmith`
  shows them), but they have **zero pods** — there's nothing to check pod logs on,
  which is the tell that distinguishes this from the PVC/SELinux issue below (that one
  gets as far as a pod, then fails inside it). The real signal is on the StatefulSet
  itself: `kubectl describe statefulset <name> -n langsmith` shows repeated
  `FailedCreate` events, e.g. `exceeded quota: langsmith-quota,
  requested: limits.memory=..., used: limits.memory=..., limited:
  limits.memory=32Gi` (or the `limits.cpu` equivalent).
- Root cause: `module.k8s_bootstrap`'s `langsmith_quota` variable
  (`infra/modules/k8s-bootstrap/variables.tf`) defaults to
  `requests_cpu=8/requests_memory=16Gi/limits_cpu=16/limits_memory=32Gi/pods=40`. That
  default was sized assuming Postgres/Redis/ClickHouse run **externally**, each in
  their own namespace with their own `datastore_quota` (the standalone
  `infra/modules/postgres|redis|clickhouse` built earlier) — with only the LangSmith
  app tier sharing the `langsmith-quota`. Chart 0.14's "all bundled services" install
  instead puts its **own** Postgres/Redis/ClickHouse StatefulSets inside the
  `langsmith` namespace too, on top of the app tier, so the default quota is
  undersized for what's actually running in bundled mode — and every additional
  standalone component enabled afterward (Insights, Polly, Fleet — each with its own
  bundled postgres+redis pair, per §6) adds to that same namespace-wide quota again.
- Fix: override `langsmith_quota` explicitly in `infra/main.tf`'s `module
  "k8s_bootstrap"` block (not by editing the module's own default — this is a
  bundled-mode-specific override, not a new baseline for every install). Confirmed
  across three separate occurrences on this cluster, each triggered by adding more
  bundled workload to the same namespace:
  1. First bump (core Postgres/Redis/ClickHouse only): `limits_cpu=24` alone wasn't
     enough once Redis and ClickHouse joined Postgres in the same quota (needed ~35
     for `limits.cpu` alone — app tier + postgres ≈ 23, redis ≈ 4, clickhouse ≈ 8);
     landed at `requests_cpu=20 / requests_memory=64Gi / limits_cpu=48 /
     limits_memory=96Gi / pods=60`.
  2. Second bump (enabling Insights + Polly, each with their own bundled
     postgres+redis, on the v15 hop): raised again to `limits_cpu=64 /
     limits_memory=160Gi / requests_cpu=24 / requests_memory=80Gi / pods=80` — this
     time sized more generously in one step rather than iterating in small
     increments, having already learned from the first bump that undershooting just
     means a third round-trip.
  3. **Enabling a further standalone component (Fleet) did not require a third
     separate bump** — the second bump's headroom already covered it, confirming the
     "size generously up front" lesson from bump 2 rather than tracking quota per
     component 1:1.
  `limits.cpu` is deliberately overcommitted well past the strict minimum each time —
  it's a compressible resource that throttles rather than OOMs, so headroom there is
  cheap; `limits.memory` is not, size it closer to actual measured need. **General
  rule for future hops:** before enabling any new standalone component (or before a
  chart-line hop that changes a component's own defaults), re-check the current quota
  against what the new component actually needs, rather than assuming the existing
  quota still has headroom. After changing the quota,
  each of the three affected StatefulSets needs an explicit
  `kubectl rollout restart statefulset/<name> -n langsmith` — the StatefulSet
  controller enters an exponential backoff after repeated `FailedCreate` events and
  does **not** retry immediately just because the quota changed underneath it; waiting
  it out is slower than forcing the restart.

**Node CPU exhaustion during a rolling upgrade — genuinely distinct from the
ResourceQuota issue above (physical scheduling capacity, not a policy limit), first
seen on the v15 hop. Recorded against the original single-node (SNO) cluster, before
the 2026-10-23 rebuild to 3 nodes — the specific "nowhere else to schedule" root cause
below no longer applies as literally written, but the general class (old+new pod
generations briefly needing double capacity during a rollout) can still bite on a
capacity-constrained node even with 2 others available, just less often:**
- Symptom: pods stuck `Pending` with `0/1 nodes are available: 1 Insufficient cpu` in
  their events, alongside `kubectl describe node` showing CPU allocation near or at
  100% of requests. Easy to mistake for the ResourceQuota issue above at a glance —
  the distinguishing check is `kubectl describe node` (real node capacity) vs.
  `kubectl describe statefulset`/`FailedCreate quota events` (namespace policy limit);
  this one is the node-capacity kind.
- Root cause: this module's SNO cluster is a **single node** — there is no second
  node to schedule onto when requests exceed real capacity, unlike a multi-node
  cluster where the scheduler just picks a different one. Default chart replica
  counts (3x each for `backend`/`platform-backend`/`ingest-queue`) were already
  generous for a single-node POC; adding the three new standalone stacks (Fleet/
  Insights/Polly, each with their own postgres+redis) on top pushed real demand past
  what the node can actually schedule. It gets worse specifically **during** a rolling
  upgrade: Kubernetes keeps old-generation pods running (and holding their capacity)
  until new-generation pods reach `Ready` — so old and new pods briefly coexist,
  needing capacity for *both* generations at once, which can deadlock a
  capacity-constrained single node entirely (new pods can't schedule without capacity
  the old ones are holding; old ones won't terminate until new ones are Ready).
- Fix: `kubectl scale deployment <name> --replicas=1` on the over-replicated
  components (`backend`, `platform-backend`, `ingest-queue`) — a single-node POC
  doesn't need 3 replicas of anything, this module's whole point being one SNO node,
  not HA. Reducing replica count permanently frees enough real capacity for the
  rolling update to actually converge rather than deadlock. Consider setting these
  replica counts explicitly and low in `values-v<NN>.yaml` itself once a chart line is
  confirmed stable here, rather than relying on the chart's own (multi-node-oriented)
  defaults and fixing it reactively on every hop.
- **A real, mundane knock-on effect worth knowing about, so it isn't mistaken for a
  separate bug:** while old and new backend pods coexisted during this exact
  capacity crunch, `/info` (or any endpoint reflecting the running version)
  intermittently reported the **old** chart version — because the old pod was still
  alive and still in the Service's round-robin endpoint list. This is not a proxy or
  response-caching bug; it resolved immediately, with no other change, once the old
  pod actually terminated (a direct consequence of the replica-count fix above freeing
  capacity so the new pod could reach `Ready`). If `/info` seems "stuck" on a stale
  version mid-rollout, check `kubectl get pods` for an old-generation pod still
  `Running` before suspecting anything more exotic.
- **Confirmed recurring — not a one-off from the v15 hop specifically.** Hit again on
  an otherwise small, innocuous change: an env-var-only `helm upgrade` to wire up the
  LLM Auth Proxy (`LLM_AUTH_PROXY_SETUP.md` Steps 1–2, no new replicas or components
  added). `backend`, `fleet-tool-server`, and the standalone Fleet api-server all hit
  `Progress deadline exceeded` mid-rollout — same underlying old+new-generation
  capacity coexistence problem, just triggered by a rollout of *existing* deployments
  rather than newly-added ones. **General takeaway: any rollout that replaces pods
  in place — not just one that adds new components or replicas — can trigger this on
  a capacity-constrained single node,** since the old/new coexistence during the
  rollout itself is the actual trigger, independent of what the change contains.
  This time, waiting on the Deployment controller's own old-pod-drain timing did not
  resolve it (the deadlock doesn't self-clear on a genuinely capacity-constrained
  node); the working fix was to force-free capacity directly:
  `kubectl scale rs <old-generation-replicaset> --replicas=0` on the specific stuck
  old ReplicaSet(s) — more direct than scaling the Deployment itself, since it
  targets exactly the old-generation pods holding capacity without touching the
  Deployment's own desired-replica-count/rollout state.

**Stuck `pending-upgrade` lock after an interrupted `helm upgrade` — every subsequent
`helm upgrade`/`helm rollback` fails immediately with "another operation
(install/upgrade/rollback) is in progress," even though nothing is actually running:**
- Cause: any interruption of a `helm upgrade` mid-flight — lost network to the API
  server (confirmed cause here: an SSH tunnel to the API server dropped mid-upgrade,
  an unrelated networking hiccup, not anything app-specific), a killed process, a
  timeout — leaves the release's history recorded as `pending-upgrade` for that
  revision. Helm's lock check reads this status from the release history itself (the
  `sh.helm.release.v1.<release>.v<N>` Secret in the release's namespace), not from any
  live process — so once a revision is stuck in this state, Helm keeps refusing new
  operations indefinitely, with nothing to actually wait out.
- **Failed detour, don't waste time on it:** patching just the Secret's
  `status=pending-upgrade` **label** has no effect. Helm doesn't read the label as
  authoritative — the real status lives inside the compressed release blob in
  `data.release` on that same Secret, which a label-only patch never touches.
- Fix: identify the stuck revision (`helm history <release> -n <namespace>` — the
  `pending-upgrade` row) and delete that specific revision's Secret entirely:
  `kubectl delete secret sh.helm.release.v1.<release>.v<N> -n <namespace>`. This is
  safe — it's only Helm's own bookkeeping/history for that one revision, not a live
  Kubernetes resource the running workloads depend on — and unblocks new
  `helm upgrade` attempts immediately. Don't delete other revisions' history Secrets
  while doing this; only the specific stuck one.

**PVC stuck `Pending`, local-path-provisioner helper pod `CrashLoopBackOff` or looping
`mkdir: ... Permission denied`:**
- Symptom: `kubectl get pvc -n langsmith` shows `Pending` past the point every other
  resource is ready; `kubectl get pods -n local-path-storage` shows a
  `helper-pod-create-pvc-*` pod erroring on `mkdir`.
- It's probably: an SELinux AVC denial disguised as a generic permission error — SCC
  admission (`runAsUser`/`runAsGroup: 0`) grants root DAC access but **not** an
  unconfined SELinux context (`spc_t`) on RHCOS with SELinux enforcing. A direct
  `oc debug node` write to the same host path succeeding (while the provisioner still
  fails) confirms this is SELinux, not a plain Unix permission bug.
  Fix: confirm `infra/modules/k8s-bootstrap/main.tf`'s `helperPod.yaml` still has
  `securityContext = { privileged = true }` on the container spec (alongside the
  pod-level `runAsUser`/`runAsGroup: 0`) — this was already fixed there once; if it
  regresses, that's the fix to reapply. Recovery after any config change: re-apply
  `module.k8s_bootstrap`, then delete the stuck `helper-pod-create-pvc-*` pods so the
  provisioner retries clean (no need to delete the PVCs themselves).

**General rule, confirmed across every bundled StatefulSet needing persistent storage
on this cluster (originally Postgres/ClickHouse/Redis; the same pattern was later
confirmed again for RustFS and SmithDB too): every one of them needs the
privileged-SCC treatment, and the symptom can be delayed rather than immediate (Redis's
first background save, not pod startup) — apply the fix up front to every bundled
component, don't wait to discover it one at a time.** The provisioner's helper pod
creates the host directory under `privileged` SCC (unconfined SELinux, `spc_t`); any
workload pod running under a different, less-permissive SCC can't write into a
directory whose SELinux MCS category (or owning UID) doesn't match — a root
`runAsUser` alone is not enough, this is an SELinux confinement problem, not a plain
Unix DAC one.

**The full recipe (which SCC binding + which values.yaml keys, per component) is
consolidated in `SCC_PATTERNS.md` — follow that instead of reconstructing it here.**
This file used to carry the complete Postgres/ClickHouse/Redis walkthrough inline;
it's been superseded by that single reference doc so the pattern isn't maintained in
two places. The two distinct symptom shapes worth knowing before you go look it up:
- **Immediate, at StatefulSet/pod startup:** `chmod: changing permissions of
  '<data dir>': Permission denied`, or `Necessary directory '<data dir>' isn't
  accessible by user with id '<arbitrary namespace UID>'`.
- **Delayed, only on first disk write:** Redis looked healthy at startup, then hit
  `MISCONF Redis is configured to save RDB snapshots, but it's currently unable to
  persist to disk` on its first background save — rule out real disk exhaustion first,
  but if there's plenty of free space, suspect the same SELinux pattern just delayed.
  This can cascade into dependent components (e.g. `langsmith-ingest-queue` crashing
  on the same Redis failure) — a downstream symptom, not a separate bug.

**MinIO — fully superseded, not just "not applicable."** MinIO doesn't exist anywhere
in this install any more: the standalone `infra/modules/minio` module was deleted
outright on 2026-12-10, and the chart's own bundled blob storage is RustFS (added in
chart 0.18, see §6's v18 section), not MinIO. If you're troubleshooting a blob-storage
image-pull error on this cluster, it's a RustFS problem, not a MinIO one — don't reach
for the old MinIO retag fix.

**`terraform apply` on `local_sensitive_file.langsmith_license_values` fails or
produces an empty/stale overlay:** confirm all four
`langsmith_license_key`/`langsmith_api_key_salt`/`langsmith_jwt_secret`/
`langsmith_admin_password` variables are actually set (via `secrets.auto.tfvars`, not
left as unset `sensitive` variables prompting interactively mid-run) before re-running
Helm — a stale or partially-empty `langsmith-secrets.auto.yaml` will install cleanly
but leave the org unusable (no license, or a login that silently fails against an
empty JWT secret / admin password).

**`helm upgrade` fails on a pre-upgrade hook waiting for a component that itself needs
the fix the upgrade would apply (chicken-and-egg deadlock):**
- Symptom: `helm upgrade` errors with something like `pre-upgrade hooks failed:
  resource Job/langsmith/langsmith-backend-ch-migrations not ready ... Timeout
  reached. ClickHouse is not ready`. Chart 0.14's `langsmith-backend-ch-migrations`
  job carries `helm.sh/hook: post-install, pre-upgrade` — it runs **before** the
  upgrade's main StatefulSet manifests are even applied, and it blocks until
  ClickHouse (or another datastore it depends on) reports ready.
- It's probably: the datastore is still on the *old*, broken spec — e.g. still
  missing the `privileged` SCC fix from earlier in this section — so it never becomes
  ready, the hook times out, and the whole `helm upgrade` aborts before it can apply
  the very manifest change that would fix the datastore. The fix and the hook are
  stuck waiting on each other.
- Fix: break the cycle by manually syncing the affected StatefulSet(s) back to Helm's
  own intended spec, bypassing the stuck hook, **then** retry `helm upgrade`. The safe
  way to do this (confirmed working, after the `kubectl patch` mistake below) is:
  1. `helm get manifest <release> -n <namespace>` — this is Helm's own fully-rendered
     output, so it already reflects `values-v14.yaml`'s security-context settings
     correctly; there is no need to hand-write or reconstruct anything.
  2. Extract each affected StatefulSet's full block from that output (grep for
     `kind: StatefulSet`, slice from its `apiVersion: apps/v1` line to the next `---`
     separator) — the **complete** manifest, not a fragment.
  3. `kubectl apply -f` that extracted manifest directly. This is a legitimate way to
     manually sync a live object back to a Helm release's intended state when a stuck
     hook is blocking Helm itself from doing it — it is not a partial patch of any
     kind, so it carries none of the `kubectl patch --type merge` risk below.
  4. `kubectl rollout restart statefulset/<name> -n <namespace>` — confirmed as a
     recurring necessary step all through this run: a StatefulSet does **not**
     auto-recreate its existing pod(s) just because its spec changed underneath them;
     the restart is what actually makes the pod pick up the restored spec.
  5. Confirm the pod(s) reach Running/Ready **outside of Helm entirely** before
     retrying `helm upgrade`. On retry, the pre-upgrade hook succeeds immediately
     since the real dependency is now healthy, and Helm should find no drift to
     reconcile (it's re-applying its own already-correct rendered manifest) — worth
     confirming with a `helm diff` or by watching the upgrade's own plan output rather
     than assuming.
  6. **Expect the retried `helm upgrade` to need `--force-conflicts` once.** Step 3's
     `kubectl apply` (client-side-apply, the default) claims field-manager ownership
     of whatever it touches. Helm's own apply then refuses to overwrite fields it no
     longer owns, and the retry fails with a field-manager conflict, e.g.
     `conflict with "kubectl-client-side-apply" ...
     .spec.template.spec.containers[name="clickhouse"].resources.limits.cpu`. This is
     expected fallout from step 3's manual intervention, not a new bug. **Note:**
     `--force`/`--force-replace` is the wrong flag here and will error outright
     (`cannot use server-side apply and force replace together`) on a release using
     server-side apply (SSA) — the correct flag for an SSA field-manager conflict is
     `helm upgrade --force-conflicts` (confirmed via `helm upgrade --help`), which
     lets Helm reclaim ownership of the conflicting fields instead of forcing a
     replace. This should only be needed on the one retry immediately after a manual
     `kubectl apply` recovery, not on ordinary upgrades.

**`kubectl patch --type merge` on a `containers` array silently wipes the rest of the
container spec — use `strategic` (kubectl's own default) or `--type=json` instead:**
- This is a genuine, easy-to-miss footgun, not just a style preference — flagging it
  explicitly because it caused real, silent data loss on a live StatefulSet during
  the hook-deadlock recovery above.
- What happens: JSON Merge Patch (RFC 7386, `--type merge`) treats any array field —
  including `spec.template.spec.containers` — as atomic: it replaces the **whole
  list** with whatever the patch specifies, it does not merge list entries by key.
  A patch intended to add just `containers[0].securityContext` silently drops that
  container's `image`, `env`, `volumeMounts`, `ports`, `probes`, and `resources` —
  anything not explicitly repeated in the patch — with no error and no warning. The
  StatefulSet looks patched successfully; the next rollout is what breaks, and by
  then the original spec is already gone from the live object.
- Recovery, if this already happened: pull the last-known-good full container spec
  from a source that still has it — `helm get manifest <release> -n <namespace>` for
  a Helm-managed resource — and reconstruct the container block in full rather than
  patching around the gap.
- Correct approach going forward: use `kubectl patch --type strategic` (kubectl's own
  default when `--type` is omitted — don't override it to `merge` for anything
  touching a `containers` array) which merges list entries by their `name` key
  correctly, or `kubectl patch --type=json` with a precise path (e.g.
  `/spec/template/spec/containers/0/securityContext`) to touch only the exact field
  needed with zero risk to the rest of the container spec.

---

## 6. Multi-hop chart upgrades (moving across chart lines in place)

This module's own convention (§2, and `CLAUDE.md`'s "pin the chart *line*, never
hand-jump it") is one values file per chart line, upgraded in place with
`helm upgrade --install` rather than reinstalled from scratch. Hopping multiple lines
in sequence (e.g. v14 → v15 → v16) rather than jumping straight to the newest is safer
on a bundled install specifically, since each hop can change the bundled
sub-charts' own defaults (storage, quotas, security contexts) independently of
anything this module's Terraform controls — and any surprise those changes cause is
easier to isolate one hop at a time.

At each hop:

1. **Pull and diff the new chart's own `values.yaml`** the same way §1 describes for
   the first install (`helm pull langchain/langsmith --version <new> --untar
   --untardir helm/values/langsmith-chart-v<NN>`), and diff it against the *previous*
   line's untarred copy — not against this module's own `values-v<NN>.yaml` — to see
   what upstream actually changed.
2. **Copy `values-v<NN>.yaml` forward** to a new `values-v<NN+1>.yaml` per §2's
   convention, then apply only the deltas the diff in step 1 actually calls for. Don't
   carry forward a setting that no longer exists upstream, and don't skip a new
   required field just because the previous line didn't have it.
3. **Re-run `helm upgrade --install`** against the new version and the new values
   file (still layered with `langsmith-secrets.auto.yaml` — the secret overlay format
   itself doesn't change between chart lines unless the diff in step 1 says the chart
   renamed one of the four secret fields).
4. **Re-verify §4 and re-check §5's failure classes from scratch at every hop, not
   just the first install** — none of them are one-time fixes:
   - **ResourceQuota (§5):** each hop can change what the bundled sub-charts actually
     request/limit (different default resource requests, or the chart adding/removing
     a bundled component entirely). Don't assume the quota sized for one line still
     covers the next one — re-check `kubectl describe statefulset` for `FailedCreate`
     quota events after every hop, the same way as the first install.
   - **PVC binding / `storageClassName` (§5's SELinux entry, plus a related but
     distinct gotcha):** a chart upgrade can introduce or rename bundled-datastore
     values keys that need an explicit `storageClassName` set (defaulting to `""`
     under this module's `storage.storageClassName: local-path` setting doesn't
     always propagate to every sub-chart's own PVC template — some ship their own
     separate storage-class key per component). A PVC stuck `Pending` after a hop,
     with no local-path-provisioner helper-pod error at all, is more likely this than
     the SELinux issue in §5 — check for a missing/blank `storageClassName` on the
     specific component's values keys before chasing SELinux again.
   - **Security context compatibility:** re-confirm `values-v<NN+1>.yaml`'s
     `containerSecurityContext`/`podSecurityContext` block (carried forward from
     `values-v14.yaml`, written for OpenShift's restricted SCC) still matches
     whatever securityContext keys the new chart line's bundled sub-charts expect —
     upstream can rename or add these per component between lines.
   - **Values-schema renames don't always line up with the hop number you'd expect.**
     Confirmed on the v14→v15 hop: the chart's Insights/Polly config moved from
     nested `config.insights`/`config.polly` to top-level `insights:`/`polly:` blocks
     at **0.15.1** specifically — one full patch version before 0.15.17 (the target
     of this hop), and a full minor line before 0.16 (which is where the separate,
     unrelated `agent-bootstrap`-deprecation mechanism change lands). Don't assume a
     schema-breaking rename lines up with the major hop boundary you're planning
     around — the chart's own `values.yaml`/schema (step 1's diff) is the source of
     truth for exactly which patch version introduced a given rename, not the hop
     you're colloquially calling "v15" or "v16." The old nested form isn't silently
     ignored either — the chart's schema validation actively rejects it (`config.polly
     is no longer supported ... removed in chart 0.15.1`), so this surfaces as a hard
     `helm upgrade`/`helm template` error, not a silently-dropped setting.
   - **A component enabling itself by default partway through a chart's history is a
     distinct trap from all of the above** — confirmed on the same v14→v15 hop:
     `insights.enabled`/`polly.enabled` both default to `true` in 0.15.17 (only
     `fleet.enabled` still defaults `false`), and the chart's own schema validation
     requires an `encryptionKey` (Fernet key) for each once enabled. Nothing in the
     previous chart line's values file would have flagged this, since the components
     didn't exist there — it only surfaces because upgrading silently turns them on.
     **Always dry-run `helm template` (or `helm upgrade --dry-run`) against the new
     chart version before touching the live cluster** — this is what caught it here,
     ahead of a live failure. If a newly-enabled component needs a generated secret
     value, add it the same way as the existing four secret fields in §2: a new
     Terraform variable, sourced from `secrets.auto.tfvars`, added to the same
     `local_sensitive_file.langsmith_license_values` overlay resource — generate an
     actual Fernet key for this specific case
     (`python3 -c "from cryptography.fernet import Fernet;
     print(Fernet.generate_key().decode())"`), don't fabricate a placeholder string.
     Add new keys at whatever nesting level the *target* chart version's schema
     expects (here, top-level `insightsEncryptionKey`/`pollyEncryptionKey`-style keys,
     matching the `insights:`/`polly:` top-level schema above — not nested under
     `config:` the way the original four fields were).
   - **Editing `secrets.auto.tfvars` (or any `.tfvars`/config file) by hand — verify
     the file ends in a newline before appending with `>>`.** A real mistake made on
     this hop: appending two new lines via shell redirection without checking for a
     trailing newline glued the new line onto the end of the previous value (e.g.
     `..."Imago72!"langsmith_insights_encryption_key = ...`), producing a Terraform
     parse error (`Missing newline after argument`) that reads as a syntax problem
     with the *new* line when the actual defect is the *previous* line's missing
     terminator. Prefer the `Edit` tool (or any editor that handles this correctly)
     over blind `>>` redirection for exactly this reason.
5. **Only advance to the next hop once the current one is fully stable** per §4 (pods
   Running/Ready, PVCs Bound, Route serving) — don't queue up multiple `helm upgrade`
   commands back to back without verifying in between; a failure surfaced two hops
   later is much harder to attribute to the right chart version.

This section documents the upgrade *mechanics* only. Any specific customer's actual
migration history, chart versions in use, or already-diagnosed issues belong in that
customer's own engagement folder (`accelerate_customers/<Customer>/` per this repo's
Meeting Recording Protocol), not in this module's own generic docs — matching the
same "no customer names/references" convention `SESSION_LOG.md` already states for
itself.

---

### v16 upgrade — completed and verified stable on this cluster

**Update: this hop is done, not just prepped.** Everything below this note was
originally written as prep work (chart pulled, `values.yaml`/`templates/validate.yaml`
diffed against 0.15.17, a draft `values-v16.yaml` produced) before the upgrade had
actually been run — that diff-based analysis is left in place below since it's still
the accurate explanation of *why* each change was needed, but the upgrade itself has
since been applied and confirmed stable: `insights.enabled` was set via the correct
top-level key (Fleet stayed disabled, matching this cluster's actual configuration),
`backend`'s startup-probe fix carried forward from the v15 stabilization work, and the
native LLM Auth Proxy config keys (`config.signingJwks`/`config.llmAuthProxyIssuer` —
see item 5's original prep note and `LLM_AUTH_PROXY_SETUP.md`) are wired in and
confirmed working end-to-end, replacing the manual `platformBackend.deployment.extraEnv`
wiring used on v14/v15.

Findings below were originally confirmed by pulling the real chart (`helm pull
langchain/langsmith --version 0.16.33 --untar --untardir
helm/values/langsmith-chart-v16`, the latest stable 0.16.x at the time this was
written) and diffing its `values.yaml` and `templates/validate.yaml` directly against
the 0.15.17 chart already pulled at `helm/values/langsmith-chart-v15/`. The
`helm/values/values-v16.yaml` produced from that diff is no longer a draft — it is the
file actually applied and confirmed running.

**1. Image consolidation — confirmed via `templates/validate.yaml`'s new hard-fail
checks, broader than "just 3 images":**

```yaml
# BEFORE (0.15.x) — separate image keys, each independently overridable:
images:
  hostBackendImage:
    repository: "docker.io/langchain/hosted-langserve-backend"
    tag: "0.15.24"
  platformBackendImage:              # aka "go-backend"
    repository: "docker.io/langchain/langsmith-go-backend"
    tag: "0.15.24"
  playgroundImage:
    repository: "docker.io/langchain/langsmith-playground"
    tag: "0.15.24"
  fleetToolServerImage:
    repository: "docker.io/langchain/agent-builder-tool-server"
    tag: "0.15.24"
  fleetTriggerServerImage:
    repository: "docker.io/langchain/agent-builder-trigger-server"
    tag: "0.15.24"

# AFTER (0.16.x) — all five consolidate onto the one existing backend image.
# Setting any of the five keys above now hard-fails helm template/upgrade:
# "images.<key> is deprecated: this workload now runs on the consolidated
# backend image. Configure images.backendImage instead."
images:
  backendImage:
    repository: "docker.io/langchain/langsmith-backend"
    tag: "0.16.66"
```

The underlying Deployments (`host-backend/`, `platform-backend/`, `playground/`,
fleet's tool-server/trigger-server) still exist as separate workloads with their own
top-level values blocks (`hostBackend:`, `platformBackend:`, replica counts, etc.) —
only the *image* they pull changed, not the Deployment topology. `agentBuilderToolServerImage`/`agentBuilderTriggerServerImage` (the pre-Fleet-rename key names) are deprecated the same way.

**2. `insights.*` → `engineInsightsAgent.*` — confirmed exact key paths:**

```yaml
# BEFORE (0.15.x):
insights:
  enabled: true
  encryptionKey: ""
  postgres:
    statefulSet:
      persistence:
        storageClassName: ""
  redis:
    statefulSet:
      persistence:
        storageClassName: ""

# AFTER (0.16.x): insights.enabled and insights.encryptionKey stay put.
# Everything else (namePrefix, apiServer, queue, postgres, redis) moves to a
# new shared engineInsightsAgent block — validate.yaml hard-fails with
# "insights.<key> has moved to engineInsightsAgent.<key>" if left under insights.
insights:
  enabled: true
  encryptionKey: ""
engineInsightsAgent:          # shared by BOTH the Insights and the new Engine feature
  postgres:
    statefulSet:
      persistence:
        storageClassName: ""
  redis:
    statefulSet:
      persistence:
        storageClassName: ""
```

`images.insightsAgentImage` (langsmith-clio) is also removed — replaced by
`images.engineInsightsAgentImage` (`docker.io/langchain/langsmith-insights-engine`);
the chart explicitly no longer supports langsmith-clio. `fleet.*`/`polly.*` key
paths are **unchanged** at 0.16.0 (only Insights moved).

**3. New `backend.backfillCheck` pre-upgrade hook Job** (chart default:
`enabled: true`) — runs `./backfill_check_entrypoint.sh` on the consolidated
backend image as a `helm.sh/hook: pre-upgrade` Job before any schema migration
runs, and blocks the upgrade if unfinished backfills are outstanding
(`backoffLimit: 0`, intentionally no retry — the operator must resolve the
blocker and re-attempt). No IAM-auth annotation requirement was found on this
job specifically in the chart templates — confirm this against the actual
upgrade attempt rather than assuming, since a customer's own IAM-auth setup on
dependent services (e.g. external Postgres) could still separately affect it.

**4. New `engine.*` block** (LangSmith "Engine" feature, `enabled: false` by
chart default) — shares the `engineInsightsAgent` deployment with Insights.
Needs `engine.encryptionKey` (Fernet key, must match smith-go's
`ISSUES_AGENT_ENCRYPTION_KEY`), `sandboxes.enabled: true`, and an externally
reachable `config.hostname` if ever turned on. Not enabled in the draft
`values-v16.yaml`.

**Checklist — status on this cluster's completed v15→v16 upgrade:**
- [x] Dry-run (`helm template` / `helm upgrade --dry-run`) against the real chart
      version first — this is what would catch any of the above on a real
      cluster before touching it live (same lesson as the v14→v15 hop above).
      Done before this upgrade was applied.
- [x] Remove any explicit overrides for `hostBackendImage`, `platformBackendImage`,
      `playgroundImage`, `fleetToolServerImage`, `fleetTriggerServerImage`,
      `agentBuilderToolServerImage`, `agentBuilderTriggerServerImage` — the chart
      will refuse to render if any are still set. Confirmed clean on this cluster
      (Fleet was never enabled here to begin with — see §6 — so the Fleet-specific
      keys were never a factor).
- [x] Move any `insights.namePrefix`/`apiServer`/`queue`/`postgres`/`redis`
      overrides to the equivalent `engineInsightsAgent.*` path. Moot on this
      cluster specifically — Insights was disabled via the correct top-level
      `insights.enabled: false` rather than migrated, since this cluster doesn't
      run it.
- [x] Point `images.engineInsightsAgentImage` at `langsmith-insights-engine`, not
      the old `langsmith-clio`. Confirmed via the applied `values-v16.yaml`.
- [ ] Confirm the `backend.backfillCheck` job's behavior on a real install with
      actual outstanding backfills, not just a clean POC cluster — this test
      cluster has nothing meaningful to backfill, so the job passing here isn't
      strong evidence it behaves the same on a customer's larger, older install.
      **Still open** — this cluster's own clean pass doesn't close this item for
      any other cluster; re-verify per-target.
- [ ] Check image-scanning/Cosign-signature verification policy compatibility —
      0.16.x images ship Cosign signatures + SBOM attestations; confirm this
      doesn't conflict with any admission policy in the target cluster. **Still
      open** — not exercised on this cluster, since it has no image-scanning
      admission policy to conflict with in the first place; a target cluster
      that does needs this checked independently.
- [x] Re-run all of §4/§5's verification steps from scratch per the general
      multi-hop guidance above — none of this is a substitute for that. Done;
      cluster confirmed stable post-upgrade.

---

## 7. Autoscaling: KEDA + HPA

**Source of truth for which service should use which mechanism:**
`support-workspace-setup/tutorial/block7_scaling.md` (separate repo) — a real,
detailed, actively-maintained internal doc covering exactly this question
(HPA vs. KEDA vs. fixed replicas per LangSmith service, with reasoning). This section
is a pointer to it plus this test cluster's own scaled-down convention, not a
duplicate of its content — read that doc for the general guidance and rationale.

**KEDA install (this cluster):** `kedacore/keda` chart, version `2.20.1`, installed via
`helm install` into its own `keda` namespace (separate from `langsmith`) — `make keda`
(`helm/scripts/install-keda.sh`), which `make deploy` also runs when the
`scaledobjects.keda.sh` CRD is missing. It must exist before the LangSmith install:
without it the install fails with `no matches for kind "ScaledObject" in version
"keda.sh/v1alpha1"` (hit on the 2026-12-10 rebuild). All 3
operator pods came up healthy immediately — no SCC/privileged-context issues, unlike
every bundled datastore component in §5. One compatibility note logged by KEDA itself
at install time: it's tested against Kubernetes 1.33+, and this cluster is on 1.27 —
noted as a known caveat to watch for, not something currently causing a problem.

**Applied per the tutorial's own service→mechanism mapping** (in `values-v15.yaml`,
replacing the earlier fixed `deployment.replicas: 1` workaround from §5's node-CPU-
exhaustion fix):
- **KEDA** (queue-depth-driven) on `queue` and `ingestQueue` — matches the tutorial's
  reasoning that Redis queue depth reacts faster than CPU to trace-ingestion bursts.
- **HPA** (CPU-based) on `backend` and `platformBackend`.

**This test cluster's own convention, deliberately different from the tutorial's own
numbers — document this distinction explicitly whenever copying values from the
tutorial doc onto this module:** every `minReplicaCount`/`maxReplicaCount` (KEDA) and
`minReplicas`/`maxReplicas` (HPA) is scaled down to **1/2**, not the tutorial's
production-oriented `3`/`10`. Using the tutorial's production numbers as-is would
immediately recreate the exact capacity crunch fixed in §5's "Node CPU exhaustion
during a rolling upgrade" entry. The original reasoning here (recorded on the v15 hop,
before the 2026-10-23 rebuild to 3 nodes) was that this was a single small SNO node,
not a production multi-node cluster — that specific framing is now outdated, but the
practical conclusion still holds: this is a small `Standard_D16s_v3` VM running 3
guest nodes plus every bundled datastore, not a production-sized multi-node cluster
with real headroom, so the scaled-down replica counts remain the right call for a
different reason than originally written. This is a deliberate, explicitly-commented
test-environment choice in `values-v15.yaml` itself, not an oversight or a case of
under-reading the tutorial's guidance.

---

## 8. LangSmith Deployment (LangGraph Platform) feature enablement

Enables the chart's `operator`/`listener`/`host-backend` components plus the
`LangGraphPlatform` CRD — i.e. hosted LangGraph deployments, a distinct feature from
the standalone Fleet/Insights/Polly stacks covered in §5/§6.

**Chart validation hard-fails on OpenShift's actual ingress mechanism — no awareness
of `Route` as valid, even though it's this whole module's real working ingress path:**
- Symptom: setting `config.deployment.enabled: true` fails chart validation
  (`templates/validate.yaml`) unless at least one of `ingress.enabled`,
  `gateway.enabled`, or `istioGateway.enabled` is also `true`.
- Root cause, confirmed by reading the template directly: the validation has no
  concept of OpenShift's native `Route` resource as a valid ingress mechanism at all
  — even though `route.enabled: true` (not `ingress.enabled`) is this entire module's
  actual, working ingress path (`values-v14.yaml`/`values-v15.yaml`, §1). The chart's
  validation logic was clearly written assuming a plain-Kubernetes/vanilla-Ingress or
  Istio-gateway deployment target, not OpenShift specifically.
- Workaround applied here, **per explicit sign-off** (this trades a cosmetic OpenShift
  object for passing an overly narrow validation check, not a decision to make
  silently): also set `ingress.enabled: true`, targeting the **same hostname** as the
  existing, already-working Route — purely to satisfy the validation gate, not because
  a second real ingress path is wanted. The chart's `ingress.yaml` template has no
  separate host field of its own, so there is no way to point this at a different
  hostname even if that were desired.
- **Documented, expected consequence of this workaround — not a new failure to
  chase:** OpenShift's ingress-to-route controller will attempt to auto-provision its
  own `Route` from this new `Ingress` object, seeking to claim the same hostname the
  original, already-admitted Route already owns. Expect that auto-provisioned Route to
  sit degraded/rejected as a host-conflict duplicate — this is fine and expected; the
  pre-existing, chart-managed Route (`route.enabled: true`) keeps serving all real
  traffic regardless of what the auto-provisioned duplicate reports. Don't treat that
  second Route's degraded status as something to fix.
- **Confirmed as the correct intended pattern, not just a workaround theorized on this
  test cluster** — a real self-hosted production install's own values file was
  reviewed separately and independently sets `config.deployment.enabled: true`
  together with `ingress.enabled: true`, with matching `operator.enabled` /
  `operator.createCRDs` / `operator.kedaEnabled: true`. That's the same combination
  arrived at here purely to satisfy the validation gate — good confirmation this is
  the chart's actual expected configuration for this feature on OpenShift, not an
  unusual or fragile workaround specific to this test cluster.
- Result: enables the operator/listener/host-backend components and the
  `LangGraphPlatform` CRD. Rollout outcome/final pod health to be confirmed here once
  it settles.

---

### v17 upgrade — backfilled after the fact, not live-verified at upgrade time

**This section is a reconstruction, unlike v14/v15/v16 above.** The live cluster was
actually upgraded from chart 0.16.33 to **0.17.15** (appVersion `0.17.42` — confirmed via
`helm list -A` on the running cluster) without anyone producing a `values-v17.yaml` or
writing up the diff at the time. This section backfills that diff (2026-12-04) the same
way the v16 section did it originally — pull the chart, diff `values.yaml` and
`templates/validate.yaml` against the previous line's pulled chart
(`helm pull langchain/langsmith --version 0.17.15 --untar --untardir
helm/values/langsmith-chart-v17`, diffed against `langsmith-chart-v16/`) — but after the
fact, so treat it as reconstructed, not as something confirmed stable in production the
way v16's note could honestly claim. Diff `helm/values/values-v17.yaml` against
`helm get values langsmith -n langsmith -a` on a real release before trusting it blind.

**Two changes were required to keep this engagement's actual `values-v16.yaml` content
from hard-failing chart 0.17's `validate.yaml`** (both confirmed via `helm template`
against the real pulled 0.17.15 chart, not inferred from the diff alone):

1. **`smithdb.migration.deployment` renamed to `smithdb.migration.job`.** The chart's own
   comment: "the SmithDB migration workload is a Job, so its pod/container tuning lives
   under `smithdb.migration.job`." The old path now hard-fails: `"As of v17, the
   migration workload is configured under smithdb.migration.job."` This engagement's
   `migration.deployment.resources` block (the OOM-driven 4Gi/12Gi memory bump) moved to
   `migration.job.resources` unchanged — same values, new path.

2. **Flat `autoscaling.enabled` on `smithdb.query`, `smithdb.ingestion`, and
   `smithdb.compactionWorker` now hard-fails if the key exists at all** (not just if it's
   `true` — `hasKey`, not a value check): `"smithdb.<name>.autoscaling.enabled is no
   longer supported. Use autoscaling.hpa.* for chart-managed HPA or autoscaling.keda.*
   for KEDA."` All three of this engagement's components had `autoscaling: { enabled:
   false }` set explicitly (disabled, but still present) — each moved to `autoscaling: {
   hpa: { enabled: false } }`, same intent (autoscaling off), new nesting.

**Not applicable to this engagement's config, so not touched, but worth knowing about if
scope ever expands:** `config.sandboxes` moving to a top-level `sandboxes:` block (this
install has never set Sandboxes); `engine.intelligenceBaseUrl` being replaced by
`engine.usageSigningSecret` plus a new default endpoint (this install has never set
`engine.enabled`). Neither key appears anywhere in `values-v16.yaml`, confirmed by grep
before producing `values-v17.yaml`, so neither hard-fail path is reachable here.

**Everything else diffed as either a pure image-tag bump** (every `images.*.tag` moved
from `0.16.66`/`0.1.47` to `0.17.42`/`0.1.60` — expected, chart-line-coupled, not
something to hand-edit) **or additive** (new optional blocks like SmithDB's
`recoveryStrategy`, `mutations`/`runRules`/`statsQuery` components, Azure JuiceFS/object-store
support, a Postgres volume-snapshot-restore option) that this engagement doesn't enable
and `values-v17.yaml` doesn't need to set — chart defaults cover them. Nothing else in
this engagement's actual config required a change; this was not a sweeping rewrite, just
the two renames above.

**Resulting command for a fresh install or upgrade on this chart line:**

```bash
export KUBECONFIG=./infra/generated/kubeconfig

helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith \
  --version 0.17.15 \
  -f values.yaml \
  -f values-v17.yaml \
  -f langsmith-secrets.auto.yaml \
  --wait --timeout 15m
```

(paths relative to `helm/values/`, same convention as every version above —
`--create-namespace` only on a true from-scratch run.)

---

### v18 upgrade — diffed 2026-12-09, live-verified 2026-12-10

**Update 2026-12-10: live-verified, with one incident worth knowing about.** This
chart line is confirmed actually running and stable (ClickHouse disabled in favor of
SmithDB `unified` topology + Fleet enabled — see `ARCHITECTURE.md` §5b/§5c for that
decision and `SCC_PATTERNS.md` for the SCC fixes it needed). **The exact patch
running is `0.18.23`, not `0.18.10`** — a routine upgrade using the unpinned
`~0.18.0` range silently picked up the newest available patch instead of the one
every prior revision had run, causing more simultaneous ReplicaSet churn across the
namespace than a values-only change would have and briefly destabilizing
`langsmith-host-backend` mid-rollout (self-recovered; not a lasting issue). `0.18.23`
is kept as the new pin going forward rather than rolled back — see `CLAUDE.md`'s
"Chart versioning" section and `infra/scripts/_common.sh`'s
`LANGSMITH_CHART_VERSION_DEFAULT` (what `make deploy` uses unless `CHART_VERSION` is set).
**Always pin the exact patch** in the command below, never a range.

`infra/modules/minio` (referenced below as SmithDB's object store) was deleted
2026-12-10 along with the other standalone Tier 2/3 datastore modules — SmithDB's
object store now points at the chart-bundled RustFS instance instead (see
`values-v18.yaml`'s `smithdb.config.objectStore` block), not a separate MinIO.

**Chart line bumped 0.17.x -> 0.18.x.** Pulled chart 0.18.10 locally
(`helm pull langchain/langsmith --version 0.18.10 --untar --untardir
helm/values/langsmith-chart-v18` — not yet renamed from the temp path it was first
checked against; rename/re-pull to match the `langsmith-chart-vNN` convention before
relying on it) and diffed `values.yaml` + `templates/` against the pulled 0.17.15
chart, the same methodology as the v17 section above.

**The headline change: chart 0.18 adds a new top-level `rustfs:` block and bundles
RustFS (not MinIO) as the chart's own default in-cluster blob storage.**
`config.blobStorage.enabled` was removed as a settable key — leaving
`config.blobStorage` unset (which `values-v17.yaml`/`values-v18.yaml` both already do)
now means the chart deploys its own RustFS StatefulSet
(`docker.io/rustfs/rustfs:1.0.0-beta.7`, non-root by default — `runAsUser: 10001`,
`runAsNonRoot: true`, no `privileged` needed) and creates a bucket for it via a Job,
rather than leaving payloads in ClickHouse the way v17 did. This is a **behavior
change on upgrade**, not something that needed an explicit values edit — confirm
RustFS actually comes up healthy and blob writes work before trusting this against
a real cluster.

**Two other renames found, confirmed not applicable to this engagement's config:**
- `smithdb.topology: "single"` / `smithdb.single` renamed to `smithdb.topology:
  "unified"` / `smithdb.unified` — hard-fails on the old names. `values-v17.yaml`
  never set either key, so `values-v18.yaml` is unaffected.
- A larger batch of new `fail()` validations under `fleet.*`/`sandboxes.*`/
  `config.recoveryAdmin.*` — none of this engagement's values touch those keys.

**Everything else is additive**: new `smithdb/unified-deployment.yaml` +
`unified-service.yaml` templates (alternate topology, default unchanged at
`"cluster"`), new `rustfs/` template directory, `smithdb/metrics-services.yaml`,
`smithdb/migration-service.yaml`, `platform-backend/rbac.yaml`,
`host-backend/deployment-namespaces-rbac.yaml`.

**`smithdb.config.objectStore.s3.endpoint` — UPDATED 2026-12-10**: no longer points
at a standalone MinIO (that module was deleted). It now points at the chart-bundled
RustFS Service (`langsmith-rustfs.langsmith.svc.cluster.local:9000`) with a
dedicated `smithdb` bucket — the same RustFS instance `config.blobStorage` uses,
just a different bucket. See `values-v18.yaml`'s `smithdb.config.objectStore` block.

**Resulting command for a fresh install or upgrade on this chart line (version
pinned to the actual confirmed-stable patch, see the update note above):**

```bash
export KUBECONFIG=./generated/kubeconfig

helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith \
  --version 0.18.23 \
  -f values.yaml \
  -f values-v18.yaml \
  -f langsmith-secrets.auto.yaml \
  --wait --timeout 15m
```

(paths relative to `helm/values/`, same convention as every version above —
`--create-namespace` only on a true from-scratch run.)

---

### Engine + Sandboxes — enabled 2026-12-09, Sandboxes live-tested working 2026-12-10

**Engine** (`engine.enabled: true` in `values-v18.yaml`) is enabled. The chart
hard-requires `sandboxes.enabled` whenever `engine.enabled` is true;
`engine.skipSandboxValidation: true` is kept set even though Sandboxes is now fully
enabled below, purely so a future `helm upgrade` that temporarily disables
`sandboxes.enabled` (e.g. to debug sandbox-host in isolation) doesn't also hard-fail
Engine in the same breath.

**Sandboxes** (`sandboxes.enabled: true`, `sandboxes.external.enabled: false`) now runs
its **full, non-staged, in-cluster runtime** — live-tested and confirmed: the
`sandbox-host` pod logs `"sandbox host ready"` with `"runtime":"firecracker"`, and the
JuiceFS formatter completed (`"formatted JuiceFS volume"`). See
ARCHITECTURE.md's "Sandboxes / Firecracker nested-virt requirement" section for the
full KVM/CNV research (resolved, not an open question anymore) establishing that this
in-cluster topology genuinely supports real Firecracker execution, with no VM-level
script change needed on this cluster (`/dev/kvm`, `vmx`, and `kvm_intel`'s `nested=Y`
were already present on all 3 guest nodes; `virt-install`'s `--os-variant rhel9.0`
osinfo policy had already selected `host-passthrough` without an explicit `--cpu`
flag) — and the enterprise-OCP guidance that generalizes from it (bare-metal OCP:
native; cloud-hosted OCP: needs a nested-virt-capable instance type for its worker
node pool).

Getting `sandbox-host` to actually schedule and come up ready needed three fixes
beyond just flipping `external.enabled`:

1. **Node pinning.** `sandboxHost.deployment.nodeSelector` is required by the chart (a
   toleration alone does not attract pods to the right nodes) — this module labels all
   3 guest nodes with `oc label node master-0 master-1 master-2
   sandbox.langsmith.com/kvm-capable=true` (done out-of-band, not Terraform-managed
   yet) and sets `sandboxHost.deployment.nodeSelector: {sandbox.langsmith.com/kvm-capable:
   "true"}` to match.
2. **SCC.** `sandboxHost.deployment.securityContext.privileged: true` is chart-hardcoded
   (not a toggle this module turned on) — its ServiceAccount
   (`langsmith-sandbox-host`, chart default naming) needs the same privileged-SCC
   `ClusterRoleBinding` as every other in-cluster datastore on this node; see
   `infra/main.tf`'s `kubernetes_cluster_role_binding.
   langsmith_bundled_sandbox_host_privileged`.
3. **LimitRange + resources.** The chart's default `sandboxHost.deployment.resources`
   sets only a *request* (cpu: "2", memory: 2Gi), no limit. This namespace's own
   `k8s_bootstrap`-managed `LimitRange` ("langsmith-defaults") then injects a *default
   limit* of cpu:1/memory:1Gi for any container missing one — below the chart's own
   default request, so every sandbox-host pod was rejected outright at admission
   ("requests: must be less than or equal to cpu/memory limit"), confirmed via `oc get
   events`. Fixed with an explicit
   `resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {cpu: "2", memory: 4Gi}}`
   override in `values-v18.yaml`, sized down from the chart's own un-clamped request
   given this cluster's nodes were already at 82–98% CPU *requested* from the rest of
   the stack — not the chart's recommended sizing for a real sandbox-host node pool,
   just what fits this tight test rig.

**JuiceFS** is wired to the chart-bundled RustFS (bucket, via
`sandboxes.juicefs.existingSecretName` pointing at a manually-created Secret,
`langsmith-sandbox-juicefs-config` — real credential material, deliberately not in a
tracked values file) and the chart-bundled Redis (DB index 5, separate from the app's
own default-DB usage) for metadata. One more real bug was hit and fixed here: the
chart's own JuiceFS Secret template only writes `access-key`/`secret-key` fields for
`storage: wasb`, not `storage: s3` (confirmed against the chart's own
`juicefsConfigSecretData` helper), and embedding static credentials in the `bucket`
URL (JuiceFS's own documented syntax for self-hosted S3-compatible backends,
`http://user:pass@host:port/bucket`) turned out **not** to be honored by
`sandbox-host`'s internal `--internal-juicefs-format` formatter — it silently dropped
the userinfo and fell through the AWS SDK's default credential chain all the way to EC2
IMDS (unreachable here), failing `CreateBucket`. The formatter Job has no `extraEnv`
slot in this chart (only `volumes`/`volumeMounts`), unlike `sandbox-host` itself (which
does, and gets `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` via `extraEnv` sourced
directly from the `langsmith-rustfs` Secret) — so the formatter instead gets a
manually-created Secret (`langsmith-sandbox-aws-credentials`, INI-format) mounted at
`$HOME/.aws/credentials` (confirmed via `oc exec ... id -u` / `echo $HOME` that this
image runs as an arbitrary OpenShift UID with `HOME=/`, so the mount path is
`/.aws/credentials`) — the AWS SDK's shared-credentials-file step, checked before IMDS.

**Secrets** (`engine.encryptionKey`/`usageSigningSecret`,
`sandboxes.callbackSigningJwk`/`serviceAuth.secret`) are generated into
`infra/secrets.auto.tfvars` and flow through
`infra/main.tf`'s `local_sensitive_file.langsmith_license_values` into
`langsmith-secrets.auto.yaml`, same convention as every other secret in this file —
**re-run `terraform apply` (even just targeting that one resource) before the next
Helm install/upgrade** if you're adding these for the first time on an already-applied
cluster, or the secrets file won't contain them yet.
`sandboxes.callbackSigningJwk` must be a **bare JWK object**, not a JWKS-wrapped
`{"keys": [...]}` set — confirmed by triggering the real runtime panic this produced
when it WAS JWKS-wrapped (`panic: build JWKS handler: failed to parse JWK: invalid key
type from JSON ()`), unlike `config.signingJwks` (plural), which does want the JWKS
wrapper. Fixed at `infra/secrets.auto.tfvars`.

