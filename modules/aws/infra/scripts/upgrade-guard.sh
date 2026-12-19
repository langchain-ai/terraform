#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# upgrade-guard.sh refuses an apply that would break a running install.
# make apply and make quickdeploy run it before terraform apply.
# It refuses:
#
# - any apply while the state still holds the NGINX ingress controller.
#   0.18 removed enable_nginx_ingress, so the apply would delete the controller, its TargetGroupBinding and its ALB rule, and leave the ALB with nothing behind it.
#   The variable's validation catches a terraform.tfvars that still sets it; this catches one that no longer does.
# - any apply while the state still holds the Karpenter SmithDB pools.
#   In 0.17, enable_smithdb = true runs SmithDB on Karpenter, and 0.18 has no Karpenter, so the apply would delete the pools and the controller under the running SmithDB pods.
# - the first 0.18 apply of a 0.17 install whose terraform.tfvars leaves the SmithDB settings to their defaults.
#   In 0.17 an unset enable_smithdb, smithdb_ingestion_enabled or smithdb_query_enabled meant off; in 0.18 each defaults to true.
#   Left unset, the first apply would switch the install to querying a SmithDB that holds none of its ClickHouse history.
#   A 0.17 state is one without the smithdb_query_enabled output that 0.18 added.
# - the first 0.18 apply of a 0.17 install whose terraform.tfvars leaves postgres_engine_version to its default.
#   0.17 defaulted it to 16 and 0.18 to 18, and the module does not allow a major version upgrade, so RDS rejects the change and the apply fails partway, as does every apply after it.
# - any apply while the deployed ALB is still internal.
#   0.19 removed that scheme, so the apply would replace it with an internet-facing ALB.
#
# A new install (no state) passes. A failed read of the state refuses, because
# it cannot show the apply is safe.
#
# Usage: infra/scripts/upgrade-guard.sh
# Exit 0 safe to apply, 1 refused.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

_SMITHDB_DOC='SMITHDB.md, "Upgrading from 0.17"'
_refuse() {
  echo "ERROR: $1" >&2
  echo "       See ${2:-$_SMITHDB_DOC}." >&2
  exit 1
}

if ! _state=$(terraform -chdir="$INFRA_DIR" state list 2>&1); then
  grep -q "No state file was found" <<< "$_state" && exit 0
  _refuse "could not read the Terraform state, so the upgrade checks cannot run: $_state"
fi
[[ -n "$_state" ]] || exit 0

# Any one of the three: a failed apply can leave part of the set behind.
if grep -qE '(^|\.)(helm_release\.nginx_ingress|terraform_data\.nginx_target_group_binding|aws_vpc_security_group_ingress_rule\.alb_to_nginx)\[' <<< "$_state"; then
  _refuse "this install still runs the NGINX ingress controller, which 0.18 removed. This apply would delete it and leave the ALB with nothing behind it. Keep the previous release until the install has moved to Envoy Gateway, Istio, or ALB." \
    'README.md, "Moving off NGINX ingress"'
fi

if grep -qE 'karpenter|(^|\.)kubectl_manifest\.smithdb_' <<< "$_state"; then
  _refuse "this state still has the Karpenter SmithDB node pools, and 0.18 has no Karpenter. This apply would delete them under the running SmithDB pods. Contact LangChain Support before you upgrade this install, or build a new 0.18 install."
fi

_ALB_DOC='README.md, "Upgrading from 0.18"'
while IFS= read -r _address; do
  case "$_address" in
    module.alb.aws_lb.this|*.module.alb.aws_lb.this)
      _alb=$(terraform -chdir="$INFRA_DIR" state show -no-color "$_address" 2>/dev/null) \
        || _refuse "could not verify the ALB scheme in Terraform state, so the upgrade cannot continue" "$_ALB_DOC"
      if grep -qE '^[[:space:]]*internal[[:space:]]*=[[:space:]]*true[[:space:]]*$' <<< "$_alb"; then
        _refuse "this install still has an internal ALB, which 0.19 removed.
       This apply would replace it with an internet-facing ALB.
       Stay on 0.18 if private access is required.
       Otherwise, migrate on 0.18 first: configure public subnets and trusted public CIDRs, plan for replacement downtime, and verify DNS, client and sandbox access.
       Remove alb_scheme from tfvars when upgrading to 0.19." "$_ALB_DOC"
      fi
      grep -qE '^[[:space:]]*internal[[:space:]]*=[[:space:]]*false[[:space:]]*$' <<< "$_alb" \
        || _refuse "could not verify the ALB scheme in Terraform state, so the upgrade cannot continue" "$_ALB_DOC"
      ;;
  esac
done <<< "$_state"

_outputs=$(terraform -chdir="$INFRA_DIR" output -json 2>&1) \
  || _refuse "could not read the Terraform outputs, so the upgrade checks cannot run: $_outputs"
grep -q '"smithdb_query_enabled"' <<< "$_outputs" && exit 0

if grep -qE '(^|\.)module\.postgres(\[0\])?\.aws_db_instance\.this$' <<< "$_state" \
  && ! _parse_tfvar "postgres_engine_version" > /dev/null; then
  _refuse "0.18 moves the postgres_engine_version default from 16 to 18, and RDS refuses that major upgrade in place, so this apply would fail partway. This install predates it: set postgres_engine_version in terraform.tfvars to the version its RDS instance runs, \"16\" unless you changed it." \
    'README.md, "Keep the RDS PostgreSQL version"'
fi

_parse_tfvar "enable_smithdb" > /dev/null \
  || _refuse "0.18 turns SmithDB on by default. This install predates it: set enable_smithdb in terraform.tfvars, false to keep it off or true to turn it on."
if _tfvar_is_true "enable_smithdb"; then
  for _gate in smithdb_ingestion_enabled smithdb_query_enabled; do
    _parse_tfvar "$_gate" > /dev/null \
      || _refuse "0.18 turns $_gate on by default. This install predates it: set $_gate in terraform.tfvars, false unless it has already cut over to SmithDB."
  done
fi
