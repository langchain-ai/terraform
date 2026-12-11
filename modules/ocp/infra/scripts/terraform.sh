#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# terraform.sh — terraform in infra/, with guards for this module's apply sequence.
#
# Usage (from the module root):
#   make plan | make apply | make apply-cluster | make destroy | make tf ARGS="..."
#
# Secrets reach Terraform through infra/secrets.auto.tfvars (read automatically), so
# nothing is exported here. Guards:
#   apply   — refuses a full apply before Apply 1 has written the kubeconfig: a bare
#             `terraform apply` on a fresh environment does not converge (CLAUDE.md,
#             "The three-apply sequence").
#   destroy — warns when the LangSmith release is still installed (make uninstall
#             first, TEARDOWN.md steps 1-4).

if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then
  echo "ERROR: run this script, do not source it: ${BASH_SOURCE[0]}" >&2
  return 1
fi
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"
_resolve_kubeconfig

cmd="${1:-}"

# True when the args already carry -target (Apply 1, or a deliberate targeted run).
_has_target() {
  local a
  for a in "$@"; do [[ "$a" == -target=* || "$a" == -target ]] && return 0; done
  return 1
}

case "$cmd" in
  apply|plan)
    if ! _has_target "$@" && [[ ! -f "$GENERATED_DIR/kubeconfig" ]]; then
      fail "No kubeconfig at generated/kubeconfig — Apply 1 has not completed."
      action "Run make apply-cluster first (Apply 1: -target=module.azure_host -target=module.k8s_cluster)."
      action "A full apply on a fresh environment can't converge: the kubernetes/helm providers"
      action "need the kubeconfig file Apply 1 writes. See CLAUDE.md, \"The three-apply sequence\"."
      exit 1
    fi
    ;;
  destroy)
    if _cluster_reachable && helm status langsmith -n langsmith >/dev/null 2>&1; then
      warn "Helm release langsmith is still installed in namespace langsmith."
      warn "Run make uninstall first (TEARDOWN.md steps 1-4) so the namespace and its PVCs"
      warn "don't hang Terraform's namespace deletion."
      _confirm "Destroy anyway?" || { echo "  Aborted."; exit 1; }
    fi
    info "After a failed/aborted build, terraform destroy does not remove the KVM guests"
    info "on the host VM — see TEARDOWN.md. Destroying the whole VM (module.azure_host) does."
    ;;
esac

exec terraform -chdir="$INFRA_DIR" "$@"
