#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# preflight.sh — Pre-Terraform GCP permission and prerequisite check.
#
# Run this BEFORE 'terraform apply' to verify that your GCP credentials
# have the permissions needed to provision all LangSmith infrastructure.
# Run it before sourcing setup-env.sh too: it checks that no other deployment uses the same name.
#
# Usage (from modules/gcp/):
#   make preflight                                        # read-only checks
#   make preflight ARGS="--domain langsmith.example.com"  # + Cloud DNS zone check
#   make preflight ARGS="--create-test-resources"         # + create/destroy a real GCS bucket
#   make preflight ARGS="-y"                              # non-interactive
# Sourced directly, the `set -euo pipefail` below would leak into the caller's
# shell and leave it armed to exit on the next non-zero command, and any `exit`
# here would close that shell outright. So when sourced, hand off to a child
# process and return its status - `source` then behaves exactly like running it.
# Keep this above `set`.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  bash "${BASH_SOURCE[0]}" ${@+"$@"}
  return $?
fi

set -euo pipefail

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ── Args ──────────────────────────────────────────────────────────────────────
NON_INTERACTIVE=false
CREATE_TEST_RESOURCES=false
DOMAIN=""

while [[ $# -gt 0 ]]; do
  case $1 in
    -y|--yes)                NON_INTERACTIVE=true; shift ;;
    --create-test-resources) CREATE_TEST_RESOURCES=true; shift ;;
    --domain)
      [[ $# -lt 2 ]] && { printf "ERROR: --domain requires an argument\n" >&2; exit 1; }
      DOMAIN="$2"; shift 2 ;;
    *)
      printf "Unknown option: %s\n" "$1"
      printf "Usage: %s [-y] [--create-test-resources] [--domain <domain>]\n" "$0"
      exit 1 ;;
  esac
done

[[ "${CI:-false}" == "true" ]] && NON_INTERACTIVE=true

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { printf "${BLUE}[INFO]${NC}    %s\n" "$1"; }
success() { printf "${GREEN}[OK]${NC}      %s\n" "$1"; }
warning() { printf "${YELLOW}[WARN]${NC}    %s\n" "$1"; }
error()   { printf "${RED}[ERROR]${NC}   %s\n" "$1" >&2; }

# ── Required tools ────────────────────────────────────────────────────────────
REQUIRED_TOOLS=(gcloud terraform kubectl helm curl python3)
MISSING=()
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "$tool" &>/dev/null; then
    MISSING+=("$tool")
  fi
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  error "Missing required tools: ${MISSING[*]}"
  info "Install guides:"
  info "  gcloud    → https://cloud.google.com/sdk/docs/install"
  info "  terraform → https://developer.hashicorp.com/terraform/install"
  info "  kubectl   → https://kubernetes.io/docs/tasks/tools/"
  info "  helm      → https://helm.sh/docs/intro/install/"
  info "  curl      → https://curl.se/download.html"
  info "  python3   → https://www.python.org/downloads/"
  exit 1
fi

# Minimum gcloud SDK version (450 = late 2023; required for GKE Autopilot APIs)
SDK_VERSION=$(gcloud version 2>/dev/null | awk '/Google Cloud SDK/{print $NF}' | cut -d. -f1 || echo "0")
if [[ -n "$SDK_VERSION" && "$SDK_VERSION" =~ ^[0-9]+$ && "$SDK_VERSION" -lt 450 ]]; then
  warning "gcloud SDK version may be outdated (found ${SDK_VERSION}.x, recommend 450+). Run: gcloud components update"
fi

TF_VERSION=$(terraform version -json 2>/dev/null | grep -o '"terraform_version":"[^"]*"' | cut -d'"' -f4 \
  || terraform version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+' || echo "")

printf "\n"
info "=== LangSmith GCP Preflight (Pass 1 — pre-Terraform) ==="
info "Default mode: READ-ONLY. Use --create-test-resources to also test resource creation."
printf "\n"

success "Required tools: $(printf '%s ' "${REQUIRED_TOOLS[@]}")"
[[ -n "${TF_VERSION:-}" ]] && info "Terraform version: $TF_VERSION"

# ── terraform.tfvars check ────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TFVARS="$SCRIPT_DIR/../terraform.tfvars"

if [[ ! -f "$TFVARS" ]]; then
  error "terraform.tfvars not found at $TFVARS"
  info "Quick start:"
  info "  cp terraform.tfvars.minimum terraform.tfvars    # minimum profile (cost parking, CI)"
  info "  cp terraform.tfvars.example terraform.tfvars    # full reference"
  exit 1
fi
success "terraform.tfvars found"

# ── Parse key values from tfvars ──────────────────────────────────────────────
# Inline comments are legal in tfvars and the examples use them heavily, so the
# value has to be cut at the closing quote (quoted values, which may contain a
# literal #) or at the # (bare booleans and numbers). Splitting on = and keeping
# the rest of the line would silently yield "external#CloudSQL,privateIP" and
# every comparison against it would fail. Keep this function identical to the
# copies in infra/scripts/_common.sh and helm/scripts/*.sh.
_tfvar() {
  awk -v key="$1" '
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      if (substr($0, 1, 1) == "\"") { sub(/^"/, ""); sub(/".*$/, "") }
      else { sub(/#.*$/, ""); gsub(/[[:space:]]+$/, "") }
      print; exit
    }
  ' "$TFVARS" 2>/dev/null || true
}

PROJECT_ID=$(_tfvar "project_id")
REGION=$(_tfvar "region")
REGION="${REGION:-us-west2}"
POSTGRES_SOURCE=$(_tfvar "postgres_source")
REDIS_SOURCE=$(_tfvar "redis_source")
# Same order Terraform uses: terraform.tfvars, then TF_VAR_*, then the variables.tf default.
POSTGRES_SOURCE="${POSTGRES_SOURCE:-${TF_VAR_postgres_source:-external}}"
REDIS_SOURCE="${REDIS_SOURCE:-${TF_VAR_redis_source:-external}}"
ENABLE_SECRET_MANAGER=$(_tfvar "enable_secret_manager_module")
ENABLE_DNS=$(_tfvar "enable_dns_module")
DNS_CREATE_ZONE=$(_tfvar "dns_create_zone")
DNS_CREATE_CERT=$(_tfvar "dns_create_certificate")
ENABLE_SANDBOXES=$(_tfvar "enable_sandboxes")
ENABLE_SMITHDB=$(_tfvar "enable_smithdb")
SMITHDB_METASTORE_SOURCE=$(_tfvar "smithdb_metastore_source")
SMITHDB_METASTORE_SOURCE="${SMITHDB_METASTORE_SOURCE:-create}"

if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "your-gcp-project-id" ]]; then
  error "project_id not set in terraform.tfvars — edit it before running preflight."
  exit 1
fi

info "Project : $PROJECT_ID"
info "Region  : $REGION"

# ── Authentication ────────────────────────────────────────────────────────────
printf "\n"
info "Checking gcloud authentication..."
if ! gcloud auth print-access-token &>/dev/null; then
  error "Not authenticated. Run: gcloud auth application-default login"
  exit 1
fi
success "gcloud authenticated"

# Project existence check
if ! _err=$(CLOUDSDK_CORE_SHOULD_PROMPT_TO_ENABLE_API=false \
  gcloud projects describe "$PROJECT_ID" --quiet 2>&1 >/dev/null); then
  if grep -qE 'SERVICE_DISABLED|has not been used in project|API \[[^]]*\] not enabled' <<< "$_err"; then
    error "The Cloud Resource Manager API is disabled, and Terraform cannot enable it."
    error "  In the project that gcloud names below, run: gcloud services enable cloudresourcemanager.googleapis.com --project <project>"
  elif grep -qiE 'permission|not[ _]found|not exist' <<< "$_err"; then
    error "Project '$PROJECT_ID' not found or you don't have resourcemanager.projects.get permission."
  else
    error "Could not reach Google to read project '$PROJECT_ID'. Check the network and any proxy."
  fi
  error "  gcloud: $(grep -m1 ERROR <<< "$_err" || grep -m1 . <<< "$_err" || echo "no error message")"
  exit 1
fi
success "Project '$PROJECT_ID' accessible"

# Active project alignment
ACTIVE_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
if [[ "$ACTIVE_PROJECT" != "$PROJECT_ID" ]]; then
  warning "gcloud active project ('$ACTIVE_PROJECT') differs from terraform project_id ('$PROJECT_ID')."
  warning "  Run: gcloud config set project $PROJECT_ID"
fi

# ── Billing check ─────────────────────────────────────────────────────────────
info "Checking billing status..."
BILLING_ENABLED=$(gcloud billing projects describe "$PROJECT_ID" \
  --format="value(billingEnabled)" 2>/dev/null || echo "")
if [[ "$BILLING_ENABLED" == "False" ]]; then
  error "Billing is not enabled on project '$PROJECT_ID'. Enable billing before applying Terraform."
  exit 1
elif [[ -z "$BILLING_ENABLED" ]]; then
  warning "Could not verify billing status (may lack billing.resourceAssociations.list). Verify manually."
else
  success "Billing enabled"
fi

# ── Required APIs check ───────────────────────────────────────────────────────
printf "\n"
info "Checking required APIs in project '$PROJECT_ID'..."
info "(Terraform enables all of them except Resource Manager)"

APIS=(
  "container.googleapis.com:GKE"
  "compute.googleapis.com:Compute Engine"
  "sqladmin.googleapis.com:Cloud SQL"
  "redis.googleapis.com:Memorystore"
  "storage.googleapis.com:Cloud Storage"
  "iam.googleapis.com:IAM"
  "secretmanager.googleapis.com:Secret Manager"
  "servicenetworking.googleapis.com:Service Networking (VPC peering)"
  "cloudresourcemanager.googleapis.com:Resource Manager"
  "certificatemanager.googleapis.com:Certificate Manager"
  "logging.googleapis.com:Cloud Logging"
  "monitoring.googleapis.com:Cloud Monitoring"
)

APIS_MISSING=0
APIS_CHECKED=true
RESOURCE_MANAGER_OFF=false
for entry in "${APIS[@]}"; do
  api="${entry%%:*}"
  label="${entry#*:}"
  if ! enabled=$(gcloud services list --enabled --project "$PROJECT_ID" \
    --filter="name:$api" --format="value(name)" 2>/dev/null); then
    warning "Could not list the enabled APIs (may lack serviceusage.services.list). Verify manually."
    APIS_CHECKED=false
    break
  fi
  if [[ -z "$enabled" && "$api" == "cloudresourcemanager.googleapis.com" ]]; then
    warning "API not enabled: $api ($label). Terraform cannot enable this one."
    warning "  Run before the first apply: gcloud services enable $api --project $PROJECT_ID"
    RESOURCE_MANAGER_OFF=true
  elif [[ -z "$enabled" ]]; then
    warning "API not yet enabled: $api ($label) — Terraform will enable it"
    APIS_MISSING=$((APIS_MISSING + 1))
  fi
done

if [[ "$APIS_MISSING" -eq 0 && "$APIS_CHECKED" == "true" && "$RESOURCE_MANAGER_OFF" == "false" ]]; then
  success "All required APIs already enabled"
elif [[ "$APIS_MISSING" -gt 0 ]]; then
  info "$APIS_MISSING API(s) not yet enabled — Terraform will enable them on first apply (~2 min)"
fi

# ── IAM permission checks ─────────────────────────────────────────────────────
printf "\n"
info "Checking IAM permissions..."
info "(Uses Cloud Resource Manager testIamPermissions REST API — may not reflect org policy constraints)"

# Core permissions always required.
# Note: bucket-level permissions (e.g. storage.buckets.setIamPolicy) are
# intentionally omitted — testIamPermissions applies to the project resource,
# not to individual buckets, so those permissions always appear absent here
# even when the caller holds roles/storage.admin. storage.buckets.create is
# testable at the project level and is sufficient as a proxy for storage access.
CORE_PERMISSIONS=(
  "container.clusters.create"
  "container.clusters.delete"
  "compute.networks.create"
  "compute.subnetworks.create"
  "compute.routers.create"
  "compute.firewalls.create"
  "iam.serviceAccounts.create"
  "iam.serviceAccounts.setIamPolicy"
  "storage.buckets.create"
  "resourcemanager.projects.getIamPolicy"
  "resourcemanager.projects.setIamPolicy"
  "serviceusage.services.enable"
)

# Conditional permissions based on tfvars
CONDITIONAL_PERMISSIONS=()
if [[ "$POSTGRES_SOURCE" == "external" ]]; then
  CONDITIONAL_PERMISSIONS+=("cloudsql.instances.create" "cloudsql.databases.create")
fi
# Sandboxes create their own Memorystore instance, whatever redis_source is.
if [[ "$REDIS_SOURCE" == "external" || "$ENABLE_SANDBOXES" == "true" ]]; then
  CONDITIONAL_PERMISSIONS+=("redis.instances.create")
fi
if [[ "$ENABLE_SECRET_MANAGER" == "true" ]]; then
  CONDITIONAL_PERMISSIONS+=("secretmanager.secrets.create")
fi
if [[ "$ENABLE_DNS" == "true" && "$DNS_CREATE_ZONE" != "false" ]]; then
  CONDITIONAL_PERMISSIONS+=("dns.managedZones.create")
fi
# The DNS module creates a Google-managed SSL certificate unless
# dns_create_certificate is set to false.
if [[ "$ENABLE_DNS" == "true" && "$DNS_CREATE_CERT" != "false" ]]; then
  CONDITIONAL_PERMISSIONS+=("compute.sslCertificates.create")
fi
# The SmithDB metastore is its own Cloud SQL instance, so these are needed even
# when postgres_source is not "external" and the block above did not add them.
if [[ "$ENABLE_SMITHDB" == "true" && "$SMITHDB_METASTORE_SOURCE" == "create" ]]; then
  for _p in "cloudsql.instances.create" "cloudsql.databases.create"; do
    case " ${CONDITIONAL_PERMISSIONS[*]-} " in *" $_p "*) ;; *) CONDITIONAL_PERMISSIONS+=("$_p") ;; esac
  done
fi
# The private service connection (VPC peering). Same condition as
# enable_private_service_connection in main.tf.
if [[ "$POSTGRES_SOURCE" == "external" || "$REDIS_SOURCE" == "external" || "$ENABLE_SANDBOXES" == "true" ||
  ( "$ENABLE_SMITHDB" == "true" && "$SMITHDB_METASTORE_SOURCE" == "create" ) ]]; then
  CONDITIONAL_PERMISSIONS+=("servicenetworking.services.addPeering" "compute.globalAddresses.create")
fi

# The ${arr[@]+...} guard is required: bash 3.2, which is what macOS ships as
# /bin/bash, treats expansion of an empty array as an unbound variable under
# `set -u` and aborts. CONDITIONAL_PERMISSIONS is empty whenever every optional
# module is off.
DENIED=()
IAM_CHECK_FAILED=false
ALL_PERMISSIONS=("${CORE_PERMISSIONS[@]}" ${CONDITIONAL_PERMISSIONS[@]+"${CONDITIONAL_PERMISSIONS[@]}"})

# Obtain a bearer token — requires active gcloud auth (already verified above).
_ACCESS_TOKEN=$(gcloud auth print-access-token 2>/dev/null || true)

if [[ -z "$_ACCESS_TOKEN" ]]; then
  error "Could not check IAM permissions: gcloud returned no access token. Run: gcloud auth login"
  IAM_CHECK_FAILED=true
else
  # Uses the Cloud Resource Manager v1 testIamPermissions REST endpoint directly
  # rather than 'gcloud projects test-iam-permissions', which has a quoting bug
  # when permissions are passed via shell variable expansion and requires the
  # caller to already hold resourcemanager.projects.testIamPermissions.

  # Build a JSON array of permission strings: ["perm1","perm2",...]
  json_perms=$(printf '"%s",' "${ALL_PERMISSIONS[@]}")
  json_perms="[${json_perms%,}]"

  reply=$(curl -s -X POST \
    "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:testIamPermissions" \
    -H "Authorization: Bearer $_ACCESS_TOKEN" \
    -H "Content-Type: application/json" \
    -d "{\"permissions\": ${json_perms}}" 2>/dev/null) || reply=""
  # An error reply must not read as "nothing granted", which would list every permission as missing.
  # An empty JSON object is a real answer: the caller holds none of them.
  if ! result=$(python3 -c "
import sys, json
try:
    reply = json.load(sys.stdin)
    error = reply.get('error')
    if reply and not error and not isinstance(reply.get('permissions'), list):
        raise ValueError
except Exception:
    sys.exit('no valid reply from cloudresourcemanager.googleapis.com. Check the network and any proxy.')
if error:
    message = error.get('message') if isinstance(error, dict) else None
    sys.exit(' '.join(str(message or error).split()))
print('\n'.join(reply.get('permissions', [])))
" 2>&1 <<< "$reply"); then
    # A proxy can echo the request back, and the request carries the token.
    error "Could not check IAM permissions: ${result//"$_ACCESS_TOKEN"/<token>}"
    IAM_CHECK_FAILED=true
  else
    for perm in "${ALL_PERMISSIONS[@]}"; do
      grep -qxF -- "$perm" <<< "$result" || DENIED+=("$perm")
    done
  fi

  if [[ ${#DENIED[@]} -eq 0 && "$IAM_CHECK_FAILED" == "false" ]]; then
    success "IAM permissions: all required permissions granted"
  elif [[ ${#DENIED[@]} -gt 0 ]]; then
    error "Missing IAM permissions (${#DENIED[@]} total):"
    for perm in "${DENIED[@]}"; do
      error "  ✗ $perm"
    done
    info ""
    info "Your account needs these permissions added via IAM before running terraform apply."
    info "Common roles that grant them:"
    info "  roles/owner                  — full access (not recommended for production)"
    info "  roles/editor + roles/iam.serviceAccountAdmin + roles/iam.securityAdmin"
    info "  Custom role with the specific permissions above"
  fi
fi

warning "testIamPermissions does not check Organization Policy constraints (deny policies)."
warning "If terraform apply fails with 'constraint violated', check your org policies."

# ── Deployment name check ─────────────────────────────────────────────────────
# The cluster, network, and service account names have no random suffix, so a second deployment with the same name fails partway through apply.
# setup-env.sh is worse: it finds the first deployment's secrets under that name and loads them without an error.
printf "\n"
# Same order Terraform uses: terraform.tfvars, then TF_VAR_*, then the variables.tf default.
NAME_PREFIX=$(_tfvar "name_prefix")
NAME_PREFIX="${NAME_PREFIX:-${TF_VAR_name_prefix:-ls}}"
ENVIRONMENT=$(_tfvar "environment")
ENVIRONMENT="${ENVIRONMENT:-${TF_VAR_environment:-prod}}"
BASE_NAME="${NAME_PREFIX}-${ENVIRONMENT}"
info "Checking that the deployment name '$BASE_NAME' is free in project '$PROJECT_ID'..."

# Prints the raw state.
# Before make init, terraform state pull fails because the modules are not installed, even when nothing was ever applied.
# Unless something points to state kept elsewhere, the answer is then the default local file, or no state at all.
_raw_state() {
  local dir="$SCRIPT_DIR/.."
  terraform -chdir="$dir" state pull </dev/null 2>/dev/null && return 0
  [[ -z "${TF_WORKSPACE:-}${TF_DATA_DIR:-}" ]] || return 1
  [[ ! -e "$dir/terraform.tfstate.d" && ! -e "$dir/.terraform/environment" && ! -e "$dir/.terraform/terraform.tfstate" ]] || return 1
  if grep -qsE '^[^#]*(backend[[:space:]]+"|cloud[[:space:]]*\{|"(backend|cloud)"[[:space:]]*:)' "$dir"/*.tf "$dir"/*.tf.json; then
    return 1
  fi
  [[ ! -e "$dir/terraform.tfstate" ]] || cat "$dir/terraform.tfstate"
}

# Prints "<type> <id>" for each resource this state manages now, leaving out data sources and deposed objects.
# State holds credentials, so it is piped straight into the parser: it never reaches a shell variable, a temporary file, or a bash -x trace.
_state_ids() {
  _raw_state | python3 -c '
import json, sys
raw = sys.stdin.read()
if raw.strip():
    for resource in json.loads(raw)["resources"]:
        if resource["mode"] != "managed":
            continue
        for instance in resource["instances"]:
            value = (instance.get("attributes") or {}).get("id")
            if value and not instance.get("deposed"):
                print(resource["type"], value)
' 2>/dev/null
}

# Empty output with exit 0 means nothing has been applied yet.
# A failure means ownership is unknown: a remote backend before make init, state that does not parse, or no python3.
STATE_READABLE=true
if ! STATE_IDS=$(_state_ids); then
  STATE_IDS=""
  STATE_READABLE=false
fi

NAMES_TAKEN=0
NAMES_OWNED=0
NAMES_UNKNOWN=0

# _report_taken <label> <name> <resource type> <id>
# Compares the id because it also carries the project, so the same name elsewhere is not taken for this deployment's.
_report_taken() {
  if grep -qxF -- "$3 $4" <<< "$STATE_IDS"; then
    success "$1 '$2' belongs to this deployment (tracked in Terraform state)"
    NAMES_OWNED=$((NAMES_OWNED + 1))
  elif [[ "$STATE_READABLE" == "false" ]]; then
    warning "$1 '$2' already exists, and Terraform state could not be read to tell whether it is this deployment's."
    NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  else
    error "$1 '$2' already exists and is not in this deployment's Terraform state."
    NAMES_TAKEN=$((NAMES_TAKEN + 1))
  fi
}

# _lookup <label> <not-found text> <gcloud args...>
# Sets LOOKUP_OUT. Returns 0 when the call succeeded, 1 when gcloud says the resource does not exist, and 2 when the answer is unknown.
LOOKUP_OUT=""
_lookup() {
  local label="$1" not_found="$2" errfile err rc=0
  shift 2
  errfile="$(mktemp)"
  LOOKUP_OUT=$(CLOUDSDK_CORE_SHOULD_PROMPT_TO_ENABLE_API=false \
    gcloud "$@" --project "$PROJECT_ID" --quiet 2>"$errfile") || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if [[ "$rc" -eq 0 ]]; then
    # A list succeeds even when some zones did not answer, so what it returned counts but a missing name proves nothing.
    if grep -qE 'did not respond|may be incomplete' <<< "$err"; then
      warning "The $label lookup was incomplete: $(grep -m1 -E 'did not respond|may be incomplete' <<< "$err")"
      NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
    fi
    return 0
  fi
  if [[ -n "$not_found" ]] && grep -qF -- "$not_found" <<< "$err"; then
    return 1
  fi
  # Disabling an API does not delete what it created, so this is not proof that the name is free.
  if grep -qE 'SERVICE_DISABLED|has not been used in project|API \[[^]]*\] not enabled' <<< "$err"; then
    warning "Could not check whether the $label name is free, because its API is disabled. Expected in a new project."
  else
    warning "Could not check whether the $label name is free: $(grep -m1 . <<< "$err" || echo "no error message")"
  fi
  NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  return 2
}

# Lists every location, because the network and secrets are shared by the whole project.
if _lookup "GKE cluster" "" container clusters list \
  --filter="name=${BASE_NAME}-gke" --format="value(name,location)"; then
  while read -r _name _location; do
    [[ "$_name" == "${BASE_NAME}-gke" ]] || continue
    _report_taken "GKE cluster" "$_name" google_container_cluster "projects/${PROJECT_ID}/locations/${_location}/clusters/${_name}"
  done <<< "$LOOKUP_OUT"
fi

if _lookup "VPC network" "/global/networks/${BASE_NAME}-vpc' was not found" compute networks describe "${BASE_NAME}-vpc" --format="value(name)"; then
  _report_taken "VPC network" "${BASE_NAME}-vpc" google_compute_network "projects/${PROJECT_ID}/global/networks/${BASE_NAME}-vpc"
fi

# This name leaves out the environment, so acme-dev and acme-prod in one project collide on it.
if [[ "$(_tfvar "enable_gcp_iam_module")" != "false" ]]; then
  _sa_email="${NAME_PREFIX}-langsmith@${PROJECT_ID}.iam.gserviceaccount.com"
  if _lookup "service account" ") NOT_FOUND: Unknown service account" iam service-accounts describe "$_sa_email" --format="value(email)"; then
    _report_taken "Service account" "${NAME_PREFIX}-langsmith" google_service_account "projects/${PROJECT_ID}/serviceAccounts/${_sa_email}"
  fi
fi

# setup-env.sh writes these before the first apply, so finding them without any infrastructure is normal on a first run and only worth a warning.
# Describe reads metadata only, never a secret value.
if [[ "$NAMES_TAKEN" -eq 0 && "$NAMES_OWNED" -eq 0 ]]; then
  for _key in postgres-password langsmith-license-key api-key-salt jwt-secret admin-password; do
    _rc=0
    _lookup "secret" ") NOT_FOUND: Secret" secrets describe "langsmith-${BASE_NAME}-${_key}" --format="value(name)" || _rc=$?
    if [[ "$_rc" -eq 0 ]]; then
      warning "Secret Manager already holds secrets named langsmith-${BASE_NAME}-*, and setup-env.sh will reuse them."
      warning "  Expected if you already ran setup-env.sh for this deployment. Otherwise they are left over or belong to another one, so choose a different name_prefix."
      NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
    fi
    [[ "$_rc" -eq 1 ]] || break
  done
fi

if [[ "$NAMES_TAKEN" -gt 0 ]]; then
  error "  If it is another deployment: set a different name_prefix in terraform.tfvars. Changing only environment still collides on the service account."
  error "  If it is this deployment: reconnect its original Terraform state and select the right workspace. For remote state, set infra/backend.tf and run make init. For local state, restore the original terraform.tfstate, because make init cannot recreate it."
  error "  Do not source setup-env.sh until this is resolved: it would load the existing deployment's secrets."
elif [[ "$STATE_READABLE" == "false" && "$NAMES_UNKNOWN" -gt 0 ]]; then
  warning "  Run make init so Terraform can read its state, check that python3 is installed, then rerun make preflight before you source setup-env.sh."
elif [[ "$NAMES_OWNED" -eq 0 && "$NAMES_UNKNOWN" -eq 0 ]]; then
  success "Deployment name '$BASE_NAME' is free"
fi

# ── Quota check ───────────────────────────────────────────────────────────────
printf "\n"
info "Checking key service quotas in region '$REGION'..."

# A projection like --format="value(quotas[name=CPUS].limit)" does not filter:
# gcloud returns the entire quotas array, the value never parses as a number, and
# this check used to warn unconditionally. `describe` also rejects --filter, being
# a single-resource command, so flatten the list and select the row here. One
# describe call is cached and reused because every metric comes from it.
_QUOTAS_RAW=""
_quota_avail() {
  if [[ -z "$_QUOTAS_RAW" ]]; then
    _QUOTAS_RAW=$(gcloud compute regions describe "$REGION" --project "$PROJECT_ID" \
      --flatten="quotas[]" --format="value(quotas.metric,quotas.limit,quotas.usage)" \
      2>/dev/null || true)
  fi
  awk -v m="$1" '$1 == m { print $2, $3; exit }' <<< "$_QUOTAS_RAW"
}

# Compares in awk rather than bash: limits arrive as floats ("3000.0") and the
# unmetered ones as ~9.2e18, which overflows bash integer arithmetic.
_check_quota() {
  local metric="$1" needed="$2" label="$3" line limit usage avail
  line="$(_quota_avail "$metric")"
  if [[ -z "$line" ]]; then
    warning "Could not read $metric quota — verify manually in: Console → IAM → Quotas"
    return 0
  fi
  limit="$(awk '{print $1}' <<< "$line")"
  usage="$(awk '{print $2}' <<< "$line")"
  if awk -v l="$limit" 'BEGIN{exit !(l > 1e12)}'; then
    success "$metric: unmetered in $REGION (need ~${needed} for ${label})"
    return 0
  fi
  avail="$(awk -v l="$limit" -v u="$usage" 'BEGIN{printf "%d", l - u}')"
  if awk -v a="$avail" -v n="$needed" 'BEGIN{exit !(a < n)}'; then
    warning "Low $metric in $REGION: ${avail} available, need ~${needed} for ${label}"
  else
    success "$metric: ${avail} available in $REGION (need ~${needed} for ${label})"
  fi
}

# vCPU count is the last numeric segment of the machine type, not the trailing one:
# the bundled-Local-SSD types this module documents for the cache pool carry a
# suffix after it (c3-standard-8-lssd, z3-highmem-88-standardlssd), and reading
# only the trailing segment drops exactly those out of the CPU estimate. The
# family prefix maps to the per-family quota metric. Both are best-effort — a type
# with no numeric segment at all still drops out rather than inventing a number.
_vcpu_of()   { awk -v t="$1" 'BEGIN{ n=split(t, a, "-"); for (i=n; i>=1; i--) if (a[i] ~ /^[0-9]+$/) { print a[i]; exit } print 0 }'; }
_family_of() { awk -v t="$1" 'BEGIN{ sub(/-.*$/, "", t); print toupper(t) }'; }

_check_quota "CPUS" 8 "any 2-node cluster"

# SmithDB adds two autoscaling pools. max_nodes is per zone, so the worst case is
# max_nodes x zones x vCPU per pool — that is the number that has to fit under the
# per-family quota, which is far tighter than the aggregate CPUS quota.
#
# An unset pool variable takes the default for the SmithDB size and cache mode.
# terraform output shows the last apply, not a pending tfvars change, so this
# repeats local.smithdb_sizing_by_profile and local.smithdb_pool_defaults from
# infra/locals.tf. Keep them in step.
_tfvar_or() { local v; v=$(_tfvar "$1"); [[ -z "$v" || "$v" == "null" ]] && v="$2"; printf '%s' "$v"; }
_sdb_default_sizing=small
case "$(_tfvar "sizing_profile")" in
  minimum)          _sdb_default_sizing=minimal ;;
  production)       _sdb_default_sizing=medium ;;
  production-large) _sdb_default_sizing=large ;;
esac
_sdb_sizing=$(_tfvar_or "smithdb_sizing" "$_sdb_default_sizing")
_sdb_cache=$(_tfvar_or "smithdb_cache_storage" "$([[ "$_sdb_sizing" == "minimal" ]] && echo network-disk || echo local-ssd)")
case "$_sdb_sizing/$_sdb_cache" in
  small/local-ssd)     _sdb_pools="n2-standard-16 2 n2-standard-8" ;;
  medium/local-ssd)    _sdb_pools="n2-standard-32 4 n2-standard-8" ;;
  large/local-ssd)     _sdb_pools="n2-standard-64 8 n2-standard-16" ;;
  small/network-disk)  _sdb_pools="c3-standard-22 0 n2-standard-8" ;;
  medium/network-disk) _sdb_pools="c3-standard-44 0 n2-standard-8" ;;
  large/network-disk)  _sdb_pools="c3-standard-88 0 n2-standard-16" ;;
  *)                   _sdb_pools="" ;;  # minimal: no SmithDB node pools
esac

if [[ "$ENABLE_SMITHDB" == "true" && -z "$_sdb_pools" ]]; then
  printf "\n"
  info "SmithDB is enabled with smithdb_sizing = ${_sdb_sizing}: no SmithDB node pools, so no pool quota checks."
elif [[ "$ENABLE_SMITHDB" == "true" ]]; then
  read -r _def_is_type _def_ssd_count _def_cm_type <<< "$_sdb_pools"
  _is_type=$(_tfvar_or "smithdb_instance_store_machine_type" "$_def_is_type")
  _cm_type=$(_tfvar_or "smithdb_compute_machine_type" "$_def_cm_type")
  _is_max=$(_tfvar "smithdb_instance_store_max_nodes");      _is_max="${_is_max:-3}"
  _cm_max=$(_tfvar "smithdb_compute_max_nodes");             _cm_max="${_cm_max:-3}"
  _ssd_count=$(_tfvar_or "smithdb_instance_store_local_ssd_count" "$_def_ssd_count")

  # Counts entries in the smithdb_node_locations list; unset means the pools span
  # every zone the region has, which is 3 for all current regions.
  _zones=$(_tfvar "smithdb_node_locations")
  if [[ -n "$_zones" ]]; then
    _zones=$(awk -v s="$_zones" 'BEGIN{ n=gsub(/"[^"]*"/, "", s); print (n > 0) ? n : 3 }')
  else
    _zones=3
  fi

  printf "\n"
  info "SmithDB is enabled (${_sdb_sizing}, ${_sdb_cache}) — checking node pool quota at full autoscale (${_zones} zone(s))"

  # Tally the pools per machine family before checking anything. Both pools
  # default to N2, and a per-family quota is consumed by their sum, so checking
  # each pool on its own passes wherever either fits alone — 48 and 24 both clear
  # a 60 vCPU allowance that 72 does not. bash 3.2 has no associative arrays, so
  # the tally is a plain "FAMILY need detail" list folded together by awk.
  _fam_needs=""
  for _pool in "instance-store:$_is_type:$_is_max" "compute:$_cm_type:$_cm_max"; do
    _name="${_pool%%:*}"; _rest="${_pool#*:}"; _type="${_rest%%:*}"; _max="${_rest##*:}"
    _vcpu=$(_vcpu_of "$_type")
    if [[ "$_vcpu" == "0" ]]; then
      info "  Skipping $_name pool ($_type) — cannot infer vCPU count from the machine type"
      continue
    fi
    _fam_needs="${_fam_needs}$(_family_of "$_type") $(( _vcpu * _max * _zones )) ${_name}=${_max}x${_zones}z-${_type}
"
  done

  if [[ -n "$_fam_needs" ]]; then
    while read -r _fam _need _detail; do
      [[ -n "$_fam" ]] || continue
      _check_quota "${_fam}_CPUS" "$_need" "SmithDB pools at max ($_detail)"
    done <<< "$(awk '
      NF {
        if (!($1 in need)) { order[++n] = $1 }
        need[$1] += $2
        detail[$1] = (detail[$1] == "" ? $3 : detail[$1] " + " $3)
      }
      END { for (i = 1; i <= n; i++) { f = order[i]; print f, need[f], detail[f] } }
    ' <<< "$_fam_needs")"
  fi

  if [[ "$_ssd_count" != "0" ]]; then
    _ssd_need=$(( _ssd_count * 375 * _is_max * _zones ))
    _check_quota "LOCAL_SSD_TOTAL_GB" "$_ssd_need" "${_ssd_count} x 375GB per node on the instance-store pool"
  fi
else
  # Without this the run ends on "Preflight complete!" having silently skipped
  # every SmithDB check, which reads as approval for something never examined.
  # The aggregate CPUS check above says nothing about the per-family quota the
  # SmithDB pools actually draw on.
  printf "\n"
  info "SmithDB is disabled — skipped its quota checks (N2_CPUS, LOCAL_SSD_TOTAL_GB)."
  info "  Set enable_smithdb = true in terraform.tfvars and re-run to check them."
fi

# ── Cloud DNS zone check ──────────────────────────────────────────────────────
if [[ -n "$DOMAIN" ]]; then
  printf "\n"
  info "Checking for Cloud DNS zone matching: $DOMAIN"
  ZONE_APEX=$(echo "$DOMAIN" | sed -E 's/^[^.]*\.(.+)$/\1/')

  MATCHING_ZONE=$(gcloud dns managed-zones list --project "$PROJECT_ID" \
    --filter="dnsName:${ZONE_APEX}." --format="value(name)" 2>/dev/null | head -1 || echo "")

  if [[ -n "$MATCHING_ZONE" ]]; then
    success "Cloud DNS zone found: $MATCHING_ZONE (covers $ZONE_APEX)"
    NS_RECORDS=$(gcloud dns managed-zones describe "$MATCHING_ZONE" --project "$PROJECT_ID" \
      --format="value(nameServers[0])" 2>/dev/null | head -4 || true)
    [[ -n "$NS_RECORDS" ]] && info "Name servers: $NS_RECORDS"
  else
    warning "No Cloud DNS zone found for '$ZONE_APEX'"
    warning "  If using enable_dns_module = true with dns_create_zone = true, Terraform will create it."
    warning "  After apply, delegate the zone by pointing your registrar NS records to the output name_servers."
  fi
fi

# ── Read-only checks complete ─────────────────────────────────────────────────
printf "\n"
if [[ ${#DENIED[@]} -gt 0 ]]; then
  error "Preflight failed: ${#DENIED[@]} required IAM permission(s) missing. See the list above."
  exit 1
fi
if [[ "$IAM_CHECK_FAILED" == "true" ]]; then
  error "Preflight failed: the IAM permissions could not be checked. See the reason above."
  exit 1
fi
if [[ "$NAMES_TAKEN" -gt 0 ]]; then
  error "Preflight failed: the deployment name '$BASE_NAME' is already in use. See the list above."
  exit 1
fi
if [[ "$CREATE_TEST_RESOURCES" == "false" ]]; then
  info "Read-only checks passed. Run with --create-test-resources to also validate resource creation."
  success "Preflight complete!"
  exit 0
fi

# ── Resource creation test (optional) ────────────────────────────────────────
if [[ "$NON_INTERACTIVE" == "false" ]]; then
  printf "\n"
  warning "This will create and immediately delete a real GCS bucket to verify creation permissions."
  read -p "Continue? (y/n): " -n 1 -r; printf "\n"
  [[ ! $REPLY =~ ^[Yy]$ ]] && { info "Cancelled."; exit 0; }
fi

TEST_BUCKET="langsmith-preflight-test-$$"

cleanup_bucket() {
  [[ -n "${TEST_BUCKET:-}" ]] && \
    gsutil rb "gs://$TEST_BUCKET" 2>/dev/null || true
}
trap cleanup_bucket EXIT

info "Creating test GCS bucket: gs://$TEST_BUCKET ..."
if gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$TEST_BUCKET" 2>/dev/null; then
  success "GCS bucket created — storage.buckets.create confirmed"
  if gsutil rb "gs://$TEST_BUCKET" 2>/dev/null; then
    TEST_BUCKET=""
    success "GCS bucket deleted — cleanup OK"
  else
    warning "Could not delete the test bucket gs://$TEST_BUCKET. Check that it is gone, and delete it yourself if not."
  fi
else
  error "Failed to create GCS bucket — verify storage.buckets.create permission."
  exit 1
fi

printf "\n"
if [[ -n "$TEST_BUCKET" ]]; then
  success "Preflight complete, except for the test bucket above. You are ready to run 'terraform apply'."
else
  success "Preflight complete! All checks passed. You are ready to run 'terraform apply'."
fi
