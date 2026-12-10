---
title: "Observability Setup"
description: "End-to-end runbook for Prometheus/OTEL metrics scraping for LangSmith on this module's OCP cluster."
provider: "ocp"
type: "guide"
---

# Observability Setup — Prometheus/OTEL Metrics for LangSmith on OCP

Standalone runbook for enabling Prometheus scraping of LangSmith's own metrics on
this module's OCP cluster. This is a distinct, optional operational setup, not a core
install step — see `LANGSMITH_INSTALL.md` for the base LangSmith install this depends
on. Reference material below is drawn from an internal SRE reference for LangSmith
OTEL/Prometheus metrics, validated directly against this cluster rather than taken on
faith — every claim below was independently confirmed here, not just copied from that
reference.

**Result on this cluster: done and verified end-to-end** — metrics are scraped,
queryable, and confirmed returning real values with correct labels, and a Grafana
dashboard on top of them is deployed, browser-accessible via its own `Route`, and
verified working (§6). **Not yet done, flagged as a follow-up, not implied
finished:** no alerting rules (`PrometheusRule`) — see §5.

---

## 1. Confirm user-workload monitoring is actually off before assuming it's on

OCP ships user-workload monitoring as a feature that must be explicitly enabled — it
is easy to assume it's already on and skip straight to ServiceMonitors, which will
then silently never get scraped.

```bash
# Namespace exists dormant by default even when the feature is off — not itself
# evidence the feature is enabled:
kubectl get namespace openshift-user-workload-monitoring

# The real signal: does the config that turns it on exist at all?
kubectl -n openshift-monitoring get configmap cluster-monitoring-config
```

Confirmed on this cluster: the namespace existed (dormant), but the
`cluster-monitoring-config` ConfigMap did not — `NotFound`, meaning pure defaults
(feature off).

---

## 2. Enable user-workload monitoring

```yaml
# cluster-monitoring-config.yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: cluster-monitoring-config
  namespace: openshift-monitoring
data:
  config.yaml: |
    enableUserWorkload: true
```

```bash
kubectl apply -f cluster-monitoring-config.yaml
```

**Chose this over deploying a standalone Prometheus** — this is OCP's own native
pattern (its built-in Prometheus Operator watches user namespaces once this is set),
with no redundant monitoring infrastructure to stand up or maintain separately.

**Important scope note for anyone applying this beyond a disposable test cluster:**
this setting is **cluster-wide**, not scoped to the `langsmith` namespace — it
controls whether OCP's Prometheus Operator watches user-created `ServiceMonitor`/
`PodMonitor` objects across the **entire cluster**, not just this one namespace.
On a shared or production cluster, enabling this may need broader sign-off from
whoever owns cluster-level monitoring policy — don't treat it as a
namespace-scoped, low-risk toggle just because the change described here happens to
be about LangSmith specifically.

**Confirmed lightweight, even under this cluster's ongoing capacity contention
(historical — recorded on the original single-node SNO cluster, before the
2026-10-23 rebuild to 3 nodes):** this cluster's single node had already fought
capacity contention most of the night (see `LANGSMITH_INSTALL.md` §5's
node-CPU-exhaustion entries) and was sitting at 89% CPU allocated *before* this
change. After enabling user-workload monitoring —
`prometheus-operator`, `prometheus-user-workload-0` (6/6 containers), and
`thanos-ruler-user-workload-0` (4/4 containers) all came up `Running` with 0
restarts, and node allocation barely moved (89% → 89%). Worth noting explicitly as a
genuinely lightweight addition, in contrast to nearly everything else this module's
setup has fought over capacity tonight.

---

## 3. Create ServiceMonitors manually — the chart ships none

**Confirmed, not assumed:** the LangSmith chart ships **zero** `ServiceMonitor`/
`PodMonitor` objects — confirmed both by reading the chart's own templates directly
and by the reference doc's own stated caveat ("No ServiceMonitor/PodMonitor in the
Helm chart — scraping must be configured manually"). Scraping has to be wired up by
hand, per component.

**Before writing any ServiceMonitor, verify the real Service port name — don't
assume it:**
```bash
kubectl -n langsmith get svc <service-name> -o jsonpath='{.spec.ports}'
```
A `ServiceMonitor`'s `endpoints[].port` must reference the Service's **named** port,
not the raw port number — get this wrong and the ServiceMonitor is created
successfully but never actually scrapes anything, with no error to point at the
mistake.

**Four ServiceMonitors created on this cluster, one per component** (label selector
matches each Service's real `app.kubernetes.io/component` value; port name confirmed
per the check above, not assumed) — full manifest, all four, ready to apply as-is:

```yaml
# langsmith-servicemonitors.yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: langsmith-backend
  namespace: langsmith
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: langsmith-backend
      app.kubernetes.io/instance: langsmith
  endpoints:
    - port: backend      # matches the named port on the Service, not the raw number
      path: /metrics
      interval: 30s
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: langsmith-platform-backend
  namespace: langsmith
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: langsmith-platform-backend
      app.kubernetes.io/instance: langsmith
  endpoints:
    - port: platform
      path: /metrics
      interval: 30s
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: langsmith-playground
  namespace: langsmith
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: langsmith-playground
      app.kubernetes.io/instance: langsmith
  endpoints:
    - port: playground
      path: /metrics
      interval: 30s
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: langsmith-clickhouse
  namespace: langsmith
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: langsmith-clickhouse
      app.kubernetes.io/instance: langsmith
  endpoints:
    - port: metrics
      path: /metrics
      interval: 60s   # slower than the app-tier default, per the reference doc — not a typo
```

```bash
kubectl apply -f langsmith-servicemonitors.yaml
```

**Confirmed gaps — components with no metrics to scrape at all, not a
misconfiguration on our part:**
- `listener` and the queue workers have no metrics endpoint of their own.
- `ace-backend`'s `/metrics` returns `404` — no app metrics found there.

Don't spend time writing a ServiceMonitor for either of these expecting it to work;
per the reference doc, this is a known gap in what the chart's components expose,
not something a values-file change fixes.

---

## 4. Verify end-to-end — don't stop at "applied successfully"

Applying the ConfigMap and the ServiceMonitors cleanly is not itself evidence
anything is actually being scraped. Verify the real target state and a real query
result before calling this done.

```bash
# prometheus-user-workload-0 has curl but NOT wget — use curl specifically.
kubectl -n openshift-user-workload-monitoring exec prometheus-user-workload-0 \
  -c prometheus -- curl -s http://localhost:9090/api/v1/targets
```

Confirmed on this cluster: targets initially showed `health: unknown` immediately
after the ServiceMonitors were created — this is normal, it means the first scrape
interval simply hadn't elapsed yet, not a failure. Re-checking after ~40s showed
`health: up` for all four targets.

**Confirmed real data with an actual PromQL query**, using the reference doc's own
"metric you cannot live without" (see §5 below for why this one specifically
matters):
```
langsmith_asynq_ingestion_queue_pending
```
Returned a live value (`0` — healthy, no backlog) with correct labels
(`job=langsmith-platform-backend`, `pod=langsmith-platform-backend-...`) — confirming
the full path from Service → ServiceMonitor → Prometheus scrape → queryable metric
actually works, not just that the objects exist.

**Known, expected zero-value metrics — not a bug:** the `multipart_*` metrics read
as zero-value until real trace traffic actually flows through the ingestion path.
Don't mistake this for a broken scrape configuration if you check immediately after
setup with no traffic yet.

---

## 5. Metrics to know about, alerting, and dashboards

From the internal SRE reference this setup was validated against:

**The three metrics you cannot live without:**
- `langsmith_asynq_ingestion_queue_pending` — trace-ingestion backlog depth.
- `langsmith_multipart_runs_total` (as a `rate()`) — trace-ingestion throughput.
- `lg_api_num_pending_runs` — **push-only**, requires
  `LANGGRAPH_METRICS_ENABLED=true` set separately on any LangGraph deployments; not
  something this LangSmith-side setup enables on its own.

**Tier 1 (P1, page-worthy) alert threshold worth calling out specifically:**
`langsmith_asynq_ingestion_queue_pending > 500 for 5m`. This exact signal is the kind
of thing that would catch a ClickHouse disk-exhaustion-style incident — backlog
growing because the ingestion path can no longer write through — immediately via an
alert, instead of requiring an hour of manual log-diving after the fact to
root-cause a growing backlog with no other visible symptom yet. Worth prioritizing
this specific threshold first if only one alert gets wired up initially.

**Not yet done on this cluster — real follow-ups, not implied finished:**
- **No `PrometheusRule`/alerting rules created yet.** Targets are scraped and
  queryable via PromQL right now, and a Grafana dashboard is browsable (§6), but
  nothing pages or notifies on the threshold above (or any other) until a
  `PrometheusRule` is actually written and applied. This is the one remaining open
  item from this whole setup.
- **Only validated on this OCP test cluster tonight.** This has not yet been applied
  to any customer's cluster — treat everything above as confirmed-working here
  specifically, not yet confirmed against a different cluster's actual monitoring
  stack/policies.

---

## 6. Grafana dashboard on top of the Prometheus setup above

**Done and verified end-to-end.** Deployed via the official `grafana/grafana` Helm
chart, wired directly to OpenShift's own Thanos Querier (bearer-token auth against
the secured cluster-monitoring stack from §1/§2 — no separate Prometheus/Thanos
instance stood up for this), with the 8-panel "LangSmith Core" dashboard built from
the same internal SRE reference's ready-made panel PromQL cited in §5.

Real, populated dashboard on this cluster, after generating live traffic (see the
load-generation note at the end of this section):

![Grafana LangSmith Core dashboard, populated with real data](images/grafana.png)

### 6a. RBAC — Grafana needs a token to read cluster-monitoring data

Grafana isn't part of OpenShift's own cluster-monitoring stack, so it needs its own
identity with read access to it. Full manifest — namespace, ServiceAccount, the
binding to OpenShift's built-in `cluster-monitoring-view` ClusterRole, and a static
token Secret for that ServiceAccount:

```yaml
# grafana-rbac.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: grafana
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: grafana
  namespace: grafana
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: grafana-cluster-monitoring-view
subjects:
  - kind: ServiceAccount
    name: grafana
    namespace: grafana
roleRef:
  kind: ClusterRole
  name: cluster-monitoring-view
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: Secret
metadata:
  name: grafana-sa-token
  namespace: grafana
  annotations:
    kubernetes.io/service-account.name: grafana
type: kubernetes.io/service-account-token
```

```bash
kubectl apply -f grafana-rbac.yaml
```

### 6b. Dashboard JSON — provisioned via a ConfigMap, not the chart's own values

The chart can provision dashboards straight from `values.yaml`, but an 8-panel JSON
blob makes that file unwieldy — created as its own file and mounted via a ConfigMap
instead (referenced from `dashboardsConfigMaps` in the values file below).

```json
// langsmith-core.json
{
  "annotations": { "list": [] },
  "editable": true,
  "title": "LangSmith Core - Ingestion & API Health",
  "timezone": "browser",
  "schemaVersion": 39,
  "version": 1,
  "refresh": "30s",
  "time": { "from": "now-1h", "to": "now" },
  "panels": [
    {
      "id": 1,
      "title": "Ingestion Throughput (runs/sec)",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 0 },
      "targets": [
        { "expr": "rate(langsmith_multipart_runs_total[5m])", "legendFormat": "{{app_name}}" }
      ]
    },
    {
      "id": 2,
      "title": "Ingestion Queue Depth (pending)",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 0 },
      "targets": [
        { "expr": "langsmith_asynq_ingestion_queue_pending", "legendFormat": "pending" }
      ]
    },
    {
      "id": 3,
      "title": "API Error Rate %",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 8 },
      "targets": [
        {
          "expr": "100 * sum(rate(langsmith_http_responses_total{status_code=~\"5..\"}[5m])) / sum(rate(langsmith_http_responses_total[5m]))",
          "legendFormat": "error %"
        }
      ]
    },
    {
      "id": 4,
      "title": "API Latency p50/p95/p99",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 8 },
      "targets": [
        { "expr": "histogram_quantile(0.50, sum by (le) (rate(langsmith_http_requests_latency_seconds_bucket[5m])))", "legendFormat": "p50" },
        { "expr": "histogram_quantile(0.95, sum by (le) (rate(langsmith_http_requests_latency_seconds_bucket[5m])))", "legendFormat": "p95" },
        { "expr": "histogram_quantile(0.99, sum by (le) (rate(langsmith_http_requests_latency_seconds_bucket[5m])))", "legendFormat": "p99" }
      ]
    },
    {
      "id": 5,
      "title": "DB Pool Saturation %",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 16 },
      "targets": [
        {
          "expr": "100 * langsmith_pg_pool_used / (langsmith_pg_pool_used + langsmith_pg_pool_idle)",
          "legendFormat": "pool used %"
        }
      ]
    },
    {
      "id": 6,
      "title": "Auth Cache Hit Rate %",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 16 },
      "targets": [
        {
          "expr": "100 * rate(langsmith_auth_cache_hits_total[5m]) / (rate(langsmith_auth_cache_hits_total[5m]) + rate(langsmith_auth_cache_misses_total[5m]))",
          "legendFormat": "hit rate %"
        }
      ]
    },
    {
      "id": 7,
      "title": "VIP Queue vs Standard Queue (pending)",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 24 },
      "targets": [
        { "expr": "langsmith_asynq_ingestion_vip_queue_pending", "legendFormat": "VIP pending" },
        { "expr": "langsmith_asynq_ingestion_queue_pending", "legendFormat": "standard pending" }
      ]
    },
    {
      "id": 8,
      "title": "LangGraph HTTP Error Rate % per Deployment",
      "type": "timeseries",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 24 },
      "targets": [
        {
          "expr": "100 * sum by (project_id) (rate(lg_api_http_requests_total{status=~\"5..\"}[5m])) / sum by (project_id) (rate(lg_api_http_requests_total[5m]))",
          "legendFormat": "{{project_id}}"
        }
      ]
    }
  ]
}
```

```bash
kubectl -n grafana create configmap langsmith-dashboards --from-file=langsmith-core.json
```

**DB Pool Saturation shows "No data" on this cluster (see screenshot above) — a
real, known gap, not a rendering bug:** `langsmith_pg_pool_used`/`langsmith_pg_pool_idle`
aren't present in this chart version's `/metrics` output. Every other panel populates
correctly; this one is left as-is pending confirmation of the right metric name for
the deployed chart version, rather than papering over it with a guessed PromQL
rewrite.

### 6c. Helm values — full file

```yaml
# grafana-values.yaml
serviceAccount:
  create: false
  name: grafana

# OpenShift's restricted-v2 SCC rejects the chart's hardcoded runAsUser/fsGroup
# 472 (Grafana's default image UID) — must be in this namespace's allocated
# range instead. Clearing these lets OpenShift's admission controller assign
# an allowed UID automatically, same pattern needed for every other
# non-OpenShift-aware chart tonight.
securityContext:
  runAsNonRoot: true
  runAsUser: null
  runAsGroup: null
  fsGroup: null

# extraVolumes has NO `secret:` case in this chart version's _pod.tpl — it
# silently falls back to `emptyDir: {}` for anything it doesn't recognize
# (existingClaim/hostPath/csi/configMap/emptyDir only). extraSecretMounts is
# the field actually designed for mounting a Secret.
extraSecretMounts:
  - name: grafana-sa-token
    secretName: grafana-sa-token
    defaultMode: 420
    mountPath: /var/run/secrets/tokens/grafana-token
    readOnly: true

datasources:
  datasources.yaml:
    apiVersion: 1
    datasources:
      - name: Thanos
        type: prometheus
        access: proxy
        url: https://thanos-querier.openshift-monitoring.svc.cluster.local:9091
        isDefault: true
        jsonData:
          tlsSkipVerify: true
          httpHeaderName1: "Authorization"
        secureJsonData:
          httpHeaderValue1: "Bearer $__file{/var/run/secrets/tokens/grafana-token/token}"

dashboardProviders:
  dashboardproviders.yaml:
    apiVersion: 1
    providers:
      - name: langsmith
        orgId: 1
        folder: LangSmith
        type: file
        disableDeletion: false
        editable: true
        options:
          path: /var/lib/grafana/dashboards/langsmith

dashboardsConfigMaps:
  langsmith: langsmith-dashboards

adminUser: admin
adminPassword: admin

persistence:
  enabled: false

resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    cpu: 500m
    memory: 256Mi

service:
  type: ClusterIP
```

### 6d. Install

```bash
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update grafana
helm install grafana grafana/grafana -f grafana-values.yaml -n grafana --wait --timeout 5m
```

### 6e. Verification and Route (browser access)

**Verified, not just deployed:**
- Grafana's own datasource health check against the Thanos Querier passed.
- A live query run *through Grafana itself* (not just directly against Prometheus,
  as in §4) returned real `langsmith_asynq_ingestion_queue_pending` data — confirming
  the full path (Grafana → bearer-token auth → Thanos Querier → underlying
  Prometheus data) actually works end-to-end, not just that the datasource was
  configured without erroring.
- The dashboard itself is registered and browsable.

By default the Service is `ClusterIP`-only — no browser access without a `Route`:

```yaml
# grafana-route.yaml
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: grafana
  namespace: grafana
spec:
  host: grafana.apps.ls-ocp-poc.ocp.ingenai.xyz   # replace with this cluster's own apps domain
  to:
    kind: Service
    name: grafana
  port:
    targetPort: service
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
```

```bash
kubectl apply -f grafana-route.yaml
```

Confirmed reachable: `curl -sk https://grafana.apps.ls-ocp-poc.ocp.ingenai.xyz/api/health`
→ `HTTP 200`.

**If the Route resolves but the browser times out ("This site can't be reached"):**
check whether this cluster's `*.apps.<cluster>` DNS actually routes to something
reachable, or whether (as on this SNO test cluster) access depends on an SSH tunnel
plus per-hostname `/etc/hosts` entries pointing at `127.0.0.1`. On this cluster,
`grafana.apps.ls-ocp-poc.ocp.ingenai.xyz` needed its own explicit `/etc/hosts` line —
a wildcard for `*.apps...` isn't in place, so every new Route's hostname needs its
own entry added by hand:
```
127.0.0.1 grafana.apps.ls-ocp-poc.ocp.ingenai.xyz
```

**Security note, flag before leaving this up beyond a demo:** Grafana is currently
reachable at that URL with the chart's default `admin`/`admin` credentials —
change these (or wire up real auth) before this stays up any longer than a
short-lived test/demo session.

**Two real bugs hit and fixed getting here — both worth knowing before deploying
this chart on any OpenShift cluster, not just this one:**

1. **OpenShift's `restricted-v2` SCC rejects this chart's hardcoded
   `runAsUser`/`fsGroup: 472`.** The upstream `grafana/grafana` chart assumes it can
   run as a fixed UID/GID (`472`, the image's built-in `grafana` user) — OpenShift's
   default restricted SCC assigns an arbitrary namespace UID instead and rejects a
   pod that insists on a specific one, the same class of SCC friction covered
   elsewhere in `LANGSMITH_INSTALL.md` §5, just hitting a values-level default this
   time rather than a storage-provisioner path. Fix: clear the hardcoded values and
   let OpenShift assign an allowed UID —
   ```yaml
   securityContext:
     runAsNonRoot: true
     runAsUser: null
     runAsGroup: null
     fsGroup: null
   ```
2. **This chart version's `extraVolumes` field has no `secret:` case at all —
   confirmed by reading the actual chart template source, not guessed.** Its
   template only handles `existingClaim`, `hostPath`, `csi`, `configMap`, and
   `emptyDir`; anything else — including the `secret:` shape you'd reasonably expect
   to work by analogy with `configMap:` — silently falls through to an empty
   `emptyDir: {}`. There is no error or warning: a Secret mount attempted this way
   just quietly becomes an empty directory, and whatever reads from it fails in a way
   that looks like a missing-file problem rather than a wrong-field problem. Use
   `extraSecretMounts` instead — a separate, dedicated field this chart version does
   support for Secrets, shape: `{name, secretName, defaultMode, mountPath, readOnly}`.

### 6f. Generating real data — the dashboard is empty otherwise

Immediately after setup, every panel is flat/empty — there's no traffic to measure
yet, and this is not a sign anything's broken (see the `multipart_*`-metrics note in
§4). The screenshot in §6 was taken after generating real load with this module's
in-repo load-test tool:

```bash
cd delivery/adlc-toolkit
export LANGSMITH_API_KEY="<your API key>"
export LANGSMITH_ENDPOINT="https://<this cluster's hostname>/api/v1"   # /api/v1 suffix required — see below
export LANGSMITH_TRACING=true
uv run python -m adlc.scripts.load_test \
  --target inprocess --model echo --concurrency 5 --duration 120 --think-time 0.5 --json
```

**Two real mistakes made running this, worth avoiding:**
- **`--target deployment` is not what you want here.** That mode drives a real,
  already-running Agent Server over HTTP (`--url` + `--graph <graph-id>`) — it is
  not a generic way to send traffic at any LangSmith endpoint, and fails 100% of
  requests if there's no actual deployed agent at that URL/graph-id, with no
  indication in the error that a deployed agent is what's actually missing.
  `--target inprocess` (the default) is the one that runs a compiled agent locally
  and reports real traces to LangSmith directly via the SDK — this is what actually
  populates ingestion metrics.
- **`LANGSMITH_ENDPOINT` needs the `/api/v1` suffix for this self-hosted install's
  routing.** Omitting it doesn't fail the load-test tool's own run — the agent still
  executes and the tool still reports `errors: 0` — but every background
  trace-ingestion POST silently 405s in the background (visible only as repeated
  `Failed to multipart ingest runs` lines on stderr, easy to miss). **The load
  tool's own summary JSON does not reflect trace-ingestion success or failure at
  all** — it only tracks whether the agent itself executed without error. Confirm
  real ingestion succeeded by checking for the absence of `Failed to multipart
  ingest` in the output, and independently, by querying Prometheus directly
  (§4's query) before and after the run to confirm the rate actually moved.

