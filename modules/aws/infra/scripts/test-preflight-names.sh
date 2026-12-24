#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-preflight-names.sh — Checks that preflight.sh stops on a deployment name that is already in use.
# Runs the whole script against fake aws and terraform. No AWS account, credentials, or Terraform state.
#
# Usage: bash infra/scripts/test-preflight-names.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
unset TF_VAR_name_prefix TF_VAR_environment LANGSMITH_ENV AWS_REGION AWS_DEFAULT_REGION

mkdir -p "$TMP/bin" "$TMP/infra/scripts"
cp "$SCRIPT_DIR/preflight.sh" "$SCRIPT_DIR/backend-check.sh" "$TMP/infra/scripts/"

# EXISTING lists the resources in the fake account, and LOOKUP_ERROR replaces every "not found" answer.
cat > "$TMP/bin/aws" <<'FAKE'
#!/usr/bin/env bash
args=" $* "
# find <flag> <error code> <arn prefix>
find() {
  local name="${args#* "$1" }"
  name="${name%% *}"
  case "$name" in preflight-nonexistent-*) echo "An error occurred ($2)" >&2; exit 254 ;; esac
  case " $EXISTING " in *" $name "*) echo "$3$name"; exit 0 ;; esac
  echo "An error occurred (${LOOKUP_ERROR:-$2}) when calling the operation" >&2
  exit 254
}
case "$*" in
  --version) echo "aws-cli/2.15.0" ;;
  "sts get-caller-identity --query Account"*) echo 111122223333 ;;
  "sts get-caller-identity --query Arn"*) echo arn:aws:iam::111122223333:user/test ;;
  "eks describe-cluster"*) find --name ResourceNotFoundException arn:aws:eks:us-west-2:111122223333:cluster/ ;;
  *--db-instance-identifier*) find --db-instance-identifier DBInstanceNotFound arn:aws:rds:us-west-2:111122223333:db: ;;
  *--replication-group-id*) find --replication-group-id ReplicationGroupNotFoundFault arn:aws:elasticache:us-west-2:111122223333:replicationgroup: ;;
  "iam get-role"*) find --role-name NoSuchEntity arn:aws:iam::111122223333:role/ ;;
  "ssm get-parameters-by-path"*)
    [[ -z "$LOOKUP_ERROR" ]] || exit 254
    path="${args#* --path }"; path="${path%% *}"
    for r in $EXISTING; do case "$r" in "$path"*) echo "$r" ;; esac; done ;;
  *--with-decryption*|*put-parameter*) echo "unexpected: $*" >> "$FAKE/unexpected" ;;
esac
FAKE
# Like the real one, it fails before terraform init, whether or not any state exists.
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"state pull"*)
    case "$STATE" in
      UNINITIALIZED) echo "Error: Module not installed" >&2; exit 1 ;;
      EMPTY) ;;
      *) printf '%s' "$STATE" ;;
    esac ;;
  *) echo '{"terraform_version":"1.9.0"}' ;;
esac
FAKE
printf '#!/usr/bin/env bash\necho v3.15.0\n' | tee "$TMP/bin/kubectl" > "$TMP/bin/helm"
chmod +x "$TMP/bin/"*

# state <mode> <type>=<arn>... prints a state with one resource per pair.
# Each resource also carries a credential, and nested objects that must not be read as the resource itself.
state() {
  local mode="$1" pair sep=""
  shift
  printf '{"version": 4, "resources": ['
  for pair in "$@"; do
    printf '%s{"mode": "%s", "type": "%s", "instances": [{"attributes": {"access": [{"mode": "audit"}], "arn": "%s", "password": "state-only-value"}}]}' "$sep" "$mode" "${pair%%=*}" "${pair#*=}"
    sep=,
  done
  printf ']}\n'
}

DEFAULT_TFVARS='region = "us-west-2"\nname_prefix = "acme" # note\nenvironment = "prod"\n'

# An empty <state> is a checkout before terraform init.
# run <name> <want exit> <want message> <existing> <state> [lookup error] [tfvars]
run() {
  local name="$1" want="$2" message="$3" got=0
  printf '%b' "${7:-$DEFAULT_TFVARS}" > "$TMP/infra/terraform.tfvars"
  rm -f "$TMP/unexpected"
  PATH="$TMP/bin:$PATH" FAKE="$TMP" HOME="$TMP" EXISTING="$4" STATE="${5:-UNINITIALIZED}" LOOKUP_ERROR="${6:-}" \
    bash ${TRACE:+-x} "$TMP/infra/scripts/preflight.sh" -y > "$TMP/out" 2>&1 || got=$?
  if [[ "$got" == "$want" && ! -e "$TMP/unexpected" ]] && grep -qF -- "$message" "$TMP/out" && ! grep -q state-only-value "$TMP/out"; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name (exit $got, want $want, message: $message)"; tail -15 "$TMP/out" | sed 's/^/        /'
  fi
}

A=111122223333
EKS=aws_eks_cluster=arn:aws:eks:us-west-2:$A:cluster/acme-prod-eks
OWN_ALL="$(state managed "$EKS" "aws_db_instance=arn:aws:rds:us-west-2:$A:db:acme-prod-pg" "aws_elasticache_replication_group=arn:aws:elasticache:us-west-2:$A:replicationgroup:acme-prod-redis" "aws_iam_role=arn:aws:iam::$A:role/acme-prod-eso")"
ALL="acme-prod-eks acme-prod-pg acme-prod-redis acme-prod-eso /langsmith/acme-prod/postgres-password"

run "an unused name passes" 0 "Deployment name 'acme-prod' is free" "" ""
run "another deployment's similar name passes" 0 "Deployment name 'acme-prod' is free" "acme-prod-two-eks /langsmith/acme-prod-two/postgres-password" ""
run "a cluster outside the state fails" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" ""
run "a database outside the state fails" 1 "RDS instance 'acme-prod-pg' already exists" "acme-prod-pg" ""
run "a Redis outside the state fails" 1 "ElastiCache replication group 'acme-prod-redis' already exists" "acme-prod-redis" ""
run "a role left by another region fails" 1 "IAM role 'acme-prod-eso' already exists" "acme-prod-eso" ""
run "a taken name warns against setup-env.sh" 1 "Do not source setup-env.sh" "$ALL" ""
run "a deployment that owns its resources passes" 0 "belongs to this deployment" "$ALL" "$OWN_ALL"
run "a partly applied deployment still fails on the taken name" 1 "RDS instance 'acme-prod-pg' already exists" "$ALL" "$(state managed "$EKS")"
run "the same name in another region's state fails" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "$(state managed "aws_eks_cluster=arn:aws:eks:us-east-1:$A:cluster/acme-prod-eks")"
run "a data source does not count as owned" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "$(state data "$EKS")"
run "SSM parameters alone warn" 0 "setup-env.sh will reuse them" "/langsmith/acme-prod/postgres-password" ""
run "a taken name fails after init with nothing applied" 1 "EKS cluster 'acme-prod-eks' already exists" "$ALL" EMPTY
printf '%s' "$OWN_ALL" > "$TMP/infra/terraform.tfstate"
run "local state counts before init" 0 "belongs to this deployment" "$ALL" ""
rm "$TMP/infra/terraform.tfstate"
printf '# backend "s3" {}\n' > "$TMP/infra/backend.tf"
run "a commented-out backend still fails on a taken name" 1 "EKS cluster 'acme-prod-eks' already exists" "$ALL" ""
printf 'terraform {\n  backend "s3" {}\n}\n' > "$TMP/infra/backend.tf"
run "a remote backend before init warns" 0 "before you source setup-env.sh" "$ALL" ""
rm "$TMP/infra/backend.tf"
mkdir "$TMP/infra/terraform.tfstate.d"
run "other workspaces before init warn" 0 "before you source setup-env.sh" "$ALL" ""
rmdir "$TMP/infra/terraform.tfstate.d"
run "a denied lookup warns" 0 "Could not check whether" "" "" AccessDenied
run "an unset environment uses the Terraform default" 1 "EKS cluster 'acme-dev-eks' already exists" "acme-dev-eks" "" "" 'name_prefix = "acme"\n'
run "an unset name_prefix fails" 1 "name_prefix is not set" "" "" "" 'environment = "dev"\n'
LANGSMITH_ENV=prod run "an unset environment follows LANGSMITH_ENV like setup-env.sh" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "" "" 'name_prefix = "acme"\n'
run "an unset environment checks the SSM path setup-env.sh uses" 0 "SSM already holds parameters under /langsmith/acme-/" "/langsmith/acme-/postgres-password" "" "" 'name_prefix = "acme"\n'
AWS_DEFAULT_REGION=us-east-1 run "an unset region uses the setup-env.sh default" 0 "Region     : us-west-2" "" "" "" 'name_prefix = "acme"\n'
AWS_REGION=eu-west-1 run "an unset region follows AWS_REGION like setup-env.sh" 0 "Region     : eu-west-1" "" "" "" 'name_prefix = "acme"\n'
run "an ID nested in another resource does not count as owned" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "{\"resources\": [{\"mode\": \"managed\", \"type\": \"aws_eks_cluster\", \"instances\": [{\"attributes\": {\"target\": {\"arn\": \"arn:aws:eks:us-west-2:$A:cluster/acme-prod-eks\"}}}]}]}"
run "an ID on another resource type does not count as owned" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "$(state managed "terraform_data=arn:aws:eks:us-west-2:$A:cluster/acme-prod-eks")"
run "a deposed object does not count as owned" 1 "EKS cluster 'acme-prod-eks' already exists" "acme-prod-eks" "{\"resources\": [{\"mode\": \"managed\", \"type\": \"aws_eks_cluster\", \"instances\": [{\"deposed\": \"a1\", \"attributes\": {\"arn\": \"arn:aws:eks:us-west-2:$A:cluster/acme-prod-eks\"}}]}]}"
run "state that does not parse warns" 0 "state could not be read" "$ALL" "not json"
TRACE=1 run "bash -x does not print the state" 0 "belongs to this deployment" "$ALL" "$OWN_ALL"
# backend.hcl that no init has used: Terraform would answer from the old location, so an empty answer proves nothing.
touch "$TMP/infra/backend.hcl"
run "a backend.hcl that was never initialized warns" 0 "Run make init" "$ALL" ""

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
