#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Checks from inside the cluster that LangSmith can reach beacon.langchain.com.
# deploy.sh runs it before it changes the cluster.
#
# platform-backend exchanges an lcl_ license key with Beacon at startup and caches the result.
# A first install has no cached license, so without Beacon it shuts down and restarts in a loop.
# The check only tests the connection: it does not send the license key or validate it.
#
# Usage: TF_VAR_langsmith_license_key=... ./helm/scripts/check-beacon.sh
#   NAMESPACE, RELEASE_NAME   as in deploy.sh
#   BEACON_CHECK_IMAGE        an image with curl, for a cluster that cannot pull from Docker Hub
#   SKIP_BEACON_CHECK=true    skips the check, for example when LangSmith uses a proxy
#
# Exit 1 when Beacon is unreachable and platform-backend is not already running, otherwise 0.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  bash "${BASH_SOURCE[0]}" ${@+"$@"}
  return $?
fi

set -euo pipefail

NAMESPACE="${NAMESPACE:-langsmith}"
RELEASE_NAME="${RELEASE_NAME:-langsmith}"
BEACON_CHECK_IMAGE="${BEACON_CHECK_IMAGE:-docker.io/curlimages/curl:8.11.1}"
BEACON_URL="https://beacon.langchain.com"

if [[ "${SKIP_BEACON_CHECK:-}" == "true" ]]; then
  echo "  Beacon check skipped (SKIP_BEACON_CHECK=true)"
  exit 0
fi
# Any other key is an offline license, which LangSmith verifies without Beacon.
if [[ "${TF_VAR_langsmith_license_key:-}" != lcl_* ]]; then
  echo "  Beacon check skipped (only an lcl_ license key needs Beacon at startup)"
  exit 0
fi

_pod="langsmith-beacon-check-$(date +%s)-$$"
trap 'kubectl delete pod "$_pod" -n "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true' EXIT

_not_run() {
  echo "  WARNING: could not check the connection to beacon.langchain.com: $1" >&2
  echo "           The deploy continues. A first install cannot start if Beacon is unreachable." >&2
  echo "           If the cluster cannot pull $BEACON_CHECK_IMAGE, set BEACON_CHECK_IMAGE to an image with curl." >&2
  exit 0
}

echo "Checking the connection from the cluster to beacon.langchain.com..."
# It runs in the LangSmith namespace so that the same network policies apply to it.
if ! _create_error=$(kubectl create -n "$NAMESPACE" -f - 2>&1 >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $_pod
  labels:
    app.kubernetes.io/name: langsmith-beacon-check
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 120
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: curl
      image: $BEACON_CHECK_IMAGE
      command: ["curl", "-sS", "-o", "/dev/null", "--connect-timeout", "10", "--max-time", "15", "--retry", "2", "--retry-connrefused", "$BEACON_URL"]
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          cpu: 100m
          memory: 64Mi
YAML
); then
  _not_run "$_create_error"
fi

# Up to 100 seconds, which leaves time to pull the image and for all three curl attempts.
_exit_code=""
_waiting=""
for _ in {1..50}; do
  _state=$(kubectl get pod "$_pod" -n "$NAMESPACE" \
    -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}|{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null) || _state="|"
  _exit_code="${_state%%|*}"
  _waiting="${_state#*|}"
  [[ -z "$_exit_code" ]] || break
  case "$_waiting" in
    ImagePullBackOff|InvalidImageName|CreateContainerConfigError|CreateContainerError|RunContainerError) break ;;
  esac
  sleep 2
done

if [[ -z "$_exit_code" ]]; then
  _not_run "the check pod did not run (${_waiting:-timed out})"
fi
if [[ "$_exit_code" == "0" ]]; then
  echo "  ✔ beacon.langchain.com is reachable"
  exit 0
fi

_curl_error=$(kubectl logs "$_pod" -n "$NAMESPACE" 2>/dev/null | grep '^curl:' | tail -n 1) || _curl_error=""
# curl uses 1 to 99. Anything higher is a container that failed or was killed.
if (( _exit_code > 99 )); then
  _not_run "the check pod failed with exit code $_exit_code"
fi

# A ready platform-backend has a cached license, which covers a Beacon outage until it expires.
_ready=$(kubectl get deployment "${RELEASE_NAME}-platform-backend" -n "$NAMESPACE" \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null) || _ready=""
if [[ "${_ready:-0}" -gt 0 ]]; then
  echo "  WARNING: the cluster cannot reach beacon.langchain.com (${_curl_error:-curl exit code $_exit_code})." >&2
  echo "           LangSmith keeps running on its cached license, but only until that license expires." >&2
  echo "           Allow HTTPS egress to beacon.langchain.com:443. The deploy continues." >&2
  exit 0
fi
echo "ERROR: the cluster cannot reach beacon.langchain.com (${_curl_error:-curl exit code $_exit_code})." >&2
echo "       With an lcl_ license key, LangSmith cannot start without it, so this deploy stops here." >&2
echo "       Allow HTTPS egress to beacon.langchain.com:443, then run make deploy again." >&2
echo "       Refer to \"Required outbound access\" in modules/gcp/README.md." >&2
echo "       If LangSmith reaches Beacon another way, such as a proxy, run: SKIP_BEACON_CHECK=true make deploy" >&2
exit 1
