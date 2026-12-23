#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# upgrade-guard.sh refuses an apply that would break a running install.
# make apply and make quickdeploy run it before terraform apply.
# It refuses:
#
# - any apply while the state still holds the managed CloudTrail trail or its log bucket.
#   0.19 removed them, so the apply would delete the trail and its audit logs.
# - any apply while the state still holds AWS Network Firewall resources or routes.
#   0.19 removed them, so the apply could interrupt private-subnet egress or remove its filtering.
# - any apply while the state still holds the AWS WAF web ACL or its ALB association.
#   0.19 removed them, so the apply would remove WAF protection from the ALB.
# - any apply while the state still holds the AWS bastion.
#   0.19 removed it, so the apply would delete an instance operators may still use for access.
# - any apply while the state still holds the ALB access log bucket.
#   0.19 removed it, and destroying the bucket deletes its logs.
# - any apply of an existing install whose terraform.tfvars still sets enable_public_eks_cluster = false, or whose state shows a private-only EKS API endpoint or cannot confirm public access.
#   0.19 removed the private-only option, so the apply would open the API on the public endpoint.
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

_check_eks_api_access() {
  local state="$1" cluster cluster_state doc migration
  doc='README.md, "Upgrading from 0.18"'
  migration='Stay on 0.18 if you require private-only API access.
       Otherwise, migrate the existing clusters on 0.18 to public API access restricted to trusted eks_public_access_cidrs, and remove enable_public_eks_cluster from your inputs before upgrading.'
  if grep -Eq '^[[:space:]]*enable_public_eks_cluster[[:space:]]*=[[:space:]]*(false|"false")[[:space:]]*($|#|//|/\*)' "$INFRA_DIR/terraform.tfvars" 2>/dev/null; then
    _refuse "terraform.tfvars still sets enable_public_eks_cluster = false, which 0.19 no longer supports.
       $migration" "$doc"
  fi

  while IFS= read -r cluster; do
    [[ "$cluster" =~ (^|\.)module\.(eks|sandbox_eks(\[[0-9]+\])?)\.module\.eks\.aws_eks_cluster\.this(\[[0-9]+\])?$ ]] || continue
    if ! cluster_state=$(terraform -chdir="$INFRA_DIR" state show -no-color "$cluster" 2>/dev/null); then
      _refuse "could not verify public access for $cluster in Terraform state.
       Refusing to change EKS API access." "$doc"
    fi
    if grep -Eq '^[[:space:]]*endpoint_public_access[[:space:]]*=[[:space:]]*false[[:space:]]*$' <<< "$cluster_state"; then
      _refuse "$cluster still has a private-only EKS API endpoint.
       $migration" "$doc"
    fi
    if ! grep -Eq '^[[:space:]]*endpoint_public_access[[:space:]]*=[[:space:]]*true[[:space:]]*$' <<< "$cluster_state"; then
      _refuse "could not verify public access for $cluster in Terraform state.
       Refusing to change EKS API access." "$doc"
    fi
  done <<< "$state"
}

if ! _state=$(terraform -chdir="$INFRA_DIR" state list 2>&1); then
  grep -q "No state file was found" <<< "$_state" && exit 0
  _refuse "could not read the Terraform state, so the upgrade checks cannot run: $_state"
elif [[ -n "$_state" ]]; then
  _check_eks_api_access "$_state"
fi

if grep -qE '(^|\.)module\.cloudtrail\[0\]\.(aws_cloudtrail\.this|aws_s3_bucket(_[[:alnum:]_]+)?\.cloudtrail)(\[[0-9]+\])?$' <<< "$_state"; then
  _refuse "this state still manages CloudTrail resources, which 0.19 removed.
       Applying could delete the trail and its audit logs.
       Stay on 0.18 until you have moved management of the trail and log bucket out of this Terraform state or retired them and preserved any required logs." \
    'README.md, "Upgrading from 0.18"'
fi

[[ -n "$_state" ]] || exit 0

if grep -qE '(^|\.)module\.waf\[0\]\.aws_wafv2_web_acl(_association)?\.this$' <<< "$_state"; then
  echo "ERROR: this install still manages AWS WAF, which 0.19 removes." >&2
  echo "       Applying 0.19 would remove WAF protection from the ALB." >&2
  echo "       Stay on 0.18 until you move WAF management outside this Terraform root, or explicitly remove it on 0.18 if you no longer need it." >&2
  echo '       See README.md, "Upgrading from 0.18".' >&2
  exit 1
fi

# Any one of the three: a failed apply can leave part of the set behind.
if grep -qE '(^|\.)(helm_release\.nginx_ingress|terraform_data\.nginx_target_group_binding|aws_vpc_security_group_ingress_rule\.alb_to_nginx)\[' <<< "$_state"; then
  _refuse "this install still runs the NGINX ingress controller, which 0.18 removed. This apply would delete it and leave the ALB with nothing behind it. Keep the previous release until the install has moved to Envoy Gateway, Istio, or ALB." \
    'README.md, "Moving off NGINX ingress"'
fi

if grep -qE '(^|\.)module\.alb\.aws_s3_bucket(_policy|_public_access_block)?\.access_logs\[0\]$' <<< "$_state"; then
  echo 'ERROR: this state still has Terraform-managed ALB access logs, which 0.19 removed.' >&2
  echo '       Before upgrading, back up any logs you need: the 0.18 logging bucket is configured to delete its contents when destroyed.' >&2
  echo '       On 0.18, set alb_access_logs_enabled to false and apply; then remove that setting before upgrading.' >&2
  echo '       See README.md, "Upgrading from 0.18".' >&2
  exit 1
fi

if grep -qE 'karpenter|(^|\.)kubectl_manifest\.smithdb_' <<< "$_state"; then
  _refuse "this state still has the Karpenter SmithDB node pools, and 0.18 has no Karpenter. This apply would delete them under the running SmithDB pods. Contact LangChain Support before you upgrade this install, or build a new 0.18 install."
fi

if grep -qE '(^|\.)module\.firewall\[0\]\.' <<< "$_state"; then
  _refuse "this state still has AWS Network Firewall resources or routes, which 0.19 removed.
       This apply could interrupt private-subnet egress or remove its filtering.
       Stay on 0.18 and contact LangChain Support to plan the egress migration before upgrading." \
    'README.md, "Upgrading from 0.18"'
fi

if grep -qE '(^|\.)module\.bastion\[0\]\.aws_instance\.bastion$' <<< "$_state"; then
  _refuse "this install still manages the AWS bastion, which 0.19 removed.
       This apply would delete it.
       On 0.18, establish and verify another access path, set create_bastion = false and apply, then remove the bastion settings before upgrading." \
    'README.md, "Upgrading from 0.18"'
fi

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
