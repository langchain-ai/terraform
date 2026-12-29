#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _common.sh — Shared helpers for GCP LangSmith scripts.
#
# Usage: source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
#
# Provides:
#   _parse_tfvar <key>        — Read a value from terraform.tfvars
#   _tfvar_is_true <key>      — Return 0 if tfvar == true
#   _set_tfvar <key> <value>  — Set one key in terraform.tfvars, editing only its line
#   _confirm <prompt>         — Yes/no prompt that defaults to no
#   _custom_ca_values_block <secret> <key>       — The config.customCa values block, or nothing
#   _custom_ca_secret_check <ns> <secret> <key>  — Check that the CA Secret exists and has the key
#   _custom_ca_values_check <ns> <values file>...  — deploy.sh check of the CA Secret that the values name
#   Color helpers: _bold, _green, _red, _yellow, _cyan, _dim
#   Status helpers: pass, warn, fail, skip, info, header, action

# ── Resolve INFRA_DIR ────────────────────────────────────────────────────────
# Assumes this script lives in infra/scripts/. Consumers that live elsewhere
# should override INFRA_DIR after sourcing.
_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${INFRA_DIR:-$_COMMON_DIR/..}"

# ── terraform.tfvars parser ──────────────────────────────────────────────────
# Values are cut at the closing quote (quoted strings, which may contain a
# literal #) or at an inline # (bare booleans and numbers). The previous
# grep/sed pair kept trailing comments, so `enable_smithdb = true  # step 9`
# compared as "true#step9" and read as false. Keep this function identical to
# the copies in helm/scripts/uninstall.sh, preflight.sh and setup-env.sh.
_parse_tfvar() {
  awk -v key="$1" '
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      if (substr($0, 1, 1) == "\"") { sub(/^"/, ""); sub(/".*$/, "") }
      else { sub(/#.*$/, ""); gsub(/[[:space:]]+$/, "") }
      print; exit
    }
  ' "$INFRA_DIR/terraform.tfvars" 2>/dev/null || true
}

# Parse a boolean tfvar (unquoted true/false). Returns 0 for true, 1 for false.
_tfvar_is_true() {
  [[ "$(_parse_tfvar "$1")" == "true" ]]
}

# Replace the first uncommented `key = ...` line in terraform.tfvars, or append
# one, so every other setting stays exactly as written. `cat >`, not mv, keeps
# the file permissions.
_set_tfvar() {
  local _key="$1" _value="$2" _file="$INFRA_DIR/terraform.tfvars" _tmp
  _tmp="$(mktemp)"
  if awk -v key="$_key" -v value="$_value" '
    !done && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { print key " = " value; done = 1; next }
    { print }
    END { exit done ? 0 : 3 }
  ' "$_file" > "$_tmp"; then
    cat "$_tmp" > "$_file"
  else
    [[ -s "$_file" && -n "$(tail -c 1 "$_file")" ]] && printf '\n' >> "$_file"
    printf '%s = %s\n' "$_key" "$_value" >> "$_file"
  fi
  rm -f "$_tmp"
}

_confirm() {
  local _answer
  read -r -p "  $1 [y/N] " _answer
  [[ "$_answer" =~ ^[Yy] ]]
}

# ── Color helpers ────────────────────────────────────────────────────────────
_bold()  { printf '\033[1m%s\033[0m' "$*"; }
_green() { printf '\033[32m%s\033[0m' "$*"; }
_red()   { printf '\033[31m%s\033[0m' "$*"; }
_yellow(){ printf '\033[33m%s\033[0m' "$*"; }
_cyan()  { printf '\033[0;36m%s\033[0m' "$*"; }
_dim()   { printf '\033[0;90m%s\033[0m' "$*"; }

# ── Status line helpers ──────────────────────────────────────────────────────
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
# Prints the customCa block that init-values.sh writes under `config:`, or nothing when no Secret is set.
# It starts with a newline, so the caller appends it to the previous line of the values heredoc.
_custom_ca_values_block() {
  local _secret="${1:-}" _key="${2:-ca.crt}"
  [[ -n "$_secret" ]] || return 0
  printf '\n  customCa:\n    secretName: "%s"\n    secretKey: "%s"' "$_secret" "$_key"
}

# _custom_ca_secret_check <namespace> <secret> <key>
# Returns 1, with the fix, when the namespace has no such Secret or the Secret lacks the key.
# Does nothing when <secret> is empty.
_custom_ca_secret_check() {
  local _ns="$1" _secret="${2:-}" _key="${3:-ca.crt}" _keys
  [[ -n "$_secret" ]] || return 0
  # Only NotFound means missing, so expired credentials or missing RBAC print kubectl's own message instead of a create command.
  if ! _keys=$(kubectl get secret "$_secret" -n "$_ns" -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}' 2>&1); then
    if [[ "$_keys" == *"(NotFound)"* ]]; then
      fail "The values read a CA bundle from the Secret ${_secret}, but namespace ${_ns} has none. Create it from your root and intermediate certificates, plus the public roots:"
      echo "      kubectl -n ${_ns} create secret generic ${_secret} --from-file=${_key}=ca-bundle.pem"
    else
      fail "Could not read Secret ${_secret} in namespace ${_ns}: ${_keys}"
    fi
    return 1
  fi
  # kubectl can succeed and still print a warning, which 2>&1 puts ahead of the keys, so join the lines to keep a space before the first key.
  _keys="${_keys//$'\n'/ }"
  if [[ " ${_keys} " != *" ${_key} "* ]]; then
    fail "Secret ${_secret} has no key ${_key} (it has: ${_keys% }). Re-create the Secret, or correct the key: langsmith_custom_ca_secret_key in terraform.tfvars, or config.customCa.secretKey in langsmith-values-local.yaml when you set it there."
    return 1
  fi
  pass "CA bundle ${_secret}/${_key} found in ${_ns}"
}

# _custom_ca_values_check <namespace> <values file>...
# Runs _custom_ca_secret_check on the Secret that the values name, and needs _values.sh.
# It reads the values files, not terraform.tfvars, because langsmith-values-local.yaml can name another Secret.
_custom_ca_values_check() {
  local _ns="$1" _file _secret _key
  local -a _args=()
  shift
  for _file in "$@"; do _args+=(-f "$_file"); done
  # _values_get returns 1 for an unreadable file as well as for a missing key, so a file Helm cannot read stops here.
  _values_merge /dev/null "${_args[@]}" || return 1
  _secret=$(_values_get "$@" -- config customCa secretName) || _secret=""
  [[ -n "$_secret" ]] || return 0
  _key=$(_values_get "$@" -- config customCa secretKey) || _key=""
  if [[ -z "$_key" ]]; then
    fail "The values name the CA bundle Secret ${_secret} but no key. Set config.customCa.secretKey in langsmith-values-local.yaml too, then run make init-values."
    return 1
  fi
  _custom_ca_secret_check "$_ns" "$_secret" "$_key"
}
