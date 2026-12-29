#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Runs check-beacon.sh against a stub kubectl. No cluster and no network.
# Usage: bash modules/gcp/helm/scripts/test-check-beacon.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT
mkdir -p "$TEST_TMP/bin"

# POD_STATE answers the pod query as <exit code>|<waiting reason>, and READY the deployment query.
cat > "$TEST_TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$KUBECTL_LOG"
case "$1 $2" in
  "create -n")
    cat > "$POD_FILE"
    if [[ -n "${CREATE_ERROR:-}" ]]; then echo "$CREATE_ERROR" >&2; exit 1; fi ;;
  "get pod") printf '%s' "$POD_STATE" ;;
  "get deployment") [[ -n "${READY:-}" ]] || exit 1; printf '%s' "$READY" ;;
  "logs "*) echo "curl: (28) Connection timed out after 10002 milliseconds" ;;
  "delete pod") ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\n' > "$TEST_TMP/bin/sleep"
chmod +x "$TEST_TMP/bin/kubectl" "$TEST_TMP/bin/sleep"

failed=0
LICENSE_MARK="test-only-license"
# run_case <label> <expected exit> <expected text> <pod created: yes|no> [NAME=value...]
run_case() {
  local label="$1" want_exit="$2" want_text="$3" want_pod="$4" out rc=0 problems=()
  shift 4
  rm -f "$TEST_TMP/log" "$TEST_TMP/pod"
  : > "$TEST_TMP/log"
  out=$(env -u SKIP_BEACON_CHECK -u BEACON_CHECK_IMAGE -u NAMESPACE -u RELEASE_NAME \
    PATH="$TEST_TMP/bin:$PATH" KUBECTL_LOG="$TEST_TMP/log" POD_FILE="$TEST_TMP/pod" \
    TF_VAR_langsmith_license_key="lcl_$LICENSE_MARK" POD_STATE="0|" "$@" \
    bash "$SCRIPT_DIR/check-beacon.sh" 2>&1) || rc=$?
  [[ "$rc" == "$want_exit" ]] || problems+=("exit $rc, want $want_exit")
  [[ "$out" == *"$want_text"* ]] || problems+=("the output does not say: $want_text")
  if [[ "$want_pod" == yes ]]; then
    grep -q '^kubectl create ' "$TEST_TMP/log" || problems+=("no check pod was created")
    grep -q '^kubectl delete pod langsmith-beacon-check-' "$TEST_TMP/log" || problems+=("the check pod was not deleted")
  elif [[ -s "$TEST_TMP/log" ]]; then
    problems+=("kubectl ran although the check should be skipped")
  fi
  if grep -qs "$LICENSE_MARK" "$TEST_TMP/log" "$TEST_TMP/pod" || [[ "$out" == *"$LICENSE_MARK"* ]]; then
    problems+=("the license key reached the output, kubectl or the pod")
  fi
  if [[ ${#problems[@]} -eq 0 ]]; then
    echo "PASS: $label"
  else
    failed=1
    echo "FAIL: $label"
    printf '  %s\n' "${problems[@]}"
    printf '%s\n' "$out" | sed 's/^/  | /'
  fi
}

run_case "reachable: the deploy continues" 0 "beacon.langchain.com is reachable" yes
run_case "unreachable on a first install: the deploy stops" 1 "ERROR: the cluster cannot reach beacon.langchain.com (curl: (28)" yes POD_STATE="28|"
run_case "unreachable with no ready platform-backend: the deploy stops" 1 "this deploy stops here" yes POD_STATE="6|" READY=0
run_case "unreachable on a running install: a warning" 0 "keeps running on its cached license" yes POD_STATE="28|" READY=2
run_case "the image cannot be pulled: a warning, not a Beacon failure" 0 "did not run (ImagePullBackOff)" yes POD_STATE="|ImagePullBackOff"
run_case "the pod never starts: a warning, not a Beacon failure" 0 "did not run (timed out)" yes POD_STATE="|"
run_case "the container is killed: a warning, not a Beacon failure" 0 "failed with exit code 137" yes POD_STATE="137|"
run_case "the pod is refused: a warning with the reason" 0 "exceeded quota" yes CREATE_ERROR="pods is forbidden: exceeded quota"
run_case "an offline license: skipped" 0 "only an lcl_ license key" no TF_VAR_langsmith_license_key="offline-$LICENSE_MARK"
run_case "SKIP_BEACON_CHECK: skipped" 0 "SKIP_BEACON_CHECK=true" no SKIP_BEACON_CHECK=true
run_case "BEACON_CHECK_IMAGE and NAMESPACE are used" 0 "is reachable" yes BEACON_CHECK_IMAGE="registry.example.com/curl:1" NAMESPACE=other
if ! grep -q 'image: registry.example.com/curl:1$' "$TEST_TMP/pod" || ! grep -q '^kubectl create -n other ' "$TEST_TMP/log"; then
  failed=1
  echo "FAIL: the pod does not use BEACON_CHECK_IMAGE or NAMESPACE"
fi

# The check has to run against this cluster, and before deploy.sh writes the langsmith-config Secret.
order=$(awk '
  index($0, "\"$SCRIPT_DIR/get-kubeconfig.sh\"") == 1 { kube = NR }
  index($0, "\"$SCRIPT_DIR/check-beacon.sh\"") { beacon = NR }
  /kubectl create secret generic langsmith-config/ { secret = NR }
  END { print (kube && beacon > kube && secret > beacon) ? "ok" : "kubeconfig " kube ", Beacon " beacon ", Secret " secret }
' "$SCRIPT_DIR/deploy.sh")
if [[ "$order" == ok ]]; then
  echo "PASS: deploy.sh runs the check before it changes the cluster"
else
  failed=1
  echo "FAIL: deploy.sh runs the check before it changes the cluster: $order"
fi

exit "$failed"
