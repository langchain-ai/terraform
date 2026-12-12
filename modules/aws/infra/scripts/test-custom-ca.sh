#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-custom-ca.sh — Unit tests for the custom CA bundle support (the chart's
# config.customCa): the values block init-values.sh writes from
# langsmith_custom_ca_secret_name / langsmith_custom_ca_secret_key
# (_custom_ca_values_block in _common.sh), and the Secret check deploy.sh runs
# before Helm (_custom_ca_secret_check). No AWS, no terraform, no cluster: kubectl is
# a fake that answers from an environment variable.
#
# Usage:
#   ./infra/scripts/test-custom-ca.sh        (or: make test-custom-ca)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_common.sh
source "$SCRIPT_DIR/_common.sh"

PASS=0; FAIL=0
_check() { # _check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    echo "  ok   $1"; PASS=$((PASS + 1))
  else
    echo "  FAIL $1"; FAIL=$((FAIL + 1))
    diff <(printf '%s\n' "$2") <(printf '%s\n' "$3") | sed 's/^/       /'
  fi
}

echo "values block"
_check "no Secret set: nothing is written" "" "$(_custom_ca_values_block "" "ca.crt")"
_check "Secret set: customCa with the default key" \
  '
  customCa:
    secretName: "langsmith-ca"
    secretKey: "ca.crt"' \
  "$(_custom_ca_values_block "langsmith-ca" "ca.crt")"
_check "Secret set with another key" \
  '
  customCa:
    secretName: "corp-ca"
    secretKey: "bundle.pem"' \
  "$(_custom_ca_values_block "corp-ca" "bundle.pem")"
_check "key left out: ca.crt" \
  '
  customCa:
    secretName: "corp-ca"
    secretKey: "ca.crt"' \
  "$(_custom_ca_values_block "corp-ca")"

# Where init-values.sh puts the block, and what the chart renders from it, is checked
# by the custom-ca case of helm/scripts/test-values.sh against the real script.
_check "deploy.sh runs the Secret check" "1" \
  "$(grep -c '_custom_ca_secret_check "\$NAMESPACE"' "$SCRIPT_DIR/../../helm/scripts/deploy.sh")"

echo "Secret check (deploy.sh preflight)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_KUBECTL_CALLS"
case "${FAKE_KUBECTL_MODE:-ok}" in
  notfound) echo 'Error from server (NotFound): secrets "langsmith-ca" not found' >&2; exit 1 ;;
  unauthorized) echo 'error: You must be logged in to the server (Unauthorized)' >&2; exit 1 ;;
  forbidden) echo 'Error from server (Forbidden): secrets "langsmith-ca" is forbidden: User "x" cannot get resource "secrets"' >&2; exit 1 ;;
  refused) echo 'The connection to the server localhost:8080 was refused - did you specify the right host or port?' >&2; exit 1 ;;
  warn) echo "E1207 memcache.go:265] couldn't get resource list for metrics.k8s.io/v1beta1" >&2 ;;
esac
printf '%s ' $FAKE_SECRET_KEYS
FAKE
chmod +x "$TMP/bin/kubectl"
export PATH="$TMP/bin:$PATH" FAKE_KUBECTL_CALLS="$TMP/calls"

_run() { # _run <keys the fake Secret holds> <secret> <key> [kubectl mode]; prints "<status>|<output>"
  : > "$FAKE_KUBECTL_CALLS"
  local out status
  out=$(FAKE_KUBECTL_MODE="${4:-ok}" FAKE_SECRET_KEYS="$1" _custom_ca_secret_check "langsmith" "$2" "$3" 2>&1); status=$?
  printf '%s|%s' "$status" "$out" | sed 's/\x1b\[[0-9;]*m//g'
}

r=$(_run "" "" "ca.crt")
_check "no Secret configured: passes without calling kubectl" "0|:0" "${r%%|*}|:$(wc -l < "$FAKE_KUBECTL_CALLS" | tr -d ' ')"
r=$(_run "ca.crt" "langsmith-ca" "ca.crt")
_check "Secret with the key: passes" "0" "${r%%|*}"
_check "Secret with the key: says what it found" "1" "$(printf '%s' "$r" | grep -c 'CA bundle langsmith-ca/ca.crt found in langsmith')"
_check "kubectl is asked for that Secret in that namespace" "get secret langsmith-ca -n langsmith -o go-template={{range \$k, \$v := .data}}{{\$k}} {{end}}" "$(head -1 "$FAKE_KUBECTL_CALLS")"
r=$(_run "" "langsmith-ca" "ca.crt" notfound)
_check "Secret missing: fails" "1" "${r%%|*}"
_check "Secret missing: prints the kubectl command to create it" "1" \
  "$(printf '%s' "$r" | grep -c 'kubectl -n langsmith create secret generic langsmith-ca --from-file=ca.crt=ca-bundle.pem')"
r=$(_run "tls.crt tls.key" "langsmith-ca" "ca.crt")
_check "Secret without the key: fails" "1" "${r%%|*}"
_check "Secret without the key: lists the keys it has" "1" "$(printf '%s' "$r" | grep -c 'it has: tls.crt tls.key')"
r=$(_run "" "langsmith-ca" "ca.crt")
_check "Secret exists with no data: fails, says it has no key" "1|1" "${r%%|*}|$(printf '%s' "$r" | grep -c 'has no key ca.crt')"
_check "Secret exists with no data: does not print the create command" "0" "$(printf '%s' "$r" | grep -c 'create secret')"
for mode in unauthorized forbidden refused; do
  r=$(_run "" "langsmith-ca" "ca.crt" "$mode")
  _check "kubectl $mode: fails" "1" "${r%%|*}"
  _check "kubectl $mode: shows kubectl's own message" "1" "$(printf '%s' "$r" | grep -c 'Could not read Secret langsmith-ca in namespace langsmith: ')"
  _check "kubectl $mode: does not call the Secret missing" "0" "$(printf '%s' "$r" | grep -c 'is missing\|create secret')"
done
r=$(_run "ca.crt" "langsmith-ca" "ca.crt" warn)
_check "kubectl succeeds with a warning on stderr: passes" "0" "${r%%|*}"
r=$(_run "tls.crt ca.crt" "langsmith-ca" "ca.crt" warn)
_check "kubectl warning, wanted key not first: passes" "0" "${r%%|*}"
r=$(_run "tls.crt" "langsmith-ca" "ca.crt" warn)
_check "kubectl warning, wanted key missing: fails with has no key" "1|1" "${r%%|*}|$(printf '%s' "$r" | grep -c 'has no key ca.crt')"
r=$(_run "bundle.pem" "corp-ca" "bundle.pem")
_check "custom key present: passes" "0" "${r%%|*}"

echo ""
if [[ "$FAIL" -ne 0 ]]; then
  echo "$FAIL check(s) failed, $PASS passed."
  exit 1
fi
echo "All $PASS checks passed."
