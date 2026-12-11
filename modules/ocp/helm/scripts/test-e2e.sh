#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-e2e.sh — Smoke test the LangSmith install (E2E_WALKTHROUGH.md's post-install
# checklist, LANGSMITH_INSTALL.md §4).
#
# Usage (from the module root):   make test-e2e
#
# Checks: nodes Ready; every langsmith pod Running+Ready (or Completed); every PVC
# Bound; RustFS bucket Job complete; langsmith-tls Certificate Ready; the Route
# answers HTTPS 200 with a certificate curl trusts (no -k); the API answers /api/v1/info.
# Optional trace ingest: set LANGSMITH_API_KEY (a key created in the UI) to post one
# run and read it back. The key goes to curl through a mode-600 header file, never argv.
#
# Env: WAIT_SECONDS (default 0) — keep re-checking pods/PVCs up to this long before
#      failing, useful straight after make deploy. OCP_KUBECONFIG.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"
_resolve_kubeconfig

NS="${NAMESPACE:-langsmith}"
WAIT_SECONDS="${WAIT_SECONDS:-0}"
_fails=0
_bad() { fail "$1"; _fails=$((_fails + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

_cluster_reachable || { fail "Cluster not reachable with $KUBECONFIG"; exit 1; }
HOST="$(_langsmith_host)" || { fail "No hostname in infra/terraform.auto.tfvars"; exit 1; }

header "Nodes"
_ready_nodes="$(oc get nodes --no-headers | awk '$2=="Ready"' | wc -l | tr -d ' ')"
_all_nodes="$(oc get nodes --no-headers | wc -l | tr -d ' ')"
if [[ "$_ready_nodes" == "$_all_nodes" && "$_all_nodes" -gt 0 ]]; then pass "$_ready_nodes/$_all_nodes Ready"; else _bad "$_ready_nodes/$_all_nodes nodes Ready"; fi

# Pods not Running+Ready and not Completed/Succeeded.
_unready_pods() {
  oc get pods -n "$NS" --no-headers 2>/dev/null \
    | awk '$3!="Completed" && $3!="Succeeded" {split($2,a,"/"); if (a[1]!=a[2] || $3!="Running") print $1" ("$2" "$3")"}'
}
_unbound_pvcs() { oc get pvc -n "$NS" --no-headers 2>/dev/null | awk '$2!="Bound" {print $1" ("$2")"}'; }

header "Pods and PVCs in ${NS}"
_deadline=$(( $(date +%s) + WAIT_SECONDS ))
while true; do
  _p="$(_unready_pods)"; _v="$(_unbound_pvcs)"
  [[ -z "$_p" && -z "$_v" ]] && break
  (( $(date +%s) >= _deadline )) && break
  info "Waiting: $(grep -c . <<<"$_p") pod(s) not Ready, $(grep -c . <<<"$_v") PVC(s) not Bound"
  sleep 15
done
_npods="$(oc get pods -n "$NS" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if [[ "$_npods" == 0 ]]; then _bad "No pods in $NS — is LangSmith deployed? (make deploy)"
elif [[ -z "$_p" ]]; then pass "All $_npods pods Running+Ready or Completed"
else _bad "Pods not Ready:"; sed 's/^/       /' <<<"$_p"; fi
if [[ -z "$_v" ]]; then pass "All PVCs Bound ($(oc get pvc -n "$NS" --no-headers 2>/dev/null | wc -l | tr -d ' '))"
else _bad "PVCs not Bound (see SCC_PATTERNS.md):"; sed 's/^/       /' <<<"$_v"; fi

# Chart labels: app.kubernetes.io/name is always "langsmith"; the component label is
# <release>-<component> (checked live against chart 0.18.23 on 2026-12-10).
REL="${RELEASE_NAME:-langsmith}"
_jobs="$(oc get job -n "$NS" -l "app.kubernetes.io/component=${REL}-rustfs-bucket" -o jsonpath='{range .items[*]}{.metadata.name}={.status.succeeded}{"\n"}{end}' 2>/dev/null)"
if [[ -z "$_jobs" ]]; then warn "No RustFS bucket Job found by label app.kubernetes.io/component=${REL}-rustfs-bucket (ttlSecondsAfterFinished may have removed it)"
elif grep -qv '=1$' <<<"$_jobs"; then _bad "RustFS Job not complete: $(tr '\n' ' ' <<<"$_jobs")"
else pass "RustFS bucket Job complete"; fi

for sel in "app.kubernetes.io/component=${REL}-smithdb:SmithDB" "app.kubernetes.io/component=${REL}-standalone-fleet-api-server:Fleet"; do
  _n="$(oc get pods -n "$NS" -l "${sel%%:*}" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "$_n" -gt 0 ]]; then info "${sel##*:}: $_n pod(s)"; else warn "${sel##*:}: no pods matched ${sel%%:*}"; fi
done

header "TLS and Route"
if [[ "$(_parse_tfvar tls_certificate_source)" != "none" ]]; then
  _cert="$(oc get certificate langsmith-tls -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)"
  if [[ "$_cert" == "True" ]]; then pass "Certificate langsmith-tls Ready"; else _bad "Certificate langsmith-tls ${_cert:-not found} (make cluster-issuer; oc describe certificate langsmith-tls -n $NS)"; fi
fi
if oc get route -n "$NS" -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' 2>/dev/null | grep -qx "$HOST"; then
  pass "Route for $HOST exists"
else
  _bad "No Route in $NS with host $HOST"
fi

# No -k: a self-signed or wrong certificate fails here, which is the point.
_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 "https://${HOST}/" 2>"$WORK/curl.err")"
if [[ "$_code" == 200 ]]; then
  pass "https://${HOST}/ → 200 with a trusted certificate"
else
  _bad "https://${HOST}/ → ${_code:-no response} $(head -c 200 "$WORK/curl.err")"
  info "If DNS doesn't resolve from here, this cluster may need the SSH tunnel + /etc/hosts entry (OBSERVABILITY_SETUP.md §6e)."
fi
if command -v openssl >/dev/null; then
  _issuer="$(openssl s_client -connect "${HOST}:443" -servername "$HOST" </dev/null 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ')"
  [[ -n "$_issuer" ]] && info "Cert: $_issuer"
fi

header "API"
_api=""
for path in /api/v1/info /api/info; do
  _code="$(curl -sS -o "$WORK/info.json" -w '%{http_code}' --max-time 20 "https://${HOST}${path}" 2>/dev/null)"
  if [[ "$_code" == 200 ]]; then _api="$path"; break; fi
done
if [[ -n "$_api" ]]; then
  pass "GET ${_api} → 200 (version $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version","?"))' "$WORK/info.json" 2>/dev/null || echo '?'))"
else
  _bad "GET /api/v1/info and /api/info both failed (last HTTP ${_code:-none})"
fi

header "Trace ingest (optional)"
if [[ -z "${LANGSMITH_API_KEY:-}" || -z "$_api" ]]; then
  skip "Set LANGSMITH_API_KEY (create one in the UI) to post a test run and read it back"
else
  (umask 077 && printf 'x-api-key: %s\n' "$LANGSMITH_API_KEY" > "$WORK/auth.hdr")
  _id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  _now="$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)"
  printf '{"id":"%s","name":"make-test-e2e","run_type":"chain","inputs":{"q":"ping"},"outputs":{"a":"pong"},"start_time":"%s","end_time":"%s","session_name":"ocp-test-e2e"}' \
    "$_id" "$_now" "$_now" > "$WORK/run.json"
  _code="$(curl -sS -o "$WORK/post.out" -w '%{http_code}' --max-time 20 -H @"$WORK/auth.hdr" \
    -H 'Content-Type: application/json' --data-binary @"$WORK/run.json" "https://${HOST}/api/v1/runs")"
  if [[ "$_code" =~ ^20[02]$ ]]; then
    pass "POST /api/v1/runs → $_code (run $_id)"
    # Read it back. With SmithDB (ClickHouse disabled) the v1 run reads return 501;
    # SmithDB's read is POST /api/v2/runs/query, which needs the project's UUID.
    # Fall back to GET /api/v1/runs/{id} for installs that still run ClickHouse.
    _found="" _via=""
    for _ in $(seq 1 12); do
      _pid="$(curl -sS --max-time 20 -H @"$WORK/auth.hdr" \
        "https://${HOST}/api/v2/sessions?name=ocp-test-e2e&page_size=1" 2>/dev/null \
        | python3 -c 'import json,sys
d=json.load(sys.stdin); i=d.get("items", []) if isinstance(d, dict) else d
print(i[0]["id"] if i else "")' 2>/dev/null || true)"
      if [[ -n "$_pid" ]]; then
        printf '{"project_ids":["%s"],"ids":["%s"],"selects":["ID","STATUS"]}' "$_pid" "$_id" > "$WORK/q.json"
        _code="$(curl -sS -o "$WORK/q.out" -w '%{http_code}' --max-time 20 -H @"$WORK/auth.hdr" \
          -H 'Content-Type: application/json' --data-binary @"$WORK/q.json" "https://${HOST}/api/v2/runs/query")"
        if [[ "$_code" == 200 ]] && grep -q "$_id" "$WORK/q.out"; then _found=1; _via="POST /api/v2/runs/query"; break; fi
      fi
      _code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -H @"$WORK/auth.hdr" "https://${HOST}/api/v1/runs/${_id}")"
      [[ "$_code" == 200 ]] && { _found=1; _via="GET /api/v1/runs/{id}"; break; }
      sleep 5
    done
    if [[ -n "$_found" ]]; then pass "Run read back via ${_via} (project ocp-test-e2e)"; else _bad "Run not readable after 60s (last HTTP $_code) — check the ingest queue and SmithDB"; fi
  else
    _bad "POST /api/v1/runs → $_code $(head -c 200 "$WORK/post.out")"
  fi
fi

echo ""
if (( _fails > 0 )); then
  fail "$_fails check(s) failed"
  exit 1
fi
pass "All checks passed"
