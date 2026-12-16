#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# upgrade-guard.sh — Refuses an apply that would break a running install.
# make apply and make quickdeploy run it before terraform apply. It refuses:
#
# - any apply while the state still holds the NGINX ingress controller. 0.18
#   removed enable_nginx_ingress, so the apply would delete the controller, its
#   TargetGroupBinding and its ALB rule, and leave the ALB with nothing behind
#   it. The variable's validation catches a terraform.tfvars that still sets
#   it; this catches one that no longer does.
# - any apply while the state still holds the Karpenter SmithDB pools. In 0.17,
#   enable_smithdb = true runs SmithDB on Karpenter, and 0.18 has no Karpenter,
#   so the apply would delete the pools and the controller under the running
#   SmithDB pods.
# - the first 0.18 apply of a 0.17 install whose terraform.tfvars leaves the
#   SmithDB settings to their defaults. In 0.17 an unset enable_smithdb,
#   smithdb_ingestion_enabled or smithdb_query_enabled meant off; in 0.18 each
#   defaults to true. Left unset, the first apply would switch the install to
#   querying a SmithDB that holds none of its ClickHouse history. A 0.17 state
#   is one without the smithdb_query_enabled output that 0.18 added.
# - the first 0.18 apply of a 0.17 install whose terraform.tfvars leaves
#   postgres_engine_version to its default. 0.17 defaulted it to 16 and 0.18 to
#   18, and the module does not allow a major version upgrade, so RDS rejects the
#   change and the apply fails partway, as does every apply after it.
# - any apply of a 0.18 install that runs an option 0.19 removed: the WAF,
#   CloudTrail, the Network Firewall, the bastion, ALB access logs, an internal
#   ALB, or a private-only EKS API. The apply would delete the resource (with
#   the stored audit records and access logs), fail partway on the firewall's
#   egress route, replace the internal ALB with an internet-facing one, or make
#   the EKS API public.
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

# 0.19 checks. A state written by 0.19 has none of these, so they pass it.
_UPGRADE_018_DOC='README.md, "Upgrading from 0.18"'

_KEEP_018='Keep the previous release for this install, or build a new 0.19 install.'

if grep -qE '(^|\.)module\.firewall(\[0\])?\.' <<< "$_state"; then
  _refuse "this install runs the Network Firewall, which 0.19 removed. Its route sends egress through the firewall, so this apply would fail partway when it routes egress to the NAT gateway. $_KEEP_018" \
    "$_UPGRADE_018_DOC"
fi

# <state address pattern>;<what 0.19 removed>;<what else the apply deletes>
while IFS=';' read -r _pattern _what _also; do
  if grep -qE "$_pattern" <<< "$_state"; then
    _refuse "this install runs $_what, which 0.19 removed. This apply would delete it${_also}. $_KEEP_018" "$_UPGRADE_018_DOC"
  fi
done <<'EOF'
(^|\.)module\.waf(\[0\])?\.;the WAF;
(^|\.)module\.cloudtrail(\[0\])?\.;CloudTrail; and its stored audit records
(^|\.)module\.bastion(\[0\])?\.;the bastion;
(^|\.)module\.alb\.aws_s3_bucket\.access_logs(\[0\])?$;ALB access logs; and the stored logs
EOF

# Reads one attribute of each resource whose state address matches $1, and
# refuses with $4 when the attribute equals $3.
_refuse_if_attribute() {
  local pattern="$1" attribute="$2" value="$3" message="$4" address shown
  while IFS= read -r address; do
    shown=$(terraform -chdir="$INFRA_DIR" state show "$address" 2>&1) \
      || _refuse "could not read $address from the Terraform state, so the upgrade checks cannot run: $shown"
    if grep -qE "^[[:space:]]*${attribute}[[:space:]]*=[[:space:]]*${value}[[:space:]]*$" <<< "$shown"; then
      _refuse "$message" "$_UPGRADE_018_DOC"
    fi
  done < <(grep -E "$pattern" <<< "$_state" || true)
}

_refuse_if_attribute '(^|\.)module\.alb\.aws_lb\.this$' internal true \
  "this install runs an internal ALB, which 0.19 removed. This apply would replace it with an internet-facing ALB. $_KEEP_018"
_refuse_if_attribute '(^|\.)aws_eks_cluster\.this(\[0\])?$' endpoint_public_access false \
  "this install has a private-only EKS API, which 0.19 removed. This apply would make the API public. $_KEEP_018"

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
