#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# observability.sh — OBSERVABILITY_SETUP.md §2, §3, §6 and §7 in one run.
#
# Usage (from the module root):   make observability      (after make deploy)
#
#   §2  user-workload monitoring: applies helm/values/cluster-monitoring-config.yaml
#       only when openshift-monitoring/cluster-monitoring-config does not exist yet. An
#       existing ConfigMap is never overwritten (the file replaces config.yaml whole);
#       if it exists without enableUserWorkload: true, this stops and says so.
#       This is a CLUSTER-WIDE setting — get sign-off before running it on a shared cluster.
#   §3  ServiceMonitors (helm/values/langsmith-servicemonitors.yaml)
#   §6  Grafana: grafana-rbac.yaml, the langsmith-dashboards ConfigMap, the grafana/grafana
#       chart with grafana-values.yaml, and a Route at grafana.apps.<project>.<dns_zone_name>
#   §7  helm/scripts/import-observability-bundle.sh (alert rules + bundle dashboard)
#
# Grafana admin login: user "admin", password from GRAFANA_ADMIN_PASSWORD or, when that
# is unset, infra/.grafana_admin_password (generated on first run, mode 600, gitignored).
# It reaches the cluster as the Secret grafana/grafana-admin and the chart reads it via
# admin.existingSecret, so grafana-values.yaml's admin/admin default is never used.
#
# Env: GRAFANA_HOST (default grafana.<apps domain>), GRAFANA_CHART_VERSION (optional,
#      exact), HELM_REF (passed to the bundle import; see OBSERVABILITY_SETUP.md §7a),
#      SKIP_BUNDLE=1 to stop after §6, OCP_KUBECONFIG.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

GRAFANA_NS=grafana
PW_FILE="$INFRA_DIR/.grafana_admin_password"

_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }

if [[ -z "${GRAFANA_HOST:-}" ]]; then
  _domain="$(_apps_domain)" || { fail "Set project and dns_zone_name in infra/terraform.auto.tfvars, or GRAFANA_HOST"; exit 1; }
  GRAFANA_HOST="grafana.${_domain}"
fi
[[ "$GRAFANA_HOST" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { fail "GRAFANA_HOST '$GRAFANA_HOST' is not a valid DNS name"; exit 1; }
if [[ -n "${GRAFANA_CHART_VERSION:-}" ]]; then
  _require_exact_version GRAFANA_CHART_VERSION "$GRAFANA_CHART_VERSION" || exit 1
fi

# ── §2 user-workload monitoring ──────────────────────────────────────────────
header "§2 User-workload monitoring (cluster-wide)"
if _cfg="$(oc -n openshift-monitoring get configmap cluster-monitoring-config -o jsonpath='{.data.config\.yaml}' 2>/dev/null)"; then
  if grep -q 'enableUserWorkload: *true' <<<"$_cfg"; then
    pass "Already enabled"
  else
    fail "openshift-monitoring/cluster-monitoring-config exists without enableUserWorkload: true."
    action "Add 'enableUserWorkload: true' to its config.yaml by hand (oc -n openshift-monitoring edit"
    action "configmap cluster-monitoring-config); this script won't overwrite settings it didn't write."
    exit 1
  fi
else
  warn "Enabling user-workload monitoring for the WHOLE cluster, not just langsmith."
  _confirm "Apply cluster-monitoring-config.yaml?" || { echo "  Aborted."; exit 1; }
  oc apply -f "$VALUES_DIR/cluster-monitoring-config.yaml"
  pass "Applied"
fi
info "Waiting for prometheus-user-workload (up to 5m)"
for _ in $(seq 1 30); do
  oc -n openshift-user-workload-monitoring get statefulset prometheus-user-workload >/dev/null 2>&1 && break
  sleep 10
done
oc -n openshift-user-workload-monitoring rollout status statefulset/prometheus-user-workload --timeout=300s \
  || warn "prometheus-user-workload not ready yet — check oc get pods -n openshift-user-workload-monitoring"

# ── §3 ServiceMonitors ───────────────────────────────────────────────────────
header "§3 ServiceMonitors"
oc apply -f "$VALUES_DIR/langsmith-servicemonitors.yaml"

# Sandbox hosts run on the node network (hostNetwork, port 19190) with no Service, so
# they need their own PodMonitor. It mirrors the bundle's
# components/sandboxes/prometheus/host-scrape.yaml: keep only langsmith_sandbox_*
# series and add the `cluster` label the dashboard's "Sandbox cluster" filter reads
# (from tfvars `project`). Applied only when sandbox-host is deployed.
_ls_ns="$(_parse_tfvar langsmith_namespace 2>/dev/null || true)"; _ls_ns="${_ls_ns:-langsmith}"
if oc -n "$_ls_ns" get deploy -l app.kubernetes.io/component=langsmith-sandbox-host -o name 2>/dev/null | grep -q .; then
  _cluster="${SANDBOX_CLUSTER_NAME:-$(_parse_tfvar project 2>/dev/null || true)}"
  [[ "$_cluster" =~ ^[A-Za-z0-9._-]+$ ]] || { fail "Set project in infra/terraform.auto.tfvars, or SANDBOX_CLUSTER_NAME"; exit 1; }
  oc apply -f - <<EOF
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: langsmith-sandbox-host
  namespace: ${_ls_ns}
spec:
  selector:
    matchLabels:
      app.kubernetes.io/component: langsmith-sandbox-host
      app.kubernetes.io/instance: langsmith
  podMetricsEndpoints:
    - port: http
      path: /metrics
      interval: 15s
      scrapeTimeout: 10s
      relabelings:
        - targetLabel: cluster
          replacement: ${_cluster}
      metricRelabelings:
        - sourceLabels: [__name__]
          action: keep
          regex: 'langsmith_sandbox_(host|egress)_.*'
EOF
  pass "Sandbox host PodMonitor (cluster=${_cluster})"
else
  skip "No sandbox-host Deployment in ${_ls_ns}; skipped its PodMonitor"
fi

# ── §6 Grafana ───────────────────────────────────────────────────────────────
header "§6 Grafana → https://${GRAFANA_HOST}"
oc apply -f "$VALUES_DIR/grafana-rbac.yaml"

# Admin password: env, else the stored file, else a new random one. Written with no
# trailing newline and read by oc from the file, so it never appears in argv.
umask 077
if [[ -n "${GRAFANA_ADMIN_PASSWORD:-}" ]]; then
  printf '%s' "$GRAFANA_ADMIN_PASSWORD" > "$PW_FILE"
elif [[ ! -s "$PW_FILE" ]]; then
  openssl rand -base64 24 | tr -d '\n/+=' > "$PW_FILE"
  pass "Generated a Grafana admin password → infra/.grafana_admin_password"
fi
chmod 600 "$PW_FILE"
oc -n "$GRAFANA_NS" create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-file=admin-password="$PW_FILE" \
  --dry-run=client -o yaml | oc apply -f -

oc -n "$GRAFANA_NS" create configmap langsmith-dashboards \
  --from-file="$VALUES_DIR/grafana-dashboards/langsmith-core.json" \
  --dry-run=client -o yaml | oc apply -f -

helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update grafana >/dev/null
helm upgrade --install grafana grafana/grafana \
  --namespace "$GRAFANA_NS" \
  ${GRAFANA_CHART_VERSION:+--version "$GRAFANA_CHART_VERSION"} \
  -f "$VALUES_DIR/grafana-values.yaml" \
  --set admin.existingSecret=grafana-admin \
  --set admin.userKey=admin-user \
  --set admin.passwordKey=admin-password \
  --wait --timeout 5m

# Route host comes from tfvars, not the host checked into grafana-route.yaml.
sed -E "s|^([[:space:]]*host:[[:space:]]*).*|\1${GRAFANA_HOST}|" "$VALUES_DIR/grafana-route.yaml" | oc apply -f -
pass "Grafana installed — https://${GRAFANA_HOST} (user admin, password in infra/.grafana_admin_password)"

# ── §7 bundle ────────────────────────────────────────────────────────────────
if [[ "${SKIP_BUNDLE:-0}" == "1" ]]; then
  skip "§7 bundle import skipped (SKIP_BUNDLE=1)"
  exit 0
fi
header "§7 LangSmith observability bundle"
GRAFANA_USER=admin GRAFANA_PASSWORD="$(cat "$PW_FILE")" \
  "$SCRIPT_DIR/import-observability-bundle.sh"
