#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# backend-check.sh — Refuses to run Terraform against the wrong state location.
# make plan, make apply, make destroy and make quickdeploy run it first.
#
# Terraform does not read infra/backend.hcl on plan or apply, only on init. So after
# backend.hcl is added, or edited, until the next successful make init, Terraform
# still uses the location from the last init, and the plan or apply goes to the old
# state while the operator thinks the bucket is in use.
#
# tf-init.sh writes infra/backend_override.tf on every init and, when the init fails,
# sets it back to an old time. So "backend.hcl is newer than the override, or the
# override is missing" means no successful init has used the current backend.hcl.
# Without backend.hcl this does nothing.
set -euo pipefail

INFRA_DIR="${INFRA_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BACKEND_HCL="$INFRA_DIR/backend.hcl"
OVERRIDE_TF="$INFRA_DIR/backend_override.tf"

[[ -f "$BACKEND_HCL" ]] || exit 0
if [[ -f "$OVERRIDE_TF" && ! "$BACKEND_HCL" -nt "$OVERRIDE_TF" ]]; then
  exit 0
fi

echo "ERROR: infra/backend.hcl exists, but no successful terraform init has used it yet:" >&2
echo "       it was added, or changed, or the last init failed." >&2
echo "       Terraform would keep using the state location from the last init." >&2
echo "       Initialize again first (add ARGS=\"-migrate-state\" to move existing state):" >&2
echo "         make init ARGS=\"-migrate-state\"" >&2
exit 1
