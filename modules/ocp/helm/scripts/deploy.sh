#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Deploys or upgrades LangSmith via Helm on OpenShift.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELM_DIR="$SCRIPT_DIR/.."

RELEASE_NAME="${RELEASE_NAME:-langsmith}"
NAMESPACE="${NAMESPACE:-langsmith}"
# Pin an EXACT chart patch, not a `~` range. A `~0.18.0` range bit this project live
# on 2026-12-10: a routine `helm upgrade` silently resolved to the newest 0.18.x
# available at apply time (0.18.23) instead of the 0.18.10 every prior revision had
# actually run, causing more simultaneous ReplicaSet churn across the namespace than
# a values-only change would have, and briefly destabilizing an unrelated component
# (langsmith-host-backend) mid-rollout. 0.18.23 is what's actually live and verified
# stable on this cluster as of that run (confirmed via `helm history` + per-pod
# health/log checks) — kept as the pin going forward rather than rolling back to
# 0.18.10, since another live upgrade to "fix" the version would be strictly more
# risky than just being deliberate about the one already running. Override with the
# CHART_VERSION env var only when you've confirmed the exact target patch, never
# with another `~`/`^` range. Note this script predates the all-bundled
# values-vNN.yaml + langsmith-secrets.auto.yaml convention (LANGSMITH_INSTALL.md
# §2-3) and isn't the path actually used for that install — it still expects
# values-overrides.yaml for external Postgres/Redis.
CHART_VERSION="${CHART_VERSION:-0.18.23}"
OVERRIDES_FILE="$HELM_DIR/values/values-overrides.yaml"

if [[ ! -f "$OVERRIDES_FILE" ]]; then
  echo "ERROR: $OVERRIDES_FILE not found." >&2
  echo "Copy values-overrides.yaml.example to values-overrides.yaml and fill in your values." >&2
  exit 1
fi

helm upgrade --install "$RELEASE_NAME" langchain/langsmith \
  --namespace "$NAMESPACE" \
  --create-namespace \
  ${CHART_VERSION:+--version "$CHART_VERSION"} \
  -f "$HELM_DIR/values/values.yaml" \
  -f "$OVERRIDES_FILE" \
  --wait

echo "LangSmith deployed."
echo "Access it via the Route: $(oc get route langsmith -n "$NAMESPACE" -o jsonpath='{.spec.host}' 2>/dev/null || echo '<check oc get route -n '"$NAMESPACE"'>')"
