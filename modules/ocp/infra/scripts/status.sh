#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# status.sh — What's deployed for the OCP module, and what to run next.
#
# Usage (from the module root):
#   make status          # full check
#   make status-quick    # skip cluster queries
#
# Read-only: reads tfvars keys (never secret values), Terraform state addresses, and
# cluster objects. No set -e — every check runs whatever the one before it returned.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"
_resolve_kubeconfig

QUICK=false
[[ "${1:-}" == "--quick" ]] && QUICK=true

NEXT_ACTION=""
set_next() { [[ -z "$NEXT_ACTION" ]] && NEXT_ACTION="$1"; }

# ── 1. Config ────────────────────────────────────────────────────────────────
header "1. Config (infra/terraform.auto.tfvars)"
if [[ -f "$(_tfvars_file)" ]]; then
  pass "$(basename "$(_tfvars_file)") exists"
  info "project=$(_parse_tfvar project)  location=$(_parse_tfvar location)  vm_size=$(_parse_tfvar vm_size)"
  info "hostname=$(_langsmith_host 2>/dev/null || echo '<unset>')"
else
  fail "No terraform.auto.tfvars"
  set_next "make setup-env"
fi

# ── 2. Secrets ───────────────────────────────────────────────────────────────
header "2. Secrets (infra/secrets.auto.tfvars — presence only)"
_missing=()
for key in ssh_public_key ssh_private_key pull_secret langsmith_license_key \
           langsmith_api_key_salt langsmith_jwt_secret langsmith_admin_password \
           langsmith_insights_encryption_key langsmith_polly_encryption_key \
           langsmith_fleet_encryption_key langsmith_engine_encryption_key \
           langsmith_engine_usage_signing_secret langsmith_sandboxes_callback_signing_jwk \
           langsmith_sandboxes_service_auth_secret langsmith_signing_jwks; do
  _secret_tfvar_set "$key" || _missing+=("$key")
done
if [[ ! -f "$SECRETS_TFVARS" ]]; then
  fail "secrets.auto.tfvars not found"
  set_next "make setup-env"
elif (( ${#_missing[@]} == 0 )); then
  pass "All secret variables set"
  _mode="$(_file_mode "$SECRETS_TFVARS")"
  [[ "$_mode" == "600" ]] || warn "mode $_mode — run: chmod 600 infra/secrets.auto.tfvars"
else
  fail "Missing: ${_missing[*]}"
  set_next "make setup-env"
fi

# ── 3. Terraform state ───────────────────────────────────────────────────────
header "3. Terraform state"
_state=""
if [[ -d "$INFRA_DIR/.terraform" ]]; then
  _state="$(terraform -chdir="$INFRA_DIR" state list 2>/dev/null)"
else
  fail "terraform init has not run"
  set_next "make init"
fi
_in_state() { grep -q "^$1" <<<"$_state"; }
if _in_state "module.azure_host."; then pass "Apply 1: module.azure_host"; else skip "Apply 1: module.azure_host not in state"; fi
if _in_state "module.k8s_cluster."; then pass "Apply 1: module.k8s_cluster"; else skip "Apply 1: module.k8s_cluster not in state"; fi
if ! _in_state "module.k8s_cluster."; then set_next "make apply-cluster   (Apply 1, 30-60+ min)"; fi
if _in_state "module.k8s_bootstrap."; then pass "Apply 2: module.k8s_bootstrap"; else skip "Apply 2: module.k8s_bootstrap not in state"; fi
if ! _in_state "module.k8s_bootstrap."; then set_next "make apply   (Apply 2)"; fi

if [[ -f "$GENERATED_DIR/kubeconfig" ]]; then
  pass "generated/kubeconfig exists"
else
  skip "generated/kubeconfig not written yet"
fi
if [[ -f "$VALUES_DIR/langsmith-secrets.auto.yaml" ]]; then
  pass "helm/values/langsmith-secrets.auto.yaml rendered"
else
  skip "helm/values/langsmith-secrets.auto.yaml not rendered yet (Apply 2 writes it)"
  set_next "make apply"
fi

# ── 4. Cluster ───────────────────────────────────────────────────────────────
header "4. Cluster"
if $QUICK; then
  skip "Skipped (--quick)"
elif ! _cluster_reachable; then
  fail "Cluster not reachable with ${KUBECONFIG}"
  [[ -f "$KUBECONFIG" ]] && set_next "Check the host VM / SSH tunnel, then make preflight"
else
  _nodes="$(oc get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | wc -l | tr -d ' ')"
  pass "API reachable — ${_nodes} node(s) Ready"

  if oc get crd clusterissuers.cert-manager.io >/dev/null 2>&1; then
    pass "cert-manager CRDs installed"
    _ready="$(oc get clusterissuer letsencrypt-prod -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
    if [[ "$_ready" == "True" ]]; then
      pass "ClusterIssuer letsencrypt-prod Ready"
    elif [[ "$(_parse_tfvar tls_certificate_source)" == "none" ]]; then
      skip "ClusterIssuer skipped (tls_certificate_source = none)"
    else
      fail "ClusterIssuer letsencrypt-prod ${_ready:-not found}"
      set_next "make cluster-issuer"
    fi
  else
    skip "cert-manager CRDs not installed"
  fi

  if oc get crd scaledobjects.keda.sh >/dev/null 2>&1; then
    pass "KEDA installed ($(helm list -n keda -f '^keda$' -o json 2>/dev/null | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[0]["chart"] if r else "not via helm")' 2>/dev/null))"
  else
    skip "KEDA not installed (make deploy installs it)"
  fi

  _rel="$(helm list -n langsmith -f '^langsmith$' -o json 2>/dev/null)"
  _chart="$(python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[0]["chart"]+" "+r[0]["status"] if r else "")' <<<"$_rel" 2>/dev/null)"
  if [[ -n "$_chart" ]]; then
    pass "Helm release langsmith: $_chart"
    _notready="$(oc get pods -n langsmith --no-headers 2>/dev/null | awk '$3!="Completed" {split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1}' | wc -l | tr -d ' ')"
    if [[ "$_notready" == "0" ]]; then pass "All langsmith pods Ready"; else warn "$_notready langsmith pod(s) not Ready — oc get pods -n langsmith"; fi
    _pending="$(oc get pvc -n langsmith --no-headers 2>/dev/null | awk '$2!="Bound"' | wc -l | tr -d ' ')"
    if [[ "$_pending" == "0" ]]; then pass "All langsmith PVCs Bound"; else warn "$_pending PVC(s) not Bound — see SCC_PATTERNS.md"; fi
    info "URL: https://$(_langsmith_host 2>/dev/null)"
  else
    skip "Helm release langsmith not installed"
    set_next "make deploy"
  fi

  if oc -n openshift-monitoring get configmap cluster-monitoring-config -o jsonpath='{.data.config\.yaml}' 2>/dev/null | grep -q 'enableUserWorkload: *true'; then
    pass "User-workload monitoring enabled"
  else
    skip "User-workload monitoring off (optional: make observability)"
  fi
  if helm status grafana -n grafana >/dev/null 2>&1; then
    pass "Grafana installed — https://$(oc -n grafana get route grafana -o jsonpath='{.spec.host}' 2>/dev/null)"
  else
    skip "Grafana not installed (optional: make observability)"
  fi
fi

# ── Next ─────────────────────────────────────────────────────────────────────
header "Next"
if [[ -n "$NEXT_ACTION" ]]; then
  action "$NEXT_ACTION"
else
  pass "Everything checked is in place."
  action "make test-e2e   (smoke test)"
fi
echo ""
