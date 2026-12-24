#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# upgrade-guard.sh refuses an apply that would break a running install.
# make apply and make quickdeploy run it before terraform apply.
# It refuses:
#
# - any apply while the state was last applied by 0.16 or 0.17.
#   0.19 supports upgrades from 0.18 only, so the apply could delete a running NGINX controller or the Karpenter nodes under SmithDB.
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
# - any apply while a SmithDB flag is false in the applied state.
#   0.19 has no ClickHouse, so setting the flag to true in terraform.tfvars would hide the traces that are only there.
# - the upgrade from 0.18 while the live Helm release still has ClickHouse on.
#   0.19 turns ClickHouse off, so the next make deploy would delete an in-cluster ClickHouse. deploy.sh checks this again.
#
# A new install (no state) passes. A failed read of the state or of the live
# release refuses, because it cannot show the apply is safe.
#
# Usage: infra/scripts/upgrade-guard.sh
# Exit 0 safe to apply, 1 refused.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"
# shellcheck source=_smithdb.sh
source "$SCRIPT_DIR/_smithdb.sh"

_refuse() {
  echo "ERROR: $1" >&2
  if [[ -n "${2:-}" ]]; then
    echo "       See $2." >&2
  fi
  exit 1
}

if ! _state=$(terraform -chdir="$INFRA_DIR" state list 2>&1); then
  grep -q "No state file was found" <<< "$_state" && exit 0
  _refuse "could not read the Terraform state, so the upgrade checks cannot run: $_state"
fi

# 0.16 and 0.17 write an enable_nginx_ingress output, and a full 0.18 apply removes it.
# This check comes first, because the checks below say to stay on 0.18.
_outputs=$(terraform -chdir="$INFRA_DIR" output -json 2>&1) \
  || _refuse "could not read the Terraform outputs, so the upgrade checks cannot run: $_outputs"
if grep -q '"enable_nginx_ingress"' <<< "$_outputs"; then
  _refuse "0.17 or earlier last applied this state, and 0.19 supports upgrades from 0.18 only.
       Check out the latest v0.18.* tag and upgrade to 0.18 first, as described under \"Version upgrades\" in its root README.md. Then upgrade to 0.19."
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

if grep -qE '(^|\.)module\.alb\.aws_s3_bucket(_policy|_public_access_block)?\.access_logs\[0\]$' <<< "$_state"; then
  echo 'ERROR: this state still has Terraform-managed ALB access logs, which 0.19 removed.' >&2
  echo '       Before upgrading, back up any logs you need: the 0.18 logging bucket is configured to delete its contents when destroyed.' >&2
  echo '       On 0.18, set alb_access_logs_enabled to false and apply; then remove that setting before upgrading.' >&2
  echo '       See README.md, "Upgrading from 0.18".' >&2
  exit 1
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

_smithdb_require_enabled || exit 1

# A default 0.18 install still runs ClickHouse, and only the live Helm release shows it.
# 0.18 writes a firewall_enabled output, and a 0.19 apply removes it, so only the upgrade from 0.18 needs the cluster here.
# Without a cluster_name output no deploy has run, so there is no release to read.
if grep -q '"firewall_enabled"' <<< "$_outputs" && grep -q '"cluster_name"' <<< "$_outputs"; then
  _cluster=$(terraform -chdir="$INFRA_DIR" output -raw cluster_name 2>/dev/null) \
    || _refuse "could not read the cluster_name output, so the ClickHouse check cannot run."
  _region=$(_parse_tfvar "region") || _region="${AWS_REGION:-}"
  _use_cluster_kubeconfig "$_cluster" "$_region" > /dev/null \
    || _refuse "could not get a kubeconfig for the cluster $_cluster (message above), so the ClickHouse check cannot run."
  _release=$(_parse_tfvar "langsmith_release_name") || _release="langsmith"
  _namespace=$(_parse_tfvar "langsmith_namespace") || _namespace="langsmith"
  _clickhouse_removed_check "${RELEASE_NAME:-$_release}" "${NAMESPACE:-$_namespace}" || exit 1
fi
