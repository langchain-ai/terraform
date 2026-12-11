#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# setup-env.sh — Check and complete the inputs Terraform needs, before Apply 1.
#
# Usage (from the module root):   make setup-env
#
#   1. infra/terraform.auto.tfvars  (non-secret config) — created from
#      terraform.tfvars.example if missing; required keys checked, you edit it.
#   2. infra/secrets.auto.tfvars    (gitignored, mode 600) — every secret variable in
#      infra/variables.tf. A key that is already set is kept, never rotated (rotating
#      langsmith_api_key_salt / langsmith_jwt_secret invalidates every API key and
#      session). A missing key is filled from, in order:
#        TF_VAR_<name> in your environment
#        a file (ssh key pair at SSH_KEY_PATH, pull secret at PULL_SECRET_PATH)
#        a generator (salts, Fernet keys, JWKs)
#        a hidden prompt (license key, initial admin password)
#
# Executed, not sourced: Terraform reads *.auto.tfvars by itself, so nothing needs
# exporting into your shell. Values are never printed.
#
# Non-interactive use: export TF_VAR_langsmith_license_key and
# TF_VAR_langsmith_admin_password before running.

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  echo "ERROR: run this script, do not source it: ${BASH_SOURCE[0]}" >&2
  return 1
fi
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

SSH_KEY_PATH="${SSH_KEY_PATH:-${HOME}/.ssh/id_rsa}"
PULL_SECRET_PATH="${PULL_SECRET_PATH:-${INFRA_DIR}/pull-secret.txt}"

for bin in openssl python3; do
  command -v "$bin" >/dev/null || { fail "$bin is required"; exit 1; }
done

_errors=0

# ── 1. Non-secret config ─────────────────────────────────────────────────────
header "1. Config → $(_tfvars_file | sed "s|$MODULE_DIR/||")"

if [[ ! -f "$INFRA_DIR/terraform.auto.tfvars" && ! -f "$INFRA_DIR/terraform.tfvars" ]]; then
  cp "$INFRA_DIR/terraform.tfvars.example" "$INFRA_DIR/terraform.auto.tfvars"
  warn "Created infra/terraform.auto.tfvars from terraform.tfvars.example — edit it, then rerun."
  _errors=$((_errors + 1))
fi

# Required by infra/variables.tf (no default) or by the scripts (letsencrypt_email,
# hostname). Lists are checked for presence only.
for key in project location dns_zone_name dns_zone_resource_group_name hostname; do
  val="$(_parse_tfvar "$key")"
  if [[ -z "$val" || "$val" == *example* || "$val" == "<"* ]]; then
    fail "$key is missing or still a placeholder"
    _errors=$((_errors + 1))
  else
    pass "$key = $val"
  fi
done
for key in admin_source_cidrs app_source_cidrs; do
  if grep -Eq "^[[:space:]]*${key}[[:space:]]*=" "$(_tfvars_file)" 2>/dev/null; then
    pass "$key set"
  else
    fail "$key is missing (no default — scope it to your own IP)"
    _errors=$((_errors + 1))
  fi
done
if [[ "$(_parse_tfvar tls_certificate_source)" != "none" ]]; then
  if [[ "$(_parse_tfvar letsencrypt_email)" == *@* ]]; then
    pass "letsencrypt_email set"
  else
    fail "letsencrypt_email is missing (make cluster-issuer reads it)"
    _errors=$((_errors + 1))
  fi
fi
_kc="$(_parse_tfvar kubeconfig_path)"
if [[ "$_kc" != "../generated/kubeconfig" ]]; then
  warn "kubeconfig_path is '${_kc:-<unset, default ./generated/kubeconfig>}' — module.k8s_cluster writes ../generated/kubeconfig (relative to infra/). Set kubeconfig_path = \"../generated/kubeconfig\" unless you manage the kubeconfig yourself."
fi

# ── 2. Secrets ───────────────────────────────────────────────────────────────
header "2. Secrets → infra/secrets.auto.tfvars"

if [[ ! -f "$SECRETS_TFVARS" ]]; then
  (umask 077 && : > "$SECRETS_TFVARS")
  info "Created infra/secrets.auto.tfvars (mode 600)"
fi
chmod 600 "$SECRETS_TFVARS"

# Write KEY = "<value>" as an HCL string. The value is read from stdin (never argv)
# and JSON-escaped, which HCL accepts for quoted strings; ${ and %{ are escaped so
# HCL doesn't treat them as template sequences. An existing `key = ""` line is
# dropped first so the result has exactly one assignment.
_tfvar_put() {
  local key="$1" tmp
  tmp="$(umask 077 && mktemp "$SECRETS_TFVARS.XXXXXX")"
  awk -v key="$key" '
    !($0 ~ "^[[:space:]]*" key "[[:space:]]*=[[:space:]]*\"\"[[:space:]]*$")
  ' "$SECRETS_TFVARS" > "$tmp"
  # shellcheck disable=SC2016  # python source, not shell
  python3 -c '
import json, sys
key = sys.argv[1]
val = sys.stdin.read().rstrip("\n")
if not val.strip():
    sys.exit("empty value for " + key)
enc = json.dumps(val).replace("${", "$${").replace("%{", "%%{")
print(key + " = " + enc)
' "$key" >> "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  mv -f "$tmp" "$SECRETS_TFVARS"
}

# Generators — kept in line with modules/baremetal/infra/scripts/_common.sh.
_gen_b64()    { openssl rand -base64 32 | tr -d '\n'; }
_gen_hex32()  { openssl rand -hex 32; }
_gen_fernet() { openssl rand -base64 32 | tr '+/' '-_' | tr -d '\n'; }
_b64url_nopad() { base64 | tr -d '\n' | tr '+/' '-_' | tr -d '='; }
_gen_ed25519_jwk() {
  local tmpdir d x kid
  tmpdir="$(mktemp -d)"
  if ! openssl genpkey -algorithm ED25519 -out "$tmpdir/k.pem" >/dev/null 2>&1 \
    || ! openssl pkey -in "$tmpdir/k.pem" -outform DER -out "$tmpdir/priv.der" >/dev/null 2>&1 \
    || ! openssl pkey -in "$tmpdir/k.pem" -pubout -outform DER -out "$tmpdir/pub.der" >/dev/null 2>&1; then
    rm -rf "$tmpdir"
    return 1
  fi
  d="$(tail -c 32 "$tmpdir/priv.der" | _b64url_nopad)"
  x="$(tail -c 32 "$tmpdir/pub.der" | _b64url_nopad)"
  rm -rf "$tmpdir"
  kid="${1:-sandbox-callback}-$(openssl rand -hex 8)"
  printf '{"kty":"OKP","crv":"Ed25519","alg":"EdDSA","use":"sig","kid":"%s","x":"%s","d":"%s"}' "$kid" "$x" "$d"
}
_gen_signing_jwks() { printf '{"keys":[%s]}' "$(_gen_ed25519_jwk langsmith-signing)"; }

# Validators print a reason and return 1 on reject.
_valid_license() {
  [[ -n "$1" && "$1" != *[[:space:]]* ]] || { echo "empty or contains whitespace"; return 1; }
}
_valid_admin_password() {
  local symbols='!#$%()+,-./:?@[\]^_{~}'
  (( ${#1} >= 12 )) || { echo "shorter than 12 characters"; return 1; }
  [[ "$1" == *["$symbols"]* ]] || { echo "needs at least one of $symbols"; return 1; }
}

# _ensure KEY SOURCE [ARG]
#   SOURCE: gen:<function> | prompt:<validator> | file:<path> | value:<literal>
_ensure() {
  local key="$1" source="$2" arg="${3:-}" envvar="TF_VAR_$1" val reason
  if _secret_tfvar_set "$key"; then
    skip "$key already set (kept)"
    return 0
  fi
  if [[ -n "${!envvar:-}" ]]; then
    printf '%s' "${!envvar}" | _tfvar_put "$key"
    pass "$key stored (from \$$envvar)"
    return 0
  fi
  case "$source" in
    gen:*)
      val="$("${source#gen:}")" || { fail "generator for $key failed"; return 1; }
      printf '%s' "$val" | _tfvar_put "$key"
      pass "$key generated and stored"
      ;;
    value:*)
      printf '%s' "${source#value:}" | _tfvar_put "$key"
      pass "$key set to default '${source#value:}'"
      ;;
    file:*)
      local path="${source#file:}"
      if [[ -f "$path" ]]; then
        _tfvar_put "$key" < "$path"
        pass "$key stored (from ${path/#$HOME/\~})"
      else
        fail "$key not set and ${path/#$HOME/\~} not found${arg:+ — $arg}"
        return 1
      fi
      ;;
    prompt:*)
      if [[ ! -t 0 ]]; then
        fail "$key is not set and stdin is not a terminal; export $envvar and rerun."
        return 1
      fi
      local attempt=0
      while true; do
        attempt=$((attempt + 1))
        printf '  %s: ' "$arg"
        read -rs val
        echo
        if reason="$("${source#prompt:}" "$val")"; then break; fi
        warn "Rejected: $reason"
        (( attempt < 3 )) || { fail "$key still invalid after 3 attempts; nothing stored."; return 1; }
      done
      printf '%s' "$val" | _tfvar_put "$key"
      pass "$key stored"
      ;;
  esac
}

_try() { "$@" || _errors=$((_errors + 1)); }

# Apply 1 inputs. local-preflight.sh (make preflight) can generate the RSA key pair
# and validates the pull secret's shape.
if [[ -f "$SSH_KEY_PATH.pub" ]] && ! ssh-keygen -l -f "$SSH_KEY_PATH.pub" 2>/dev/null | grep -qi RSA; then
  fail "$SSH_KEY_PATH.pub is not RSA — Azure's admin_ssh_key rejects ed25519. Set SSH_KEY_PATH to an RSA key."
  _errors=$((_errors + 1))
else
  _try _ensure ssh_public_key "file:$SSH_KEY_PATH.pub" "run make preflight to generate one, or set SSH_KEY_PATH"
  _try _ensure ssh_private_key "file:$SSH_KEY_PATH" "run make preflight to generate one, or set SSH_KEY_PATH"
fi
if [[ -f "$PULL_SECRET_PATH" ]] && ! python3 -c 'import json,sys; sys.exit(0 if "auths" in json.load(open(sys.argv[1])) else 1)' "$PULL_SECRET_PATH" 2>/dev/null; then
  fail "$PULL_SECRET_PATH does not parse as a pull secret (no top-level \"auths\")"
  _errors=$((_errors + 1))
else
  _try _ensure pull_secret "file:$PULL_SECRET_PATH" "download it from https://console.redhat.com/openshift/install/pull-secret"
fi

# LangSmith Helm overlay inputs (rendered to helm/values/langsmith-secrets.auto.yaml).
_try _ensure langsmith_license_key "prompt:_valid_license" "LangSmith license key (input hidden)"
_try _ensure langsmith_admin_password "prompt:_valid_admin_password" 'Initial org admin password (input hidden; >= 12 chars, one of !#$%()+,-./:?@[]^_{~})'
_try _ensure langsmith_api_key_salt "gen:_gen_b64"
_try _ensure langsmith_jwt_secret "gen:_gen_b64"
_try _ensure langsmith_insights_encryption_key "gen:_gen_fernet"
_try _ensure langsmith_polly_encryption_key "gen:_gen_fernet"
_try _ensure langsmith_fleet_encryption_key "gen:_gen_fernet"
_try _ensure langsmith_engine_encryption_key "gen:_gen_fernet"
_try _ensure langsmith_engine_usage_signing_secret "gen:_gen_hex32"
_try _ensure langsmith_sandboxes_callback_signing_jwk "gen:_gen_ed25519_jwk"
_try _ensure langsmith_sandboxes_service_auth_secret "gen:_gen_b64"
_try _ensure langsmith_signing_jwks "gen:_gen_signing_jwks"
# Not secret; must match jwtIssuer in helm/values/langsmith-auth-proxy-values.yaml.
_try _ensure langsmith_llm_auth_proxy_issuer "value:langsmith"

_mode="$(_file_mode "$SECRETS_TFVARS")"
[[ "$_mode" == "600" ]] || warn "secrets.auto.tfvars has mode $_mode — run: chmod 600 $SECRETS_TFVARS"

echo ""
if (( _errors > 0 )); then
  fail "$_errors item(s) need attention — fix them and rerun make setup-env."
  exit 1
fi
pass "Inputs complete. Back up infra/secrets.auto.tfvars somewhere safe."
action "Next: make preflight → make init → make apply-cluster"
