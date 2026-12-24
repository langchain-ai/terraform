#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

set -euo pipefail
# clean.sh — Remove local generated and sensitive files after teardown.
# It deletes nothing in GCP, and it stops while Terraform state or Secret Manager still holds this deployment.
#
# Usage (from gcp/):
#   make clean
#
# Removes:
#   infra/terraform.tfvars                       — live deployment config
#   infra/terraform.tfstate and its backups      — local state (when not using a remote backend)
#   infra/terraform.tfstate.d/<workspace>/       — the same files of the selected Terraform workspace
#   infra/*tfplan*, infra/plan.out               — saved plans, which hold credentials
#   infra/.pg_password and similar               — local secret files from older versions
#   helm/values/langsmith-values*.yaml           — the values files make init-values wrote,
#                                                  and your langsmith-values-local.yaml
#   helm/values/langsmith-sandbox-values*.yaml   — generated runtime chart values (external runtime)
#   helm/values/values-overrides.yaml            — 0.17 values, which can hold plaintext secrets
#
# Does NOT remove:
#   infra/backend.tf                    — remote state configuration
#   infra/terraform.tfvars.example/.minimum  — templates
#   infra/terraform.tfstate.d/<other>/  — state of the other Terraform workspaces
#   helm/values/examples/               — the module's values sources
#   .terraform/                         — provider cache, not sensitive
#   ~/.kube/config                      — shared with your other clusters

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GCP_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# Same overrides as init-values.sh and deploy.sh.
INFRA_DIR="${LANGSMITH_INFRA_DIR:-$GCP_DIR/infra}"
VALUES_DIR="${LANGSMITH_VALUES_DIR:-$GCP_DIR/helm/values}"

source "$SCRIPT_DIR/_common.sh"

# Every key setup-env.sh can store. test-clean.sh fails when one is missing.
SECRET_KEYS=(
  postgres-password langsmith-license-key api-key-salt jwt-secret admin-password
  sandbox-callback-signing-jwk sandbox-service-auth-secret
  oauth-client-id oauth-client-secret oauth-issuer-url
  deployments-encryption-key agent-builder-encryption-key insights-encryption-key polly-encryption-key
)

# ── Local files ───────────────────────────────────────────────────────────────
FILES=()
BACKUPS=()

_add() {
  local f
  for f in "$@"; do
    [[ ! -f "$f" ]] || FILES+=("$f")
  done
}

_add "$VALUES_DIR"/langsmith-values*.yaml "$VALUES_DIR"/langsmith-sandbox-values*.yaml "$VALUES_DIR/values-overrides.yaml"
_add "$INFRA_DIR"/*tfplan* "$INFRA_DIR/plan.out"
for _name in pg_password api_key_salt jwt_secret license_key admin_password admin_email; do
  _add "$INFRA_DIR/.$_name"
done
# Local state of a workspace other than default is in its own directory.
STATE_DIRS=("$INFRA_DIR")
WORKSPACE="$(terraform -chdir="$INFRA_DIR" workspace show 2>/dev/null </dev/null)" || WORKSPACE=""
if [[ -n "$WORKSPACE" && "$WORKSPACE" != "default" ]]; then
  STATE_DIRS+=("$INFRA_DIR/terraform.tfstate.d/$WORKSPACE")
fi
for _dir in "${STATE_DIRS[@]}"; do
  for _backup in "$_dir/terraform.tfstate.backup" "$_dir"/terraform.tfstate.*.backup; do
    [[ ! -f "$_backup" ]] || BACKUPS+=("$_backup")
  done
done
[[ ${#BACKUPS[@]} -eq 0 ]] || _add "${BACKUPS[@]}"
# The checks below read the state files and terraform.tfvars, so they go last: an interrupted run can then be repeated.
_add "${STATE_DIRS[@]/%//terraform.tfstate}" "$INFRA_DIR/terraform.tfvars"

echo ""
echo "══════════════════════════════════════════════════════"
echo "  LangSmith GCP — Clean local files"
echo "══════════════════════════════════════════════════════"
echo ""
warn "This removes local files only; it does not delete GCP resources or Secret Manager secrets."
echo ""

if [[ ${#FILES[@]} -eq 0 ]]; then
  skip "No local generated files to clean."
  exit 0
fi

if [[ ! -f "$INFRA_DIR/terraform.tfvars" ]]; then
  fail "terraform.tfvars not found, so the Terraform and Secret Manager cleanup cannot be verified."
  exit 1
fi

# ── Terraform state ───────────────────────────────────────────────────────────
# Prints the raw state.
# Before make init, terraform state pull fails because the modules are not installed, even when nothing was ever applied.
# Unless something points to state kept elsewhere, the answer is then the default local file, or no state at all.
_raw_state() {
  local dir="$INFRA_DIR"
  terraform -chdir="$dir" state pull </dev/null 2>/dev/null && return 0
  [[ -z "${TF_WORKSPACE:-}${TF_DATA_DIR:-}" ]] || return 1
  [[ ! -e "$dir/terraform.tfstate.d" && ! -e "$dir/.terraform/environment" && ! -e "$dir/.terraform/terraform.tfstate" ]] || return 1
  if grep -qsE '^[^#]*(backend[[:space:]]+"|cloud[[:space:]]*\{|"(backend|cloud)"[[:space:]]*:)' "$dir"/*.tf "$dir"/*.tf.json; then
    return 1
  fi
  [[ ! -e "$dir/terraform.tfstate" ]] || cat "$dir/terraform.tfstate"
}

# Reads a state on stdin and prints each resource that still exists, or "none" when there is no state at all.
# State holds credentials, so it is only ever piped: it never reaches a shell variable, a temporary file, or a bash -x trace.
_tracked() {
  python3 -c '
import json, sys
raw = sys.stdin.read()
if not raw.strip():
    print("none")
else:
    for resource in json.loads(raw)["resources"]:
        if resource["mode"] == "managed" and resource["instances"]:
            print(".".join(filter(None, [resource.get("module"), resource["type"], resource["name"]])))
' 2>/dev/null
}

_refuse_tracked() {
  local count
  count=$(grep -c . <<< "$2")
  fail "$1 still tracks resources ($count); refusing to clean. Run 'make destroy' first."
  sed -n '1,10s/^/     /p' <<< "$2"
  [[ "$count" -le 10 ]] || echo "     ... and $((count - 10)) more"
  exit 1
}

if _state=$(_raw_state | _tracked); then
  if [[ "$_state" == "none" ]]; then
    warn "No Terraform state found here, so nothing proves the infrastructure is gone."
  elif [[ -n "$_state" ]]; then
    _refuse_tracked "Terraform state" "$_state"
  else
    pass "Terraform state tracks no resources"
  fi
else
  # Without this way out, a deleted backend or .terraform/ would leave credentials on disk for good.
  _state=""
  warn "Could not read Terraform state, so nothing proves the infrastructure is gone."
  info "Run 'make init' and check that python3 is installed, then try again."
  _confirm "Clean anyway?" || { echo "  Aborted."; exit 0; }
fi

# With a remote backend or another workspace selected, a local file is a different state from the one above.
for _file in "${STATE_DIRS[@]/%//terraform.tfstate}"; do
  [[ -f "$_file" ]] || continue
  if ! _local=$(_tracked < "$_file"); then
    warn "Could not read ${_file#"$GCP_DIR"/}, so it may still track resources."
    _confirm "Delete it anyway?" || { echo "  Aborted."; exit 0; }
  elif [[ -n "$_local" && "$_local" != "none" ]]; then
    _refuse_tracked "The local file ${_file#"$GCP_DIR"/}" "$_local"
  fi
done

# ── Secret Manager ────────────────────────────────────────────────────────────
# Same order Terraform uses: terraform.tfvars, then TF_VAR_*, then the variables.tf default.
PROJECT_ID="$(_parse_tfvar project_id)"
PROJECT_ID="${PROJECT_ID:-${TF_VAR_project_id:-}}"
NAME_PREFIX="$(_parse_tfvar name_prefix)"
NAME_PREFIX="${NAME_PREFIX:-${TF_VAR_name_prefix:-ls}}"
ENVIRONMENT="$(_parse_tfvar environment)"
ENVIRONMENT="${ENVIRONMENT:-${TF_VAR_environment:-prod}}"
BASE_NAME="${NAME_PREFIX}-${ENVIRONMENT}"
if [[ -z "$PROJECT_ID" ]]; then
  fail "project_id is not set in terraform.tfvars, so Secret Manager cannot be checked."
  exit 1
fi

info "Checking project '$PROJECT_ID' for secrets of deployment '$BASE_NAME'..."
_err="$(mktemp)"
trap 'rm -f "$_err"' EXIT
if ! _secrets=$(CLOUDSDK_CORE_SHOULD_PROMPT_TO_ENABLE_API=false gcloud secrets list \
  --project "$PROJECT_ID" --format="value(name.basename())" --quiet 2>"$_err" </dev/null); then
  fail "Could not check Secret Manager; refusing to remove local configuration."
  sed 's/^/     /' "$_err"
  info "If the whole project was deleted, its secrets are gone too: delete the local files yourself."
  exit 1
fi

# Compares exact names, because a prefix match for acme-dev also finds the secrets of a deployment named acme-dev-two.
# The last name is the one Terraform creates when enable_secret_manager_module = true.
_remaining=()
for _name in "${SECRET_KEYS[@]/#/langsmith-${BASE_NAME}-}" "${BASE_NAME}-langsmith"; do
  if grep -qxF -- "$_name" <<< "$_secrets"; then
    _remaining+=("$_name")
  fi
done
if [[ ${#_remaining[@]} -gt 0 ]]; then
  fail "${#_remaining[@]} secret(s) of this deployment remain in Secret Manager; refusing to clean."
  warn "A deployment that is still running needs these secrets, and deleting them cannot be undone."
  info "Only after 'make destroy' has finished, run these, then 'make clean' again:"
  for _name in "${_remaining[@]}"; do
    echo "     gcloud secrets delete $_name --project $PROJECT_ID"
  done
  exit 1
fi
pass "No secrets of this deployment remain"

# ── Confirm and remove ────────────────────────────────────────────────────────
if [[ "$_state" == "none" && ${#BACKUPS[@]} -gt 0 ]]; then
  echo ""
  warn "There is no Terraform state, but these backups remain. They may be the only record of this deployment:"
  printf '     %s\n' "${BACKUPS[@]#"$GCP_DIR"/}"
  read -r -p "  Type DELETE BACKUPS to continue: " _answer || _answer=""
  [[ "$_answer" == "DELETE BACKUPS" ]] || { echo "  Aborted."; exit 0; }
fi

header "Files to remove"
printf '     %s\n' "${FILES[@]#"$GCP_DIR"/}"
echo ""
_confirm "Permanently delete these ${#FILES[@]} file(s)?" || { echo "  Aborted."; exit 0; }
echo ""
for _file in "${FILES[@]}"; do
  rm -f "$_file"
  pass "Removed: ${_file#"$GCP_DIR"/}"
done

echo ""
if [[ -d "$INFRA_DIR/terraform.tfstate.d" && -n "$(find "$INFRA_DIR/terraform.tfstate.d" -type f)" ]]; then
  warn "Kept the state of other Terraform workspaces, which can hold credentials:"
  find "$INFRA_DIR/terraform.tfstate.d" -type f | sed "s|^$GCP_DIR/|     |"
fi
info "To redeploy from scratch: make quickstart"
echo ""
