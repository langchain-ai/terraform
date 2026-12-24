#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# quickstart.sh — Interactive setup wizard for LangSmith on GCP
#
# Generates infra/terraform.tfvars from a guided questionnaire.
# Run from the gcp/ directory:
#
#   ./infra/scripts/quickstart.sh
#
# Also available as: make quickstart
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/_common.sh"
OUTPUT="$INFRA_DIR/terraform.tfvars"

# ── Colors (extend _common.sh with raw vars for printf in heredocs) ───────────
BOLD='\033[1m'
CYAN='\033[0;36m'
DIM='\033[0;90m'
RESET='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────

_ask() {
  local prompt="$1" default="${2:-}"
  while true; do
    if [[ -n "$default" ]]; then
      printf "  %s ${DIM}[%s]${RESET}: " "$prompt" "$default"
    else
      printf "  %s: " "$prompt"
    fi
    read -r _REPLY
    _REPLY="${_REPLY:-$default}"
    # Answers are written into quoted strings in terraform.tfvars, where a quote ends the string and %{ starts a template.
    if [[ "$_REPLY" =~ [\`\"\$\!\\] || "$_REPLY" == *"%{"* ]]; then
      _red "  ERROR: enter a plain value without quotes, \`, \$, !, %{, or \\. Try again."
      echo ""
      continue
    fi
    break
  done
}

_ask_yn() {
  local prompt="$1" default="${2:-y}"
  local hint="Y/n"
  [[ "$default" == "n" ]] && hint="y/N"
  printf "  %s ${DIM}[%s]${RESET}: " "$prompt" "$hint"
  read -r _REPLY
  _REPLY="${_REPLY:-$default}"
  [[ "$_REPLY" =~ ^[Yy] ]]
}

_ask_choice() {
  local prompt="$1"
  shift
  local options=("$@")
  echo ""
  printf "  ${BOLD}%s${RESET}\n" "$prompt"
  local i=1
  for opt in "${options[@]}"; do
    printf "    %d) %s\n" "$i" "$opt"
    ((i++))
  done
  while true; do
    printf "  Choice: "
    read -r _CHOICE
    [[ "$_CHOICE" =~ ^[1-9]$ ]] && (( _CHOICE <= ${#options[@]} )) && break
    _red "  ERROR: enter a number from 1 to ${#options[@]}. Try again."
    echo ""
  done
}

# The checks below ask again for an answer that terraform plan, GCP, or the gateway would refuse.

# _ask_valid <prompt> <default> <regex> <what a valid answer is>
_ask_valid() {
  while true; do
    _ask "$1" "$2"
    [[ "$_REPLY" =~ $3 ]] && break
    _red "  ERROR: $4. Try again."
    echo ""
  done
}

# _ask_int <prompt> <default> <min> <max>
_ask_int() {
  while true; do
    _ask "$1" "$2"
    if [[ "$_REPLY" =~ ^[0-9]{1,6}$ ]]; then
      _REPLY=$((10#$_REPLY))
      (( _REPLY >= $3 && _REPLY <= $4 )) && break
    fi
    _red "  ERROR: must be a whole number from $3 to $4. Try again."
    echo ""
  done
}

EMAIL_PATTERN='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
# The last part starts with a letter, so an IP address is not a domain: a Gateway listener hostname cannot be an IP.
DOMAIN_PATTERN='^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?$'
# Labels go on GCP resources and Kubernetes objects, so a value follows both sets of rules.
LABEL_PATTERN='^([a-z0-9]([a-z0-9_-]{0,61}[a-z0-9])?)?$'
LABEL_RULES="must be up to 63 lowercase letters, digits, '_' or '-', starting and ending with a letter or digit (write name@example.com as name_example_com)"

_section() {
  echo ""
  printf "${BOLD}── %s ──${RESET}\n" "$1"
}

# ── Guard ─────────────────────────────────────────────────────────────────────

if [[ -f "$OUTPUT" ]]; then
  echo ""
  _yellow "WARNING"; printf ": %s already exists.\n" "$OUTPUT"
  if ! _ask_yn "Overwrite it?" "n"; then
    echo "Aborted."
    exit 0
  fi
fi

# ── Banner ────────────────────────────────────────────────────────────────────

echo ""
printf "${BOLD}  LangSmith on GCP — Quickstart Setup${RESET}\n"
printf "${DIM}  Generates terraform.tfvars for your deployment.${RESET}\n"

# ═══════════════════════════════════════════════════════════════════════════
# 1. Profile
# ═══════════════════════════════════════════════════════════════════════════

_section "1. Deployment Profile"

_ask_choice "What kind of deployment is this?" \
  "Dev / POC  — minimal resources, in-cluster services OK" \
  "Production — HA resources, external managed services"

PROFILE="dev"
[[ "$_CHOICE" == "2" ]] && PROFILE="prod"

echo ""
printf "  Profile: $(_green "$PROFILE")\n"

# ═══════════════════════════════════════════════════════════════════════════
# 2. GCP Identity
# ═══════════════════════════════════════════════════════════════════════════

_section "2. GCP Project & Naming"

# Try to auto-detect project from gcloud
_default_project=$(gcloud config get-value project 2>/dev/null) || _default_project=""

_ask_valid "GCP project ID" "${_default_project}" '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' \
  "must be 6-30 lowercase letters, numbers, or hyphens, starting with a letter"
PROJECT_ID="$_REPLY"

_ask_valid "Company/team prefix (max 11 chars, lowercase)" "myco" '^[a-z][a-z0-9-]{0,10}$' \
  "must be 1-11 lowercase letters, numbers, or hyphens, starting with a letter"
NAME_PREFIX="$_REPLY"

_ask_valid "Environment (dev, staging, prod, test, uat)" "$PROFILE" '^(dev|staging|prod|test|uat)$' \
  "must be one of: dev, staging, prod, test, uat"
ENVIRONMENT="$_REPLY"

_ask_valid "GCP region" "us-west2" '^[a-z]+-[a-z]+[0-9]+$' "must be a region such as us-west2"
REGION="$_REPLY"

# Zone: default to first zone in the region
_default_zone="${REGION}-a"
_ask_valid "GCP zone (for zonal resources)" "$_default_zone" "^${REGION}-[a-z]\$" "must be a zone in ${REGION}"
ZONE="$_REPLY"

_ask_valid "Owner (team or person, for labels)" "platform-team" "$LABEL_PATTERN" "$LABEL_RULES"
OWNER="$_REPLY"

_ask_valid "Cost center (for billing, leave blank to skip)" "" "$LABEL_PATTERN" "$LABEL_RULES"
COST_CENTER="$_REPLY"

_default_email="${LANGSMITH_ADMIN_EMAIL:-}"
[[ "$_default_email" =~ $EMAIL_PATTERN ]] || _default_email=""
_ask_valid "Initial org admin email" "$_default_email" "$EMAIL_PATTERN" "must be an email address"
ADMIN_EMAIL="$_REPLY"

echo ""
printf "  Resources will be named: $(_cyan "${NAME_PREFIX}-${ENVIRONMENT}")-{resource}\n"

# ═══════════════════════════════════════════════════════════════════════════
# 3. GKE Cluster
# ═══════════════════════════════════════════════════════════════════════════

_section "3. GKE Cluster"

USE_AUTOPILOT="false"
if [[ "$PROFILE" == "dev" ]]; then
  printf "  $(_dim "Dev profile: using Standard mode GKE.")\n"
else
  if _ask_yn "Use GKE Autopilot mode?" "n"; then
    USE_AUTOPILOT="true"
    printf "  $(_dim "Autopilot: node management is fully managed by GKE.")\n"
  fi
fi

# Node sizing (only relevant for Standard mode)
if [[ "$USE_AUTOPILOT" == "false" ]]; then
  if [[ "$PROFILE" == "prod" ]]; then
    MACHINE_TYPE="e2-standard-8"
    NODE_MIN=3
    NODE_MAX=10
    NODE_COUNT=3
  else
    MACHINE_TYPE="e2-standard-4"
    NODE_MIN=2
    NODE_MAX=5
    NODE_COUNT=2
  fi

  echo ""
  _ask "Machine type" "$MACHINE_TYPE"
  MACHINE_TYPE="$_REPLY"
  _ask_int "Initial node count" "$NODE_COUNT" 1 100
  NODE_COUNT="$_REPLY"
  _ask_int "Min nodes (autoscaling)" "$NODE_MIN" 1 1000
  NODE_MIN="$_REPLY"
  (( NODE_MAX >= NODE_MIN )) || NODE_MAX="$NODE_MIN"
  _ask_int "Max nodes (autoscaling)" "$NODE_MAX" "$NODE_MIN" 1000
  NODE_MAX="$_REPLY"
fi

# ═══════════════════════════════════════════════════════════════════════════
# 4. Backend Services
# ═══════════════════════════════════════════════════════════════════════════

_section "4. Backend Services"

if [[ "$PROFILE" == "prod" ]]; then
  echo ""
  printf "  $(_dim "Production: external Cloud SQL and Memorystore recommended.")\n"
  PG_SOURCE="external"
  REDIS_SOURCE="external"

  if ! _ask_yn "Use external PostgreSQL (Cloud SQL)?" "y"; then
    PG_SOURCE="in-cluster"
  fi
  if ! _ask_yn "Use external Redis (Memorystore)?" "y"; then
    REDIS_SOURCE="in-cluster"
  fi
else
  _ask_choice "Backend services:" \
    "All external — Cloud SQL + Memorystore (recommended even for dev)" \
    "All in-cluster — everything runs as pods (simplest, least durable)"

  if [[ "$_CHOICE" == "1" ]]; then
    PG_SOURCE="external"
    REDIS_SOURCE="external"
  else
    PG_SOURCE="in-cluster"
    REDIS_SOURCE="in-cluster"
  fi
fi

# Postgres sizing
PG_TIER="db-custom-2-8192"
PG_DISK=50
PG_HA="false"
PG_DELETION_PROTECTION="false"

if [[ "$PG_SOURCE" == "external" ]]; then
  if [[ "$PROFILE" == "prod" ]]; then
    PG_TIER="db-custom-4-16384"
    PG_DISK=100
    PG_HA="true"
    PG_DELETION_PROTECTION="true"
  fi
  echo ""
  _ask "Cloud SQL tier (vCPU-RAM in MB)" "$PG_TIER"
  PG_TIER="$_REPLY"
  _ask_int "Cloud SQL disk size (GB)" "$PG_DISK" 10 65536
  PG_DISK="$_REPLY"
  if [[ "$PROFILE" == "prod" ]]; then
    _ask_yn "Enable Cloud SQL HA (REGIONAL)?" "y" && PG_HA="true" || PG_HA="false"
    PG_DELETION_PROTECTION="true"
  fi
fi

# Redis sizing
REDIS_MEMORY=5
if [[ "$REDIS_SOURCE" == "external" ]]; then
  [[ "$PROFILE" != "prod" ]] && REDIS_MEMORY=2
  _ask_int "Memorystore memory size (GB)" "$REDIS_MEMORY" 1 300
  REDIS_MEMORY="$_REPLY"
fi

# ClickHouse
echo ""
_ask_choice "ClickHouse:" \
  "In-cluster — single pod, dev/POC only" \
  "LangSmith-managed — production-grade, managed by LangChain"

CH_SOURCE="in-cluster"
CH_HOST=""
[[ "$_CHOICE" == "2" ]] && CH_SOURCE="langsmith-managed"

if [[ "$PROFILE" == "prod" && "$CH_SOURCE" == "in-cluster" ]]; then
  echo ""
  _yellow "NOTE"; printf ": In-cluster ClickHouse is not recommended for production.\n"
  printf "  See: https://docs.langchain.com/langsmith/langsmith-managed-clickhouse\n"
fi

if [[ "$CH_SOURCE" != "in-cluster" ]]; then
  echo ""
  _ask_valid "ClickHouse host" "" '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' "must be a host name, without https:// or a port"
  CH_HOST="$_REPLY"
  # Not prompted for: a password belongs in the environment, not in tfvars.
  # infra/main.tf requires it whenever clickhouse_source != "in-cluster", so
  # apply hard-fails without it. Keep this loud.
  echo ""
  _yellow "REQUIRED"; printf ": export TF_VAR_clickhouse_password before running apply.\n"
  printf "  clickhouse_source=%s has no default password.\n" "$CH_SOURCE"
fi

# ═══════════════════════════════════════════════════════════════════════════
# 5. TLS / HTTPS
# ═══════════════════════════════════════════════════════════════════════════

_section "5. TLS / HTTPS"

TLS_SOURCE="none"
LE_EMAIL=""
DOMAIN=""

_ask_choice "TLS certificate:" \
  "Let's Encrypt — auto-provisioned via cert-manager (recommended)" \
  "Existing certificate — provide your own TLS cert and key" \
  "None — HTTP only (deploy first, add TLS after DNS is pointed)"

case "$_CHOICE" in
  1)
    TLS_SOURCE="letsencrypt"
    echo ""
    _ask_valid "Email for Let's Encrypt registration" "" "$EMAIL_PATTERN" "must be an email address"
    LE_EMAIL="$_REPLY"
    ;;
  2)
    TLS_SOURCE="existing"
    echo ""
    printf "  ${DIM}Set tls_certificate_crt and tls_certificate_key in terraform.tfvars.${RESET}\n"
    printf "  ${DIM}You can use file() references or inline PEM strings.${RESET}\n"
    ;;
  3)
    TLS_SOURCE="none"
    if [[ "$PROFILE" == "prod" ]]; then
      echo ""
      _yellow "NOTE"; printf ": Consider using TLS for production (staged-deploy walkthrough in tfvars.example).\n"
    fi
    ;;
esac

echo ""
if [[ "$TLS_SOURCE" == "letsencrypt" ]]; then
  _ask_valid "LangSmith domain" "" "$DOMAIN_PATTERN" "Let's Encrypt needs a domain name, such as langsmith.example.com"
else
  _blank="blank = use the gateway IP"
  [[ "$TLS_SOURCE" == "existing" ]] && _blank="$_blank, which your certificate must cover"
  _ask_valid "LangSmith domain ($_blank)" "" "^\$|$DOMAIN_PATTERN" \
    "must be a domain name, such as langsmith.example.com, or blank"
fi
DOMAIN="$_REPLY"

INSTALL_INGRESS="true"

# ═══════════════════════════════════════════════════════════════════════════
# 6. Product Features
# ═══════════════════════════════════════════════════════════════════════════

_section "6. Product Features (LangGraph Platform)"

ENABLE_DEPLOYMENTS="false"
ENABLE_AGENT_BUILDER="false"
ENABLE_INSIGHTS="false"
ENABLE_SMITHDB="false"
SMITHDB_SIZING_LINES=""

# SmithDB teardown posture follows the same split as the LangSmith metastore:
# production protects the data, a dev stack stays disposable so the test cycle
# does not need manual gcloud steps between runs.
if [[ "$PROFILE" == "prod" ]]; then
  SMITHDB_DELETION_PROTECTION="true"
  SMITHDB_BUCKET_FORCE_DESTROY="false"
else
  SMITHDB_DELETION_PROTECTION="false"
  SMITHDB_BUCKET_FORCE_DESTROY="true"
fi

if [[ "$PROFILE" == "prod" ]]; then
  echo ""
  printf "  ${DIM}Each feature requires the matching license entitlement.${RESET}\n"
  _ask_yn "Enable Deployments? (deploy agents from LangSmith UI)" "n" \
    && ENABLE_DEPLOYMENTS="true" || true
  if [[ "$ENABLE_DEPLOYMENTS" == "true" ]]; then
    _ask_yn "Enable Agent Builder? (requires Deployments)" "n" \
      && ENABLE_AGENT_BUILDER="true" || true
  fi
  _ask_yn "Enable Insights? (ClickHouse-backed analytics)" "n" \
    && ENABLE_INSIGHTS="true" || true
else
  printf "  $(_dim "Dev profile: all features disabled. Edit terraform.tfvars to enable.")\n"
fi

# SmithDB needs its own node pools (or the general pool for minimal), which
# Autopilot cannot provide, so only offer it on Standard clusters.
if [[ "$USE_AUTOPILOT" == "false" ]]; then
  echo ""
  _ask_yn "Enable SmithDB? (columnar trace store, adds SmithDB node pools)" "n" \
    && ENABLE_SMITHDB="true" || true
  if [[ "$ENABLE_SMITHDB" == "true" ]]; then
    _ask_choice "SmithDB size (see SMITHDB.md#sizing)" \
      "minimal — development only, no SmithDB node pools" \
      "small   — 10 ingest / 10 query QPS" \
      "medium  — 100 ingest / 40 query QPS" \
      "large   — 1000 ingest / 100 query QPS, about 350 vCPU"
    _smithdb_sizing=$(echo "minimal small medium large" | cut -d' ' -f"$_CHOICE")
    # minimal writes null: null gives network-disk for minimal, and a later
    # size change gets local-ssd.
    _smithdb_cache="network-disk"
    _smithdb_cache_value="null"
    if [[ "$_smithdb_sizing" != "minimal" ]]; then
      _ask_choice "SmithDB cache storage" \
        "local-ssd    — node Local SSD (recommended)" "network-disk — Hyperdisk Balanced on C3 nodes"
      [[ "$_CHOICE" == "1" ]] && _smithdb_cache="local-ssd"
      _smithdb_cache_value="\"${_smithdb_cache}\""
    fi
    SMITHDB_SIZING_LINES="
smithdb_sizing            = \"${_smithdb_sizing}\"
smithdb_cache_storage     = ${_smithdb_cache_value}"
    printf "  $(_dim "SmithDB starts in dual write: LangSmith writes to SmithDB and ClickHouse, reads stay on ClickHouse.")\n"
  fi
fi

# ═══════════════════════════════════════════════════════════════════════════
# 7. Storage
# ═══════════════════════════════════════════════════════════════════════════

_section "7. Storage (GCS)"

TTL_SHORT=14
TTL_LONG=400

if [[ "$PROFILE" == "prod" ]]; then
  _ask_int "Short-lived trace TTL (days, ttl_s/ prefix)" "14" 1 3650
  TTL_SHORT="$_REPLY"
  _ask_int "Long-lived trace TTL (days, ttl_l/ prefix)" "400" 1 3650
  TTL_LONG="$_REPLY"
else
  printf "  $(_dim "Using defaults: short=14d, long=400d. Edit terraform.tfvars to change.")\n"
fi

# ═══════════════════════════════════════════════════════════════════════════
# Generate terraform.tfvars
# ═══════════════════════════════════════════════════════════════════════════

_section "Generating terraform.tfvars"

cat > "$OUTPUT" << TFVARS
# Generated by quickstart.sh on $(date -u +"%Y-%m-%d %H:%M UTC")
# Profile: ${PROFILE}

#------------------------------------------------------------------------------
# Identity & GCP Project
#------------------------------------------------------------------------------
project_id  = "${PROJECT_ID}"
name_prefix = "${NAME_PREFIX}"
environment = "${ENVIRONMENT}"
region      = "${REGION}"
zone        = "${ZONE}"
owner       = "${OWNER}"
langsmith_admin_email = "${ADMIN_EMAIL}"
TFVARS

if [[ -n "$COST_CENTER" ]]; then
  echo "cost_center = \"${COST_CENTER}\"" >> "$OUTPUT"
fi

cat >> "$OUTPUT" << TFVARS

#------------------------------------------------------------------------------
# GKE Cluster
#------------------------------------------------------------------------------
gke_use_autopilot       = ${USE_AUTOPILOT}
TFVARS

if [[ "$USE_AUTOPILOT" == "false" ]]; then
  cat >> "$OUTPUT" << TFVARS
gke_machine_type        = "${MACHINE_TYPE}"
gke_node_count          = ${NODE_COUNT}
gke_min_nodes           = ${NODE_MIN}
gke_max_nodes           = ${NODE_MAX}
TFVARS
fi

cat >> "$OUTPUT" << TFVARS
gke_deletion_protection = $( [[ "$PROFILE" == "prod" ]] && echo "true" || echo "false" )

#------------------------------------------------------------------------------
# Backend Services
#------------------------------------------------------------------------------
postgres_source = "${PG_SOURCE}"
redis_source    = "${REDIS_SOURCE}"
TFVARS

if [[ "$PG_SOURCE" == "external" ]]; then
  cat >> "$OUTPUT" << TFVARS

# PostgreSQL (Cloud SQL)
postgres_tier                = "${PG_TIER}"
postgres_disk_size           = ${PG_DISK}
postgres_high_availability   = ${PG_HA}
postgres_deletion_protection = ${PG_DELETION_PROTECTION}
# postgres_password = ""  # Set via: export TF_VAR_postgres_password=... OR source infra/scripts/setup-env.sh
TFVARS
fi

if [[ "$REDIS_SOURCE" == "external" ]]; then
  cat >> "$OUTPUT" << TFVARS

# Redis (Memorystore)
redis_memory_size       = ${REDIS_MEMORY}
redis_high_availability = $( [[ "$PROFILE" == "prod" ]] && echo "true" || echo "false" )
TFVARS
fi

cat >> "$OUTPUT" << TFVARS

# ClickHouse
clickhouse_source = "${CH_SOURCE}"
TFVARS

if [[ -n "$CH_HOST" ]]; then
  cat >> "$OUTPUT" << TFVARS
clickhouse_host = "${CH_HOST}"
clickhouse_tls  = true
# clickhouse_password = ""  # Set via: export TF_VAR_clickhouse_password=...
TFVARS
fi

cat >> "$OUTPUT" << TFVARS

#------------------------------------------------------------------------------
# Storage (GCS)
#------------------------------------------------------------------------------
storage_ttl_short_days = ${TTL_SHORT}
storage_ttl_long_days  = ${TTL_LONG}

#------------------------------------------------------------------------------
# TLS / HTTPS
#------------------------------------------------------------------------------
tls_certificate_source = "${TLS_SOURCE}"
TFVARS

[[ -n "$LE_EMAIL" ]] && echo "letsencrypt_email      = \"${LE_EMAIL}\"" >> "$OUTPUT"
# Always written: without it, Terraform uses langsmith.example.com and the gateway answers to that name only.
echo "langsmith_domain       = \"${DOMAIN}\"" >> "$OUTPUT"

cat >> "$OUTPUT" << TFVARS

#------------------------------------------------------------------------------
# Ingress
#------------------------------------------------------------------------------
install_ingress = ${INSTALL_INGRESS}
ingress_type    = "envoy"

#------------------------------------------------------------------------------
# GCP Modules
#------------------------------------------------------------------------------
enable_gcp_iam_module        = true
enable_secret_manager_module = false
enable_langsmith_deployment  = true

#------------------------------------------------------------------------------
# Product Features
# Set to true to enable addons. Each requires the matching license entitlement.
# Run setup-env.sh to auto-generate and store the required encryption keys.
#------------------------------------------------------------------------------
enable_deployments   = ${ENABLE_DEPLOYMENTS}
enable_agent_builder = ${ENABLE_AGENT_BUILDER}
enable_insights      = ${ENABLE_INSIGHTS}

#------------------------------------------------------------------------------
# SmithDB
# The gates below are a staged rollout, and a new install starts with
# ingestion (dual write). For cutover, set smithdb_query_enabled = true.
# ClickHouse stays enabled throughout.
#------------------------------------------------------------------------------
enable_smithdb            = ${ENABLE_SMITHDB}
smithdb_ingestion_enabled = ${ENABLE_SMITHDB}
smithdb_query_enabled     = false${SMITHDB_SIZING_LINES}

# Teardown controls for the metastore and object store. Production keeps both
# protected; a dev stack stays destroyable and rebuildable without manual steps.
smithdb_metastore_deletion_protection = ${SMITHDB_DELETION_PROTECTION}
smithdb_bucket_force_destroy          = ${SMITHDB_BUCKET_FORCE_DESTROY}

#------------------------------------------------------------------------------
# Labels
#------------------------------------------------------------------------------
labels = {}
TFVARS

# ═══════════════════════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════════════════════

echo ""
printf "  $(_green "✔")  Written to: $(_bold "$OUTPUT")\n"
echo ""
printf "${BOLD}── Summary ──${RESET}\n"
echo ""
printf "  %-22s %s\n" "Profile:"    "$PROFILE"
printf "  %-22s %s\n" "Project:"    "$PROJECT_ID"
printf "  %-22s %s\n" "Name:"       "${NAME_PREFIX}-${ENVIRONMENT}"
printf "  %-22s %s\n" "Region:"     "${REGION} / ${ZONE}"
printf "  %-22s %s\n" "Admin email:" "$ADMIN_EMAIL"
printf "  %-22s %s\n" "GKE:"        "$( [[ "$USE_AUTOPILOT" == "true" ]] && echo "Autopilot" || echo "Standard (${MACHINE_TYPE})" )"
printf "  %-22s %s\n" "PostgreSQL:" "$PG_SOURCE"
printf "  %-22s %s\n" "Redis:"      "$REDIS_SOURCE"
printf "  %-22s %s\n" "ClickHouse:" "$CH_SOURCE"
printf "  %-22s %s\n" "TLS:"        "$TLS_SOURCE"
printf "  %-22s %s\n" "Domain:"     "${DOMAIN:-none (gateway IP)}"
printf "  %-22s %s\n" "Features:"   "deployments=${ENABLE_DEPLOYMENTS}  agent_builder=${ENABLE_AGENT_BUILDER}  insights=${ENABLE_INSIGHTS}"
printf "  %-22s %s\n" "SmithDB:"    "$ENABLE_SMITHDB${_smithdb_sizing:+ (${_smithdb_sizing}, ${_smithdb_cache}, dual write)}"

echo ""
printf "${BOLD}── Next Steps ──${RESET}\n"
echo ""
printf "  1. Review the generated file:\n"
printf "     ${CYAN}cat infra/terraform.tfvars${RESET}\n"
echo ""
printf "  2. Enable Secret Manager, then set up passwords and keys:\n"
printf "     ${CYAN}gcloud services enable secretmanager.googleapis.com --project %s${RESET}\n" "$PROJECT_ID"
printf "     ${CYAN}source infra/scripts/setup-env.sh${RESET}\n"
echo ""
printf "  3. Deploy infrastructure:\n"
printf "     ${CYAN}make init && make plan${RESET}\n"
printf "     ${CYAN}make apply${RESET}\n"
echo ""
printf "  4. Deploy LangSmith:\n"
printf "     ${CYAN}make init-values && make deploy${RESET}\n"
echo ""
