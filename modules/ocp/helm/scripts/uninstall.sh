#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# uninstall.sh — TEARDOWN.md steps 1-4, plus the add-ons the Makefile installs.
#
# Usage (from the module root):   make uninstall        (then make destroy)
#
# Order:
#   1. LangGraph Platform CRs (lgp --all), while the operator can still finalize them,
#      then the lgps.apps.langchain.ai CRD (helm uninstall leaves CRDs behind)
#   2. Helm releases langsmith-auth-proxy (if present) and langsmith
#      Then the add-ons, if present: grafana release + namespace + ClusterRoleBinding,
#      the langsmith-observability PrometheusRule, and keda (after langsmith, whose
#      ScaledObjects it manages)
#   3. cert-manager (a Terraform helm_release — removing it here is optional, and the
#      next terraform destroy/refresh simply finds it gone)
#   4. the langsmith namespace
#
# User-workload monitoring (openshift-monitoring/cluster-monitoring-config) is
# cluster-wide and left as is.
#
# Env: ASSUME_YES=1 skips the confirmation; KEEP_CERT_MANAGER=1 skips step 3;
#      OCP_KUBECONFIG.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

NS="${NAMESPACE:-langsmith}"

_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }

echo ""
warn "This removes LangSmith and ALL its data (bundled Postgres/Redis/RustFS/SmithDB PVCs)"
warn "from the cluster at $(oc whoami --show-server 2>/dev/null)."
_confirm "Uninstall?" || { echo "  Aborted."; exit 1; }

_release_exists() { helm status "$1" -n "$2" >/dev/null 2>&1; }
_uninstall() {
  if _release_exists "$1" "$2"; then
    helm uninstall "$1" -n "$2" --wait --timeout 10m
    pass "helm uninstall $1 -n $2"
  else
    skip "Release $1 not in $2"
  fi
}

header "1. LangGraph Platform resources"
if oc get crd lgps.apps.langchain.ai >/dev/null 2>&1; then
  oc delete lgp --all -n "$NS" --wait=true --timeout=300s || warn "lgp delete did not finish; continuing"
  oc delete crd lgps.apps.langchain.ai --wait=true --timeout=120s
  pass "lgp CRs and CRD removed"
else
  skip "CRD lgps.apps.langchain.ai not present"
fi

header "2. Helm releases"
_uninstall langsmith-auth-proxy "$NS"
_uninstall langsmith "$NS"
oc delete prometheusrule langsmith-observability -n "$NS" --ignore-not-found
if _release_exists grafana grafana; then
  _uninstall grafana grafana
  oc delete clusterrolebinding grafana-cluster-monitoring-view --ignore-not-found
  oc delete namespace grafana --wait=true --timeout=120s --ignore-not-found
fi
_uninstall keda keda
oc delete namespace keda --wait=true --timeout=120s --ignore-not-found

header "3. cert-manager"
if [[ "${KEEP_CERT_MANAGER:-0}" == "1" ]]; then
  skip "Kept (KEEP_CERT_MANAGER=1)"
else
  oc delete clusterissuer letsencrypt-prod --ignore-not-found
  _uninstall cert-manager cert-manager
fi

header "4. Namespace ${NS}"
if oc get namespace "$NS" >/dev/null 2>&1; then
  if ! oc delete namespace "$NS" --wait=true --timeout=180s; then
    warn "Namespace $NS still Terminating. Look for a pod/PVC holding a"
    warn "kubernetes.io/pvc-protection finalizer: oc get pvc,pods -n $NS"
    exit 1
  fi
  pass "Namespace $NS deleted"
else
  skip "Namespace $NS not present"
fi

echo ""
pass "Uninstalled. Next: make destroy"
