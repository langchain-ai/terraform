#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# upgrade-guard.sh checks Terraform state before make apply or make quickdeploy.
#
# A new install (no state) passes.
# A failed read of the state refuses, because it cannot show the apply is safe.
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
[[ -n "$_state" ]] || exit 0
