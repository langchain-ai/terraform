#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-letsencrypt-issuer.sh — Checks that the HTTP-01 ClusterIssuer script
# (modules/k8s-bootstrap/scripts/letsencrypt-issuer.sh) acts on the cluster
# Terraform manages, with a different cluster selected in the caller's
# environment. Fake aws and kubectl; no AWS and no cluster.
#
# Usage: bash infra/scripts/test-letsencrypt-issuer.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISSUER="$SCRIPT_DIR/../modules/k8s-bootstrap/scripts/letsencrypt-issuer.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

mkdir -p "$TMP/bin" "$TMP/home"
# The fake aws records its call; it fails when AWS_FAIL is set.
cat > "$TMP/bin/aws" <<'FAKE'
#!/usr/bin/env bash
echo "aws $*" >> "$CALLS"
[[ -n "${AWS_FAIL:-}" ]] && exit 1
exit 0
FAKE
# The fake kubectl records the kubeconfig it was given and any manifest on stdin.
cat > "$TMP/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl KUBECONFIG=$KUBECONFIG $*" >> "$CALLS"
[[ "$1" == apply ]] && cat >> "$CALLS"
exit 0
FAKE
chmod +x "$TMP/bin/aws" "$TMP/bin/kubectl"

# run <expected exit> <name> <args...>: runs the script with cluster B selected
# in the environment, then leaves the calls in $TMP/calls and stderr in $TMP/err.
run() {
  local want="$1" name="$2"
  shift 2
  : > "$TMP/calls"
  CALLS="$TMP/calls" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
    KUBECONFIG="$TMP/home/.kube/cluster-b" \
    bash "$ISSUER" "$@" <<< "MANIFEST-BODY" 2> "$TMP/err"
  RC=$?
  if [[ "$RC" != "$want" ]]; then
    echo "FAIL: $name: exit $RC, want $want"; FAIL=$((FAIL + 1)); return 1
  fi
}
ok() { PASS=$((PASS + 1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
no_kubectl() { grep -q '^kubectl' "$TMP/calls" && bad "$1: kubectl ran"; }

# apply and delete use the managed cluster's own kubeconfig, not cluster B's.
if run 0 "apply selects the managed cluster" apply cluster-a us-east-1; then
  grep -q "^kubectl KUBECONFIG=$TMP/home/.kube/langsmith-cluster-a apply" "$TMP/calls" && ok || bad "apply did not use langsmith-cluster-a"
  grep -q 'cluster-b' "$TMP/calls" && bad "apply touched cluster-b"
  grep -q '^MANIFEST-BODY' "$TMP/calls" && ok || bad "apply dropped the manifest"
  grep -q -- '--name cluster-a --region us-east-1 .*--kubeconfig '"$TMP/home/.kube/langsmith-cluster-a" "$TMP/calls" && ok || bad "kubeconfig not refreshed for cluster-a"
fi
if run 0 "delete selects the managed cluster" delete cluster-a us-east-1; then
  grep -q "^kubectl KUBECONFIG=$TMP/home/.kube/langsmith-cluster-a delete clusterissuer letsencrypt-prod" "$TMP/calls" && ok || bad "delete did not use langsmith-cluster-a"
  grep -q 'cluster-b' "$TMP/calls" && bad "delete touched cluster-b"
fi

# A failed refresh: apply fails, delete skips. Neither falls back to cluster B.
if AWS_FAIL=1 run 1 "apply with a failed refresh" apply cluster-a us-east-1; then
  no_kubectl "apply with a failed refresh"; ok
fi
if AWS_FAIL=1 run 0 "delete with a failed refresh" delete cluster-a us-east-1; then
  no_kubectl "delete with a failed refresh"
  grep -q 'skipping the delete' "$TMP/err" && ok || bad "delete with a failed refresh did not warn"
fi

# State without a recorded cluster (written before the issuer kept one).
if run 0 "delete with no recorded cluster" delete "" ""; then
  no_kubectl "delete with no recorded cluster"
  [[ ! -s "$TMP/calls" ]] && ok || bad "delete with no recorded cluster called aws"
fi
if run 1 "apply with no cluster" apply "" ""; then
  no_kubectl "apply with no cluster"; ok
fi
run 2 "bad action" frobnicate cluster-a us-east-1 && ok

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
