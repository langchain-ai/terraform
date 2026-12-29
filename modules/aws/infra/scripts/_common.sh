#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _common.sh — Shared helpers for AWS LangSmith scripts.
#
# Usage: source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
#
# Provides:
#   _parse_tfvar <key>        — Read a value from terraform.tfvars
#   _parse_tfvar_quoted <key> [file] — Read a quoted string value, preserving spaces
#   _read_applied_flag <key> <default> — Resolve an applied boolean flag from Terraform outputs
#   _stop_if_nginx_applied    — Return 1, with the reason, while the last apply ran NGINX ingress
#   _use_cluster_kubeconfig <cluster> <region> — Export KUBECONFIG for one cluster
#   _wait_for_eso_webhook     — Wait for a ready External Secrets webhook endpoint
#   _set_tfvar <key> <value>  — Set one key in terraform.tfvars, editing only its line
#   _ssm_exists / _ssm_put    — Check or write an SSM parameter in $_region
#   _confirm <prompt>         — Yes/no prompt that defaults to no
#   _custom_ca_values_block <secret> <key>        — The config.customCa values block, or nothing
#   _custom_ca_secret_check <ns> <secret> <key>   — deploy.sh check that the CA Secret exists
#   _helm_release_listed <release> <ns>           — Print the release name if it exists in any status
#   Color helpers: _bold, _green, _red, _yellow, _cyan, _dim
#   Status helpers: pass, warn, fail, skip, info, header, action

# ── Resolve INFRA_DIR ────────────────────────────────────────────────────────
# Assumes this script lives in infra/scripts/. Consumers that live elsewhere
# (e.g. helm/scripts/) should override INFRA_DIR after sourcing.
_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${INFRA_DIR:-$_COMMON_DIR/..}"

# ── terraform.tfvars parser ──────────────────────────────────────────────────
# Handles both quoted strings (key = "value") and unquoted values (key = true / key = 42).
# Returns non-zero if the key is not found.
_parse_tfvar() {
  local key="$1"
  local tfvars_file="${INFRA_DIR}/terraform.tfvars"
  local raw val
  raw=$(grep -E "^\s*${key}\s*=" "$tfvars_file" 2>/dev/null | head -1) || return 1
  [[ -n "$raw" ]] || return 1
  # Quoted string: key = "value"
  val=$(echo "$raw" | sed -n 's/.*=[[:space:]]*"\([^"]*\)".*/\1/p' | tr -d '[:space:]')
  if [[ -z "$val" ]]; then
    # Unquoted value: key = true / key = 42 / key = {} / key = ["m5.2xlarge"]
    # Strip any trailing `# comment` BEFORE collapsing whitespace, otherwise
    # `enable_fleet = true # note` parses to `true#note` and breaks _tfvar_is_true
    # (migration issue #1).
    val=$(echo "$raw" | sed 's/.*=[[:space:]]*//; s/#.*//' | tr -d '[:space:]"[]')
  fi
  [[ -n "$val" ]] || return 1
  echo "$val"
}

# Read a quoted scalar out of a tfvars file, preserving whitespace inside the quotes.
_parse_tfvar_quoted() {
  local key="$1"
  local file="${2:-terraform.tfvars}"
  [[ "$file" == /* ]] || file="${INFRA_DIR}/${file}"
  local val
  val=$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
    "$file" 2>/dev/null | head -1)
  [[ -n "$val" ]] || return 1
  echo "$val"
}

# Returns 0 if KEY = true or "true" in terraform.tfvars.
_tfvar_is_true() {
  local val
  val=$(_parse_tfvar "$1") || return 1
  [[ "$val" == "true" ]]
}

# Edits only KEY's line (or appends it), so every other setting stays exactly as written.
_set_tfvar() {
  local _key="$1" _value="$2" _file="${INFRA_DIR}/terraform.tfvars" _tmp
  _tmp="$(mktemp)"
  if grep -qE "^[[:space:]]*${_key}[[:space:]]*=" "$_file"; then
    sed -E "s/^([[:space:]]*${_key}[[:space:]]*=).*/\1 ${_value}/" "$_file" > "$_tmp"
  else
    cat "$_file" > "$_tmp"
    printf '\n%s = %s\n' "$_key" "$_value" >> "$_tmp"
  fi
  cat "$_tmp" > "$_file"
  rm -f "$_tmp"
}

# _region is set by the calling script from terraform.tfvars.
# shellcheck disable=SC2154
_ssm_exists() {
  local _err
  _err=$(aws ssm get-parameter --region "$_region" --name "$1" --query Parameter.Name --output text 2>&1) && return 0
  [[ "$_err" == *"(ParameterNotFound)"* ]] && return 1
  # Callers use this in conditions, so returning an error would look like a missing parameter.
  echo "ERROR: SSM check for $1 failed: $_err" >&2
  exit 1
}

# Passes the value through a private temp file so it never appears in the process list or shell history.
_ssm_put() {
  local _path="$1" _value="$2" _tmp _rc=0
  _tmp="$(mktemp)"
  chmod 600 "$_tmp"
  printf '%s' "$_value" > "$_tmp"
  aws ssm put-parameter --region "$_region" --name "$_path" --type SecureString \
    --value "file://$_tmp" --overwrite --output text >/dev/null || _rc=$?
  rm -f "$_tmp"
  return $_rc
}

_confirm() {
  local _answer
  read -r -p "  $1 [y/N] " _answer
  [[ "$_answer" =~ ^[Yy] ]]
}

# Resolve a boolean flag as applied, for post-apply scripts: the gateway
# controllers (enable_envoy_gateway / enable_istio_gateway)
# and the SmithDB gates.
#
# Neither is readable from terraform.tfvars text alone. enable_envoy_gateway is
# derived in Terraform (unset means "on unless Istio was chosen"), and a
# SmithDB gate left out of tfvars takes a variable default of true. Read the
# Terraform output instead; fall back to tfvars, then to <default>, only when no
# state exists yet (pre-apply callers such as preflight).
_read_applied_flag() {
  local key="$1" default="$2" val
  val=$(terraform -chdir="$INFRA_DIR" output -raw "$key" 2>/dev/null) || val=""
  if [[ "$val" != "true" && "$val" != "false" ]]; then
    val=$(_parse_tfvar "$key") || val="$default"
  fi
  echo "$val"
}

# Prints the SmithDB ingest and query enablement gates as "<ingestion> <query>", each true or false, as Terraform resolves them for make plan.
# Terraform reads TF_VAR_*, terraform.tfvars, and the *.auto.tfvars and .json files in its own order, so no script parses them.
# A gate left out takes its variable default.
# Prints Terraform's error and returns 1 when Terraform cannot read them, such as for a value that is not true or false.
_smithdb_gates() {
  local out
  if ! out=$(echo 'format("%t %t", var.smithdb_ingestion_enabled, var.smithdb_query_enabled)' |
    terraform -chdir="$INFRA_DIR" console -no-color 2>&1); then
    echo "$out" >&2
    return 1
  fi
  # Warnings come before the value, so only the last line is the answer.
  out=$(tail -n 1 <<< "$out" | tr -d '"')
  if [[ ! "$out" =~ ^(true|false)\ (true|false)$ ]]; then
    echo "ERROR: terraform console answered \"$out\" for the SmithDB ingest and query enablement gates." >&2
    return 1
  fi
  echo "$out"
}

# 0.18 removed NGINX ingress. An enable_nginx_ingress output of true, left in
# the state by an earlier release's apply, means the install still serves
# through ingress-nginx: init-values.sh would write routing for a mode Terraform
# has not built, and deploy.sh would apply it. The first 0.18 apply drops the
# output, and terraform.tfvars then reads false or nothing.
# Prints the reason and returns 1 when the install still runs NGINX.
_stop_if_nginx_applied() {
  [[ "$(_read_applied_flag "enable_nginx_ingress" false)" == "true" ]] || return 0
  echo "ERROR: this install still runs NGINX ingress, which 0.18 removed." >&2
  echo "       Keep the previous release until it has moved to Envoy Gateway, Istio, or ALB." >&2
  echo "       See README.md, \"Moving off NGINX ingress\"." >&2
  return 1
}

# Point kubectl and helm at one cluster without touching ~/.kube/config: write
# the same per-cluster file set-kubeconfig.sh writes, and export it.
_use_cluster_kubeconfig() {
  local cluster="$1" region="$2"
  export KUBECONFIG="$HOME/.kube/langsmith-${cluster}"
  aws eks update-kubeconfig --name "$cluster" --region "$region" --alias "$cluster" --kubeconfig "$KUBECONFIG"
}

# The API server rejects every ClusterSecretStore and ExternalSecret while the
# External Secrets webhook has no ready endpoint ("failed calling webhook ... no
# endpoints available"), and the webhook can lose its endpoint after its Helm
# release reported ready. Only kubectl's stdout counts as an answer: while an
# aggregated API such as metrics.k8s.io is down, kubectl exits 0 and prints
# discovery errors on stderr. Returns 1, with kubectl's last answer and the state of
# the namespace, when no endpoint is ready within ESO_WEBHOOK_WAIT_SECONDS.
_wait_for_eso_webhook() {
  local timeout="${ESO_WEBHOOK_WAIT_SECONDS:-300}" interval="${ESO_WEBHOOK_POLL_SECONDS:-5}"
  local start=$SECONDS deadline=$((SECONDS + timeout)) ready last err waited=""
  err="$(mktemp)"
  while :; do
    if ready=$(kubectl get endpointslices -n external-secrets --request-timeout=10s \
        -l kubernetes.io/service-name=external-secrets-webhook \
        -o jsonpath='{.items[*].endpoints[?(@.conditions.ready==true)].addresses[*]}' 2>"$err"); then
      if [[ -n "$ready" ]]; then
        rm -f "$err"
        [[ -z "$waited" ]] || echo "  External Secrets webhook ready after $((SECONDS - start))s."
        return 0
      fi
      last="no ready endpoint"
    else
      last="$(<"$err")"
    fi
    if (( SECONDS >= deadline )); then
      rm -f "$err"
      {
        echo "ERROR: the External Secrets webhook was not ready after ${timeout}s, so its resources cannot be created: $last"
        echo "       Pods and EndpointSlices in external-secrets:"
        kubectl get pods,endpointslices -n external-secrets -o wide --request-timeout=10s 2>&1 \
          | sed 's/^/         /' || true
        echo "       Recent events in external-secrets:"
        kubectl get events -n external-secrets --sort-by=.metadata.creationTimestamp --request-timeout=10s 2>&1 \
          | tail -n 15 | sed 's/^/         /' || true
      } >&2
      return 1
    fi
    if [[ -z "$waited" ]]; then
      echo "  Waiting up to ${timeout}s for the External Secrets webhook to have a ready endpoint..."
      waited=1
    fi
    sleep "$interval"
  done
}

# ── AWS credential helpers ───────────────────────────────────────────────────
# Problem: AWS_CREDENTIAL_EXPIRATION (set by `eval $(aws configure export-credentials)`)
# poisons all subprocesses — even fresh inline credentials get rejected because the
# SDK sees the expired expiry timestamp and refuses to use them.
#
# Solution: _aws() strips the four stale env vars before every AWS call so the
# SDK falls through to ~/.aws/credentials (kept fresh by `hydrate-creds.sh`).
# All scripts in this repo use _aws instead of aws directly.
#
# The central credential file:
#   ~/.aws/credentials [default]  ← written by hydrate-creds.sh
#
# To refresh from any terminal:
#   infra/scripts/hydrate-creds.sh   (reads from awslogin / aws configure export-credentials)
#   # or with explicit values:
#   infra/scripts/hydrate-creds.sh KEY SECRET TOKEN

_AWS_STALE_VARS=(AWS_CREDENTIAL_EXPIRATION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN)

_aws() {
  env "${_AWS_STALE_VARS[@]/#/-u }" aws "$@"
}

_kubectl() {
  env "${_AWS_STALE_VARS[@]/#/-u }" kubectl "$@"
}

_helm() {
  env "${_AWS_STALE_VARS[@]/#/-u }" helm "$@"
}

_terraform() {
  env "${_AWS_STALE_VARS[@]/#/-u }" terraform "$@"
}

# ── Color helpers ────────────────────────────────────────────────────────────
_bold()  { printf '\033[1m%s\033[0m' "$*"; }
_green() { printf '\033[32m%s\033[0m' "$*"; }
_red()   { printf '\033[31m%s\033[0m' "$*"; }
_yellow(){ printf '\033[33m%s\033[0m' "$*"; }
_cyan()  { printf '\033[0;36m%s\033[0m' "$*"; }
_dim()   { printf '\033[0;90m%s\033[0m' "$*"; }

# ── Status line helpers (used by status.sh, available to all) ────────────────
_RESET='\033[0m'
pass()  { printf "  \033[32m✔${_RESET}  %s\n" "$1"; }
warn()  { printf "  \033[1;33m⚠${_RESET}  %s\n" "$1"; }
fail()  { printf "  \033[31m✘${_RESET}  %s\n" "$1"; }
skip()  { printf "  \033[0;90m○${_RESET}  %s\n" "$1"; }
info()  { printf "  \033[0;36mℹ${_RESET}  %s\n" "$1"; }
header(){ printf "\n\033[1m── %s ──${_RESET}\n" "$1"; }
action(){ printf "  \033[1;33m→${_RESET}  %s\n" "$1"; }

# ── Custom CA bundle (the chart's config.customCa) ────────────────────────────

# _custom_ca_values_block <secret> <key>
# The config.customCa block that init-values.sh writes under `config:`, for endpoints
# a private CA signed. Prints nothing when no Secret is set. It starts with a newline,
# so the caller appends it to the previous line of the values heredoc.
_custom_ca_values_block() {
  local _secret="${1:-}" _key="${2:-ca.crt}"
  [[ -n "$_secret" ]] || return 0
  printf '\n  customCa:\n    secretName: "%s"\n    secretKey: "%s"' "$_secret" "$_key"
}

# _custom_ca_secret_check <namespace> <secret> <key>
# deploy.sh preflight: the Secret exists in the namespace and has the key. Prints how
# to fix it and returns 1 if not. Does nothing when <secret> is empty.
_custom_ca_secret_check() {
  local _ns="$1" _secret="${2:-}" _key="${3:-ca.crt}" _keys
  [[ -n "$_secret" ]] || return 0
  # Only NotFound means "missing". Expired credentials, a wrong context or missing RBAC
  # are not, so those print kubectl's own message instead of a create command that
  # would fail or that the Secret already satisfies.
  if ! _keys=$(kubectl get secret "$_secret" -n "$_ns" -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}' 2>&1); then
    if [[ "$_keys" == *"(NotFound)"* ]]; then
      fail "langsmith_custom_ca_secret_name = \"${_secret}\" but that Secret is missing in namespace ${_ns}. Create it from your root and intermediate certificates:"
      echo "      kubectl -n ${_ns} create secret generic ${_secret} --from-file=${_key}=ca-bundle.pem"
    else
      fail "Could not read Secret ${_secret} in namespace ${_ns}: ${_keys}"
    fi
    return 1
  fi
  # kubectl can exit 0 and still write a warning to stderr (an aggregated API such as
  # metrics.k8s.io is down), and 2>&1 puts it ahead of the keys: flatten the lines so
  # the first key still follows a space.
  _keys="${_keys//$'\n'/ }"
  if [[ " ${_keys} " != *" ${_key} "* ]]; then
    fail "Secret ${_secret} has no key ${_key} (it has: ${_keys% }). Set langsmith_custom_ca_secret_key, or re-create the Secret."
    return 1
  fi
  pass "CA bundle ${_secret}/${_key} found in ${_ns}"
}

# ── Helm release lookup ──────────────────────────────────────────────────────
# Prints the release name when the release exists in any status, and nothing when it does not.
# Helm 4 rejects the old -a flag, so the status flags are listed instead, and they work on Helm 3 and Helm 4 alike.
# A failed or pending release counts, so an interrupted upgrade still gets the cutover checks.
# Returns non-zero when helm cannot list the releases.
_helm_release_listed() {
  helm list --deployed --failed --pending --superseded --uninstalled --uninstalling \
    -n "$2" --filter "^${1}\$" -q
}
