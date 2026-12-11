#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# deploy.sh — Install or upgrade LangSmith on this module's OCP cluster.
#
# Usage (from the module root):   make deploy
#
# Runs the LANGSMITH_INSTALL.md §3/§6 ("v18 upgrade") command — Tier 1 all-bundled,
# ClickHouse off in favor of SmithDB, Fleet on — with the values layered in this order
# (later files win field by field):
#
#   helm/values/values.yaml                   checked in, OCP base settings
#   helm/values/values-v18.yaml               checked in, chart-line settings, no secrets
#   helm/values/langsmith-cluster.auto.yaml   gitignored, written here from tfvars:
#                                             config.hostname + ingress TLS host
#   helm/values/langsmith-secrets.auto.yaml   gitignored, mode 600, written by Apply 2
#
# The cluster overlay makes the hostname follow infra/terraform.auto.tfvars instead of
# the host hard-coded in values-v18.yaml; when the two match it changes nothing.
#
# Before installing: KEDA is installed if its CRDs are missing (values-v18.yaml's
# ScaledObjects need them), and a missing letsencrypt-prod ClusterIssuer is reported.
# The SmithDB/sandbox objects values-v18.yaml expects (helm/scripts/langsmith-prereqs.sh)
# are created when missing; on a fresh cluster that takes a --no-hooks first pass to
# get the bundled datastores up (see "Prerequisites" below).
#
# Env:
#   CHART_VERSION   exact chart patch (default 0.18.23). Ranges (~, ^) are refused:
#                   a ~0.18.0 range silently resolved to a newer patch on 2026-12-10
#                   and destabilized a live upgrade (CLAUDE.md, "Chart versioning").
#   VALUES_FILE     chart-line values file in helm/values/ (default values-v18.yaml)
#   LANGSMITH_ADMIN_EMAIL  optional; sets config.initialOrgAdminEmail in the overlay
#                   (also read from infra/.admin_email). Only matters on first install.
#   RELEASE_NAME / NAMESPACE   default langsmith / langsmith
#   OCP_KUBECONFIG  default generated/kubeconfig
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

RELEASE_NAME="${RELEASE_NAME:-langsmith}"
NAMESPACE="${NAMESPACE:-langsmith}"
CHART_VERSION="${CHART_VERSION:-$LANGSMITH_CHART_VERSION_DEFAULT}"
VALUES_FILE="${VALUES_FILE:-values-v18.yaml}"
CLUSTER_OVERLAY="$VALUES_DIR/langsmith-cluster.auto.yaml"
SECRETS_OVERLAY="$VALUES_DIR/langsmith-secrets.auto.yaml"

_require_exact_version CHART_VERSION "$CHART_VERSION" || exit 1

# values-vNN.yaml is written for one chart line (0.NN.x).
_line="$(echo "$CHART_VERSION" | cut -d. -f2)"
if [[ "$VALUES_FILE" != "values-v${_line}.yaml" ]]; then
  warn "CHART_VERSION $CHART_VERSION is chart line 0.${_line}.x but VALUES_FILE is $VALUES_FILE."
  _confirm "Continue anyway?" || exit 1
fi

header "Inputs"
for f in "$VALUES_DIR/values.yaml" "$VALUES_DIR/$VALUES_FILE"; do
  [[ -f "$f" ]] || { fail "Missing ${f#"$MODULE_DIR"/}"; exit 1; }
done
if [[ ! -f "$SECRETS_OVERLAY" ]]; then
  fail "Missing helm/values/langsmith-secrets.auto.yaml — Terraform renders it on Apply 2."
  action "Run make setup-env (fills secrets.auto.tfvars), then make apply."
  exit 1
fi
_mode="$(_file_mode "$SECRETS_OVERLAY")"
[[ "$_mode" == "600" ]] || warn "langsmith-secrets.auto.yaml has mode $_mode — run: chmod 600 $SECRETS_OVERLAY"
pass "values.yaml, $VALUES_FILE, langsmith-secrets.auto.yaml"

HOST="$(_langsmith_host)" || { fail "Set hostname (or project + dns_zone_name) in infra/terraform.auto.tfvars"; exit 1; }
[[ "$HOST" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { fail "hostname '$HOST' is not a valid DNS name"; exit 1; }

ADMIN_EMAIL="${LANGSMITH_ADMIN_EMAIL:-}"
if [[ -z "$ADMIN_EMAIL" && -f "$INFRA_DIR/.admin_email" ]]; then
  ADMIN_EMAIL="$(tr -d '[:space:]' < "$INFRA_DIR/.admin_email")"
fi
if [[ -n "$ADMIN_EMAIL" && ! "$ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
  fail "LANGSMITH_ADMIN_EMAIL is not an email address"; exit 1
fi

# Not secret, but host and email stay out of git (gitignored).
{
  echo "# Written by helm/scripts/deploy.sh from infra/terraform.auto.tfvars — do not edit."
  echo "config:"
  echo "  hostname: ${HOST}"
  [[ -n "$ADMIN_EMAIL" ]] && echo "  initialOrgAdminEmail: \"${ADMIN_EMAIL}\""
  echo "ingress:"
  echo "  tls:"
  echo "    - hosts:"
  echo "        - ${HOST}"
  echo "      secretName: langsmith-tls"
} > "$CLUSTER_OVERLAY"
pass "langsmith-cluster.auto.yaml → hostname ${HOST}"
if ! grep -q "hostname: ${HOST}\$" "$VALUES_DIR/$VALUES_FILE"; then
  info "$VALUES_FILE has a different config.hostname; the overlay overrides it."
fi

header "Cluster"
_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }
pass "API reachable ($(oc whoami 2>/dev/null))"

if ! oc get crd scaledobjects.keda.sh >/dev/null 2>&1; then
  warn "KEDA CRDs missing — installing KEDA first"
  "$SCRIPT_DIR/install-keda.sh"
else
  pass "KEDA CRDs present"
fi

if [[ "$(_parse_tfvar tls_certificate_source)" != "none" ]]; then
  _ready="$(oc get clusterissuer letsencrypt-prod -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [[ "$_ready" == "True" ]]; then
    pass "ClusterIssuer letsencrypt-prod Ready"
  else
    warn "ClusterIssuer letsencrypt-prod not Ready — the langsmith-tls certificate won't issue."
    action "Run make cluster-issuer (can be done before or after this deploy)."
  fi
fi

_current="$(helm list -n "$NAMESPACE" -f "^${RELEASE_NAME}\$" -o json 2>/dev/null \
  | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[0]["chart"] if r else "")' 2>/dev/null || true)"
if [[ -z "$_current" ]]; then
  info "Fresh install of langsmith-${CHART_VERSION}"
elif [[ "$_current" != "langsmith-${CHART_VERSION}" ]]; then
  warn "Upgrading the running ${_current} to langsmith-${CHART_VERSION}."
  _confirm "Change the chart version on a live release?" || exit 1
else
  info "Upgrading in place (${_current}, values only)"
fi

helm repo add langchain https://langchain-ai.github.io/helm/ >/dev/null 2>&1 || true
helm repo update langchain >/dev/null
mkdir -p "$LOGS_DIR"
LOG="$LOGS_DIR/helm-install-$(date +%Y%m%d-%H%M).log"

_helm() {
  helm upgrade --install "$RELEASE_NAME" langchain/langsmith \
    --namespace "$NAMESPACE" --create-namespace \
    --version "$CHART_VERSION" \
    -f "$VALUES_DIR/values.yaml" \
    -f "$VALUES_DIR/$VALUES_FILE" \
    -f "$CLUSTER_OVERLAY" \
    -f "$SECRETS_OVERLAY" \
    "$@"
}

# ── Prerequisites values-v18.yaml assumes already exist ─────────────────────
# (helm/scripts/langsmith-prereqs.sh). SmithDB's metastore lives in the chart-bundled
# Postgres and its object store in the chart-bundled RustFS, but the chart runs the
# SmithDB metastore migration as a PRE-INSTALL hook — before that Postgres exists. A
# one-shot fresh install therefore hangs on the hook (Secret smithdb-config not found,
# and no Postgres to migrate) until --timeout. Found on the 2026-12-10 from-scratch
# rebuild. On a cluster without those objects:
#   pass 1  install with --no-hooks and sandboxes off, no --wait: creates the bundled
#           Postgres/Redis/RustFS (other pods may crash-loop until pass 2; expected);
#   prereqs Postgres role/db, RustFS bucket, smithdb-config + sandbox Secrets;
#   pass 2  the normal install below, hooks on. Its pre-upgrade backfill-check is
#           skipped once: "backfills are irrelevant on a fresh install" (the chart's
#           own comment), and pass 1 ran no schema migrations for it to query.
"$SCRIPT_DIR/langsmith-prereqs.sh" nodes
_pass2_args=()
if "$SCRIPT_DIR/langsmith-prereqs.sh" check; then
  pass "SmithDB/sandbox prerequisites present"
else
  if ! oc -n "$NAMESPACE" get statefulset "${RELEASE_NAME}-postgres" >/dev/null 2>&1; then
    # A first install that failed (for example on the hook above) leaves a release with
    # no deployed revision, which an upgrade refuses; it holds nothing yet, so clear it.
    _status="$(helm status "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || true)"
    if [[ -n "$_status" && "$_status" != "deployed" ]] \
       && ! helm history "$RELEASE_NAME" -n "$NAMESPACE" -o json 2>/dev/null | grep -q '"status":"deployed"\|"status":"superseded"'; then
      warn "Release $RELEASE_NAME is '$_status' with no deployed revision and no datastores — removing it before pass 1"
      helm uninstall "$RELEASE_NAME" -n "$NAMESPACE" --wait --timeout 5m || true
    fi
    header "Pass 1/2: bundled datastores (--no-hooks, sandboxes off, no --wait)"
    _helm --no-hooks --set sandboxes.enabled=false --timeout 10m 2>&1 | tee "$LOG"
    [[ "${PIPESTATUS[0]}" == 0 ]] || { fail "Pass 1 failed — see ${LOG#"$MODULE_DIR"/}"; exit 1; }
  fi
  "$SCRIPT_DIR/langsmith-prereqs.sh" datastores
  _pass2_args+=(--set backend.backfillCheck.enabled=false)
fi

header "helm upgrade --install ${RELEASE_NAME} langchain/langsmith --version ${CHART_VERSION}"
set +e
_helm ${_pass2_args[@]+"${_pass2_args[@]}"} --wait --timeout 15m 2>&1 | tee -a "$LOG"
_rc="${PIPESTATUS[0]}"
set -e
info "Log: ${LOG#"$MODULE_DIR"/}"
if [[ "$_rc" != 0 ]]; then
  fail "helm exited $_rc — see LANGSMITH_INSTALL.md §5 for this cluster's known failure modes."
  exit "$_rc"
fi

echo ""
pass "LangSmith ${CHART_VERSION} deployed — https://${HOST}"
warn "--wait passing is not enough on this cluster (LANGSMITH_INSTALL.md §4)."
action "Next: make test-e2e   (pods Ready, PVCs Bound, Route HTTPS with a valid cert)"
