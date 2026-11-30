#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-eso-webhook.sh — Checks _wait_for_eso_webhook in _common.sh against a fake
# kubectl that answers from a script of replies. No cluster.
#
# Usage: bash infra/scripts/test-eso-webhook.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

# Each kubectl call prints the next line of replies: an address list, EMPTY for no
# ready endpoint, or ERROR for a failed call. The last line repeats.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
n=$(( $(cat "$FAKE/calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$FAKE/calls"
reply=$(sed -n "${n}p" "$FAKE/replies")
[[ -n "$reply" ]] || reply=$(tail -1 "$FAKE/replies")
case "$reply" in
  EMPTY) ;;
  ERROR) echo "The connection to the server was refused" >&2; exit 1 ;;
  *) printf '%s' "$reply" ;;
esac
FAKE
chmod +x "$TMP/bin/kubectl"

# run <name> <want exit> <want message> <timeout seconds> <reply>...
run() {
  local name="$1" want="$2" message="$3" timeout="$4" got=0
  shift 4
  printf '%s\n' "$@" > "$TMP/replies"
  rm -f "$TMP/calls"
  PATH="$TMP/bin:$PATH" FAKE="$TMP" ESO_WEBHOOK_WAIT_SECONDS="$timeout" ESO_WEBHOOK_POLL_SECONDS=0 \
    bash -c 'source "$1" && _wait_for_eso_webhook' _ "$SCRIPT_DIR/_common.sh" > "$TMP/out" 2>&1 || got=$?
  if [[ "$got" == "$want" ]] && { [[ -z "$message" ]] || grep -qF -- "$message" "$TMP/out"; }; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name (exit $got, want $want)"; sed 's/^/        /' "$TMP/out"
  fi
}

run "a ready endpoint passes at once" 0 "" 5 "10.0.1.7"
run "the webhook becoming ready after a few polls passes" 0 "" 5 EMPTY EMPTY ERROR "10.0.1.7"
run "no ready endpoint by the deadline stops" 1 "no ready endpoint" 1 EMPTY
run "kubectl failing until the deadline stops with its error" 1 "connection to the server was refused" 1 ERROR

echo ""
echo "passed=$PASS failed=$FAIL"
(( FAIL == 0 ))
