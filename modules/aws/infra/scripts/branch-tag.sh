#!/usr/bin/env bash
# Print the checkout's deployment tag. Leave it empty for Terraform's
# name_prefix-environment fallback when deploying from a source archive.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

ref=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || ref=
if [[ -z "$ref" || "$ref" == HEAD ]]; then
  # CI and release-tag checkouts commonly have a detached HEAD.
  ref=${GITHUB_HEAD_REF:-${GITHUB_REF_NAME:-${CI_COMMIT_REF_NAME:-}}}
  if [[ -z "$ref" || "$ref" == HEAD ]]; then
    ref=$(git describe --tags --exact-match HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null) || ref=
  fi
fi

# Git permits characters that AWS and the controllers' tag flags don't.
# Only normalize the automatic value; never rewrite an operator's tags.
printf '%s' "$ref" | LC_ALL=C tr -c 'A-Za-z0-9_./+@-' '-' | cut -c1-256
