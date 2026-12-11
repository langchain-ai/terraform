#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _common.sh — Shared helpers for the OCP LangSmith scripts.
#
# Usage: source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_common.sh"
#
# Provides:
#   INFRA_DIR, MODULE_DIR, HELM_DIR, VALUES_DIR, GENERATED_DIR, SECRETS_TFVARS
#   _parse_tfvar <key>          — Read a NON-secret value from terraform.auto.tfvars
#   _tfvar_is_true <key>        — Return 0 if that value is true
#   _secret_tfvar_set <key>     — Return 0 if secrets.auto.tfvars sets <key> to a non-empty value
#                                 (never prints the value)
#   _resolve_kubeconfig         — Export KUBECONFIG for this module's cluster
#   _apps_domain                — apps.<project>.<dns_zone_name>
#   _langsmith_host             — tfvars hostname, else langsmith.<apps domain>
#   _cluster_reachable          — Return 0 if the API server answers within 10s
#   Color helpers: _bold, _green, _red, _yellow, _cyan, _dim
#   Status helpers: pass, warn, fail, skip, info, header, action
#
# Sourced, not executed: it sets no shell options of its own.
# shellcheck disable=SC2034  # variables below are used by the scripts that source this

# ── Paths ────────────────────────────────────────────────────────────────────
# Assumes this script lives in infra/scripts/. Consumers elsewhere (helm/scripts/)
# source it by path; every path below is derived from this file's own location.
_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${INFRA_DIR:-$(cd "$_COMMON_DIR/.." && pwd)}"
MODULE_DIR="$(cd "$INFRA_DIR/.." && pwd)"
HELM_DIR="$MODULE_DIR/helm"
VALUES_DIR="$HELM_DIR/values"
# Where module.k8s_cluster writes kubeconfig + kubeadmin-password
# (infra/modules/k8s-cluster/locals.tf: ${path.module}/../../../generated).
GENERATED_DIR="$MODULE_DIR/generated"
SECRETS_TFVARS="$INFRA_DIR/secrets.auto.tfvars"
LOGS_DIR="$INFRA_DIR/logs"

# Non-secret config file. The live module uses terraform.auto.tfvars; a plain
# terraform.tfvars is accepted as a fallback.
_tfvars_file() {
  if [[ -f "$INFRA_DIR/terraform.auto.tfvars" ]]; then
    echo "$INFRA_DIR/terraform.auto.tfvars"
  else
    echo "$INFRA_DIR/terraform.tfvars"
  fi
}

# ── terraform.auto.tfvars parser ─────────────────────────────────────────────
# Single-line values only. Quoted strings are cut at the closing quote; bare
# values (booleans, numbers) at an inline #. Prints nothing if the key is unset.
# Never point this at secrets.auto.tfvars: callers print what it returns.
_parse_tfvar() {
  awk -v key="$1" '
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      if (substr($0, 1, 1) == "\"") { sub(/^"/, ""); sub(/".*$/, "") }
      else { sub(/#.*$/, ""); gsub(/[[:space:]]+$/, "") }
      print; exit
    }
  ' "$(_tfvars_file)" 2>/dev/null || true
}

_tfvar_is_true() {
  [[ "$(_parse_tfvar "$1")" == "true" ]]
}

# Return 0 if secrets.auto.tfvars assigns <key> something other than "" — a quoted
# string, a heredoc, or a bare value. Reads the file but never prints any value.
_secret_tfvar_set() {
  [[ -f "$SECRETS_TFVARS" ]] || return 1
  awk -v key="$1" '
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "")
      found = 1
      if ($0 == "\"\"" || $0 == "") exit 1
      exit 0
    }
    END { if (!found) exit 1 }
  ' "$SECRETS_TFVARS"
}

# ── Cluster helpers ──────────────────────────────────────────────────────────
# KUBECONFIG is pinned to the file Apply 1 writes, NOT inherited from your shell,
# so a stray KUBECONFIG pointing at some other cluster can't be deployed to by
# accident. Set OCP_KUBECONFIG to use a different file deliberately (for example an
# existing cluster, see EXISTING_CLUSTER_INSTALL.md).
_resolve_kubeconfig() {
  KUBECONFIG="${OCP_KUBECONFIG:-$GENERATED_DIR/kubeconfig}"
  export KUBECONFIG
}

_cluster_reachable() {
  [[ -f "${KUBECONFIG:-}" ]] || return 1
  oc --request-timeout=10s whoami >/dev/null 2>&1
}

# apps.<cluster_name>.<base_domain>; the module passes project as cluster_name and
# dns_zone_name as base_domain (infra/main.tf, module "k8s_cluster").
_apps_domain() {
  local project zone
  project="$(_parse_tfvar project)"
  zone="$(_parse_tfvar dns_zone_name)"
  [[ -n "$project" && -n "$zone" ]] || return 1
  echo "apps.${project}.${zone}"
}

_langsmith_host() {
  local host domain
  host="$(_parse_tfvar hostname)"
  if [[ -n "$host" ]]; then
    echo "$host"
    return 0
  fi
  domain="$(_apps_domain)" || return 1
  echo "langsmith.${domain}"
}

# Exact chart version pinned for the LangSmith release (CLAUDE.md, "Chart versioning").
LANGSMITH_CHART_VERSION_DEFAULT="0.18.23"
KEDA_CHART_VERSION_DEFAULT="2.20.1"

# Reject ranges: CLAUDE.md requires an exact patch for every install/upgrade.
_require_exact_version() {
  local name="$1" ver="$2"
  if [[ ! "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "$name '$ver' is not an exact MAJOR.MINOR.PATCH version (no ~, ^, ranges or empty)."
    return 1
  fi
}

# Mode of a file, GNU stat first (BSD stat has no -c).
_file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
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

# Ask y/N unless ASSUME_YES=1. Returns 0 on yes.
_confirm() {
  [[ "${ASSUME_YES:-0}" == "1" ]] && return 0
  local reply
  printf "  %s [y/N] " "$1"
  read -r reply || return 1
  [[ "$reply" =~ ^[Yy]$ ]]
}
