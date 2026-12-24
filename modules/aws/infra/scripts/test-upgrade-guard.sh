#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-upgrade-guard.sh checks upgrade-guard.sh against a fake terraform.
# No AWS, Terraform state, or cluster.
#
# Usage: bash infra/scripts/test-upgrade-guard.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$SCRIPT_DIR/upgrade-guard.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

# The fake reads its answers from files: state (the state list, or the word NOSTATE / BROKEN) and outputs.json.
mkdir -p "$TMP/bin" "$TMP/infra"
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"state list"*)
    s=$(cat "$FAKE/state")
    [[ "$s" == NOSTATE ]] && { echo "No state file was found!"; exit 1; }
    [[ "$s" == BROKEN ]] && { echo "Error: backend unreachable"; exit 1; }
    printf '%s\n' "$s" ;;
  *"output -json"*) cat "$FAKE/outputs.json" ;;
  *"output -raw "*) jq -r --arg key "${!#}" 'if has($key) then .[$key].value else error("no such output") end' "$FAKE/outputs.json" 2>/dev/null ;;
esac
FAKE
# The fake cluster has at most one release. The file release holds its namespace, its name, and clickhouse.enabled, or the word DOWN.
cat > "$TMP/bin/helm" <<'FAKE'
#!/usr/bin/env bash
read -r ns name clickhouse < "$FAKE/release"
[[ "$ns" != DOWN ]] || { echo "Error: kubernetes cluster unreachable" >&2; exit 1; }
case "$1" in
  list) [[ "$*" != *" -n $ns "*"^$name\$"* ]] || echo "$name" ;;
  get) printf '{"clickhouse":{"enabled":%s}}\n' "$clickhouse" ;;
esac
FAKE
# Only the cluster and region of these tests have a kubeconfig.
cat > "$TMP/bin/aws" <<'FAKE'
#!/usr/bin/env bash
[[ "$*" == "eks update-kubeconfig --name test-eks --region us-west-2 "* ]] || { echo "unexpected aws $*" >&2; exit 1; }
FAKE
: > "$TMP/release"
chmod +x "$TMP/bin/terraform" "$TMP/bin/helm" "$TMP/bin/aws"

# run <name> <want exit> <want message> <tfvars> <state> [outputs json]
# A refusal must name its reason, so a refusal for the wrong reason fails.
run() {
  local name="$1" want="$2" message="$3" tfvars="$4" state="$5" outputs_json="${6:-}"
  [[ -n "$outputs_json" ]] || outputs_json='{}'
  printf '%b' "$tfvars" > "$TMP/infra/terraform.tfvars"
  printf '%b' "$state" > "$TMP/state"
  printf '%s' "$outputs_json" > "$TMP/outputs.json"
  local got=0
  PATH="$TMP/bin:$PATH" FAKE="$TMP" INFRA_DIR="$TMP/infra" HOME="$TMP" RELEASE_NAME="" NAMESPACE="" \
    bash "$GUARD" > "$TMP/out" 2>&1 || got=$?
  if [[ "$got" == "$want" ]] && { [[ -z "$message" ]] || grep -qF -- "$message" "$TMP/out"; }; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name (exit $got, want $want)"; sed 's/^/        /' "$TMP/out"
  fi
}

R='region = "us-west-2"\n'
V017='{"enable_nginx_ingress":{"value":false}}'
V018='{"smithdb_query_enabled":{"value":true}}'

run "a new install with no state passes" 0 "" "$R" "NOSTATE"

run "0.18 state with CloudTrail refuses even without its tfvars" 1 "still manages CloudTrail" "$R" 'module.eks.x\nmodule.cloudtrail[0].aws_cloudtrail.this' "$V018"
run "a CloudTrail log bucket left under a wrapper module refuses" 1 "still manages CloudTrail" "$R" 'module.langsmith.module.cloudtrail[0].aws_s3_bucket.cloudtrail' "$V018"
run "a counted CloudTrail lifecycle rule left alone refuses" 1 "still manages CloudTrail" "$R" 'module.cloudtrail[0].aws_s3_bucket_lifecycle_configuration.cloudtrail[0]' "$V018"
run "data-only CloudTrail state and unrelated trails pass" 0 "" "$R" 'module.cloudtrail_external[0].aws_cloudtrail.this\naws_cloudtrail.external\nmodule.cloudtrail[0].data.aws_caller_identity.current' "$V018"
run "an empty state passes" 0 "" "$R" ""
run "readable state with no release-marker output passes" 0 "" "$R" 'module.eks.x'
run "readable state with existing outputs passes" 0 "" "$R" 'module.eks.x' "$V018"
run "0.17 state refuses before the checks that say to stay on 0.18" 1 "supports upgrades from 0.18 only" "$R" 'module.eks.x\nmodule.cloudtrail[0].aws_cloudtrail.this' "$V017"
run "0.18 state with only the WAF ACL refuses even without create_waf" 1 "still manages AWS WAF" "$R" 'module.eks.x\nmodule.waf[0].aws_wafv2_web_acl.this' "$V018"
run "0.18 state with only the WAF association under a wrapper refuses" 1 "still manages AWS WAF" "$R" 'module.install.module.waf[0].aws_wafv2_web_acl_association.this' "$V018"
run "0.18 state with a separately managed WAF passes" 0 "" "$R" 'module.edge.aws_wafv2_web_acl.this\nmodule.waf[0].data.aws_wafv2_web_acl.this' "$V018"
run "an unreadable state refuses" 1 "could not read the Terraform state" "$R" "BROKEN"
run "0.18 state that still uses Network Firewall refuses without a tfvar" 1 "still has AWS Network Firewall" "$R" 'module.firewall[0].aws_networkfirewall_firewall.this' "$V018"
run "a leftover Network Firewall route under a wrapper module refuses even with the flag off" 1 "still has AWS Network Firewall" "${R}create_firewall = false\n" 'module.langsmith.module.firewall[0].aws_route.private_to_firewall["rtb-00000000000000001"]' "$V018"
run "ordinary NAT routing does not trip the Network Firewall guard" 0 "" "$R" 'module.vpc[0].module.vpc.aws_route.private_nat_gateway[0]' "$V018"
run "0.18 state with the bastion still in use refuses" 1 "still manages the AWS bastion" "${R}create_bastion = true\n" 'module.bastion[0].aws_instance.bastion' "$V018"
run "removing the bastion setting does not bypass the state check" 1 "still manages the AWS bastion" "$R" 'module.langsmith["prod"].module.bastion[0].aws_instance.bastion' "$V018"
run "unrelated EC2 access hosts do not trip the bastion check" 0 "" "$R" 'module.access.aws_instance.bastion\nmodule.bastion_other[0].aws_instance.bastion' "$V018"
run "0.18 state with the ALB access log bucket refuses" 1 "still has Terraform-managed ALB access logs" "$R" 'module.alb.aws_s3_bucket.access_logs[0]' "$V018"
run "the ALB access log policy still refuses with the old option set to false" 1 "still has Terraform-managed ALB access logs" "${R}alb_access_logs_enabled = false\n" 'module.alb.aws_s3_bucket_policy.access_logs[0]' "$V018"
run "ALB access log public access block under a wrapper module refuses" 1 "still has Terraform-managed ALB access logs" "$R" 'module.langsmith.module.alb.aws_s3_bucket_public_access_block.access_logs[0]' "$V018"
run "0.18 state with a regular ALB and shared storage passes" 0 "" "$R" 'module.alb.aws_lb.this\nmodule.storage.aws_s3_bucket.bucket\nmodule.other.aws_s3_bucket.access_logs[0]' "$V018"
# 0.19 needs a finished SmithDB cutover. The applied state shows it, whatever terraform.tfvars says now.
STAGED='{"enable_smithdb":{"value":true},"smithdb_ingestion_enabled":{"value":true},"smithdb_query_enabled":{"value":false}}'
NO_SMITHDB='{"enable_smithdb":{"value":false},"smithdb_ingestion_enabled":{"value":false},"smithdb_query_enabled":{"value":false}}'
CUT_OVER='{"enable_smithdb":{"value":true},"smithdb_ingestion_enabled":{"value":true},"smithdb_query_enabled":{"value":true}}'
run "0.18 state that queries ClickHouse refuses even with true in terraform.tfvars" 1 "requires smithdb_query_enabled = true" "${R}smithdb_query_enabled = true\n" 'module.eks.x' "$STAGED"
run "0.18 state without SmithDB refuses even with the setting removed" 1 "requires enable_smithdb = true" "$R" 'module.eks.x' "$NO_SMITHDB"
run "0.18 state with the SmithDB cutover done passes" 0 "" "$R" 'module.eks.x' "$CUT_OVER"
# A default 0.18 install still runs ClickHouse, and only the live release shows it.
FROM_018='{"cluster_name":{"value":"test-eks"},"firewall_enabled":{"value":false},"smithdb_query_enabled":{"value":true}}'
ON_019='{"cluster_name":{"value":"test-eks"},"smithdb_query_enabled":{"value":true}}'
run "the upgrade from 0.18 with no release passes" 0 "" "$R" 'module.eks.x' "$FROM_018"
echo "langsmith langsmith false" > "$TMP/release"
run "the upgrade from 0.18 with ClickHouse off passes" 0 "" "$R" 'module.eks.x' "$FROM_018"
echo "langsmith langsmith true" > "$TMP/release"
run "the upgrade from 0.18 with ClickHouse on refuses" 1 "release langsmith still has ClickHouse on" "$R" 'module.eks.x' "$FROM_018"
run "the upgrade from 0.18 without a kubeconfig refuses" 1 "could not get a kubeconfig" 'region = "eu-west-1"\n' 'module.eks.x' "$FROM_018"
echo "ls-ns ls-prod true" > "$TMP/release"
run "the release and namespace come from terraform.tfvars" 1 "release ls-prod still has ClickHouse on" "${R}langsmith_release_name = \"ls-prod\"\nlangsmith_namespace = \"ls-ns\"\n" 'module.eks.x' "$FROM_018"
echo "DOWN" > "$TMP/release"
run "the upgrade from 0.18 refuses while the cluster cannot be reached" 1 "could not list the Helm releases" "$R" 'module.eks.x' "$FROM_018"
run "a 0.18 state without a cluster passes without a lookup" 0 "" "$R" 'module.vpc[0].x' '{"firewall_enabled":{"value":false}}'
run "a later 0.19 apply passes without a lookup" 0 "" "$R" 'module.eks.x' "$ON_019"
echo ""
echo "passed=$PASS failed=$FAIL"
(( FAIL == 0 ))
