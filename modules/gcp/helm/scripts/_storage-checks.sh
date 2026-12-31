#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _storage-checks.sh — Checks that stop a deploy which would leave data or a
# Secret of the in-cluster storage behind. Sourced by init-values.sh, deploy.sh,
# and test-values.sh, after _values.sh.

# _clickhouse_chart_secret_check <namespace> <release> <values file>...
# Returns 1, with the fix, when the values read an external ClickHouse from the
# Secret that the chart made for its in-cluster one. Both can have the name
# langsmith-clickhouse, and the upgrade to an external ClickHouse deletes it.
_clickhouse_chart_secret_check() {
  local namespace="$1" release="$2" name owner
  shift 2
  [[ "$(_values_get "$@" -- clickhouse external enabled 2>/dev/null)" == true ]] || return 0
  name=$(_values_get "$@" -- clickhouse external existingSecretName 2>/dev/null) || name=""
  [[ -n "$name" ]] || return 0
  if ! owner=$(kubectl get secret "$name" -n "$namespace" --ignore-not-found \
    -o 'jsonpath={.metadata.annotations.meta\.helm\.sh/release-name}'); then
    echo "ERROR: kubectl could not read the Secret $name in namespace $namespace (message above)." >&2
    return 1
  fi
  [[ "$owner" == "$release" ]] || return 0
  echo "ERROR: the Secret $name in namespace $namespace belongs to the in-cluster ClickHouse, and a deploy with an external ClickHouse deletes it." >&2
  echo "       To keep the in-cluster ClickHouse, set clickhouse_source = \"in-cluster\" in infra/terraform.tfvars." >&2
  echo "       To use the external one, create a Secret with another name and the keys clickhouse_host," >&2
  echo "       clickhouse_port, clickhouse_native_port, clickhouse_user, clickhouse_password, clickhouse_db" >&2
  echo "       and clickhouse_tls, and set clickhouse.external.existingSecretName to it in $_VALUES_LOCAL." >&2
  echo "       Then run make init-values." >&2
  return 1
}

# _addon_storage_check <namespace> <release> <values file>...
# Returns 1, with the fix, when the release runs PostgreSQL for Insights or Chat
# in the cluster and the values move that add-on to Cloud SQL, where its new
# database is empty. ADDON_DATA_MOVED=true confirms that the data was moved.
_addon_storage_check() {
  local namespace="$1" release="$2" live addon section found=""
  shift 2
  [[ "${ADDON_DATA_MOVED:-}" != true ]] || return 0
  if ! live=$(kubectl get statefulsets -n "$namespace" -l "app.kubernetes.io/instance=$release" -o name); then
    echo "ERROR: kubectl could not list the StatefulSets of release $release in namespace $namespace (message above)." >&2
    return 1
  fi
  for addon in insights polly; do
    section="$addon"
    [[ "$addon" != insights ]] || section=engineInsightsAgent
    grep -q -- "-standalone-$addon-postgres\$" <<< "$live" || continue
    [[ "$(_values_get "$@" -- "$addon" enabled 2>/dev/null)" == true ]] || continue
    [[ "$(_values_get "$@" -- "$section" postgres external enabled 2>/dev/null)" == true ]] || continue
    found+=" $addon"
  done
  [[ -n "$found" ]] || return 0
  echo "ERROR: these add-ons keep their data in the cluster, and this deploy would point them at new," >&2
  echo "       empty databases on Cloud SQL:$found" >&2
  echo "       Move the data as \"Move Insights or Chat data to Cloud SQL\" in README.md describes," >&2
  echo "       then run: ADDON_DATA_MOVED=true make deploy" >&2
  return 1
}
