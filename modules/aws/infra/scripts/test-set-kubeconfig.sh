#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-set-kubeconfig.sh checks that set-kubeconfig.sh propagates aws eks
# update-kubeconfig failures without modifying KUBECONFIG.
#
# Usage: bash infra/scripts/test-set-kubeconfig.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="$SCRIPT_DIR/set-kubeconfig.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

mkdir -p "$TMP/bin" "$TMP/home"
cat > "$TMP/bin/aws" <<'FAKE'
#!/usr/bin/env bash
exit "${FAKE_AWS_EXIT:-0}"
FAKE
chmod +x "$TMP/bin/aws"

assert_case() {
  local name="$1" aws_exit="$2" initial_kc="$3" want_rc="$4" want_kc="$5"
  local got_rc=0 got_kc=""
  got_kc=$(
    PATH="$TMP/bin:$PATH" HOME="$TMP/home" FAKE_AWS_EXIT="$aws_exit" KUBECONFIG="$initial_kc" \
      bash -c '
        # shellcheck disable=SC1090
        source "$1" my-cluster us-west-2 >/dev/null 2>&1
        rc=$?
        printf "%s\n" "$KUBECONFIG"
        exit "$rc"
      ' _ "$TARGET"
  ) || got_rc=$?

  if [[ "$got_rc" == "$want_rc" && "$got_kc" == "$want_kc" ]]; then
    PASS=$((PASS + 1))
    echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1))
    echo "  FAIL  $name (rc=$got_rc want=$want_rc, KUBECONFIG='$got_kc' want='$want_kc')"
  fi
}

assert_case "failed aws eks update-kubeconfig returns 1 and keeps prior KUBECONFIG" \
  1 "/tmp/original-kubeconfig" 1 "/tmp/original-kubeconfig"

assert_case "successful aws eks update-kubeconfig returns 0 and exports new KUBECONFIG" \
  0 "/tmp/original-kubeconfig" 0 "$TMP/home/.kube/langsmith-my-cluster"

echo ""
echo "passed=$PASS failed=$FAIL"
(( FAIL == 0 ))
