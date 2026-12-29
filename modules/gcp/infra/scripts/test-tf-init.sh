#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Tests for tf-init.sh and backend-check.sh, through the make targets and scripts that run them.
# A fake terraform records its arguments, so the tests need no cloud access and no providers.
# Usage: bash modules/gcp/infra/scripts/test-tf-init.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

GCP="$TEST_TMP/gcp"
HCL="$GCP/infra/backend.hcl"
OVERRIDE="$GCP/infra/backend_override.tf"
CALLS="$TEST_TMP/calls"
OUT="$TEST_TMP/out"
mkdir -p "$TEST_TMP/bin" "$GCP/infra/scripts"
cp "$SCRIPT_DIR/tf-init.sh" "$SCRIPT_DIR/backend-check.sh" "$SCRIPT_DIR/tf-run.sh" "$GCP/infra/scripts/"
cp "$SCRIPT_DIR/../../Makefile" "$GCP/"
mkdir -p "$GCP/helm"
cp -R "$SCRIPT_DIR/../../helm/scripts" "$GCP/helm/"
# tf-run.sh sources setup-env.sh, which reads and writes Secret Manager.
# shellcheck disable=SC2016 # the generated script expands CALLS
echo 'echo setup-env >> "$CALLS"' > "$GCP/infra/scripts/setup-env.sh"
cat > "$TEST_TMP/bin/terraform" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
[[ -z "${FAKE_TF_EDITS:-}" ]] || echo "# edited" >> "$FAKE_TF_EDITS"
exit "${FAKE_TF_EXIT:-0}"
EOF
# The Helm scripts must not reach a real cluster from this test.
for tool in gcloud kubectl helm; do
  # shellcheck disable=SC2016 # the generated script expands these
  printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\n' "$tool" > "$TEST_TMP/bin/$tool"
done
chmod +x "$TEST_TMP"/bin/*
export CALLS PATH="$TEST_TMP/bin:$PATH"
unset MAKEFLAGS MAKELEVEL ARGS

failures=0
check() { # check <name> <command...>: passes when the command succeeds
  local name="$1"
  shift
  if "$@"; then
    echo "  ok   $name"
  else
    echo "  FAIL $name"
    failures=$((failures + 1))
  fi
}
not() { ! "$@"; }
mk() { rm -f "$CALLS"; make -C "$GCP" "$@" > "$OUT" 2>&1 < /dev/null; }
called() { grep -qF -- "$1" "$CALLS" 2>/dev/null; }
reset() { rm -f "$HCL" "$OVERRIDE"; }
use_bucket() { printf 'bucket = "%s"\nprefix = "langsmith/acme-prod"\n' "$1" > "$HCL"; }
hand_written() { printf 'terraform {\n  backend "gcs" {\n    bucket = "mine"\n  }\n}\n' > "$OVERRIDE"; }

echo "without backend.hcl, state stays local"
reset
check "make init runs" mk init ARGS="-upgrade"
check "init gets the extra flags" called " init -upgrade"
check "init gets no backend settings" not called "-backend-config"
check "no backend is declared" test ! -e "$OVERRIDE"
check "make plan runs" mk plan
hand_written
check "make init runs with an override file of your own" mk init
check "your own override file is kept" grep -q '"mine"' "$OVERRIDE"

echo "with backend.hcl, state goes to the bucket"
reset
use_bucket acme-state
check "make init runs" mk init ARGS="-migrate-state"
check "init gets backend.hcl and the extra flags" called " init -backend-config=backend.hcl -migrate-state"
check "a GCS backend is declared" grep -q 'backend "gcs" {}' "$OVERRIDE"

echo "a run stops while Terraform would not use backend.hcl"
# stops <case> <text>: every command that uses the state refuses, prints <text>, and does not reach Terraform or Secret Manager.
stops() {
  local target
  for target in plan apply destroy "tf ARGS=apply" init-values deploy uninstall kubeconfig; do
    # shellcheck disable=SC2086 # the target and its ARGS are separate words
    check "$1: make $target stops" not mk ${target}
    check "$1: make $target says what to do" grep -qF -- "$2" "$OUT"
    check "$1: make $target reaches neither terraform nor the cluster" test ! -e "$CALLS"
  done
  rm -f "$CALLS"
  check "$1: tf-run.sh apply stops" not bash "$GCP/infra/scripts/tf-run.sh" apply 2> "$OUT"
  check "$1: tf-run.sh apply runs neither setup-env.sh nor terraform" test ! -e "$CALLS"
}
reset
use_bucket acme-state
stops "added after the last init" 'make init ARGS="-reconfigure"'
check "get-kubeconfig.sh runs with a cluster name, because it needs no state" \
  bash "$GCP/helm/scripts/get-kubeconfig.sh" acme-gke us-west2 acme-project > "$OUT" 2>&1
check "get-kubeconfig.sh fetches that cluster" called "get-credentials acme-gke"
check "make init runs" mk init
for target in plan apply destroy "tf ARGS=apply"; do
  # shellcheck disable=SC2086 # the target and its ARGS are separate words
  check "after make init, make $target runs" mk ${target}
done
check "after make init, tf-run.sh apply runs" bash "$GCP/infra/scripts/tf-run.sh" apply
use_bucket other-state
# A copied file can keep an old modification time.
touch -t 202001010000 "$HCL"
stops "changed after the last init" 'make init ARGS="-reconfigure"'
check "make init fails when terraform does" not env FAKE_TF_EXIT=3 make -C "$GCP" init > "$OUT" 2>&1
stops "the last init failed" 'make init ARGS="-reconfigure"'
reset
use_bucket acme-state
check "make init runs while backend.hcl is edited" env FAKE_TF_EDITS="$HCL" make -C "$GCP" init > "$OUT" 2>&1
stops "edited during the last init" 'make init ARGS="-reconfigure"'
reset
use_bucket acme-state
mk init
rm -f "$HCL"
stops "deleted after the last init" 'make init ARGS="-migrate-state"'
reset
hand_written
check "make plan runs with an override file of your own" mk plan

echo "unsafe setups are refused before terraform runs"
reset
cp "$SCRIPT_DIR/../backend.hcl.example" "$HCL"
check "an unedited example is refused" not mk init
check "the message asks for one prefix per install" grep -q "one prefix per install" "$OUT"
sed 's/my-terraform-state-bucket/acme-state/' "$SCRIPT_DIR/../backend.hcl.example" > "$HCL"
check "an example without its own prefix is refused" not mk init
check "terraform did not run" test ! -e "$CALLS"
sed -e 's/my-terraform-state-bucket/acme-state/' -e 's/<name_prefix>-<environment>/acme-prod/' "$SCRIPT_DIR/../backend.hcl.example" > "$HCL"
check "a filled-in example is accepted" mk init
printf 'bucket = "acme-state"\nprefix = "langsmith/acme-prod" # was <name_prefix>\n' > "$HCL"
check "a placeholder in a comment is accepted" mk init
# refuses_prefix <case> <line>: GCS accepts a missing prefix and puts the state at the root of the bucket.
refuses_prefix() {
  printf 'bucket = "acme-state"\n%s\n' "$2" > "$HCL"
  check "$1 is refused" not mk init
  check "$1: terraform did not run" test ! -e "$CALLS"
}
refuses_prefix "a missing prefix" ''
refuses_prefix "an empty prefix" 'prefix = ""'
refuses_prefix "a prefix in a comment" '# prefix = "langsmith/acme-prod"'
reset
use_bucket acme-state
hand_written
check "backend.hcl with an override file of your own is refused" not mk init
check "your own override file is kept" grep -q '"mine"' "$OVERRIDE"
check "terraform did not run" test ! -e "$CALLS"

echo "deleting backend.hcl goes back to local state"
reset
use_bucket acme-state
mk init
rm -f "$HCL"
check "make init runs" mk init ARGS="-migrate-state"
check "the message says how to move the state back" grep -qF 'make init ARGS="-migrate-state"' "$OUT"
check "the backend declaration is gone" test ! -e "$OVERRIDE"
check "init gets no backend settings" not called "-backend-config"

echo
if [[ "$failures" -ne 0 ]]; then
  echo "$failures check(s) failed."
  exit 1
fi
echo "All checks passed."
