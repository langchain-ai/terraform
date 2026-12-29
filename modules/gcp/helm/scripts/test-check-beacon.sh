#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Runs check-beacon.sh against a stub kubectl, so it needs no cluster and no network.
# Usage: bash modules/gcp/helm/scripts/test-check-beacon.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT
mkdir -p "$TEST_TMP/bin"

# POD_STATE answers the pod query as <exit code>|<waiting reason>, READY the deployment query, and DEPLOYED_KEY the Secret query.
cat > "$TEST_TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$KUBECTL_LOG"
case "$1 $2" in
  "create -n")
    cat > "$POD_FILE"
    if [[ -n "${CREATE_ERROR:-}" ]]; then echo "$CREATE_ERROR" >&2; exit 1; fi ;;
  "get pod") printf '%s' "$POD_STATE" ;;
  "get deployment") [[ -z "${GET_ERROR:-}" ]] || exit 1; printf '%s' "${READY:-}" ;;
  "get secret") [[ -n "${DEPLOYED_KEY:-}" ]] || exit 1; printf '%s' "$DEPLOYED_KEY" | base64 ;;
  "logs "*) echo "curl: (28) Connection timed out after 10002 milliseconds" ;;
  "delete pod") ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
STUB
printf '#!/usr/bin/env bash\n' > "$TEST_TMP/bin/sleep"
chmod +x "$TEST_TMP/bin/kubectl" "$TEST_TMP/bin/sleep"

failed=0
LICENSE_MARK="test-only-license"
# run_case <label> <expected exit> <expected text> <pod created: yes, no, or lookup when only the Deployment is read> [NAME=value...]
run_case() {
  local label="$1" want_exit="$2" want_text="$3" want_pod="$4" out rc=0 problems=()
  shift 4
  rm -f "$TEST_TMP/log" "$TEST_TMP/pod"
  : > "$TEST_TMP/log"
  out=$(env -u SKIP_BEACON_CHECK -u BEACON_CHECK_IMAGE -u NAMESPACE -u RELEASE_NAME \
    PATH="$TEST_TMP/bin:$PATH" KUBECTL_LOG="$TEST_TMP/log" POD_FILE="$TEST_TMP/pod" \
    TF_VAR_langsmith_license_key="lcl_$LICENSE_MARK" POD_STATE="0|" BEACON_CHECK_TIMEOUT=1 "$@" \
    bash "$SCRIPT_DIR/check-beacon.sh" 2>&1) || rc=$?
  [[ "$rc" == "$want_exit" ]] || problems+=("exit $rc, want $want_exit")
  [[ "$out" == *"$want_text"* ]] || problems+=("the output does not say: $want_text")
  if [[ "$want_pod" == yes ]]; then
    grep -q '^kubectl create ' "$TEST_TMP/log" || problems+=("no check pod was created")
    grep -q '^kubectl delete pod langsmith-beacon-check-' "$TEST_TMP/log" || problems+=("the check pod was not deleted")
  elif [[ "$want_pod" == lookup ]]; then
    grep -q '^kubectl create ' "$TEST_TMP/log" && problems+=("a check pod was created")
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
for want in '"https://beacon.langchain.com"]' '"--connect-timeout", "10"' '"--max-time", "15"' 'runAsNonRoot: true'; do
  if ! grep -qF -- "$want" "$TEST_TMP/pod"; then
    failed=1
    echo "FAIL: the check pod does not have: $want"
  fi
done
run_case "unreachable on a first install: the deploy stops" 1 "ERROR: the cluster cannot reach beacon.langchain.com (curl: (28)" yes POD_STATE="28|" RELEASE_NAME=ls
if ! grep -q '^    app.kubernetes.io/name: langsmith$' "$TEST_TMP/pod" || ! grep -q '^    app.kubernetes.io/instance: ls$' "$TEST_TMP/pod" \
  || ! grep -q '^    app.kubernetes.io/component: ls-platform-backend$' "$TEST_TMP/pod"; then
  failed=1
  echo "FAIL: on a first install, the pod does not carry the platform-backend labels that network policies select"
fi
run_case "unreachable with no ready platform-backend: the deploy stops" 1 "this deploy stops here" yes POD_STATE="6|" READY=0
run_case "unreachable on a running install: a warning" 0 "if it has already started with this license key" yes POD_STATE="28|" READY=2 \
  RELEASE_NAME=ls DEPLOYED_KEY="lcl_$LICENSE_MARK"
if ! grep -q '^kubectl get deployment ls-platform-backend ' "$TEST_TMP/log"; then
  failed=1
  echo "FAIL: the check does not look at the platform-backend of the release"
fi
if grep -q 'app.kubernetes.io/component' "$TEST_TMP/pod"; then
  failed=1
  echo "FAIL: on a running install, the platform-backend Services would select the check pod"
fi
run_case "unreachable with a changed license key: the deploy stops" 1 "not confirmed to use this license key" yes \
  POD_STATE="28|" READY=2 DEPLOYED_KEY="lcl_$LICENSE_MARK-old"
run_case "unreachable and the deployed key cannot be read: the deploy stops" 1 "not confirmed to use this license key" yes \
  POD_STATE="28|" READY=2
run_case "an untrusted certificate: the deploy stops and names TLS inspection" 1 "the network inspects TLS" yes POD_STATE="60|"
run_case "the image cannot be pulled: a warning, not a Beacon failure" 0 "did not run (ImagePullBackOff)" yes POD_STATE="|ImagePullBackOff"
if [[ "$(grep -c '^kubectl get pod ' "$TEST_TMP/log")" != 1 ]]; then
  failed=1
  echo "FAIL: the check keeps waiting for an image that cannot be pulled"
fi
run_case "the pod never starts: a warning, not a Beacon failure" 0 "did not run (timed out)" yes POD_STATE="|"
run_case "the container is killed: a warning, not a Beacon failure" 0 "failed with exit code 137" yes POD_STATE="137|"
run_case "the pod is refused: a warning with the reason" 0 "exceeded quota" yes CREATE_ERROR="pods is forbidden: exceeded quota"
run_case "the state of LangSmith is unknown: a warning, and no pod" 0 "could not read the langsmith-platform-backend Deployment" lookup GET_ERROR=1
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

# Runs the lines of deploy.sh from the check to the Secret, with a check that passes and one that fails.
mkdir "$TEST_TMP/scripts"
awk '
  index($0, "\"$SCRIPT_DIR/check-beacon.sh\"") { on = 1 }
  on { print }
  on && /kubectl apply -f -/ { exit }
' "$SCRIPT_DIR/deploy.sh" > "$TEST_TMP/deploy-part.sh"
# shellcheck disable=SC2016 # the stubs expand these
printf '#!/usr/bin/env bash\necho "$NAMESPACE $RELEASE_NAME" > "$CHECK_LOG"\nexit "$CHECK_EXIT"\n' > "$TEST_TMP/scripts/check-beacon.sh"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\necho "kubectl $*" >> "$KUBECTL_LOG"\ncat >/dev/null\n' > "$TEST_TMP/scripts/kubectl"
chmod +x "$TEST_TMP/scripts/check-beacon.sh" "$TEST_TMP/scripts/kubectl"
# deploy_part <exit status of the check>
deploy_part() {
  : > "$TEST_TMP/log"
  PATH="$TEST_TMP/scripts:$PATH" SCRIPT_DIR="$TEST_TMP/scripts" NAMESPACE=ns RELEASE_NAME=ls _langsmith_config_env="a=b" \
    KUBECTL_LOG="$TEST_TMP/log" CHECK_LOG="$TEST_TMP/check" CHECK_EXIT="$1" \
    bash -euo pipefail "$TEST_TMP/deploy-part.sh" >/dev/null 2>&1
}
if deploy_part 1 || [[ -s "$TEST_TMP/log" ]]; then
  failed=1
  echo "FAIL: deploy.sh goes on after a failed check"
elif ! deploy_part 0 || ! grep -q 'create secret generic langsmith-config' "$TEST_TMP/log"; then
  failed=1
  echo "FAIL: deploy.sh stops after a check that passed"
elif [[ "$(cat "$TEST_TMP/check")" != "ns ls" ]]; then
  failed=1
  echo "FAIL: deploy.sh does not pass NAMESPACE and RELEASE_NAME to the check"
else
  echo "PASS: a failed check stops deploy.sh before the Secret, and a passed one does not"
fi

exit "$failed"
