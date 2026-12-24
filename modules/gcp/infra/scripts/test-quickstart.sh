#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-quickstart.sh — Checks the terraform.tfvars that the GCP QuickStart wizard writes, and the answers it refuses.
# Runs the real wizard in temporary directories with scripted answers and a fake gcloud. No GCP project, credentials, or state.
#
# Usage: bash infra/scripts/test-quickstart.sh
# Also available as: make test-quickstart
set -uo pipefail

command -v terraform >/dev/null 2>&1 || { echo "ERROR: Terraform is required to check the QuickStart output." >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
unset LANGSMITH_ADMIN_EMAIL
mkdir "$TMP/bin" "$TMP/infra"
printf '#!/bin/sh\n[ "$*" = "config get-value project" ] && echo active-project\n' > "$TMP/bin/gcloud"
chmod +x "$TMP/bin/gcloud"
OUT="$TMP/infra/terraform.tfvars"

ok()  { PASS=$((PASS + 1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL  $1"; }

# has <name> <key> <value as written>, or no value when the key must be absent.
has() {
  local got
  got="$(awk -v key="$2" '$1 == key { sub(/^[^=]*= */, ""); print }' "$OUT" 2>/dev/null)"
  [[ "$got" == "${3:-}" ]] && ok "$1" || bad "$1 ($2 is '$got', want '${3:-absent}')"
}
says() { grep -qF -- "$2" "$TMP/log" && ok "$1" || bad "$1 (not printed: $2)"; }

wizard() { PATH="$TMP/bin:$PATH" INFRA_DIR="$TMP/infra" bash "$SCRIPT_DIR/quickstart.sh" > "$TMP/log" 2>&1; }

# answer <name> <answers...> runs a new setup.
# Every run must use up exactly the answers given, so a new, missing, or repeated question fails here instead of shifting later answers onto the wrong setting.
answer() {
  local name="$1" rc=0 left key unknown=""
  shift
  rm -f "$OUT"
  printf '%s\n' "$@" END > "$TMP/answers"
  { wizard || rc=$?; left="$(cat)"; } < "$TMP/answers"
  if [[ "$rc" -ne 0 || "$left" != END ]]; then
    bad "$name (exit $rc, unused answers: ${left//$'\n'/, })"
    tail -5 "$TMP/log" | sed 's/^/        /'
    return
  fi
  # Terraform only warns about a setting it does not know, so a typo would be ignored silently.
  for key in $(sed -nE 's/^([a-z_]+)[[:space:]]*=.*/\1/p' "$OUT"); do
    grep -q "^variable \"$key\"" "$SCRIPT_DIR/../variables.tf" || unknown="$unknown $key"
  done
  if ! terraform fmt - < "$OUT" >/dev/null 2>"$TMP/fmt"; then
    bad "$name (Terraform cannot read the file: $(grep -m1 Error "$TMP/fmt"))"
  elif [[ -n "$unknown" ]]; then
    bad "$name (not Terraform variables:$unknown)"
  else
    ok "$name"
  fi
}

# settings <name> compares every setting in the file with the list on stdin, so a wrong, missing, or extra one fails.
settings() {
  local want got
  want="$(cat)"
  got="$(sed -nE 's/^([a-z_]+)[[:space:]]*=[[:space:]]*/\1 = /p' "$OUT")"
  if [[ "$got" == "$want" ]]; then
    ok "$1"
  else
    bad "$1 (< expected, > written)"
    diff <(echo "$want") <(echo "$got") | grep '^[<>]' | sed 's/^/        /'
  fi
}

# Answers for each part of the wizard. An empty string accepts the default.
DEV_ID=(1 "" "" "" "" "" "" "" admin@example.com)
PROD_ID=(2 my-project acme "" us-central1 "" data-team cc-1 admin@example.com)
NODES=("" "" "" "")
DEV_SERVICES=(1 "" "" "" 1)  # Cloud SQL and Memorystore, in-cluster ClickHouse
PROD_SERVICES=("" "" "" "" "" "" 1)

echo "1. Dev"
answer "dev setup completes" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n
settings "dev: gcloud's project, nothing protected from deletion, HTTP on the gateway IP" <<'EOF'
project_id = "active-project"
name_prefix = "myco"
environment = "dev"
region = "us-west2"
zone = "us-west2-a"
owner = "platform-team"
langsmith_admin_email = "admin@example.com"
gke_use_autopilot = false
gke_machine_type = "e2-standard-4"
gke_node_count = 2
gke_min_nodes = 2
gke_max_nodes = 5
gke_deletion_protection = false
postgres_source = "external"
redis_source = "external"
postgres_tier = "db-custom-2-8192"
postgres_disk_size = 50
postgres_high_availability = false
postgres_deletion_protection = false
redis_memory_size = 2
redis_high_availability = false
clickhouse_source = "in-cluster"
storage_ttl_short_days = 14
storage_ttl_long_days = 400
tls_certificate_source = "none"
langsmith_domain = ""
install_ingress = true
ingress_type = "envoy"
enable_gcp_iam_module = true
enable_secret_manager_module = false
enable_langsmith_deployment = true
enable_deployments = false
enable_agent_builder = false
enable_insights = false
enable_smithdb = false
smithdb_ingestion_enabled = false
smithdb_query_enabled = false
smithdb_metastore_deletion_protection = false
smithdb_bucket_force_destroy = true
labels = {}
EOF

answer "dev setup with everything in-cluster completes" "${DEV_ID[@]}" "${NODES[@]}" 2 1 3 "" n
has "in-cluster Postgres" postgres_source '"in-cluster"'
has "in-cluster Redis" redis_source '"in-cluster"'
has "no Cloud SQL settings" postgres_tier
has "no Memorystore settings" redis_memory_size

echo "2. Production"
answer "production setup completes" "${PROD_ID[@]}" n e2-standard-16 4 3 12 "" "" db-custom-8-32768 200 "" 10 2 ch.example.com \
  1 certs@example.com langsmith.example.org y y y n 30 365
settings "production: every answer is written, and data is protected from deletion" <<'EOF'
project_id = "my-project"
name_prefix = "acme"
environment = "prod"
region = "us-central1"
zone = "us-central1-a"
owner = "data-team"
langsmith_admin_email = "admin@example.com"
cost_center = "cc-1"
gke_use_autopilot = false
gke_machine_type = "e2-standard-16"
gke_node_count = 4
gke_min_nodes = 3
gke_max_nodes = 12
gke_deletion_protection = true
postgres_source = "external"
redis_source = "external"
postgres_tier = "db-custom-8-32768"
postgres_disk_size = 200
postgres_high_availability = true
postgres_deletion_protection = true
redis_memory_size = 10
redis_high_availability = true
clickhouse_source = "langsmith-managed"
clickhouse_host = "ch.example.com"
clickhouse_tls = true
storage_ttl_short_days = 30
storage_ttl_long_days = 365
tls_certificate_source = "letsencrypt"
letsencrypt_email = "certs@example.com"
langsmith_domain = "langsmith.example.org"
install_ingress = true
ingress_type = "envoy"
enable_gcp_iam_module = true
enable_secret_manager_module = false
enable_langsmith_deployment = true
enable_deployments = true
enable_agent_builder = true
enable_insights = true
enable_smithdb = false
smithdb_ingestion_enabled = false
smithdb_query_enabled = false
smithdb_metastore_deletion_protection = true
smithdb_bucket_force_destroy = false
labels = {}
EOF
says "the missing ClickHouse password is pointed out" "export TF_VAR_clickhouse_password"

answer "production setup on Autopilot with an existing certificate completes" "${PROD_ID[@]}" y "${PROD_SERVICES[@]}" 2 "" n n "" ""
settings "Autopilot: no node settings, SmithDB off, and the existing certificate on the gateway IP" <<'EOF'
project_id = "my-project"
name_prefix = "acme"
environment = "prod"
region = "us-central1"
zone = "us-central1-a"
owner = "data-team"
langsmith_admin_email = "admin@example.com"
cost_center = "cc-1"
gke_use_autopilot = true
gke_deletion_protection = true
postgres_source = "external"
redis_source = "external"
postgres_tier = "db-custom-4-16384"
postgres_disk_size = 100
postgres_high_availability = true
postgres_deletion_protection = true
redis_memory_size = 5
redis_high_availability = true
clickhouse_source = "in-cluster"
storage_ttl_short_days = 14
storage_ttl_long_days = 400
tls_certificate_source = "existing"
langsmith_domain = ""
install_ingress = true
ingress_type = "envoy"
enable_gcp_iam_module = true
enable_secret_manager_module = false
enable_langsmith_deployment = true
enable_deployments = false
enable_agent_builder = false
enable_insights = false
enable_smithdb = false
smithdb_ingestion_enabled = false
smithdb_query_enabled = false
smithdb_metastore_deletion_protection = true
smithdb_bucket_force_destroy = false
labels = {}
EOF
says "the certificate files are pointed out" "Set tls_certificate_crt and tls_certificate_key"
answer "an existing certificate with a domain completes" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 2 ls.example.org n
has "existing certificate" tls_certificate_source '"existing"'
has "its domain" langsmith_domain '"ls.example.org"'
answer "declining Cloud SQL high availability completes" "${PROD_ID[@]}" y "" "" "" "" n "" 1 3 "" n n "" ""
has "no database high availability" postgres_high_availability false

echo "3. SmithDB"
smithdb() { local name="$1"; shift; answer "$name" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" y "$@"; }
smithdb "SmithDB minimal completes" 1
has "minimal size" smithdb_sizing '"minimal"'
has "minimal leaves the cache to Terraform" smithdb_cache_storage null
smithdb "SmithDB small with Local SSD completes" 2 1
has "small size" smithdb_sizing '"small"'
has "Local SSD cache" smithdb_cache_storage '"local-ssd"'
has "new traces are written to SmithDB" smithdb_ingestion_enabled true
has "reads stay on ClickHouse" smithdb_query_enabled false
smithdb "SmithDB medium with network disks completes" 3 2
has "medium size" smithdb_sizing '"medium"'
has "network disk cache" smithdb_cache_storage '"network-disk"'
smithdb "SmithDB large completes" 4 1
has "large size" smithdb_sizing '"large"'

echo "4. Answers Terraform or GCP would reject are asked again"
answer "invalid identity answers are asked again" 1 Bad_Project "" Acme twelve-chars eleven-char production dev us-west us-west2 us-east1-b "" \
  "Data Team" name@example.com -team data_team "R&D 42" cc-1 admin admin@example admin@example.com "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n
has "the valid project is written" project_id '"active-project"'
has "the valid prefix is written" name_prefix '"eleven-char"'
has "the valid environment is written" environment '"dev"'
has "the valid region is written" region '"us-west2"'
has "the zone is in the region" zone '"us-west2-a"'
has "the valid owner is written" owner '"data_team"'
has "the valid cost center is written" cost_center '"cc-1"'
has "the valid email is written" langsmith_admin_email '"admin@example.com"'
says "the rule for labels is explained" "write name@example.com as name_example_com"

answer "a region with two digits is accepted" 1 "" "" "" europe-west12 "" "" "" admin@example.com "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n
has "its zone" zone '"europe-west12-a"'

# The machine type has no rule of its own, so only the check for plain values can refuse these.
answer "characters that break terraform.tfvars are asked again" "${DEV_ID[@]}" 'a"b' 'a`b' 'a$b' 'a!b' 'a\b' '%{ if' e2-standard-8 "" "" "" "${DEV_SERVICES[@]}" 3 "" n
has "the plain machine type is written" gke_machine_type '"e2-standard-8"'

answer "numbers above the limit are asked again" "${DEV_ID[@]}" "" x 101 100 1001 1000 1001 1000 1 "" 65537 65536 301 300 1 3 "" n
has "node count limit" gke_node_count 100
has "node minimum limit" gke_min_nodes 1000
has "node maximum limit" gke_max_nodes 1000
has "database disk limit" postgres_disk_size 65536
has "Redis memory limit" redis_memory_size 300
answer "numbers below the limit are asked again" "${DEV_ID[@]}" "" 0 1 0 08 7 "" 1 "" 9 10 0 1 1 3 "" n
has "node count" gke_node_count 1
has "a leading zero is dropped" gke_min_nodes 8
has "the offered maximum is not below the minimum" gke_max_nodes 8
has "database disk" postgres_disk_size 10
has "Redis memory" redis_memory_size 1
answer "trace retention out of range is asked again" "${PROD_ID[@]}" y "${PROD_SERVICES[@]}" 2 "" n n 0 1 3651 3650
has "short trace retention" storage_ttl_short_days 1
has "long trace retention" storage_ttl_long_days 3650

answer "an invalid choice is asked again" 9 x "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 0 4 3 "" n
answer "Let's Encrypt needs an email and a domain" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 1 "" nobody a@example.com "" localhost https://ls.example.org 203.0.113.10 ls.example.org n
has "Let's Encrypt email" letsencrypt_email '"a@example.com"'
has "Let's Encrypt domain" langsmith_domain '"ls.example.org"'
answer "the gateway IP is not accepted as a domain" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 203.0.113.10 "" n
has "blank serves on the gateway IP" langsmith_domain '""'
answer "managed ClickHouse needs a host name" "${DEV_ID[@]}" "${NODES[@]}" 1 "" "" "" 2 "" https://ch.example.com:8443/ ch.example.com 3 "" n
has "ClickHouse host" clickhouse_host '"ch.example.com"'

export LANGSMITH_ADMIN_EMAIL=nobody
answer "a run with an invalid LANGSMITH_ADMIN_EMAIL completes" "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n
grep -q nobody "$TMP/log" && bad "the invalid address is not offered" || ok "the invalid address is not offered"
export LANGSMITH_ADMIN_EMAIL=ops@example.com
answer "a valid LANGSMITH_ADMIN_EMAIL is offered" 1 "" "" "" "" "" "" "" "" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n
has "the offered email is written" langsmith_admin_email '"ops@example.com"'
unset LANGSMITH_ADMIN_EMAIL

echo "5. An existing terraform.tfvars"
echo 'name_prefix = "keep"' > "$OUT"
printf '\n' | wizard && ok "declining to overwrite exits cleanly" || bad "declining to overwrite exits cleanly"
has "the existing file is untouched" name_prefix '"keep"'
printf '%s\n' y "${DEV_ID[@]}" | wizard && bad "an unfinished run fails" || ok "an unfinished run fails"
has "an unfinished run leaves the existing file" name_prefix '"keep"'
printf '%s\n' y "${DEV_ID[@]}" "${NODES[@]}" "${DEV_SERVICES[@]}" 3 "" n | wizard && ok "agreeing overwrites it" || bad "agreeing overwrites it"
has "the new answers are written" name_prefix '"myco"'

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
