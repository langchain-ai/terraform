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
