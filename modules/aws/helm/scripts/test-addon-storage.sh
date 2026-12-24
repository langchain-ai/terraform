#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-addon-storage.sh — Checks _addon_storage_values under set -u.
# No cluster or Helm release.
#
# Usage: bash helm/scripts/test-addon-storage.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_addon-storage.sh
source "$SCRIPT_DIR/_addon-storage.sh"
PASS=0
FAIL=0

# init-values.sh calls _addon_storage_values on every run, with every add-on off on a default install.
# bash 3.2 (macOS) aborts on an empty array under set -u.
if (set -u; VALUES_ARGS=(); _addon_storage_values false false false && (( ${#VALUES_ARGS[@]} == 0 ))); then
  PASS=$((PASS + 1)); echo "  PASS  every add-on off adds no values"
else
  FAIL=$((FAIL + 1)); echo "  FAIL  every add-on off adds no values"
fi

echo ""
echo "passed=$PASS failed=$FAIL"
(( FAIL == 0 ))
