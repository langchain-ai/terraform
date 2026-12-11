#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Loads the LangSmith observability bundle from langchain-ai/helm
# (charts/langsmith/examples/langsmith-observability) onto this module's cluster:
#   1. its alert rules, as a PrometheusRule in the LangSmith namespace (evaluated by
#      OpenShift's user-workload Thanos Ruler; see OBSERVABILITY_SETUP.md §2), and
#   2. its Grafana 13 dashboard ("LangSmith Self-Hosted", uid langsmith-self-hosted),
#      through Grafana's dashboard API.
#
# The dashboard goes through the API, not the langsmith-dashboards ConfigMap, because
# it is ~1.1 MB and a ConfigMap caps at 1 MiB. With grafana-values.yaml's
# `persistence.enabled: false`, an API-imported dashboard is lost when the Grafana pod
# restarts; rerun this script (it updates in place) after a restart.
#
# Re-running is safe: the PrometheusRule is applied, and the dashboard is created or
# replaced under the same uid. Nothing else in Grafana is touched.
set -euo pipefail

KUBECONFIG="${KUBECONFIG:?set KUBECONFIG to the cluster kubeconfig path}"
GRAFANA_USER="${GRAFANA_USER:?set GRAFANA_USER to a Grafana admin user}"
GRAFANA_PASSWORD="${GRAFANA_PASSWORD:?set GRAFANA_PASSWORD to the password of that user}"
export KUBECONFIG

HELM_REF="${HELM_REF:-main}"                    # branch, tag or commit of langchain-ai/helm
LANGSMITH_NAMESPACE="${LANGSMITH_NAMESPACE:-langsmith}"
GRAFANA_NAMESPACE="${GRAFANA_NAMESPACE:-grafana}"
GRAFANA_SERVICE="${GRAFANA_SERVICE:-grafana}"
GRAFANA_FOLDER="${GRAFANA_FOLDER:-LangSmith}"   # existing folder title; empty = General
LOCAL_PORT="${LOCAL_PORT:-3300}"
RULE_NAME="${RULE_NAME:-langsmith-observability}"

BUNDLE_URL="https://raw.githubusercontent.com/langchain-ai/helm/${HELM_REF}/charts/langsmith/examples/langsmith-observability"
DASH_API="apis/dashboard.grafana.app/v2beta1/namespaces/default/dashboards"
DASH_NAME="langsmith-self-hosted"

for bin in kubectl curl python3; do
  command -v "$bin" >/dev/null || { echo "missing required command: $bin" >&2; exit 1; }
done

WORK="$(mktemp -d)"
PF_PID=""
cleanup() {
  [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# Credentials go to curl through a mode-600 netrc file, so they never appear in argv
# (visible in `ps`) or in this script's output.
umask 077
printf 'machine 127.0.0.1 login %s password %s\n' "$GRAFANA_USER" "$GRAFANA_PASSWORD" > "$WORK/netrc"

echo "==> Downloading the bundle from langchain-ai/helm@${HELM_REF}"
for f in grafana-dashboard.json rules/prometheus-rules.yaml; do
  if ! curl -fsSL "${BUNDLE_URL}/${f}" -o "$WORK/$(basename "$f")"; then
    echo "could not download ${f} at ref '${HELM_REF}'. Until langchain-ai/helm#1483 merges," >&2
    echo "run with HELM_REF=reed/grafana-observability-catalog" >&2
    exit 1
  fi
done

echo "==> Applying PrometheusRule ${LANGSMITH_NAMESPACE}/${RULE_NAME}"
{
  printf 'apiVersion: monitoring.coreos.com/v1\nkind: PrometheusRule\n'
  printf 'metadata:\n  name: %s\n  namespace: %s\n' "$RULE_NAME" "$LANGSMITH_NAMESPACE"
  printf '  labels:\n    app.kubernetes.io/part-of: langsmith-observability\n'
  printf '  annotations:\n    langchain.com/source: "langchain-ai/helm@%s"\n' "$HELM_REF"
  printf 'spec:\n'
  grep -v '^#' "$WORK/prometheus-rules.yaml" | sed 's/^/  /'
} > "$WORK/prometheusrule.yaml"
kubectl apply -f "$WORK/prometheusrule.yaml"

echo "==> Port-forwarding ${GRAFANA_NAMESPACE}/svc/${GRAFANA_SERVICE} to 127.0.0.1:${LOCAL_PORT}"
kubectl -n "$GRAFANA_NAMESPACE" port-forward --address 127.0.0.1 "svc/${GRAFANA_SERVICE}" \
  "${LOCAL_PORT}:80" >"$WORK/port-forward.log" 2>&1 &
PF_PID=$!
G="http://127.0.0.1:${LOCAL_PORT}"
for _ in $(seq 1 30); do
  curl -fs "$G/api/health" >/dev/null 2>&1 && break
  kill -0 "$PF_PID" 2>/dev/null || { cat "$WORK/port-forward.log" >&2; exit 1; }
  sleep 1
done
curl -fs "$G/api/health" >/dev/null || { echo "Grafana did not answer on $G" >&2; exit 1; }

gapi() { curl -sS --netrc-file "$WORK/netrc" "$@"; }

FOLDER_UID=""
if [[ -n "$GRAFANA_FOLDER" ]]; then
  gapi -f "$G/api/folders" -o "$WORK/folders.json"
  FOLDER_UID="$(python3 -c '
import json, sys
print(next((f["uid"] for f in json.load(open(sys.argv[1])) if f["title"] == sys.argv[2]), ""))
' "$WORK/folders.json" "$GRAFANA_FOLDER")"
  [[ -n "$FOLDER_UID" ]] || echo "    folder '${GRAFANA_FOLDER}' not found; importing into General"
fi

# Create, or replace an existing dashboard (an update must carry its resourceVersion).
CODE="$(gapi -o "$WORK/existing.json" -w '%{http_code}' "$G/${DASH_API}/${DASH_NAME}")"
case "$CODE" in
  200) METHOD=PUT;  URL="$G/${DASH_API}/${DASH_NAME}" ;;
  404) METHOD=POST; URL="$G/${DASH_API}" ;;
  *)   echo "Grafana returned HTTP $CODE reading the dashboard:" >&2; cat "$WORK/existing.json" >&2; exit 1 ;;
esac

python3 - "$WORK/grafana-dashboard.json" "$WORK/existing.json" "$METHOD" "$FOLDER_UID" "$WORK/import.json" <<'PY'
import json, sys
src, existing, method, folder, out = sys.argv[1:]
d = json.load(open(src))
meta = d.setdefault("metadata", {})
if folder:
    meta.setdefault("annotations", {})["grafana.app/folder"] = folder
if method == "PUT":
    meta["resourceVersion"] = json.load(open(existing))["metadata"]["resourceVersion"]
json.dump(d, open(out, "w"))
PY

echo "==> ${METHOD} dashboard ${DASH_NAME}"
CODE="$(gapi -X "$METHOD" -H 'Content-Type: application/json' --data-binary "@$WORK/import.json" \
  -o "$WORK/resp.json" -w '%{http_code}' "$URL")"
if [[ "$CODE" != 200 && "$CODE" != 201 ]]; then
  echo "Grafana returned HTTP $CODE importing the dashboard:" >&2
  head -c 2000 "$WORK/resp.json" >&2; echo >&2
  exit 1
fi

echo "Done. Dashboard: /d/${DASH_NAME} on your Grafana Route."
echo "Rule health: kubectl -n openshift-user-workload-monitoring exec thanos-ruler-user-workload-0 \\"
echo "  -c thanos-ruler -- curl -s localhost:10902/api/v1/rules"
