#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Runs on YOUR machine, before `terraform apply` — checks the two credentials
# azure_host/k8s_cluster require (ssh_public_key/ssh_private_key, pull_secret)
# and offers to fix what's missing, instead of Terraform failing on an unset
# required variable with no guidance. The 00-05-*.sh scripts are a different
# thing: those run ON the Azure host, after it exists.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SSH_KEY_PATH="${SSH_KEY_PATH:-${HOME}/.ssh/id_rsa}"
PULL_SECRET_PATH="${PULL_SECRET_PATH:-${INFRA_DIR}/pull-secret.txt}"

echo "== SSH key (must be RSA — Azure's admin_ssh_key rejects ed25519) =="
if [[ -f "${SSH_KEY_PATH}" && -f "${SSH_KEY_PATH}.pub" ]]; then
  if ssh-keygen -l -f "${SSH_KEY_PATH}.pub" 2>/dev/null | grep -qi "RSA"; then
    echo "OK: found RSA key at ${SSH_KEY_PATH}"
  else
    echo "FOUND but NOT RSA: ${SSH_KEY_PATH}.pub — Azure will reject this. Generate a separate RSA key (see below) and set SSH_KEY_PATH to it." >&2
    exit 1
  fi
else
  echo "No key found at ${SSH_KEY_PATH}."
  read -r -p "Generate a new RSA-4096 key there now? [y/N] " reply
  if [[ "${reply}" =~ ^[Yy]$ ]]; then
    ssh-keygen -t rsa -b 4096 -f "${SSH_KEY_PATH}" -N "" -C "ls-ocp-poc"
    echo "Generated ${SSH_KEY_PATH} / ${SSH_KEY_PATH}.pub"
  else
    echo "Skipped. Set TF_VAR_ssh_public_key / TF_VAR_ssh_private_key yourself, or SSH_KEY_PATH to an existing RSA key, before apply." >&2
    exit 1
  fi
fi

echo ""
echo "== Red Hat pull secret =="
if [[ -f "${PULL_SECRET_PATH}" ]]; then
  if python3 -c "import json,sys; d=json.load(open('${PULL_SECRET_PATH}')); sys.exit(0 if 'auths' in d else 1)" 2>/dev/null; then
    echo "OK: found a valid-looking pull secret at ${PULL_SECRET_PATH}"
  else
    echo "FOUND but doesn't parse as a pull secret (expects a top-level \"auths\" key): ${PULL_SECRET_PATH}" >&2
    exit 1
  fi
else
  cat >&2 <<EOF
No pull secret found at ${PULL_SECRET_PATH}.

This can't be generated — it's tied to your Red Hat account. Get one from:
  https://console.redhat.com/openshift/install/pull-secret

Save it to ${PULL_SECRET_PATH} (gitignored — see .gitignore), or set
PULL_SECRET_PATH to wherever you already have one, then re-run this check.
EOF
  exit 1
fi

echo ""
echo "Preflight OK. Next:"
echo "  export TF_VAR_ssh_public_key=\"\$(cat ${SSH_KEY_PATH}.pub)\""
echo "  export TF_VAR_ssh_private_key=\"\$(cat ${SSH_KEY_PATH})\""
echo "  export TF_VAR_pull_secret=\"\$(cat ${PULL_SECRET_PATH})\""
