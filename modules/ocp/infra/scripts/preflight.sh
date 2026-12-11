#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# preflight.sh — Local checks before Apply 1, plus cluster checks once one exists.
#
# Usage (from the module root):   make preflight
#
#   1. infra/scripts/local-preflight.sh — RSA SSH key pair (offers to generate one)
#      and the Red Hat pull secret.
#   2. Local tools on PATH, and an Azure CLI login.
#   3. If generated/kubeconfig exists: helm/scripts/preflight-check.sh (oc/kubectl
#      reach the cluster, langchain Helm repo added and updated).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"
_resolve_kubeconfig

_errors=0

header "1. SSH key + pull secret (local-preflight.sh)"
if ! "$SCRIPT_DIR/local-preflight.sh"; then
  _errors=$((_errors + 1))
fi

header "2. Local tools"
for bin in terraform az oc kubectl helm python3 openssl curl ssh; do
  if command -v "$bin" >/dev/null 2>&1; then
    pass "$bin"
  else
    fail "$bin not found on PATH"
    _errors=$((_errors + 1))
  fi
done
if command -v az >/dev/null 2>&1; then
  if az account show >/dev/null 2>&1; then
    pass "az logged in"
  else
    fail "az is not logged in — run: az login"
    _errors=$((_errors + 1))
  fi
fi

header "3. Cluster (after Apply 1)"
if [[ -f "$KUBECONFIG" ]]; then
  if "$HELM_DIR/scripts/preflight-check.sh"; then
    pass "Cluster reachable with $KUBECONFIG"
  else
    _errors=$((_errors + 1))
  fi
else
  skip "No kubeconfig at ${KUBECONFIG#"$MODULE_DIR"/} yet — expected before Apply 1"
fi

echo ""
if (( _errors > 0 )); then
  fail "Preflight found $_errors problem(s)."
  exit 1
fi
pass "Preflight OK."
