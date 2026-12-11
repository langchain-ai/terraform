#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# langsmith-prereqs.sh — The cluster objects values-v18.yaml expects to already exist,
# which LANGSMITH_INSTALL.md ("Engine + Sandboxes", "v18 upgrade") and the comments in
# values-v18.yaml record as hand-made, out-of-band steps. Called by deploy.sh; safe to
# re-run (every step is create-or-keep).
#
# Usage:  helm/scripts/langsmith-prereqs.sh nodes        # before any helm run
#         helm/scripts/langsmith-prereqs.sh datastores   # once the bundled Postgres,
#                                                        # Redis and RustFS are Running
#         helm/scripts/langsmith-prereqs.sh check        # exit 0 if all of it exists
#
# nodes       labels every node sandbox.langsmith.com/kvm-capable=true
#             (sandboxHost.deployment.nodeSelector).
# datastores  in the chart-bundled datastores and the langsmith namespace:
#   - Postgres role `smithdb` + database `smithdb_metastore` on langsmith-postgres
#     (smithdb.config.metastore). The role's password is generated once and kept in
#     the smithdb-config Secret; re-runs reuse it.
#   - RustFS bucket `smithdb` (smithdb.config.objectStore.bucket). The chart's own
#     bucket Job only creates `langsmith`.
#   - Secret smithdb-config: smithdb_metastore_host/db/user/password,
#     smithdb_s3_access_key/secret_key.
#   - Secret langsmith-sandbox-juicefs-config: name, metaurl, storage, bucket
#     (sandboxes.juicefs.existingSecretName; RustFS `langsmith` bucket, Redis DB 5).
#   - Secret langsmith-sandbox-aws-credentials: key `credentials`, AWS INI format
#     (sandboxes.juicefsFormatJob mounts it at /.aws).
#
# Credential values are read from the cluster's own Secrets (langsmith-rustfs) into a
# mode-700 temp dir and passed to oc/psql by file or stdin, never argv, and never printed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

NS="${NAMESPACE:-langsmith}"
RELEASE_NAME="${RELEASE_NAME:-langsmith}"
SMITHDB_SECRET=smithdb-config
JUICEFS_SECRET=langsmith-sandbox-juicefs-config
AWS_SECRET=langsmith-sandbox-aws-credentials
PG_HOST="${RELEASE_NAME}-postgres.${NS}.svc.cluster.local"
RUSTFS_URL="http://${RELEASE_NAME}-rustfs.${NS}.svc.cluster.local:9000"
REDIS_URL="redis://${RELEASE_NAME}-redis.${NS}.svc.cluster.local:6379/5"
SMITHDB_DB=smithdb_metastore
SMITHDB_USER=smithdb
SMITHDB_BUCKET=smithdb
JUICEFS_BUCKET=langsmith

_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }

_has_secret() { oc -n "$NS" get secret "$1" >/dev/null 2>&1; }

cmd_nodes() {
  header "Node label sandbox.langsmith.com/kvm-capable=true"
  oc label nodes --all sandbox.langsmith.com/kvm-capable=true --overwrite >/dev/null
  pass "$(oc get nodes -l sandbox.langsmith.com/kvm-capable=true --no-headers | wc -l | tr -d ' ') node(s) labelled"
}

cmd_check() {
  local missing=()
  for s in "$SMITHDB_SECRET" "$JUICEFS_SECRET" "$AWS_SECRET"; do
    _has_secret "$s" || missing+=("$s")
  done
  if (( ${#missing[@]} > 0 )); then
    info "Missing in $NS: ${missing[*]}"
    return 1
  fi
}

# Secret value -> file, decoded; nothing reaches stdout.
_secret_to_file() {
  local secret="$1" key="$2" out="$3"
  oc -n "$NS" get secret "$secret" -o jsonpath="{.data.${key}}" | base64 -d > "$out"
  [[ -s "$out" ]] || { fail "Secret $secret has no $key"; exit 1; }
}

cmd_datastores() {
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  chmod 700 "$WORK"
  umask 077

  header "Waiting for the chart-bundled datastores"
  # Short polling requests, not `oc rollout status`: that holds one watch open, and on
  # this cluster the API VIP moving between masters (apiserver revision rollouts) left
  # it hanging on a dead stream with the StatefulSet already Ready (2026-12-10).
  for sts in postgres redis rustfs; do
    local ok="" _
    for _ in $(seq 1 120); do
      if oc -n "$NS" --request-timeout=10s get statefulset "${RELEASE_NAME}-${sts}" \
           -o jsonpath='{.status.readyReplicas}/{.spec.replicas}/{.status.updateRevision}/{.status.currentRevision}' 2>/dev/null \
         | awk -F/ '$1 != "" && $1 == $2 && $3 == $4 { ok = 1 } END { exit !ok }'; then
        ok=1; break
      fi
      sleep 5
    done
    [[ -n "$ok" ]] || { fail "statefulset/${RELEASE_NAME}-${sts} not Ready after 10m"; exit 1; }
    pass "${RELEASE_NAME}-${sts} Ready"
  done
  pass "Postgres, Redis and RustFS are Running"

  _secret_to_file "${RELEASE_NAME}-rustfs" access_key "$WORK/s3_access"
  _secret_to_file "${RELEASE_NAME}-rustfs" secret_key "$WORK/s3_secret"

  # ── SmithDB metastore role + database ──────────────────────────────────────
  header "Postgres: role ${SMITHDB_USER}, database ${SMITHDB_DB}"
  if _has_secret "$SMITHDB_SECRET"; then
    _secret_to_file "$SMITHDB_SECRET" smithdb_metastore_password "$WORK/pg_pass"
    info "Reusing the password stored in Secret $SMITHDB_SECRET"
  else
    openssl rand -hex 24 | tr -d '\n' > "$WORK/pg_pass"
  fi
  # Hex only, so it is safe inside the single-quoted SQL literal below. psql runs in
  # the postgres pod over its local socket (trusted by the image's pg_hba.conf) and
  # reads the SQL, password included, from stdin.
  {
    echo "SELECT 'CREATE ROLE ${SMITHDB_USER} LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${SMITHDB_USER}')\\gexec"
    printf "ALTER ROLE %s WITH LOGIN PASSWORD '%s';\n" "$SMITHDB_USER" "$(cat "$WORK/pg_pass")"
    echo "SELECT 'CREATE DATABASE ${SMITHDB_DB} OWNER ${SMITHDB_USER}' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = '${SMITHDB_DB}')\\gexec"
    echo "GRANT ALL PRIVILEGES ON DATABASE ${SMITHDB_DB} TO ${SMITHDB_USER};"
  } > "$WORK/smithdb.sql"
  oc -n "$NS" exec -i "${RELEASE_NAME}-postgres-0" -c postgres -- \
    sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < "$WORK/smithdb.sql" >/dev/null
  pass "Role and database present"

  # ── RustFS bucket for SmithDB ──────────────────────────────────────────────
  header "RustFS: bucket ${SMITHDB_BUCKET}"
  # Same signed PUT the chart's own rustfs-bucket Job uses, run inside the RustFS pod
  # with that pod's own credentials (env), so nothing leaves the cluster.
  _code="$(oc -n "$NS" exec "${RELEASE_NAME}-rustfs-0" -- sh -c '
    printf "user = \"%s:%s\"\n" "$RUSTFS_ACCESS_KEY" "$RUSTFS_SECRET_KEY" |
      curl --config - -s -o /dev/null -w "%{http_code}" --max-time 30 \
        --aws-sigv4 "aws:amz:us-east-1:s3" -X PUT "http://127.0.0.1:9000/'"$SMITHDB_BUCKET"'"' 2>/dev/null || true)"
  case "$_code" in
    200|409) pass "Bucket ${SMITHDB_BUCKET} present (HTTP $_code)" ;;
    *) fail "Creating bucket ${SMITHDB_BUCKET} returned HTTP ${_code:-none}"; exit 1 ;;
  esac

  # ── Secrets ────────────────────────────────────────────────────────────────
  header "Secrets in ${NS}"
  printf '%s' "$PG_HOST" > "$WORK/pg_host"
  printf '%s' "$SMITHDB_DB" > "$WORK/pg_db"
  printf '%s' "$SMITHDB_USER" > "$WORK/pg_user"
  oc -n "$NS" create secret generic "$SMITHDB_SECRET" \
    --from-file=smithdb_metastore_host="$WORK/pg_host" \
    --from-file=smithdb_metastore_db="$WORK/pg_db" \
    --from-file=smithdb_metastore_user="$WORK/pg_user" \
    --from-file=smithdb_metastore_password="$WORK/pg_pass" \
    --from-file=smithdb_s3_access_key="$WORK/s3_access" \
    --from-file=smithdb_s3_secret_key="$WORK/s3_secret" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  pass "$SMITHDB_SECRET"

  printf 'sandbox-juicefs' > "$WORK/jfs_name"
  printf 's3' > "$WORK/jfs_storage"
  printf '%s/%s' "$RUSTFS_URL" "$JUICEFS_BUCKET" > "$WORK/jfs_bucket"
  printf '%s' "$REDIS_URL" > "$WORK/jfs_meta"
  oc -n "$NS" create secret generic "$JUICEFS_SECRET" \
    --from-file=name="$WORK/jfs_name" \
    --from-file=storage="$WORK/jfs_storage" \
    --from-file=bucket="$WORK/jfs_bucket" \
    --from-file=metaurl="$WORK/jfs_meta" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  pass "$JUICEFS_SECRET"

  {
    echo "[default]"
    echo "aws_access_key_id = $(cat "$WORK/s3_access")"
    echo "aws_secret_access_key = $(cat "$WORK/s3_secret")"
  } > "$WORK/aws_credentials"
  oc -n "$NS" create secret generic "$AWS_SECRET" \
    --from-file=credentials="$WORK/aws_credentials" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  pass "$AWS_SECRET"
}

case "${1:-}" in
  nodes)      cmd_nodes ;;
  datastores) cmd_datastores ;;
  check)      cmd_check ;;
  *) echo "usage: $0 nodes|datastores|check" >&2; exit 2 ;;
esac
