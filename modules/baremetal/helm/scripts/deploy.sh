#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# deploy.sh — Install or upgrade LangSmith (with SmithDB) on bare metal.
#
# Usage (from baremetal/):   make deploy
#
# Needs: make setup-env (infra/.secrets.env) and make apply (datastores + their Secrets); make deploy
# runs make init-values (helm/values/) first.
#
# 1. Builds the langsmith-config Secret from infra/.secrets.env. Values go to
#    kubectl on stdin: never on argv, never echoed, never written to disk.
# 2. Layers the values files in the order of terraform output values_files (last wins):
#      values.yaml                             base bare-metal config (committed)
#      langsmith-values-overrides.yaml         hostname, gateway (Terraform output)
#      langsmith-values-admin.yaml             initial org admin email
#      langsmith-values-sizing-<profile>.yaml  app sizing, as the budget gate counted it
#      langsmith-values-<feature>.yaml         enabled features (same order as modules/gcp), then sso
#      langsmith-values-smithdb.yaml           SmithDB sizing + wiring (Terraform output)
#      langsmith-values-local.yaml             optional local experiments (gitignored)
# 3. helm upgrade --install langsmith langchain/langsmith --version $CHART_VERSION
#    With sandbox_runtime_source = external: first the runtime's Secret in sandbox_namespace, copied from
#    langsmith-config; then, after the release, helm upgrade --install langsmith-sandbox
#    langchain/langsmith-sandbox at the version whose appVersion is the langsmith chart's.
# 4. Waits for SmithDB (cluster-manager first, when it is on) and the core Deployments.

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  bash "${BASH_SOURCE[0]}" ${@+"$@"}
  return $?
fi
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HELM_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INFRA_DIR="$(cd "$HELM_DIR/../infra" && pwd)"
VALUES_DIR="$HELM_DIR/values"
export INFRA_DIR
# shellcheck source=../../infra/scripts/_common.sh
source "$INFRA_DIR/scripts/_common.sh"

RELEASE_NAME="langsmith"
NAMESPACE="langsmith"
# Line pin, like the other providers: Helm resolves ~0.18.0 to the newest 0.18
# patch. langsmith_helm_chart_version in terraform.tfvars pins an exact patch, as on the cloud modules;
# CHART_VERSION in the environment overrides it.
CHART_VERSION="${CHART_VERSION:-$(_parse_tfvar langsmith_helm_chart_version)}"
CHART_VERSION="${CHART_VERSION:-~0.18.0}"
SANDBOX_RELEASE_NAME="langsmith-sandbox"

# These values use the chart 0.18 schema (SmithDB per-component sizing, the
# gateway HTTPRoute, standalone Insights/Polly wiring). Like the other providers,
# accept only the pinned line rather than deploy a half-configured release.
_chart_line="$(printf '%s' "$CHART_VERSION" | grep -oE '[0-9]+\.[0-9]+' | head -1 || true)"
if [[ "$_chart_line" != "0.18" ]]; then
  echo "ERROR: CHART_VERSION '$CHART_VERSION' does not resolve to the chart 0.18 line." >&2
  echo "       Leave CHART_VERSION unset to use the pin, or name a 0.18 patch explicitly:" >&2
  echo "         CHART_VERSION=0.18.5 make deploy" >&2
  exit 1
fi

# ── Preconditions ────────────────────────────────────────────────────────────
header "Preflight"
for tool in terraform kubectl helm python3; do
  command -v "$tool" >/dev/null || { fail "$tool not found"; exit 1; }
done

# Always the cluster named in terraform.tfvars, never the current context.
kube_context="$(_parse_tfvar kube_context)"
# kubeconfig_path defaults to ~/.kube/config, as the variable does: required here, a terraform.tfvars that
# left it to its default stopped make deploy.
kubeconfig="$(_parse_tfvar kubeconfig_path)"
kubeconfig="${kubeconfig:-~/.kube/config}"
kubeconfig="${kubeconfig/#\~/$HOME}"
if [[ -z "$kube_context" ]]; then
  fail "kube_context must be set in infra/terraform.tfvars"
  exit 1
fi
_kubectl() { kubectl --kubeconfig "$kubeconfig" --context "$kube_context" "$@"; }
_helm()    { helm --kubeconfig "$kubeconfig" --kube-context "$kube_context" "$@"; }

if ! _kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  fail "cannot reach namespace $NAMESPACE on context $kube_context — run make apply (or check macOS Local Network permission)"
  exit 1
fi
pass "cluster: $kube_context, namespace $NAMESPACE"

# The datastore Secrets come from Terraform, or are created by hand for an external store; the chart
# fails late without them.
datastore_secrets="$(terraform -chdir="$INFRA_DIR" output -raw datastore_secrets)"
for secret in $datastore_secrets; do
  if ! _kubectl get secret "$secret" -n "$NAMESPACE" >/dev/null 2>&1; then
    fail "Secret $NAMESPACE/$secret is missing — run make apply, or create it for a store you run (*_source = external)"
    exit 1
  fi
done
pass "datastore Secrets: $datastore_secrets"

_secrets_file_check
if [[ ! -f "$SECRETS_FILE" ]]; then
  fail "$SECRETS_FILE not found — run make setup-env"
  exit 1
fi

# Enabled features, from the applied Terraform state (not a tfvars parse).
features_json="$(terraform -chdir="$INFRA_DIR" output -json features)" || {
  fail "terraform output features is missing — run make apply"
  exit 1
}
_feature_on() {
  python3 -I -c '
import json, sys
f = json.loads(sys.argv[1]); name = sys.argv[2]
on = f.get(name) is True or name in f.get("standalone", {})
sys.exit(0 if on else 1)
' "$features_json" "$1"
}

# The separate sandbox runtime (sandbox_runtime_source = external): its namespace and Secret, or null.
sandbox_json="$(terraform -chdir="$INFRA_DIR" output -json sandbox_runtime)" || {
  fail "terraform output sandbox_runtime is missing — run make apply"
  exit 1
}
_sandbox_external() { [[ "$sandbox_json" != "null" ]]; }
# _sandbox_field NAME: namespace, secret_name or secret_keys (space-separated) of the runtime.
_sandbox_field() {
  python3 -I -c '
import json, sys
v = json.loads(sys.argv[1]); f = sys.argv[2]
print({"namespace": v["namespace"], "secret_name": v["secret"]["name"], "secret_keys": " ".join(v["secret"]["keys"])}[f])
' "$sandbox_json" "$1"
}
if _sandbox_external; then
  sandbox_ns="$(_sandbox_field namespace)"
  # The langsmith-sandbox chart is paired with this chart by appVersion, so the version is one exact release,
  # the rule modules/aws applies. CHART_VERSION in the environment can override the tfvar the plan checked.
  if [[ ! "$CHART_VERSION" =~ ^(0\.(1[89]|[2-9][0-9])|[1-9][0-9]*\.[0-9]+)\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
    fail "sandbox_runtime_source = external needs one exact langsmith chart version, not '$CHART_VERSION'"
    action "langsmith_helm_chart_version = \"0.18.5\" in terraform.tfvars, or CHART_VERSION=0.18.5 make deploy"
    exit 1
  fi
  if ! _kubectl get namespace "$sandbox_ns" >/dev/null 2>&1; then
    fail "namespace $sandbox_ns is missing — run make apply"
    exit 1
  fi
  pass "sandbox runtime: namespace $sandbox_ns"
fi

# ── 1. langsmith-config Secret ───────────────────────────────────────────────
header "langsmith-config Secret (from infra/.secrets.env)"

# Prints secret_key=value for each pair, failing on the first empty value.
# Built fully before kubectl runs, so a missing value never replaces the
# Secret with a partial one.
_config_payload() {
  local pair key store value
  for pair in "$@"; do
    key="${pair%%:*}"
    store="${pair#*:}"
    value="$(_secret_get "$store")"
    if [[ -z "$value" ]]; then
      fail "$store is not set in $SECRETS_FILE — run make setup-env" >&2
      return 1
    fi
    printf '%s=%s\n' "$key" "$value"
  done
}

# The keys and where each value comes from are Terraform's (output config_secret), so an install that applies the chart
# with its own Helm or Argo CD reads the same list.
config_json="$(terraform -chdir="$INFRA_DIR" output -json config_secret)" || {
  fail "terraform output config_secret is missing — run make apply"
  exit 1
}
# One colon-joined line per key of the list named by $1 (from_secrets_file or from_cluster_secrets).
_config_keys() {
  python3 -I -c '
import json, sys
for k in json.loads(sys.argv[1])[sys.argv[2]]:
    print(":".join([k["key"], k["name"]] if "name" in k else [k["key"], k["secret"], k["secret_key"]]))
' "$config_json" "$1"
}
# Read whole before the loops: a failure inside <( ) would not stop the script, and the Secret would be applied without
# the keys it lost.
from_file="$(_config_keys from_secrets_file)"
from_cluster="$(_config_keys from_cluster_secrets)"
config_pairs=()  # bash 3.2 on macOS has no mapfile
while IFS= read -r pair; do config_pairs+=("$pair"); done <<<"$from_file"
if ! config_env="$(_config_payload "${config_pairs[@]}")"; then
  fail "The langsmith-config Secret was not changed."
  exit 1
fi

# Keys copied from a Secret Terraform made. Held in shell variables only; never printed or passed on argv.
while IFS=: read -r key secret secret_key; do
  [[ -n "$key" ]] || continue  # an empty list reads as one empty line
  value="$(_kubectl get secret "$secret" -n "$NAMESPACE" -o "jsonpath={.data.$secret_key}" | base64 -d)" || value=""
  if [[ -z "$value" ]]; then
    fail "$secret has no $secret_key — run make apply. The langsmith-config Secret was not changed."
    exit 1
  fi
  config_env+=$'\n'"$key=$value"
  config_pairs+=("$key")
  unset value
done <<<"$from_cluster"
printf '%s\n' "$config_env" | _kubectl create secret generic langsmith-config \
  --namespace "$NAMESPACE" \
  --from-env-file=/dev/stdin \
  --dry-run=client -o yaml | _kubectl apply -f - >/dev/null
unset config_env
pass "langsmith-config (${#config_pairs[@]} keys; values not printed)"

# The runtime's Secret: the keys output sandbox_runtime names, copied from the Secret just written. Never the
# whole of langsmith-config, whose API key salt the runtime must not hold. Held in shell variables only.
if _sandbox_external; then
  sandbox_secret="$(_sandbox_field secret_name)"
  sandbox_env=""
  for key in $(_sandbox_field secret_keys); do
    value="$(_kubectl get secret langsmith-config -n "$NAMESPACE" -o "jsonpath={.data.$key}" | base64 -d)" || value=""
    if [[ -z "$value" ]]; then
      fail "langsmith-config has no $key — run make setup-env, then rerun. $sandbox_ns/$sandbox_secret was not changed."
      exit 1
    fi
    sandbox_env+="${sandbox_env:+$'\n'}$key=$value"
    unset value
  done
  printf '%s\n' "$sandbox_env" | _kubectl create secret generic "$sandbox_secret" \
    --namespace "$sandbox_ns" \
    --from-env-file=/dev/stdin \
    --dry-run=client -o yaml | _kubectl apply -f - >/dev/null
  unset sandbox_env
  pass "$sandbox_ns/$sandbox_secret ($(_sandbox_field secret_keys | wc -w | tr -d ' ') keys; values not printed)"
fi

# Engine's gateway key, the file ENGINE_GATEWAY_API_KEY_FILE names (infra/sandboxes.tf).
if _feature_on engine_gateway; then
  gateway_key="$(_secret_get ENGINE_GATEWAY_API_KEY)"
  if [[ -z "$gateway_key" ]]; then
    fail "ENGINE_GATEWAY_API_KEY is not set in $SECRETS_FILE — run make setup-env"
    exit 1
  fi
  printf '%s' "$gateway_key" | _kubectl create secret generic engine-model-gateway \
    --namespace "$NAMESPACE" \
    --from-file=api-key=/dev/stdin \
    --dry-run=client -o yaml | _kubectl apply -f - >/dev/null
  unset gateway_key
  pass "engine-model-gateway (1 key; value not printed)"
fi

# ── 2. Values files ──────────────────────────────────────────────────────────
header "Values (in order, last wins)"

_require_values() {
  if [[ ! -f "$VALUES_DIR/$1" ]]; then
    fail "$1 not found: run make deploy, which writes it first (make init-values)"
    exit 1
  fi
  values_args+=(-f "$VALUES_DIR/$1")
  pass "$1"
}

# The order is Terraform's (output values_files): a tool that layers the same files reads the same list.
values_files="$(terraform -chdir="$INFRA_DIR" output -json values_files | python3 -I -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')" || {
  fail "terraform output values_files is missing — run make apply"
  exit 1
}

values_args=()
for file in $values_files; do
  _require_values "$file"
done
# Optional, last: your local experiments (e.g. a short trace TTL for a load
# test). Gitignored; delete the file to go back to the generated values.
if [[ -f "$VALUES_DIR/langsmith-values-local.yaml" ]]; then
  _require_values langsmith-values-local.yaml
fi

# Secrets only ever come from langsmith-config: blank any inline value a values
# file might carry, so the chart can't render its own Secret beside ours.
values_args+=(
  --set "config.existingSecretName=langsmith-config"
  --set-string "config.langsmithLicenseKey="
  --set-string "config.apiKeySalt="
  --set-string "config.basicAuth.jwtSecret="
  --set-string "config.basicAuth.initialOrgAdminPassword="
  --set-string "config.agentBuilder.encryptionKey="
  --set-string "fleet.encryptionKey="
  --set-string "insights.encryptionKey="
  --set-string "polly.encryptionKey="
)

# ── 3. Helm ──────────────────────────────────────────────────────────────────
header "Helm: $RELEASE_NAME (chart langchain/langsmith $CHART_VERSION)"

_helm repo add langchain https://langchain-ai.github.io/helm >/dev/null 2>&1 || true
# One failed fetch of the index used to end the deploy; the chart version is pinned, so a retry is
# always safe. Seen on a lab node: the fetch failed once, then answered in 0.3 s.
for attempt in 1 2 3 4 5; do
  _helm repo update langchain >/dev/null && break
  if [[ $attempt == 5 ]]; then
    fail "helm repo update langchain failed 5 times: is https://langchain-ai.github.io/helm reachable from here?"
    exit 1
  fi
  warn "helm repo update failed (attempt $attempt of 5); retrying in $((attempt * 5))s"
  sleep $((attempt * 5))
done

# The runtime chart, resolved before either release changes: the newest langsmith-sandbox whose appVersion is the
# langsmith chart's, which is the LangSmith release both run. With none, the control plane would be upgraded
# without a runtime to match, so the deploy stops here.
sandbox_chart_version=""
if _sandbox_external; then
  app_version="$(_helm show chart langchain/langsmith --version "$CHART_VERSION" | awk '/^appVersion:/{print $2}' | tr -d "\"'")" || app_version=""
  if [[ -z "$app_version" ]]; then
    fail "chart langchain/langsmith $CHART_VERSION declares no appVersion to pair the sandbox runtime with"
    exit 1
  fi
  # --devel: a release candidate pairs with a prerelease runtime chart.
  sandbox_chart_version="$(_helm search repo langchain/langsmith-sandbox --versions --devel -o json | python3 -I -c '
import json, sys
rows = [r for r in json.load(sys.stdin) if r["name"] == "langchain/langsmith-sandbox" and r["app_version"] == sys.argv[1]]
print(rows[0]["version"] if rows else "")
' "$app_version")" || sandbox_chart_version=""
  if [[ -z "$sandbox_chart_version" ]]; then
    fail "no langchain/langsmith-sandbox chart has appVersion $app_version, the appVersion of langchain/langsmith $CHART_VERSION. Neither release was changed."
    action "helm search repo langchain/langsmith-sandbox --versions --devel"
    exit 1
  fi
  pass "langchain/langsmith-sandbox $sandbox_chart_version (appVersion $app_version)"
fi

# Moving from the in-cluster runtime: a sandbox that resumes from saved memory keeps trusting the egress
# proxy CA it started with, so the runtime must keep the CA the langsmith release generated. Copied into
# its namespace before the upgrade below removes it; the Secret goes from one namespace to the other and
# is never printed.
proxy_ca="smithbox-proxy-ca"
if _sandbox_external \
  && _kubectl get secret "$proxy_ca" -n "$NAMESPACE" >/dev/null 2>&1 \
  && ! _kubectl get secret "$proxy_ca" -n "$sandbox_ns" >/dev/null 2>&1; then
  _kubectl get secret "$proxy_ca" -n "$NAMESPACE" -o json | python3 -I -c '
import json, sys
s = json.load(sys.stdin)
json.dump({"apiVersion": "v1", "kind": "Secret", "type": s["type"],
           "metadata": {"name": s["metadata"]["name"], "namespace": sys.argv[1]},
           "data": {k: s["data"][k] for k in ("tls.crt", "tls.key")}}, sys.stdout)
' "$sandbox_ns" | _kubectl apply -f - >/dev/null
  pass "copied the in-cluster runtime's $proxy_ca into $sandbox_ns"
fi

# A release stuck in pending-* (an interrupted run) blocks upgrades. Don't
# guess the fix: print it. Only "not found" means a first install; any other
# failure (an unreachable cluster) stops here instead of reading as one.
release_status=""
if status_json="$(_helm status "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null)"; then
  release_status="$(python3 -I -c 'import json,sys; print(json.load(sys.stdin)["info"]["status"])' <<<"$status_json")"
elif ! status_err="$(_helm status "$RELEASE_NAME" -n "$NAMESPACE" 2>&1 >/dev/null)" \
     && [[ "$status_err" != *"release: not found"* ]]; then
  fail "helm status $RELEASE_NAME failed: $status_err"
  exit 1
fi
case "$release_status" in
  pending-*|uninstalling)
    fail "release $RELEASE_NAME is $release_status. Check, roll back, then rerun:"
    action "helm --kube-context $kube_context history $RELEASE_NAME -n $NAMESPACE --max 5"
    action "helm --kube-context $kube_context rollback $RELEASE_NAME <revision> -n $NAMESPACE"
    exit 1
    ;;
  failed)   warn "previous release failed (often a hook timeout); upgrading in place" ;;
  "")       info "first install" ;;
  *)        info "upgrading release ($release_status)" ;;
esac

# Helm 4 defaults a fresh install to server-side apply; the chart is tested with
# client-side apply. Helm 3 rejects the flag, so pass it on Helm 4 only.
helm_major="$(helm version --template '{{.Version}}' 2>/dev/null | sed -e 's/^v//' -e 's/[^0-9].*$//')" || helm_major=""
ssa_args=()
[[ -n "$helm_major" && "$helm_major" -ge 4 ]] && ssa_args=(--server-side=false)

# No --wait: hooks (DB migrations, smithdb metastore migration) still run to
# completion; the rollout checks below report per component.
# A failed hook leaves Helm reporting only "job failed: BackoffLimitExceeded",
# which never names the job. The chart's hooks use hook-delete-policy
# before-hook-creation, so the failed Job and its pod are still there to read,
# as the AWS module does (#476).
_report_failed_hook_jobs() {
  local job failed
  _kubectl get jobs -n "$NAMESPACE" >&2 || true
  while read -r job failed; do
    [[ -n "$job" && "${failed:-}" =~ ^[0-9]+$ ]] || continue
    ((failed > 0)) || continue
    echo "── failed hook job: ${job} ──" >&2
    _kubectl describe job "$job" -n "$NAMESPACE" >&2 || true
    _kubectl logs "job/$job" -n "$NAMESPACE" --all-containers --tail=200 >&2 || true
  done < <(_kubectl get jobs -n "$NAMESPACE" \
    -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.status.failed}{"\n"}{end}' 2>/dev/null || true)
}

info "running hooks (Postgres + SmithDB metastore migrations) — a few minutes"
if ! _helm upgrade --install "$RELEASE_NAME" langchain/langsmith \
  --namespace "$NAMESPACE" \
  --version "$CHART_VERSION" \
  ${ssa_args[@]+"${ssa_args[@]}"} \
  "${values_args[@]}" \
  --timeout 20m; then
  fail "helm upgrade failed"
  _report_failed_hook_jobs
  exit 1
fi
pass "helm release applied"

# ── The separate sandbox runtime ──────────────────────────────────────────────
# After the control plane, which trusts it through the same service-auth key. No --wait: hosts roll one at a
# time, and the rollout check below reports them. The namespace is Terraform's (privileged), so no --create-namespace.
if _sandbox_external; then
  header "Helm: $SANDBOX_RELEASE_NAME (chart langchain/langsmith-sandbox $sandbox_chart_version)"
  sandbox_ca_args=()
  # A proxy CA this release does not own was copied in above: run on it, since the default generatedSecret
  # mode would try to adopt it and Helm refuses a Secret it does not own.
  if proxy_ca_owner="$(_kubectl get secret "$proxy_ca" -n "$sandbox_ns" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null)" \
    && [[ "$proxy_ca_owner" != "$SANDBOX_RELEASE_NAME" ]]; then
    sandbox_ca_args=(--set proxyCa.mode=existingSecret --set-string "proxyCa.existingSecretName=$proxy_ca")
  fi
  if ! _helm upgrade --install "$SANDBOX_RELEASE_NAME" langchain/langsmith-sandbox \
    --namespace "$sandbox_ns" \
    --version "$sandbox_chart_version" \
    ${ssa_args[@]+"${ssa_args[@]}"} \
    -f "$VALUES_DIR/langsmith-sandbox-values-overrides.yaml" \
    ${sandbox_ca_args[@]+"${sandbox_ca_args[@]}"} \
    --timeout 20m; then
    fail "helm upgrade $SANDBOX_RELEASE_NAME failed"
    exit 1
  fi
  pass "helm release $SANDBOX_RELEASE_NAME applied in $sandbox_ns"
fi

# ── Long-running streams: no request timeout ─────────────────────────────────
# Fleet run streams and the Deployments proxy (/api-host/v2) stream for longer
# than any request timeout, and were reset mid-response; an LLM Gateway model
# call (/gateway) runs as long as the model does, up to the 900 s the chart's
# frontend allows it. A second HTTPRoute
# with only those path prefixes and timeouts.request: 0s takes them (the longer
# prefix wins over the chart's "/"), as the AWS and Azure modules' route of the
# same name (#299, #424). The module's request-timeout policy targets the
# chart's route and the LAN route, never the Gateway, so it does not reach this
# one or the operator's agent routes. Hostname and base path come from the
# release's values, as the chart's route takes them; with no DNS name (the
# Gateway IP, this module's default) the route has no hostnames, like the
# chart's. Applied with Fleet, Deployments or the LLM Gateway on, removed when all are off.
if _feature_on fleet || _feature_on deployments || _feature_on llm_gateway; then
  read -r _streams_host _streams_base _streams_gw _streams_gw_ns < <(_helm get values "$RELEASE_NAME" -n "$NAMESPACE" --all -o json 2>/dev/null \
    | python3 -I -c '
import json, re, sys
v = json.load(sys.stdin) or {}
cfg = v.get("config") or {}
host = re.sub(r"^[a-z][a-z0-9+.-]*://", "", str(cfg.get("hostname") or "").strip(), flags=re.I).rstrip("/")
dns = re.fullmatch(r"([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]", host, flags=re.I)
base = "/" + str(cfg.get("basePath") or "").strip("/ ")
gw = v.get("gateway") or {}
print(host if dns else "-", base if base != "/" else "-", gw.get("name") or "langsmith-gateway", gw.get("namespace") or "-")
' 2>/dev/null) || true
  [[ "${_streams_base:--}" == "-" ]] && _streams_base=""
  # An existing_gateway lives in its own namespace; without it the route attaches to nothing and apply still succeeds.
  [[ "${_streams_gw_ns:--}" == "-" ]] && _streams_gw_ns="$NAMESPACE"
  # _streams_route NAME HOSTNAMES_BLOCK: one no-timeout route for the stream paths.
  _streams_route() {
    _kubectl apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: $1
  namespace: ${NAMESPACE}
spec:
  parentRefs:
  - name: ${_streams_gw:-langsmith-gateway}
    namespace: ${_streams_gw_ns}
$2
  rules:
  - matches:
    - path:
        type: PathPrefix
        value: ${_streams_base}/api/v1/fleet/threads
    - path:
        type: PathPrefix
        value: ${_streams_base}/api/v1/fleet/lg
    - path:
        type: PathPrefix
        value: ${_streams_base}/api-host/v2
    - path:
        type: PathPrefix
        value: ${_streams_base}/gateway
    backendRefs:
    - name: ${RELEASE_NAME}-frontend
      port: 80
    timeouts:
      request: 0s
EOF
  }
  _streams_ok=true
  if [[ -n "${_streams_host:-}" && "$_streams_host" != "-" ]]; then
    _streams_route langsmith-fleet-streams "  hostnames:
  - \"${_streams_host}\"" || _streams_ok=false
    # With a domain the gateway also serves its LAN IP through the hostless langsmith-lan route, and a
    # route bound to the domain never matches a request by IP: streams there hit the route timeout
    # (Dzmitry Dubarau's review of #488). The same paths without hostnames cover it.
    # A failed read is unknown, not false: taken as false it deleted the route and printed pass.
    if ! _lan_route="$(terraform -chdir="$INFRA_DIR" output -raw lan_route 2>/dev/null)"; then
      warn "terraform output lan_route is missing (run make apply): langsmith-fleet-streams-lan left as it is"
    elif [[ "$_lan_route" == "true" ]]; then
      _streams_route langsmith-fleet-streams-lan "" || _streams_ok=false
    else
      _kubectl delete httproute langsmith-fleet-streams-lan -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
    fi
  else
    _streams_route langsmith-fleet-streams "" || _streams_ok=false
    _kubectl delete httproute langsmith-fleet-streams-lan -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
  fi
  if $_streams_ok; then
    pass "HTTPRoute langsmith-fleet-streams: no request timeout on ${_streams_base}/api/v1/fleet, ${_streams_base}/api-host/v2 and ${_streams_base}/gateway"
  else
    warn "could not apply HTTPRoute langsmith-fleet-streams; Fleet, Deployments and LLM Gateway streams keep the chart route's request timeout until it applies: re-run make deploy"
  fi
else
  _kubectl delete httproute langsmith-fleet-streams langsmith-fleet-streams-lan -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
fi

# ── 4. Rollout ───────────────────────────────────────────────────────────────
header "Rollout"

# Every Deployment the release made, read from the cluster rather than a list kept here: the list
# missed sandbox-host, Fleet, Insights and Polly, so a chart upgrade reported ready while sandbox-host
# was still rolling (reed-lab, chart 0.17.33, 2026-10-29). The cluster-manager first: ingestion pods
# fail to start until it answers.
if ! release_deployments="$(_kubectl get deployments -n "$NAMESPACE" \
  -o jsonpath="{range .items[?(@.metadata.annotations.meta\.helm\.sh/release-name==\"$RELEASE_NAME\")]}{.metadata.name}{\"\\n\"}{end}")" \
  || [[ -z "$release_deployments" ]]; then
  fail "could not list the Deployments of release $RELEASE_NAME in $NAMESPACE"
  exit 1
fi
deployments=()
while IFS= read -r dep; do
  deployments+=("$dep")
done < <(grep -- '-smithdb-cluster-manager$' <<<"$release_deployments"; grep -v -- '-smithdb-cluster-manager$' <<<"$release_deployments")

all_ready=true
for dep in "${deployments[@]}"; do
  if _kubectl rollout status "deployment/$dep" -n "$NAMESPACE" --timeout=5m >/dev/null 2>&1; then
    pass "$dep"
  else
    warn "$dep not ready within 5m"
    all_ready=false
  fi
done
# The runtime is a release of its own, in its own namespace: its hosts register with LangSmith, which
# accepts them a few minutes after the in-cluster ones stop reporting.
if _sandbox_external; then
  if _kubectl rollout status deployment -n "$sandbox_ns" -l "app.kubernetes.io/instance=$SANDBOX_RELEASE_NAME,app=sandbox-host" --timeout=15m >/dev/null 2>&1; then
    pass "sandbox-host ($sandbox_ns)"
  else
    warn "sandbox-host in $sandbox_ns not ready within 15m"
    all_ready=false
  fi
fi

header "Done"
if [[ "$all_ready" == true ]]; then
  pass "LangSmith is up: $(terraform -chdir="$INFRA_DIR" output -raw langsmith_url)"
  admin_email="$(_parse_tfvar langsmith_admin_email)"
  info "Log in as ${admin_email:-INITIAL_ORG_ADMIN_EMAIL from $SECRETS_FILE}, with INITIAL_ORG_ADMIN_PASSWORD from $SECRETS_FILE"
else
  warn "Some components are not ready yet. Look at:"
  action "kubectl --context $kube_context get pods -n $NAMESPACE"
  action "kubectl --context $kube_context describe pod -n $NAMESPACE <pod>"
  exit 1
fi
