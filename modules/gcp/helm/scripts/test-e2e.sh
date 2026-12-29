#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-e2e.sh — Smoke test of a running LangSmith install on GCP.
# Read-only: it changes nothing in the cluster, in GCP, or in your kubeconfig.
#
# What is tested:
#   1. The Helm release is deployed, not failed or stuck
#   2. The core services and each add-on turned on in terraform.tfvars are installed, and every
#      Deployment and StatefulSet of the release has finished its rollout
#   3. No autoscaler of the release is blind, and each of its KEDA ScaledObjects is Ready
#   4. The Gateway has an address, and its listeners and routes are accepted
#   5. DNS points at the Gateway
#   6. The certificate is trusted, and plain http does not serve LangSmith as well. No TLS is a warning.
#   7. The API (with Postgres and Redis), ClickHouse, and the web page answer
#   8. LangSmith advertises the address it is served on
#
# What is not tested: it sends no trace, so it does not show that the storage bucket can be
# written to. It does not look inside a separate sandbox cluster.
#
# Usage (from gcp/):
#   make test-e2e
#   LANGSMITH_URL=https://langsmith.example.com make test-e2e   # a proxy or your own ingress in front
#   CURL_CA_BUNDLE=/path/to/ca.pem make test-e2e                # a certificate from a private CA
#
# Exit 0 when every check passes, 1 when one fails or the cluster cannot be read (make itself then exits 2).
# A warning does not fail the run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$SCRIPT_DIR/../../infra"
source "$INFRA_DIR/scripts/_common.sh"

NAMESPACE="${NAMESPACE:-langsmith}"
RELEASE_NAME="${RELEASE_NAME:-langsmith}"
GATEWAY_NAMESPACE="envoy-gateway-system"

PASSED=0
FAILED=0
WARNED=0
_unconfirmed=""
ok()   { PASSED=$((PASSED + 1)); pass "$1"; }
bad()  { FAILED=$((FAILED + 1)); fail "$1"; }
note() { WARNED=$((WARNED + 1)); warn "$1"; }

# ── Resolve the install ───────────────────────────────────────────────────────
# terraform.tfvars, then TF_VAR_*, then the variables.tf default, for settings with no Terraform output.
_setting() {
  local value env="TF_VAR_$1"
  value="$(_parse_tfvar "$1")"
  if [[ -z "$value" ]] && ! grep -qE "^[[:space:]]*$1[[:space:]]*=" "$INFRA_DIR/terraform.tfvars" 2>/dev/null; then
    value="${!env-$2}"
  fi
  printf '%s' "$value"
}

# The output is what was applied, wherever it was set (*.auto.tfvars, -var, TF_VAR_*).
# An output can be empty on purpose: no domain means the install is served on its IP.
_applied() { terraform -chdir="$INFRA_DIR" output -raw "$1" 2>/dev/null || _setting "$1" "$2"; }

CLUSTER_NAME="$(terraform -chdir="$INFRA_DIR" output -raw cluster_name 2>/dev/null)" || CLUSTER_NAME=""
if [[ -z "$CLUSTER_NAME" ]]; then
  fail "Could not read cluster_name from the Terraform outputs. Run make apply first, or make init on a new machine."
  exit 1
fi
PROJECT_ID="$(_applied project_id "")"
REGION="$(_applied region us-west2)"
DOMAIN="$(_applied langsmith_domain langsmith.example.com)"
TLS_SOURCE="$(_applied tls_certificate_source none)"
# With another ingress, Terraform creates no Gateway, and only the caller knows the address.
# The output is "not installed" when install_ingress is false.
_ingress="$(_applied ingress_type envoy)"
[[ "$(_setting install_ingress true)" == "true" ]] || _ingress="not installed"
MODULE_GATEWAY=false
[[ "$_ingress" != "envoy" ]] || MODULE_GATEWAY=true
CLICKHOUSE_SOURCE="$(_applied clickhouse_source in-cluster)"
GATEWAY_NAME="$(_applied name_prefix ls)-$(_applied environment prod)-gateway"

# A kubeconfig of its own, so the test cannot read another cluster or change the current context.
KUBECONFIG="$(mktemp)"
export KUBECONFIG
_ERRORS="$(mktemp)"
trap 'rm -f "$KUBECONFIG" "$_ERRORS"' EXIT
# Helm prefers these to the kubeconfig.
unset HELM_KUBECONTEXT HELM_KUBEAPISERVER HELM_KUBETOKEN
if ! _err=$(gcloud container clusters get-credentials "$CLUSTER_NAME" \
  --region "$REGION" --project "$PROJECT_ID" --quiet 2>&1 >/dev/null); then
  fail "Could not get credentials for cluster $CLUSTER_NAME"
  printf '%s\n' "$_err"
  exit 1
fi
_kubectl() { kubectl --request-timeout=15s "$@"; }
# Prints the objects of this release. Agents that users deploy share the namespace but not the
# label, so one broken agent does not fail the test.
_list() { _kubectl get "$1" -n "$NAMESPACE" -l "app.kubernetes.io/instance=$RELEASE_NAME" -o jsonpath="$2" 2>"$_ERRORS"; }
# --raw skips API discovery, which repeats the timeout five times when the cluster does not answer.
if ! _err=$(_kubectl get --raw "/api/v1/namespaces/$NAMESPACE" 2>&1 >/dev/null); then
  fail "Could not read namespace $NAMESPACE in cluster $CLUSTER_NAME, so nothing was tested"
  printf '%s\n' "$_err"
  info "If gke_master_authorized_cidrs is set, check that it holds your current public IP."
  exit 1
fi

echo ""
echo "══════════════════════════════════════════════════════"
echo "  LangSmith GCP — Smoke test"
echo "══════════════════════════════════════════════════════"
info "Cluster: $CLUSTER_NAME   Namespace: $NAMESPACE"

# ── 1. Helm release ───────────────────────────────────────────────────────────
header "Helm release"
_status=$(helm status "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null \
  | grep -oE '"status": ?"[^"]*"' | awk -F'"' 'NR == 1 { print $4 }') || _status=""
if [[ "$_status" == "deployed" ]]; then
  ok "Release $RELEASE_NAME is deployed"
else
  bad "Release $RELEASE_NAME is ${_status:-not installed}"
fi

# ── 2. Workloads ──────────────────────────────────────────────────────────────
header "Workloads"
_workloads_read=true
_workloads=$(_list deployments,statefulsets \
  '{range .items[*]}{.metadata.name}|{.spec.replicas}|{.status.replicas}|{.status.readyReplicas}|{.status.updatedReplicas}|{.metadata.generation}|{.status.observedGeneration}{"\n"}{end}') \
  || { _workloads=""; _workloads_read=false; bad "Could not read the workloads: $(tail -1 "$_ERRORS")"; }

# A component that is not installed at all is not in the list, so these are looked for by name.
# deploy.sh reads the add-on flags from terraform.tfvars only, so this does too.
_required=" frontend backend platform-backend queue ingest-queue "
_require() {
  local name
  for name in "$@"; do
    [[ "$_required" == *" $name "* ]] || _required+="$name "
  done
}
if _tfvar_is_true enable_deployments; then _require host-backend listener operator; fi
if _tfvar_is_true enable_agent_builder; then _require fleet-tool-server fleet-trigger-server; fi
if _tfvar_is_true enable_fleet; then
  _require standalone-fleet-api-server standalone-fleet-queue host-backend fleet-tool-server fleet-trigger-server
fi
if _tfvar_is_true enable_polly || _tfvar_is_true enable_standalone_polly; then
  _require standalone-polly-api-server standalone-polly-queue
fi
if _tfvar_is_true enable_insights || _tfvar_is_true enable_standalone_insights; then
  _require standalone-insights-api-server standalone-insights-queue
fi
if _tfvar_is_true enable_smithdb; then
  _require smithdb-cluster-manager smithdb-ingestion smithdb-query smithdb-compaction smithdb-compaction-worker
fi
# When the list cannot be read, that failure is the answer, not one more for each service.
if [[ "$_workloads_read" == "true" ]]; then
  for _name in $_required; do
    if ! grep -q "^$RELEASE_NAME-$_name|" <<< "$_workloads"; then
      bad "$RELEASE_NAME-$_name is not installed"
    elif grep -q "^$RELEASE_NAME-$_name|0|" <<< "$_workloads"; then
      bad "$RELEASE_NAME-$_name is scaled to 0, so nothing does its work"
    fi
  done
  _clickhouse=false
  if grep -q "^$RELEASE_NAME-clickhouse|" <<< "$_workloads"; then _clickhouse=true; fi
  if [[ "$CLICKHOUSE_SOURCE" == "in-cluster" && "$_clickhouse" == "false" ]]; then
    bad "$RELEASE_NAME-clickhouse is not installed, and clickhouse_source is in-cluster. If your values use another ClickHouse, set clickhouse_source to match."
  elif [[ "$CLICKHOUSE_SOURCE" != "in-cluster" && "$_clickhouse" == "true" ]]; then
    bad "clickhouse_source is $CLICKHOUSE_SOURCE, but the chart runs its own single-pod ClickHouse, so traces go there. Set clickhouse.external in langsmith-values-local.yaml."
  fi
fi
if _tfvar_is_true enable_sandboxes && [[ "$(_setting sandbox_runtime_source in-cluster)" != "external" ]]; then
  # Its name can include the chart name, so deploy.sh finds it by label as well.
  if ! _sandbox_host=$(_kubectl get deployments -n "$NAMESPACE" -l "app.kubernetes.io/instance=$RELEASE_NAME,app=sandbox-host" -o name 2>"$_ERRORS"); then
    bad "Could not read the sandbox-host Deployment: $(tail -1 "$_ERRORS")"
  elif [[ -z "$_sandbox_host" ]]; then
    bad "sandbox-host is not installed"
  fi
fi

while IFS='|' read -r _name _want _total _ready _updated _generation _observed; do
  [[ -n "$_name" ]] || continue
  _want="${_want:-1}"
  if [[ "$_want" -eq 0 ]]; then
    # A required service at 0 has already failed above.
    [[ "$_required" == *" ${_name#"$RELEASE_NAME-"} "* ]] || skip "$_name is scaled to 0"
  elif [[ "${_ready:-0}" -lt "$_want" ]]; then
    bad "$_name has ${_ready:-0} of $_want replicas ready. If it is still starting or scaling up, wait a few minutes and test again."
  elif [[ "${_updated:-0}" -lt "$_want" ]]; then
    bad "$_name has ${_updated:-0} of $_want replicas on the current version"
  elif [[ "${_total:-0}" -gt "${_updated:-0}" || "${_observed:-0}" -lt "${_generation:-0}" ]]; then
    # The old replicas answer until the new ones are ready, so the service still looks healthy.
    bad "$_name has not finished its rollout: replicas of an older version still run"
  else
    ok "$_name ready (${_ready:-0}/$_want)"
  fi
done <<< "$_workloads"

# ── 3. Autoscaling ────────────────────────────────────────────────────────────
header "Autoscaling"
_hpas=$(_list hpa \
  '{range .items[*]}{.metadata.name}|{.spec.minReplicas}|{.spec.maxReplicas}|{.status.currentReplicas}|{.status.conditions[?(@.type=="ScalingActive")].status}|{.status.conditions[?(@.type=="ScalingActive")].reason}|{.spec.scaleTargetRef.name}{"\n"}{end}') \
  || { _hpas=""; bad "Could not read the autoscalers: $(tail -1 "$_ERRORS")"; }
_scaled=$(_list scaledobjects \
  '{range .items[*]}{.metadata.name}|{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}') || {
  _scaled=""
  # Without KEDA the cluster has no such type, and there is nothing to test.
  grep -q "doesn't have a resource type" "$_ERRORS" || bad "Could not read the ScaledObjects: $(tail -1 "$_ERRORS")"
}
[[ -n "$_hpas$_scaled" ]] || info "The release has no autoscalers"
while IFS='|' read -r _name _min _max _current _active _reason _target; do
  [[ -n "$_name" ]] || continue
  # The autoscaler can take minutes to notice a scale to or from 0, so the service's own count decides.
  if grep -q "^$_target|0|" <<< "$_workloads"; then
    skip "$_name is paused, because its service is scaled to 0"
  elif [[ "$_reason" == "ScalingDisabled" ]]; then
    skip "$_name was not checked: it still reports its service as scaled to 0. Wait a few minutes and test again."
  elif [[ "$_active" != "True" ]]; then
    bad "$_name cannot read its metrics, so it does not scale (${_reason:-no reason given}). Just after a deploy, wait a few minutes and test again."
  elif [[ "$_max" -gt "${_min:-1}" && "${_current:-0}" -ge "$_max" ]]; then
    note "$_name is at its maximum of $_max replicas"
  else
    ok "$_name can scale (${_current:-0} now, $_max at most)"
  fi
done <<< "$_hpas"
while IFS='|' read -r _name _ready; do
  [[ -n "$_name" ]] || continue
  if [[ "$_ready" == "True" ]]; then
    ok "ScaledObject $_name is Ready"
  else
    bad "ScaledObject $_name is not Ready"
  fi
done <<< "$_scaled"

# ── 4. Gateway ────────────────────────────────────────────────────────────────
GATEWAY_IP=""
if [[ "$MODULE_GATEWAY" == "true" ]]; then
  header "Gateway"
  _gateway() { _kubectl get gateway "$GATEWAY_NAME" -n "$GATEWAY_NAMESPACE" -o jsonpath="$1" 2>/dev/null || true; }
  GATEWAY_IP=$(_gateway '{.status.addresses[0].value}')
  if [[ "$(_gateway '{.status.conditions[?(@.type=="Programmed")].status}')" == "True" && -n "$GATEWAY_IP" ]]; then
    ok "Gateway $GATEWAY_NAME is programmed at $GATEWAY_IP"
  else
    bad "Gateway $GATEWAY_NAME is not programmed, or has no address"
  fi

  _listeners=$(_gateway '{range .status.listeners[*]}{.name}|{.conditions[?(@.type=="Programmed")].status}|{.conditions[?(@.type=="ResolvedRefs")].status}|{.conditions[?(@.type=="ResolvedRefs")].message}{"\n"}{end}')
  _listener="http"
  [[ "$TLS_SOURCE" == "none" ]] || _listener="https"
  IFS='|' read -r _name _programmed _resolved _message <<< "$(grep "^$_listener|" <<< "$_listeners" || true)"
  if [[ -z "$_name" ]]; then
    bad "The Gateway has no $_listener listener, and tls_certificate_source is $TLS_SOURCE"
  elif [[ "$_programmed" == "True" && "$_resolved" == "True" ]]; then
    ok "The $_listener listener is ready"
  else
    bad "The $_listener listener is not ready: ${_message:-no reason given}"
  fi

  _routes_read=true
  _routes=$(_list httproutes \
    '{range .items[*]}{.metadata.name}|{.status.parents[*].conditions[?(@.type=="Accepted")].status}|{.status.parents[*].conditions[?(@.type=="ResolvedRefs")].status}{"\n"}{end}') || {
    _routes=""
    _routes_read=false
    bad "Could not read the HTTPRoutes: $(tail -1 "$_ERRORS")"
  }
  [[ "$_routes_read" == "false" ]] || grep -q "^$RELEASE_NAME|" <<< "$_routes" || bad "HTTPRoute $RELEASE_NAME is not installed"
  while IFS='|' read -r _name _accepted _resolved; do
    [[ -n "$_name" ]] || continue
    if [[ -z "$_accepted" || -z "$_resolved" || "$_accepted $_resolved" == *False* || "$_accepted $_resolved" == *Unknown* ]]; then
      bad "HTTPRoute $_name is not accepted by the Gateway"
    else
      ok "HTTPRoute $_name is accepted"
    fi
  done <<< "$_routes"
fi

# ── Address ───────────────────────────────────────────────────────────────────
header "Address"
_scheme="http"
[[ "$TLS_SOURCE" == "none" ]] || _scheme="https"
BASE_URL="${LANGSMITH_URL:-}"
[[ -z "$BASE_URL" || "$BASE_URL" == *://* ]] || BASE_URL="https://$BASE_URL"
if [[ -z "$BASE_URL" && "$MODULE_GATEWAY" == "true" && -n "${DOMAIN:-$GATEWAY_IP}" ]]; then
  BASE_URL="$_scheme://${DOMAIN:-$GATEWAY_IP}"
fi
BASE_URL="${BASE_URL%/}"
# Schemes and host names have no case. A path does.
_lower_host() {
  local origin
  origin="$(grep -oE '^[^:]*://[^/]*' <<< "$1" || true)"
  printf '%s%s' "$(tr '[:upper:]' '[:lower:]' <<< "$origin")" "${1#"$origin"}"
}
BASE_URL="$(_lower_host "$BASE_URL")"

if [[ -z "$BASE_URL" ]]; then
  bad "No address to test. Set LANGSMITH_URL to the address users open."
else
  info "URL: $BASE_URL"
  _host="${BASE_URL#*://}"
  _host="${_host%%/*}"
  _host="${_host%%:*}"

  # ── 5. DNS ──────────────────────────────────────────────────────────────────
  if [[ ! "$_host" =~ ^[0-9.]+$ ]]; then
    # curl looks the name up as a browser does (IPv6, /etc/hosts), and exits 6 when it cannot.
    _rc=0
    curl -sk -o /dev/null --connect-timeout 5 --max-time 15 "$BASE_URL/" 2>/dev/null || _rc=$?
    _addresses=$(dig +short "$_host" 2>/dev/null | grep -E '^[0-9.]+$' || true)
    if [[ "$_rc" -eq 6 ]]; then
      bad "$_host has no DNS record. Point it at ${GATEWAY_IP:-your ingress}."
    elif ! command -v dig >/dev/null 2>&1; then
      skip "dig is not installed, so whether $_host points at the Gateway was not checked"
    elif [[ -z "$_addresses" ]]; then
      note "This machine finds $_host, but public DNS has no IPv4 address for it. Others may not reach it."
    elif [[ -z "$GATEWAY_IP" || -n "${LANGSMITH_URL:-}" ]] || grep -qxF "$GATEWAY_IP" <<< "$_addresses"; then
      ok "$_host resolves to ${_addresses//$'\n'/, }"
    else
      note "$_host resolves to ${_addresses//$'\n'/, }, not to the Gateway at $GATEWAY_IP. That is right only with a proxy in front."
    fi
  fi

  # ── 6. Certificate, 7. API and web page ─────────────────────────────────────
  # The certificate is checked on its own, so the requests after it still show whether LangSmith answers.
  if [[ "$BASE_URL" == https://* ]]; then
    if _err=$(curl -sS -o /dev/null --connect-timeout 5 --max-time 15 "$BASE_URL/" 2>&1); then
      ok "The certificate is valid and trusted"
    else
      bad "The certificate check failed: ${_err#curl: }"
    fi
    _code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 "http://$_host/" 2>/dev/null) || _code=""
    if [[ "$_code" == "200" ]]; then
      note "http://$_host also serves LangSmith, without encryption and without a redirect to https"
    fi
  else
    note "LangSmith is served without TLS, so this install is not finished. Set tls_certificate_source, or set LANGSMITH_URL to the https address of the proxy in front."
  fi

  _code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 "$BASE_URL/api/v1/health" 2>/dev/null) || _code="no answer"
  if [[ "$_code" == "200" ]]; then
    ok "The API is healthy (/api/v1/health)"
  else
    bad "The API health check returned $_code (/api/v1/health)"
    if [[ "$_code" != [1-5][0-9][0-9] && "$(_setting gateway_load_balancer_type external)" == "internal" ]]; then
      info "gateway_load_balancer_type is internal, so run this test from inside the VPC."
    fi
  fi

  # /api/v1/health does not cover ClickHouse, which stores the traces. This endpoint reads its free disk space.
  _code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 30 "$BASE_URL/api/v1/info/health" 2>/dev/null) || _code="no answer"
  if [[ "$_code" == "200" ]]; then
    ok "ClickHouse answers (/api/v1/info/health)"
  elif [[ "$CLICKHOUSE_SOURCE" == "in-cluster" ]]; then
    bad "The ClickHouse check returned $_code (/api/v1/info/health)"
  else
    _unconfirmed="ClickHouse was not confirmed to work. Send a trace and check that it appears."
    # An external ClickHouse can refuse to show its disks, or have none to show, and still store traces.
    note "The ClickHouse check returned $_code (/api/v1/info/health)"
  fi

  _page=$(curl -skL -w '\n%{http_code}' --connect-timeout 5 --max-time 15 "$BASE_URL/" 2>/dev/null) || _page=""
  if [[ "${_page##*$'\n'}" == "200" ]] && grep -q "LangSmith" <<< "$_page"; then
    ok "The web page loads"
  else
    bad "The web page does not load"
  fi

  # ── 8. Advertised address ───────────────────────────────────────────────────
  # SDK clients and the OAuth callbacks use this address, not the one in the browser.
  _advertised=$(_kubectl get configmap "$RELEASE_NAME-config" -n "$NAMESPACE" \
    -o jsonpath='{.data.LANGSMITH_PUBLIC_API_ENDPOINT}' 2>/dev/null) || _advertised=""
  if [[ -z "$_advertised" ]]; then
    skip "The chart does not set LANGSMITH_PUBLIC_API_ENDPOINT, so the advertised address was not checked"
  elif [[ "$(_lower_host "$_advertised")" == "$BASE_URL/"* ]]; then
    ok "LangSmith advertises the address it is served on"
  elif [[ "$(_lower_host "$_advertised")" == "https://${BASE_URL#http://}/"* ]]; then
    # The missing TLS is already a warning above.
    info "LangSmith advertises $_advertised, which works once TLS is on"
  else
    bad "LangSmith advertises $_advertised, but it is served on $BASE_URL"
  fi
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo "══════════════════════════════════════════════════════"
_summary="$PASSED passed, $FAILED failed, $WARNED warning(s)"
if [[ "$FAILED" -eq 0 ]]; then
  echo "  PASSED: $_summary"
  [[ -z "$_unconfirmed" ]] || echo "  $_unconfirmed"
else
  echo "  FAILED: $_summary"
fi
echo "══════════════════════════════════════════════════════"
echo ""
[[ "$FAILED" -eq 0 ]]
