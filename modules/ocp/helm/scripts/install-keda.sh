#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# install-keda.sh — Install (or upgrade) KEDA, which the LangSmith chart needs here.
#
# Usage (from the module root):   make keda        (make deploy runs it when KEDA is missing)
#
# values-v18.yaml turns on KEDA ScaledObjects for queue/ingestQueue and
# operator.kedaEnabled (LANGSMITH_INSTALL.md §7/§8). Without KEDA's CRDs the LangSmith
# install fails with: no matches for kind "ScaledObject" in version "keda.sh/v1alpha1".
# KEDA is not part of Terraform; it is a plain Helm release in its own namespace.
#
# Env: KEDA_VERSION (exact chart version, default 2.20.1 — what this cluster runs),
#      OCP_KUBECONFIG (default generated/kubeconfig).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

KEDA_VERSION="${KEDA_VERSION:-$KEDA_CHART_VERSION_DEFAULT}"
_require_exact_version KEDA_VERSION "$KEDA_VERSION"

_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }

header "KEDA ${KEDA_VERSION} → namespace keda"
helm repo add kedacore https://kedacore.github.io/charts >/dev/null 2>&1 || true
helm repo update kedacore >/dev/null
helm upgrade --install keda kedacore/keda \
  --namespace keda --create-namespace \
  --version "$KEDA_VERSION" \
  --wait --timeout 10m

oc get crd scaledobjects.keda.sh >/dev/null
pass "KEDA ${KEDA_VERSION} installed; ScaledObject CRD present"
