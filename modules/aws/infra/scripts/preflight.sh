#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# preflight.sh — Pre-Terraform AWS permission and prerequisite check.
#
# Run this BEFORE 'terraform apply' to verify that your AWS credentials
# have the permissions needed to provision all LangSmith infrastructure.
# Run it before sourcing setup-env.sh too: it checks that no other deployment uses the same name.
#
# Usage (from aws/infra/):
#   ./scripts/preflight.sh                         # read-only checks
#   ./scripts/preflight.sh --domain langsmith.example.com  # + ACM/Route53 domain check
#   ./scripts/preflight.sh --create-test-resources # + create/destroy real AWS resources
#   ./scripts/preflight.sh -y                      # non-interactive
#   ./scripts/preflight.sh --post-infra            # post-terraform checks (kubectl + SSM + helm values)
#   ./scripts/preflight.sh --ssm-only              # check SSM params only (after make setup-env)
set -euo pipefail
export AWS_PAGER=""

# ── Colors ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

DENY_RE='AccessDenied|AccessDeniedException|UnauthorizedOperation|not authorized|NotAuthorized|is not authorized'

# ── Args ──────────────────────────────────────────────────────────────────────
SKIP_RESOURCE_TESTS=false
NON_INTERACTIVE=false
CREATE_TEST_RESOURCES=false
ACM_DOMAIN=""
MODE="default"   # default | post-infra | ssm-only

while [[ $# -gt 0 ]]; do
  case $1 in
    -s|--skip_resource_tests) SKIP_RESOURCE_TESTS=true; shift ;;
    -y|--yes)                 NON_INTERACTIVE=true; shift ;;
    --create-test-resources)  CREATE_TEST_RESOURCES=true; shift ;;
    --domain)                 [[ $# -lt 2 ]] && { printf "ERROR: --domain requires an argument\n" >&2; exit 1; }; ACM_DOMAIN="$2"; shift 2 ;;
    --post-infra)             MODE="post-infra"; shift ;;
    --ssm-only)               MODE="ssm-only"; shift ;;
    *)
      printf "Unknown option: %s\n" "$1"
      printf "Usage: %s [-s] [-y] [--create-test-resources] [--domain <domain>] [--post-infra] [--ssm-only]\n" "$0"
      exit 1 ;;
  esac
done

[[ "${CI:-false}" == "true" ]] && NON_INTERACTIVE=true

# ── Helpers ───────────────────────────────────────────────────────────────────
# NOTE: helpers are defined here so they are available in all modes below.
info()    { printf "${BLUE}[INFO]${NC}    %s\n" "$1"; }
success() { printf "${GREEN}[OK]${NC}      %s\n" "$1"; }
warning() { printf "${YELLOW}[WARN]${NC}    %s\n" "$1"; }
error()   { printf "${RED}[ERROR]${NC}   %s\n" "$1"; }

check_denied() { echo "$1" | grep -Eqi "$DENY_RE"; }

# ── Post-infra / SSM-only mode functions ──────────────────────────────────────
# These run AFTER 'terraform apply' but BEFORE 'make deploy'.
# They are invoked by the routing block below and exit the script when done.

# Parse a value from terraform.tfvars for a given key.
# Usage: _tfvars_get <key> <tfvars_path>
# Prints nothing and returns 0 when the key is not in the file. Without "|| true",
# pipefail returns the grep status, and set -e stops a top-level caller on an
# optional key such as enable_engine.
_tfvars_get() {
  local key="$1" file="$2"
  grep -E "^[[:space:]]*${key}[[:space:]]*=" "$file" 2>/dev/null \
    | head -1 \
    | sed -E 's/^[^=]+=//; s/[[:space:]]*//g; s/^"//; s/"$//' || true
}

# Check that all required SSM params exist under /langsmith/{prefix}-{env}/
run_ssm_checks() {
  local tfvars="$1"
  local region="$2"

  info "--- SSM Parameter Check ---"

  # Derive the SSM path prefix from tfvars
  local name_prefix environment ssm_path
  name_prefix=$(_tfvars_get "name_prefix" "$tfvars")
  environment=$(_tfvars_get "environment" "$tfvars")

  if [[ -z "$name_prefix" || -z "$environment" ]]; then
    error "Could not read 'name_prefix' or 'environment' from terraform.tfvars — cannot construct SSM path."
    return 1
  fi

  ssm_path="/langsmith/${name_prefix}-${environment}"
  info "SSM path prefix : $ssm_path"

  local required_params=(
    "langsmith-license-key"
    "langsmith-api-key-salt"
    "langsmith-jwt-secret"
    "langsmith-admin-password"
  )

  # Engine reads both keys from langsmith-config, which apply-eso.sh fills from SSM.
  local enable_engine
  enable_engine=$(_tfvars_get "enable_engine" "$tfvars")
  if [[ "${enable_engine%%#*}" == "true" ]]; then
    required_params+=(
      "engine-encryption-key"
      "engine-usage-signing-secret"
    )
  fi

  local all_ok=true
  for param in "${required_params[@]}"; do
    local full_path="${ssm_path}/${param}"
    local out
    out=$(aws ssm get-parameter --name "$full_path" --region "$region" \
          --query "Parameter.Name" --output text 2>&1 || true)
    if echo "$out" | grep -qi "ParameterNotFound\|does not exist\|AccessDenied\|not authorized"; then
      if echo "$out" | grep -qi "AccessDenied\|not authorized"; then
        error "SSM access denied for: $full_path"
      else
        error "SSM param missing : $full_path"
      fi
      all_ok=false
    else
      success "SSM param found   : $full_path"
    fi
  done

  if [[ "$all_ok" == "false" ]]; then
    error "One or more SSM params are missing. Run 'make setup-env' to populate them."
    return 1
  fi
  success "All required SSM params are populated."
}

# Full post-infra check: kubectl context + cluster health + SSM + helm values + TLS config
run_post_infra_checks() {
  local script_dir="$1"
  local tfvars="${script_dir}/../terraform.tfvars"
  local helm_dir="${script_dir}/../../helm/values"

  printf "\n"
  info "=== LangSmith AWS Preflight (Pass 2 — post-Terraform) ==="
  info "Validating cluster access, SSM params, Helm values, and TLS config."
  printf "\n"

  # Resolve region — terraform.tfvars is the source of truth (matches
  # secrets-status.sh, manage-ssm.sh, etc.). Falls back to env vars and
  # `aws configure` when tfvars is absent or has no `region`.
  local region
  region=$(_tfvars_get "region" "$tfvars")
  region=${region:-${AWS_REGION:-}}
  region=${region:-$(aws configure get region 2>/dev/null || true)}
  region=${region:-${AWS_DEFAULT_REGION:-us-east-2}}
  info "Region : $region"
  printf "\n"

  # ── 1. kubectl context ──────────────────────────────────────────────────────
  info "--- kubectl Context Check ---"
  local ctx
  ctx=$(kubectl config current-context 2>&1 || true)
  if [[ -z "$ctx" || "$ctx" == *"error"* ]]; then
    error "kubectl has no current context. Run 'make kubeconfig' to configure it."
    return 1
  fi
  info "Current context : $ctx"

  # Verify the context name references the expected cluster (name_prefix + environment)
  local name_prefix environment
  name_prefix=$(_tfvars_get "name_prefix" "$tfvars")
  environment=$(_tfvars_get "environment" "$tfvars")
  local expected_fragment="${name_prefix}-${environment}"
  if [[ -n "$expected_fragment" ]] && ! echo "$ctx" | grep -q "$expected_fragment"; then
    warning "Context '$ctx' does not contain '$expected_fragment' — verify you are targeting the correct cluster."
  else
    success "Context matches expected cluster fragment: $expected_fragment"
  fi
  printf "\n"

  # ── 2. Cluster reachability ─────────────────────────────────────────────────
  info "--- Cluster Reachability ---"
  local version_out
  version_out=$(kubectl version 2>&1 || true)
  if echo "$version_out" | grep -qi "error\|unable to connect\|refused\|timed out"; then
    error "Cannot reach the cluster: $version_out"
    error "Check VPN/network access and re-run 'make kubeconfig'."
    return 1
  fi
  success "Cluster API server is reachable."
  printf "\n"

  # ── 3. Node readiness ───────────────────────────────────────────────────────
  info "--- Node Readiness ---"
  local nodes_out ready_count
  nodes_out=$(kubectl get nodes --no-headers 2>&1 || true)
  if echo "$nodes_out" | grep -qi "error\|unable\|refused"; then
    error "kubectl get nodes failed: $nodes_out"
    return 1
  fi
  ready_count=$(echo "$nodes_out" | grep -c " Ready" || true)
  if [[ "$ready_count" -lt 1 ]]; then
    error "No Ready nodes found. Check node group status in the AWS console."
    return 1
  fi
  success "Ready nodes : $ready_count"
  printf "\n"

  # ── 4. SSM params ───────────────────────────────────────────────────────────
  run_ssm_checks "$tfvars" "$region" || return 1
  printf "\n"

  # ── 5. Helm values files ────────────────────────────────────────────────────
  info "--- Helm Values Files ---"
  local values_ok=true
  for f in "langsmith-values.yaml" "langsmith-values-overrides.yaml"; do
    local full_path="${helm_dir}/${f}"
    if [[ -f "$full_path" ]]; then
      success "Found : $full_path"
    else
      error "Missing: $full_path  — run 'make init-values' to generate it."
      values_ok=false
    fi
  done
  [[ "$values_ok" == "false" ]] && return 1
  printf "\n"

  # ── 6. TLS readiness ────────────────────────────────────────────────────────
  info "--- TLS Configuration ---"
  local tls_source langsmith_domain
  tls_source=$(_tfvars_get "tls_certificate_source" "$tfvars")
  langsmith_domain=$(_tfvars_get "langsmith_domain" "$tfvars")

  if [[ "$tls_source" == "acm" ]]; then
    if [[ -z "$langsmith_domain" ]]; then
      error "tls_certificate_source = \"acm\" requires 'langsmith_domain' to also be set in terraform.tfvars."
      return 1
    fi
    success "ACM TLS mode: langsmith_domain = $langsmith_domain"
  elif [[ -n "$tls_source" ]]; then
    info "TLS source : $tls_source (no additional checks required)"
  else
    info "tls_certificate_source not set — skipping TLS check."
  fi
  printf "\n"

  success "Post-infra preflight complete! Ready to run 'make deploy'."
}

# ── Mode routing ──────────────────────────────────────────────────────────────
# Resolve SCRIPT_DIR early so the new modes can use it without re-deriving later.
_SCRIPT_DIR_EARLY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "$MODE" == "ssm-only" ]]; then
  # For SSM-only we still need AWS credentials; do a quick check.
  if ! aws sts get-caller-identity &>/dev/null; then
    error "Not authenticated. Run 'aws configure' or set AWS_* environment variables."
    exit 1
  fi
  _TFVARS="${_SCRIPT_DIR_EARLY}/../terraform.tfvars"
  if [[ ! -f "$_TFVARS" ]]; then
    error "terraform.tfvars not found at $_TFVARS"
    exit 1
  fi
  # Resolve region — terraform.tfvars is the source of truth (matches
  # secrets-status.sh, manage-ssm.sh, etc.). Falls back to env vars and
  # `aws configure` when tfvars has no `region`.
  _REGION=$(_tfvars_get "region" "$_TFVARS")
  _REGION=${_REGION:-${AWS_REGION:-}}
  _REGION=${_REGION:-$(aws configure get region 2>/dev/null || true)}
  _REGION=${_REGION:-${AWS_DEFAULT_REGION:-us-east-2}}
  printf "\n"
  info "=== LangSmith AWS Preflight (SSM-only) ==="
  printf "\n"
  run_ssm_checks "$_TFVARS" "$_REGION" || exit 1
  exit 0
fi

if [[ "$MODE" == "post-infra" ]]; then
  # Credentials check is embedded in run_post_infra_checks via AWS calls.
  if ! aws sts get-caller-identity &>/dev/null; then
    error "Not authenticated. Run 'aws configure' or set AWS_* environment variables."
    exit 1
  fi
  _TFVARS="${_SCRIPT_DIR_EARLY}/../terraform.tfvars"
  if [[ ! -f "$_TFVARS" ]]; then
    error "terraform.tfvars not found at $_TFVARS"
    exit 1
  fi
  run_post_infra_checks "$_SCRIPT_DIR_EARLY" || exit 1
  exit 0
fi

# ── Required tools ────────────────────────────────────────────────────────────
REQUIRED_TOOLS=(aws terraform kubectl helm)
MISSING=()
for tool in "${REQUIRED_TOOLS[@]}"; do
  if ! command -v "$tool" &>/dev/null; then
    MISSING+=("$tool")
  fi
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
  error "Missing required tools: ${MISSING[*]}"
  info "Install guide:"
  info "  terraform  → https://developer.hashicorp.com/terraform/install"
  info "  aws        → https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  info "  kubectl    → https://kubernetes.io/docs/tasks/tools/"
  info "  helm       → https://helm.sh/docs/intro/install/"
  exit 1
fi

# Verify minimum versions
TF_VERSION=$(terraform version -json 2>/dev/null | grep -o '"terraform_version":"[^"]*"' | cut -d'"' -f4 || terraform version | head -1 | grep -oE '[0-9]+\.[0-9]+')
AWS_VERSION=$(aws --version 2>&1 | grep -oE 'aws-cli/[0-9]+' | cut -d/ -f2)
if [[ -n "$AWS_VERSION" && "$AWS_VERSION" -lt 2 ]]; then
  error "AWS CLI v2 required (found v${AWS_VERSION}). Upgrade: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  exit 1
fi

# The documented floor is Helm 3.12, and deploy.sh picks the apply mode from the
# major, so 3.12+ and 4.x both work. Checked here rather than at the last step of
# Pass 2, where a wrong version fails after every resource is already metered.
HELM_VERSION=$(helm version --template '{{.Version}}' 2>/dev/null | sed 's/^v//') || HELM_VERSION=""
HELM_MAJOR=${HELM_VERSION%%.*}
HELM_MINOR=$(echo "$HELM_VERSION" | cut -s -d. -f2)
if ! echo "${HELM_MAJOR}|${HELM_MINOR}" | grep -qE '^[0-9]+\|[0-9]+$'; then
  info "helm: could not parse a version from '${HELM_VERSION:-no output}', so the 3.12 minimum is unverified"
elif [[ "$HELM_MAJOR" -lt 3 ]] || { [[ "$HELM_MAJOR" -eq 3 ]] && [[ "$HELM_MINOR" -lt 12 ]]; }; then
  error "Helm 3.12+ required (found ${HELM_VERSION}). Upgrade: https://helm.sh/docs/intro/install/"
  exit 1
fi

printf "\n"
info "=== LangSmith AWS Preflight (Pass 1 — pre-Terraform) ==="
info "Default mode: READ-ONLY. Use --create-test-resources to test resource creation."
printf "\n"

success "Required tools: $(printf '%s ' "${REQUIRED_TOOLS[@]}")"
[[ -n "${TF_VERSION:-}" ]] && info "Terraform version: $TF_VERSION"

# ── terraform.tfvars check ────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TFVARS="$SCRIPT_DIR/../terraform.tfvars"
if [[ ! -f "$TFVARS" ]]; then
  error "terraform.tfvars not found at $TFVARS"
  info "Quick start:"
  info "  cp terraform.tfvars.dev terraform.tfvars         # dev profile"
  info "  cp terraform.tfvars.production terraform.tfvars  # production profile"
  info "  cp terraform.tfvars.example terraform.tfvars     # full reference"
  exit 1
fi
success "terraform.tfvars found"

# Engine runs every analysis in a sandbox. Terraform rejects the combination too,
# but only at plan time. _tfvars_get keeps a trailing "# comment", so cut it off.
ENABLE_ENGINE=$(_tfvars_get "enable_engine" "$TFVARS")
ENABLE_ENGINE=${ENABLE_ENGINE%%#*}
ENABLE_SANDBOXES=$(_tfvars_get "enable_sandboxes" "$TFVARS")
ENABLE_SANDBOXES=${ENABLE_SANDBOXES%%#*}
if [[ "$ENABLE_ENGINE" == "true" && "$ENABLE_SANDBOXES" != "true" ]]; then
  error "enable_engine = true requires enable_sandboxes = true in terraform.tfvars. Every Engine run executes in a sandbox."
  exit 1
fi

# ── Credentials ───────────────────────────────────────────────────────────────
info "Checking AWS credentials..."
if ! aws sts get-caller-identity &>/dev/null; then
  error "Not authenticated. Run 'aws configure' or set AWS_* environment variables."
  exit 1
fi

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
USER_ARN=$(aws sts get-caller-identity --query Arn --output text)
# Same order as setup-env.sh, which sets TF_VAR_region, so preflight checks the region Terraform deploys to.
REGION=$(_tfvars_get "region" "$TFVARS")
REGION=${REGION%%\"*}
REGION=${REGION:-${AWS_REGION:-us-west-2}}

info "Account ID : $ACCOUNT_ID"
info "Identity   : $USER_ARN"
info "Region     : $REGION"

if [[ "$NON_INTERACTIVE" == "false" ]]; then
  printf "\n"
  read -p "Is the region '$REGION' correct? (y/n): " -n 1 -r; printf "\n"
  if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    error "Set region in terraform.tfvars, then rerun make preflight."
    exit 1
  fi
fi

# ── Sandbox detection ─────────────────────────────────────────────────────────
info "Checking for sandbox/restricted account indicators..."
ALIASES=$(aws iam list-account-aliases --query 'AccountAliases' --output text 2>/dev/null || echo "")
if echo "$ALIASES" | grep -qi "sandbox\|test\|dev"; then
  warning "Account alias suggests sandbox/test: $ALIASES"
  warning "Verify this account is not restricted by SCPs before proceeding."
fi

# ── Read-only permission checks ───────────────────────────────────────────────
printf "\n"
info "Running read-only permission checks..."
printf "\n"

# EC2 — VPCs, subnets, AZs (needed for vpc module + alb module)
info "EC2 — VPCs, subnets, availability zones..."
EC2_VPC=$(aws ec2 describe-vpcs --region "$REGION" --max-items 1 2>&1 || true)
EC2_SUB=$(aws ec2 describe-subnets --region "$REGION" --max-items 1 2>&1 || true)
EC2_AZ=$(aws ec2 describe-availability-zones --region "$REGION" 2>&1 || true)
if check_denied "$EC2_VPC" || check_denied "$EC2_SUB" || check_denied "$EC2_AZ"; then
  error "EC2 read permission denied. Required: ec2:DescribeVpcs, ec2:DescribeSubnets, ec2:DescribeAvailabilityZones"
  exit 1
fi
success "EC2 read permissions OK"

# EKS — cluster operations (needed for eks module)
info "EKS — cluster operations..."
EKS_OUT=$(aws eks describe-cluster --name "preflight-nonexistent-$$" --region "$REGION" 2>&1 || true)
if check_denied "$EKS_OUT"; then
  error "EKS permission denied. Required: eks:* (DescribeCluster, CreateCluster, etc.)"
  exit 1
elif echo "$EKS_OUT" | grep -q "ResourceNotFoundException"; then
  success "EKS permissions OK"
else
  EKS_LIST=$(aws eks list-clusters --region "$REGION" 2>&1 || true)
  if check_denied "$EKS_LIST"; then
    error "EKS permission denied. Required: eks:ListClusters"
    exit 1
  fi
  success "EKS permissions OK"
fi
warning "Passing EKS checks does not guarantee node group creation — iam:PassRole and service quotas are not tested here."

# IAM — role management (needed for IRSA roles, ESO role, EBS CSI role)
info "IAM — role listing..."
IAM_OUT=$(aws iam list-roles --max-items 1 2>&1 || true)
if check_denied "$IAM_OUT"; then
  error "IAM read permission denied. Required: iam:ListRoles, iam:CreateRole, iam:PassRole"
  exit 1
fi
success "IAM read permissions OK"

# IAM — the policy that terraform apply attaches to the Engine IRSA role. The
# managed policy is not in every partition, and a custom ARN can be wrong.
if [[ "$ENABLE_ENGINE" == "true" ]]; then
  ENGINE_POLICY_ARN=$(_tfvars_get "engine_bedrock_policy_arn" "$TFVARS")
  ENGINE_POLICY_ARN=${ENGINE_POLICY_ARN%%#*}
  ENGINE_POLICY_ARN=${ENGINE_POLICY_ARN%\"}
  if [[ -z "$ENGINE_POLICY_ARN" ]]; then
    ENGINE_POLICY_ARN="arn:$(echo "$USER_ARN" | cut -d: -f2):iam::aws:policy/AmazonBedrockMantleInferenceAccess"
  fi
  info "IAM — Engine Bedrock policy $ENGINE_POLICY_ARN..."
  ENGINE_POLICY_OUT=$(aws iam get-policy --policy-arn "$ENGINE_POLICY_ARN" --query 'Policy.Arn' --output text 2>&1 || true)
  if check_denied "$ENGINE_POLICY_OUT"; then
    warning "iam:GetPolicy denied, so the Engine policy is not verified. terraform apply attaches it with iam:AttachRolePolicy."
  elif echo "$ENGINE_POLICY_OUT" | grep -q "NoSuchEntity"; then
    error "IAM policy $ENGINE_POLICY_ARN does not exist. Set engine_bedrock_policy_arn to a policy that grants Amazon Bedrock Mantle access."
    exit 1
  elif [[ "$ENGINE_POLICY_OUT" != "$ENGINE_POLICY_ARN" ]]; then
    warning "Could not verify the Engine policy: $ENGINE_POLICY_OUT"
  else
    success "Engine Bedrock policy found"
  fi
fi

# RDS — PostgreSQL (needed for postgres module)
info "RDS — PostgreSQL..."
RDS_OUT=$(aws rds describe-db-instances --region "$REGION" 2>&1 || true)
if check_denied "$RDS_OUT"; then
  error "RDS permission denied. Required: rds:*"
  exit 1
fi
success "RDS permissions OK"

# ElastiCache — Redis (needed for redis module)
info "ElastiCache — Redis..."
CACHE_OUT=$(aws elasticache describe-cache-clusters --region "$REGION" 2>&1 || true)
if check_denied "$CACHE_OUT"; then
  error "ElastiCache permission denied. Required: elasticache:*"
  exit 1
fi
success "ElastiCache permissions OK"

# ELBv2 — ALB (needed for alb module + ALB ingress controller)
info "ELBv2 — Application Load Balancer..."
ALB_OUT=$(aws elbv2 describe-load-balancers --region "$REGION" 2>&1 || true)
if check_denied "$ALB_OUT"; then
  error "ELBv2 permission denied. Required: elasticloadbalancing:*"
  exit 1
fi
success "ELBv2 permissions OK"

# S3 — blob storage (needed for storage module)
info "S3 — blob storage bucket..."
S3_OUT=$(aws s3api list-buckets --query 'Buckets[0]' 2>&1 || true)
if check_denied "$S3_OUT"; then
  error "S3 permission denied. Required: s3:CreateBucket, s3:PutBucketPolicy, s3:GetObject, s3:PutObject, s3:DeleteObject, s3:ListBucket"
  exit 1
fi
# Check VPC endpoint creation (needed for S3 VPC gateway endpoint in storage module)
EC2_ENDPOINTS=$(aws ec2 describe-vpc-endpoints --region "$REGION" --max-items 1 2>&1 || true)
if check_denied "$EC2_ENDPOINTS"; then
  error "ec2:DescribeVpcEndpoints denied. Required for VPC S3 gateway endpoint (storage module)."
  exit 1
fi
success "S3 + VPC endpoint permissions OK"

# SSM Parameter Store — secret management (needed for setup-env.sh + ESO)
info "SSM Parameter Store — secret management..."
SSM_OUT=$(aws ssm describe-parameters --region "$REGION" --max-items 1 2>&1 || true)
if check_denied "$SSM_OUT"; then
  error "SSM permission denied. Required: ssm:PutParameter, ssm:GetParameter, ssm:GetParametersByPath"
  error "SSM is used by setup-env.sh to store secrets and by ESO to sync them into the cluster."
  exit 1
fi
success "SSM Parameter Store permissions OK"

# ACM — TLS certificates (needed for acm TLS mode)
info "ACM — TLS certificate management..."
ACM_OUT=$(aws acm list-certificates --region "$REGION" 2>&1 || true)
if check_denied "$ACM_OUT"; then
  error "ACM permission denied. Required: acm:ListCertificates, acm:DescribeCertificate"
  exit 1
fi
success "ACM permissions OK"

if [[ -n "$ACM_DOMAIN" ]]; then
  info "Checking for ACM certificate matching: $ACM_DOMAIN"
  ZONE_APEX=$(echo "$ACM_DOMAIN" | sed -E 's/^[^.]*\.(.+)$/\1/')

  CERT_ARN=$(aws acm list-certificates --region "$REGION" \
    --query "CertificateSummaryList[?DomainName=='$ACM_DOMAIN'].CertificateArn" \
    --output text 2>/dev/null || echo "")

  if [[ -z "$CERT_ARN" && "$ZONE_APEX" != "$ACM_DOMAIN" ]]; then
    CERT_ARN=$(aws acm list-certificates --region "$REGION" \
      --query "CertificateSummaryList[?DomainName=='*.$ZONE_APEX'].CertificateArn" \
      --output text 2>/dev/null || echo "")
  fi

  if [[ -z "$CERT_ARN" ]]; then
    ALL_CERTS=$(aws acm list-certificates --region "$REGION" \
      --query "CertificateSummaryList[*].CertificateArn" --output text 2>/dev/null || echo "")
    for cert_arn in $ALL_CERTS; do
      CERT_DETAILS=$(aws acm describe-certificate --certificate-arn "$cert_arn" --region "$REGION" \
        --query "Certificate.{Domain:DomainName,SANs:SubjectAlternativeNames}" --output json 2>/dev/null || echo "{}")
      if echo "$CERT_DETAILS" | grep -q "\"$ACM_DOMAIN\"" || echo "$CERT_DETAILS" | grep -q "\"*.$ZONE_APEX\""; then
        CERT_ARN="$cert_arn"; break
      fi
    done
  fi

  if [[ -n "$CERT_ARN" ]]; then
    success "ACM certificate found: $CERT_ARN"
  else
    warning "No ACM certificate found for '$ACM_DOMAIN' in $REGION — request one before deploying with tls_certificate_source = \"acm\""
  fi
fi

# Route53 — DNS (needed for dns module; optional for basic deploys)
info "Route53 — hosted zones..."
R53_OUT=$(aws route53 list-hosted-zones 2>&1 || true)
if check_denied "$R53_OUT"; then
  error "Route53 permission denied. Required: route53:ListHostedZones, route53:ChangeResourceRecordSets"
  exit 1
fi
success "Route53 permissions OK"
ZONE_COUNT=$(aws route53 list-hosted-zones --query "HostedZones | length(@)" --output text 2>/dev/null || echo "0")
if [[ "$ZONE_COUNT" == "0" || -z "$ZONE_COUNT" ]]; then
  warning "No Route53 hosted zones found. Required only if using the dns module or custom domain."
else
  info "Found $ZONE_COUNT Route53 hosted zone(s)"
  if [[ -n "$ACM_DOMAIN" ]]; then
    ZONE_APEX=$(echo "$ACM_DOMAIN" | sed -E 's/^[^.]*\.(.+)$/\1/')
    MATCHING_ZONE=$(aws route53 list-hosted-zones \
      --query "HostedZones[?Name=='${ZONE_APEX}.'].Id" --output text 2>/dev/null || echo "")
    if [[ -n "$MATCHING_ZONE" ]]; then
      success "Route53 hosted zone found for: $ZONE_APEX"
    else
      warning "No Route53 zone found for '$ZONE_APEX'"
    fi
  fi
fi

# WAFv2 — optional
info "WAFv2 — optional, for production WAF coverage..."
WAF_OUT=$(aws wafv2 list-web-acls --scope REGIONAL --region "$REGION" 2>&1 || true)
if check_denied "$WAF_OUT"; then
  warning "WAFv2 permission denied (optional — not required for basic deployment)"
else
  success "WAFv2 permissions OK (optional)"
fi

# ── Deployment name check ─────────────────────────────────────────────────────
# These names have no random suffix, so a second deployment with the same name fails partway through apply.
# setup-env.sh is worse: it finds the first deployment's SSM parameters under that name and loads them without an error.
printf "\n"
# setup-env.sh sets TF_VAR_environment, so resolve the names the way it does. Keep the two in step.
# _tfvars_get keeps a trailing "# comment" after the closing quote, so cut there.
NAME_PREFIX=$(_tfvars_get "name_prefix" "$TFVARS")
NAME_PREFIX=${NAME_PREFIX%%\"*}
TFVARS_ENVIRONMENT=$(_tfvars_get "environment" "$TFVARS")
TFVARS_ENVIRONMENT=${TFVARS_ENVIRONMENT%%\"*}
ENVIRONMENT=${TFVARS_ENVIRONMENT:-${LANGSMITH_ENV:-dev}}
if [[ -z "$NAME_PREFIX" ]]; then
  error "name_prefix is not set in terraform.tfvars. Every resource name starts with it."
  exit 1
fi
BASE_NAME="${NAME_PREFIX}-${ENVIRONMENT}"
# setup-env.sh builds the SSM path from terraform.tfvars alone, so without environment there the path ends in a hyphen.
SSM_PATH="/langsmith/${NAME_PREFIX}-${TFVARS_ENVIRONMENT}/"
if [[ -z "$TFVARS_ENVIRONMENT" ]]; then
  warning "environment is not set in terraform.tfvars, so resources are named '$BASE_NAME' but setup-env.sh keeps secrets under $SSM_PATH. For a new deployment, set environment first."
fi
info "Checking that the deployment name '$BASE_NAME' is free in account $ACCOUNT_ID..."

# Prints the raw state.
# Before make init, terraform state pull fails because the modules are not installed, even when nothing was ever applied.
# Unless something points to state kept elsewhere, the answer is then the default local file, or no state at all.
_raw_state() {
  local dir="$SCRIPT_DIR/.."
  terraform -chdir="$dir" state pull </dev/null 2>/dev/null && return 0
  [[ -z "${TF_WORKSPACE:-}${TF_DATA_DIR:-}" ]] || return 1
  [[ ! -e "$dir/terraform.tfstate.d" && ! -e "$dir/.terraform/environment" && ! -e "$dir/.terraform/terraform.tfstate" ]] || return 1
  if grep -qsE '^[^#]*(backend[[:space:]]+"|cloud[[:space:]]*\{|"(backend|cloud)"[[:space:]]*:)' "$dir"/*.tf "$dir"/*.tf.json; then
    return 1
  fi
  [[ ! -e "$dir/terraform.tfstate" ]] || cat "$dir/terraform.tfstate"
}

# Prints "<type> <arn>" for each resource this state manages now, leaving out data sources and deposed objects.
# State holds credentials, so it is piped straight into the parser: it never reaches a shell variable, a temporary file, or a bash -x trace.
_state_ids() {
  _raw_state | python3 -c '
import json, sys
raw = sys.stdin.read()
if raw.strip():
    for resource in json.loads(raw)["resources"]:
        if resource["mode"] != "managed":
            continue
        for instance in resource["instances"]:
            value = (instance.get("attributes") or {}).get("arn")
            if value and not instance.get("deposed"):
                print(resource["type"], value)
' 2>/dev/null
}

# Empty output with exit 0 means nothing has been applied yet.
# A failure means ownership is unknown: a remote backend before make init, state that does not parse, or no python3.
STATE_READABLE=true
# After backend.hcl is added or edited, Terraform reads the old location until the next make init, so that state does not count as readable.
if ! INFRA_DIR="$SCRIPT_DIR/.." bash "$SCRIPT_DIR/backend-check.sh" >/dev/null 2>&1 \
  || ! STATE_IDS=$(_state_ids); then
  STATE_IDS=""
  STATE_READABLE=false
fi

NAMES_TAKEN=0
NAMES_OWNED=0
NAMES_UNKNOWN=0

# _report_taken <label> <name> <resource type> <arn>
# Compares the arn because it also carries the account and region, so the same name elsewhere is not taken for this deployment's.
_report_taken() {
  if grep -qxF -- "$3 $4" <<< "$STATE_IDS"; then
    success "$1 '$2' belongs to this deployment (tracked in Terraform state)"
    NAMES_OWNED=$((NAMES_OWNED + 1))
  elif [[ "$STATE_READABLE" == "false" ]]; then
    warning "$1 '$2' already exists, and Terraform state could not be read to tell whether it is this deployment's."
    NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  else
    error "$1 '$2' already exists and is not in this deployment's Terraform state."
    NAMES_TAKEN=$((NAMES_TAKEN + 1))
  fi
}

# _check_name <label> <name> <resource type> <not-found error code> <aws args that print the ARN...>
_check_name() {
  local label="$1" name="$2" type="$3" not_found="$4" errfile err out rc=0
  shift 4
  errfile="$(mktemp)"
  out=$(aws "$@" --output text 2>"$errfile") || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if [[ "$rc" -eq 0 && "$out" == arn:* ]]; then
    _report_taken "$label" "$name" "$type" "$out"
  elif [[ "$rc" -eq 0 ]] || ! grep -qF "($not_found)" <<< "$err"; then
    warning "Could not check whether the $label name '$name' is free: $(grep -m1 . <<< "$err" || echo "unexpected response")"
    NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  fi
}

_check_name "EKS cluster" "${BASE_NAME}-eks" aws_eks_cluster ResourceNotFoundException \
  eks describe-cluster --region "$REGION" --name "${BASE_NAME}-eks" --query cluster.arn
_check_name "RDS instance" "${BASE_NAME}-pg" aws_db_instance DBInstanceNotFound \
  rds describe-db-instances --region "$REGION" --db-instance-identifier "${BASE_NAME}-pg" --query 'DBInstances[0].DBInstanceArn'
_check_name "ElastiCache replication group" "${BASE_NAME}-redis" aws_elasticache_replication_group ReplicationGroupNotFoundFault \
  elasticache describe-replication-groups --region "$REGION" --replication-group-id "${BASE_NAME}-redis" --query 'ReplicationGroups[0].ARN'
# IAM is account-wide, so this also catches a deployment with the same name in another region.
_check_name "IAM role" "${BASE_NAME}-eso" aws_iam_role NoSuchEntity \
  iam get-role --role-name "${BASE_NAME}-eso" --query Role.Arn

# setup-env.sh writes these before the first apply, so finding them without any infrastructure is normal on a first run and only worth a warning.
# Only the parameter names are printed, and the values are never decrypted.
if [[ "$NAMES_TAKEN" -eq 0 && "$NAMES_OWNED" -eq 0 ]]; then
  if ! _ssm_names=$(aws ssm get-parameters-by-path --region "$REGION" --path "${SSM_PATH}" \
    --recursive --query 'Parameters[].Name' --output text 2>/dev/null); then
    warning "Could not check for existing SSM parameters under ${SSM_PATH} (needs ssm:GetParametersByPath)."
    NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  elif [[ "$_ssm_names" == */langsmith/* ]]; then
    warning "SSM already holds parameters under ${SSM_PATH}, and setup-env.sh will reuse them."
    warning "  Expected if you already ran setup-env.sh for this deployment. Otherwise they are left over or belong to another one, so choose a different name_prefix."
    NAMES_UNKNOWN=$((NAMES_UNKNOWN + 1))
  fi
fi

if [[ "$NAMES_TAKEN" -gt 0 ]]; then
  error "  If it is another deployment: set a different name_prefix or environment in terraform.tfvars."
  error "  If it is this deployment: reconnect its original Terraform state and select the right workspace. For remote state, set infra/backend.hcl and run make init. For local state, restore the original terraform.tfstate, because make init cannot recreate it."
  error "  Do not source setup-env.sh until this is resolved: it would load the existing deployment's secrets."
  error "Preflight failed: the deployment name '$BASE_NAME' is already in use."
  exit 1
elif [[ "$STATE_READABLE" == "false" && "$NAMES_UNKNOWN" -gt 0 ]]; then
  warning "  Run make init so Terraform can read its state, check that python3 is installed, then rerun make preflight before you source setup-env.sh."
elif [[ "$NAMES_OWNED" -eq 0 && "$NAMES_UNKNOWN" -eq 0 ]]; then
  success "Deployment name '$BASE_NAME' is free"
fi

# ── Resource creation tests ───────────────────────────────────────────────────
printf "\n"

if [[ "$SKIP_RESOURCE_TESTS" == "true" ]]; then
  info "Skipping resource creation tests (--skip_resource_tests)."
  success "Preflight complete (resource tests skipped)."
  exit 0
fi

if [[ "$CREATE_TEST_RESOURCES" == "false" ]]; then
  info "Read-only checks passed. Run with --create-test-resources to also validate resource creation permissions."
  success "Preflight complete!"
  exit 0
fi

# ── Cleanup trap (only registered when creating real resources) ───────────────
cleanup() {
  info "Cleaning up test resources..."
  for _ in {1..3}; do
    [[ -n "${TEST_SG_ID:-}" ]] && aws ec2 delete-security-group --group-id "$TEST_SG_ID" --region "$REGION" 2>/dev/null && break || sleep 2
  done
  for _ in {1..3}; do
    [[ -n "${TEST_SUBNET_ID:-}" ]] && aws ec2 delete-subnet --subnet-id "$TEST_SUBNET_ID" --region "$REGION" 2>/dev/null && break || sleep 2
  done
  for _ in {1..3}; do
    [[ -n "${TEST_VPC_ID:-}" ]] && aws ec2 delete-vpc --vpc-id "$TEST_VPC_ID" --region "$REGION" 2>/dev/null && break || sleep 2
  done
  [[ -n "${TEST_ROLE_NAME:-}" ]] && aws iam delete-role --role-name "$TEST_ROLE_NAME" 2>/dev/null || true
}
trap cleanup EXIT

if [[ "$NON_INTERACTIVE" == "false" ]]; then
  printf "\n"
  warning "This will create and immediately delete: VPC, Subnet, Security Group, IAM Role."
  read -p "Continue? (y/n): " -n 1 -r; printf "\n"
  [[ ! $REPLY =~ ^[Yy]$ ]] && { info "Cancelled."; exit 0; }
fi

info "Running resource creation tests..."

VPC_CREATED=false
for attempt in {1..3}; do
  RANDOM_SUFFIX=$(( (RANDOM % 250) + 1 ))
  TEST_CIDR="10.254.${RANDOM_SUFFIX}.0/28"
  info "Creating test VPC with CIDR $TEST_CIDR (attempt $attempt/3)..."
  VPC_OUT=$(aws ec2 create-vpc --cidr-block "$TEST_CIDR" --region "$REGION" \
    --query 'Vpc.VpcId' --output text 2>&1) || {
    if echo "$VPC_OUT" | grep -qi "InvalidVpc.Range\|overlap\|conflict" && [[ $attempt -lt 3 ]]; then
      warning "CIDR conflict, retrying..."; continue
    fi
    error "Failed to create VPC. Required: ec2:CreateVpc"; exit 1
  }
  TEST_VPC_ID="$VPC_OUT"; VPC_CREATED=true
  success "VPC created: $TEST_VPC_ID"; break
done
[[ "$VPC_CREATED" == "false" ]] && { error "Failed to create VPC after 3 attempts."; exit 1; }

info "Creating test subnet..."
AZ=$(aws ec2 describe-availability-zones --region "$REGION" --query 'AvailabilityZones[0].ZoneName' --output text)
TEST_SUBNET_ID=$(aws ec2 create-subnet --vpc-id "$TEST_VPC_ID" --cidr-block "$TEST_CIDR" \
  --availability-zone "$AZ" --region "$REGION" --query 'Subnet.SubnetId' --output text 2>/dev/null) || {
  error "Failed to create subnet. Required: ec2:CreateSubnet"; exit 1
}
success "Subnet created: $TEST_SUBNET_ID"

info "Creating test security group..."
TEST_SG_ID=$(aws ec2 create-security-group \
  --group-name "preflight-test-sg-$$" \
  --description "LangSmith preflight test — will be deleted" \
  --vpc-id "$TEST_VPC_ID" --region "$REGION" \
  --query 'GroupId' --output text 2>/dev/null) || {
  error "Failed to create security group. Required: ec2:CreateSecurityGroup"; exit 1
}
success "Security group created: $TEST_SG_ID"

info "Creating test IAM role..."
TEST_ROLE_NAME="preflight-test-role-$$"
TRUST_POLICY='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
aws iam create-role --role-name "$TEST_ROLE_NAME" \
  --assume-role-policy-document "$TRUST_POLICY" --output text >/dev/null 2>&1 || {
  error "Failed to create IAM role. Required: iam:CreateRole"; exit 1
}
success "IAM role created: $TEST_ROLE_NAME"

info "All test resources will be cleaned up on exit..."
printf "\n"
success "Preflight complete! All permissions verified. You are ready to run 'terraform apply'."
