#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-tfvars-templates.sh — Plans the module with each terraform.tfvars.<profile> file it ships.
# Uses mock providers in a temporary copy. No GCP project, credentials, or state.
#
# Usage: bash infra/scripts/test-tfvars-templates.sh
# Also available as: make test-tfvars-templates
set -uo pipefail

command -v terraform >/dev/null 2>&1 || { echo "ERROR: Terraform is required to plan the templates." >&2; exit 2; }

INFRA="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL  $1"; }

mkdir "$TMP/infra"
# The copy leaves out a developer's own settings, state, and backend.
cp "$INFRA"/{main,variables,outputs,locals,versions}.tf "$TMP/infra/"
cp -R "$INFRA/modules" "$TMP/infra/"
if ! (cd "$TMP/infra" && terraform init -backend=false -input=false -no-color) > "$TMP/init" 2>&1; then
  cat "$TMP/init" >&2
  exit 2
fi

# profile <name> <what the profile promises> <condition>
profile() {
  local name="$1" file="$INFRA/terraform.tfvars.$1" key unknown=""
  if ! terraform fmt - < "$file" >/dev/null 2>"$TMP/fmt"; then
    bad "$name can be read by Terraform ($(grep -m1 Error "$TMP/fmt"))"
    return
  fi
  # Terraform only warns about a setting it does not know, so a renamed variable would be ignored silently.
  for key in $(sed -nE 's/^([a-z0-9_]+)[[:space:]]*=.*/\1/p' "$file"); do
    grep -q "^variable \"$key\"" "$INFRA/variables.tf" || unknown="$unknown $key"
  done
  [[ -z "$unknown" ]] && ok "$name sets only variables of this module" || bad "$name sets only variables of this module (unknown:$unknown)"

  cp "$file" "$TMP/infra/terraform.tfvars"
  cat > "$TMP/infra/template.tftest.hcl" <<EOF
mock_provider "google" {}
mock_provider "google-beta" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "time" {}
mock_provider "null" {}
mock_provider "local" {}

# A mock provider returns no master_auth block, which the module's outputs index.
override_module {
  target = module.gke_cluster
  outputs = {
    cluster_name   = "template-test-gke"
    cluster_id     = "projects/template-test/locations/us-west2/clusters/template-test-gke"
    endpoint       = "10.0.0.1"
    ca_certificate = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
    location       = "us-west2"
  }
}

run "template" {
  command = plan
  variables {
    postgres_password = "fixture-not-a-real-secret-Aa1"
  }
  assert {
    condition     = $3
    error_message = "$2: a setting does not match"
  }
}
EOF
  if (cd "$TMP/infra" && terraform test -no-color) > "$TMP/test" 2>&1; then
    ok "$name plans, and $2"
  else
    bad "$name plans, and $2"
    grep -A8 '^Error' "$TMP/test" | sed 's/^/        /'
  fi
}

# nodes <vCPU>: the machine type has at least this many
nodes() { echo "tonumber(regex(\"[0-9]+\$\", var.gke_machine_type)) >= $1"; }

DISPOSABLE='var.langsmith_domain == "" && !var.gke_deletion_protection && !var.postgres_deletion_protection && !var.redis_prevent_destroy'
DELETES_DATA='var.storage_force_destroy && !var.smithdb_metastore_deletion_protection && var.smithdb_bucket_force_destroy'
PROTECTED='var.gke_deletion_protection && var.postgres_deletion_protection && var.redis_prevent_destroy && !var.storage_force_destroy && var.smithdb_metastore_deletion_protection && !var.smithdb_bucket_force_destroy'
HA='var.postgres_high_availability && var.redis_high_availability'

profile dev "it is dev-sized, unprotected, and serves on the gateway IP" "$DISPOSABLE && $DELETES_DATA && var.sizing_profile == \"dev\" && $(nodes 4)"
profile production "it is production-sized, protected, and highly available" "$PROTECTED && $HA && var.sizing_profile == \"production\" && $(nodes 8)"
profile minimum "it is minimum-sized, unprotected, and serves on the gateway IP" "$DISPOSABLE && var.sizing_profile == \"minimum\" && $(nodes 4)"
profile example "it is protected" "$PROTECTED"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
