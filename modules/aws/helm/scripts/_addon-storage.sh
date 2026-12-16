#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _addon-storage.sh — The storage Fleet, Chat and Insights get: each its own database on the shared RDS and its own DB index on the shared ElastiCache, through the Secrets Terraform creates (infra/main.tf).
# Sourced by init-values.sh, which writes these on every run so the add-ons never use the chart's in-cluster StatefulSets.

# _addon_storage_values <fleet> <chat> <engine-insights-agent>
# Each argument is true or false. Engine and Insights share the
# engineInsightsAgent deployment and its langsmith_insights database.
# Appends --set arguments to the caller's VALUES_ARGS array.
_addon_storage_values() {
  local section secret
  local -a sections=()
  [[ "$1" == true ]] && sections+=("fleet:fleet")
  [[ "$2" == true ]] && sections+=("polly:polly")
  [[ "$3" == true ]] && sections+=("engineInsightsAgent:insights")
  for section in ${sections[@]+"${sections[@]}"}; do
    secret="${section#*:}"
    section="${section%%:*}"
    VALUES_ARGS+=(
      --set "$section.postgres.external.enabled=true"
      --set "$section.postgres.external.existingSecretName=langsmith-$secret-postgres"
      --set "$section.redis.external.enabled=true"
      --set "$section.redis.external.existingSecretName=langsmith-$secret-redis"
    )
  done
}
