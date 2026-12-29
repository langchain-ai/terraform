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
#   BEACON_CHECK_TIMEOUT      seconds to wait for the pod, 100 by default
#   SKIP_BEACON_CHECK=true    skips the check, for example when LangSmith uses a proxy
#
# Exit 1 when Beacon is unreachable and LangSmith has no cached license for this key, otherwise 0.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  bash "${BASH_SOURCE[0]}" ${@+"$@"}
  return $?
fi

set -euo pipefail

NAMESPACE="${NAMESPACE:-langsmith}"
RELEASE_NAME="${RELEASE_NAME:-langsmith}"
BEACON_CHECK_IMAGE="${BEACON_CHECK_IMAGE:-docker.io/curlimages/curl:8.11.1}"
BEACON_URL="https://beacon.langchain.com"
_timeout="${BEACON_CHECK_TIMEOUT:-100}"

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
  echo "           The deploy continues." >&2
  echo "           A first install cannot start if Beacon is unreachable." >&2
  echo "           If the cluster cannot pull $BEACON_CHECK_IMAGE, set BEACON_CHECK_IMAGE to an image with curl." >&2
  exit 0
}

echo "Checking the connection from the cluster to beacon.langchain.com..."
# A missing Deployment prints nothing and succeeds, so a failure means that the state of LangSmith is unknown.
if ! _ready=$(kubectl get deployment "${RELEASE_NAME}-platform-backend" -n "$NAMESPACE" --ignore-not-found \
  -o jsonpath='{.status.readyReplicas}' 2>/dev/null); then
  _not_run "kubectl could not read the ${RELEASE_NAME}-platform-backend Deployment"
fi
# LangSmith caches a license for each key, so the cache covers an outage only when this key is the one already deployed.
_same_key=false
if [[ "${_ready:-0}" -gt 0 ]]; then
  _deployed_key=$(kubectl get secret langsmith-config -n "$NAMESPACE" \
    -o jsonpath='{.data.langsmith_license_key}' 2>/dev/null | base64 --decode 2>/dev/null) || _deployed_key=""
  [[ "$_deployed_key" != "$TF_VAR_langsmith_license_key" ]] || _same_key=true
fi
# Network policies select pods by label, so the pod carries the labels of platform-backend.
# On a running install it does not, because the autoscaler and the disruption budget of platform-backend would count it.
_labels="app.kubernetes.io/name: langsmith-beacon-check"
if [[ "${_ready:-0}" -eq 0 ]]; then
  _labels="app.kubernetes.io/name: langsmith
    app.kubernetes.io/instance: $RELEASE_NAME
    app.kubernetes.io/component: ${RELEASE_NAME}-platform-backend"
fi
if ! _create_error=$(kubectl create -n "$NAMESPACE" -f - 2>&1 >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $_pod
  labels:
    $_labels
spec:
  restartPolicy: Never
  activeDeadlineSeconds: $((_timeout + 20))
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

# The default leaves time to pull the image and for all three curl attempts.
_deadline=$((SECONDS + _timeout))
_exit_code=""
_waiting=""
while (( SECONDS < _deadline )); do
  _state=$(kubectl get pod "$_pod" -n "$NAMESPACE" --request-timeout=10s \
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
# curl exits with 1 to 99, so anything higher is a container that failed or was killed.
if (( _exit_code > 99 )); then
  _not_run "the check pod failed with exit code $_exit_code"
fi

if [[ "$_same_key" == true ]]; then
  echo "  WARNING: the cluster cannot reach beacon.langchain.com (${_curl_error:-curl exit code $_exit_code})." >&2
  echo "           LangSmith keeps running if it has already started with this license key, but only until its cached license expires." >&2
  echo "           Allow HTTPS egress to beacon.langchain.com:443." >&2
  echo "           The deploy continues." >&2
  exit 0
fi
echo "ERROR: the cluster cannot reach beacon.langchain.com (${_curl_error:-curl exit code $_exit_code})." >&2
if [[ "${_ready:-0}" -gt 0 ]]; then
  echo "       LangSmith is running, but not confirmed to use this license key, and a cached license only covers the key it was fetched with." >&2
  echo "       New pods could not start, so this deploy stops here." >&2
else
  echo "       With an lcl_ license key, LangSmith cannot start without it, so this deploy stops here." >&2
fi
if [[ "$_exit_code" == "60" ]]; then
  echo "       The connection works, but the certificate is not trusted, which usually means that the network inspects TLS." >&2
  echo "       Exempt beacon.langchain.com from inspection, then run make deploy again." >&2
  echo "       If LangSmith is set up to trust that certificate authority, run: SKIP_BEACON_CHECK=true make deploy" >&2
else
  echo "       Allow HTTPS egress to beacon.langchain.com:443, then run make deploy again." >&2
  echo "       If LangSmith reaches Beacon another way, such as a proxy, run: SKIP_BEACON_CHECK=true make deploy" >&2
fi
echo "       Refer to \"Required outbound access\" in modules/gcp/README.md." >&2
exit 1
