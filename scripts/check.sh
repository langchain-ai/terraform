#!/usr/bin/env bash
# Machine grading for HCL and shell edits. Enforced in CI by
# .github/workflows/checks.yaml, and run locally before handing back:
#   bash scripts/check.sh                   # every root, plus every script
#   bash scripts/check.sh modules/aws       # the roots under one dir, terraform only
#   bash scripts/check.sh --scripts         # shellcheck, the script tests, and the values helper
#
# Per root: terraform validate (init -backend=false, so no cloud creds or
# state) and tflint with the provider's pinned ruleset. Under each directory
# named, every local chart with a ci/ directory is linted and rendered with each
# ci/*-values.yaml, and every helm/scripts/test-values.sh runs. Scripts are
# linted repo-wide rather than per root, so naming a directory checks terraform,
# charts, and values only.
#
# set -u, deliberately without -e: a failing root records a non-zero status and
# the loop continues, so one broken root still reports on the rest.
#
# Exit 0 clean or nothing to run, 1 a failing check, 2 a check could not run,
# as in plan-tests.sh. Across roots the highest code wins.
set -u

unset CDPATH
REPO_ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
# Script linting gates at warning: the repo is clean at that bar, so holding it
# there prevents regression. tflint gates at error because the HCL still carries
# pre-existing warnings (unused variables, missing version constraints).
# CI sets neither, it inherits these, so a green local run is a green PR.
SHELLCHECK_SEVERITY=${SHELLCHECK_SEVERITY:-warning}
TFLINT_SEVERITY=${TFLINT_SEVERITY:-error}

# Every root inits its own providers, and the aws provider alone is ~650MB, so
# without a shared cache a full run puts several GB into each checkout.
: "${TF_PLUGIN_CACHE_DIR:=$HOME/.terraform.d/plugin-cache}"
export TF_PLUGIN_CACHE_DIR
mkdir -p "$TF_PLUGIN_CACHE_DIR"

# Every tracked *.sh at one bar, whole repo, once. Not scoped per provider:
# the sweep takes about a second, and scoping it left the scripts outside a
# provider tree (scripts/, .github/scripts/, modules/ocp/) with no cover at all.
# git ls-files rather than find, so ignored trees (.terraform/, a worktree under
# .claude/) drop out without an exclude list.
lint_scripts() {
  command -v shellcheck >/dev/null 2>&1 || {
    echo "   (shellcheck not installed, skipping script lint)"; return 0; }
  local count
  count=$(git -C "$REPO_ROOT" ls-files '*.sh' | wc -l | tr -d ' ')
  if [ "$count" -eq 0 ]; then
    echo "check: no *.sh tracked in git, so no script was linted" >&2
    return 2
  fi
  echo "== shellcheck $count script(s) at -S $SHELLCHECK_SEVERITY"
  (cd "$REPO_ROOT" && git ls-files -z '*.sh' \
    | xargs -0 shellcheck -S "$SHELLCHECK_SEVERITY")
}

check_scripts() {
  lint_scripts || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-setup-env-ssm.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-smithdb.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-upgrade-guard.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-letsencrypt-issuer.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-tf-init.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-eso-webhook.sh" || return $?
  bash "$REPO_ROOT/modules/aws/helm/scripts/test-addon-storage.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-custom-ca.sh" || return $?
  check_values_helper || return $?
  bash "$REPO_ROOT/modules/aws/helm/scripts/test-init-values-llm-gateway.sh" || return $?
  bash "$REPO_ROOT/modules/gcp/infra/scripts/test-setup-env-sm.sh" || return $?
  bash "$REPO_ROOT/modules/aws/infra/scripts/test-preflight-names.sh" || return $?
  bash "$REPO_ROOT/modules/gcp/infra/scripts/test-preflight-names.sh" || return $?
  bash "$REPO_ROOT/modules/gcp/infra/scripts/test-preflight.sh"
}

# AWS, Azure and GCP write their two values files with one helper. Each module
# carries a copy, so that a module works on its own. The copies must stay
# identical, and the AWS test of the helper then covers all three; a module
# without its copy fails its own values test. The test merges with helm, so CI
# treats a missing helm as a failure, as check_values does.
check_values_helper() {
  local provider copy rc=0
  for provider in azure gcp; do
    copy="$REPO_ROOT/modules/$provider/helm/scripts/_values.sh"
    [ -f "$copy" ] || continue
    cmp -s "$REPO_ROOT/modules/aws/helm/scripts/_values.sh" "$copy" || {
      echo "check: modules/$provider/helm/scripts/_values.sh differs from the AWS copy; keep the three identical" >&2
      rc=1
    }
  done
  [ "$rc" -eq 0 ] || return "$rc"
  if ! command -v helm >/dev/null 2>&1; then
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
      echo "check: helm is not installed, so the values helper test could not run" >&2
      return 2
    fi
    echo "   (helm not installed, skipping the values helper test)"
    return 0
  fi
  bash "$REPO_ROOT/modules/aws/helm/scripts/test-values-render.sh"
}

# Print the terraform roots at or beneath one repo-relative directory. Roots are
# discovered rather than listed so a new one cannot be silently missed, and so a
# CI leg can scope itself to modules/<provider> without carrying a second copy
# of the rule. A root is any directory with its own versions.tf, minus the
# internal child modules under modules/<provider>/<root>/modules/<child>/:
# those are validated transitively via --call-module-type=all, and four of them
# (azure keyvault, redis, k8s-cluster, smithdb) do carry a versions.tf, so depth
# alone cannot tell them apart from a root. Depth varies anyway,
# modules/aws/infra is two levels down and modules/byoc/aws/langsmith-byoc-role
# is three.
discover_roots() {
  local versions
  while IFS= read -r versions; do
    versions=${versions#./}
    [ -n "$versions" ] || continue
    case "${versions#modules/}" in */modules/*) continue ;; esac
    echo "${versions%/versions.tf}"
  done <<EOF
$(cd "$REPO_ROOT" && find "$1" -name versions.tf -not -path '*/.terraform/*' | sort)
EOF
}

# A local chart a root installs with helm_release is never rendered by validate
# or by the plan tests (the helm provider is mocked there), so a template error
# would first show on a cluster. Each ci/*-values.yaml is one way the chart is
# meant to render (baremetal's datastores: one per runtime); lint --strict and
# template both fail on a missing required value or a schema violation.
check_charts() {
  command -v helm >/dev/null 2>&1 || {
    echo "   (helm not installed, skipping chart lint)"; return 0; }
  local chart values rc=0
  while IFS= read -r chart; do
    [ -n "$chart" ] || continue
    chart=${chart%/ci}
    for values in "$REPO_ROOT/$chart"/ci/*-values.yaml; do
      [ -f "$values" ] || continue
      echo "== helm $chart with ci/${values##*/}"
      helm lint --strict "$REPO_ROOT/$chart" -f "$values" >/dev/null || {
        helm lint --strict "$REPO_ROOT/$chart" -f "$values"; rc=1; continue; }
      helm template ci "$REPO_ROOT/$chart" -f "$values" >/dev/null || rc=1
    done
  done <<EOF
$(cd "$REPO_ROOT" && find "$1" -type d -name ci -path '*/charts/*' -not -path '*/.terraform/*' | sort)
EOF
  return "$rc"
}

# The example values reach the published chart only through deploy.sh on a live
# cluster, so a values change the chart rejects, or one that changes which
# services autoscale, would first show on a deploy. Each test-values.sh renders
# them offline. It fetches the chart, so CI treats a missing helm as a failure
# rather than a skip: a skipped leg would pass having checked nothing.
check_values() {
  local tests t rc=0 status
  tests=$(cd "$REPO_ROOT" && find "$1" -path '*/helm/scripts/test-values.sh' -not -path '*/.terraform/*' | sort)
  [ -n "$tests" ] || return 0
  if ! command -v helm >/dev/null 2>&1; then
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
      echo "check: helm is not installed, so the values tests could not run" >&2
      return 2
    fi
    echo "   (helm not installed, skipping values tests)"
    return 0
  fi
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    echo "== values $t"
    bash "$REPO_ROOT/$t" || { status=$?; [ "$status" -le "$rc" ] || rc=$status; }
  done <<EOF
$tests
EOF
  return "$rc"
}

case "${1:-}" in
  --scripts) check_scripts; exit $? ;;
esac

lint_all=0
if [ $# -eq 0 ]; then
  set -- modules
  lint_all=1
fi

# Expand each named directory into the roots beneath it. An empty expansion
# fails rather than passing quietly: a CI leg scoped to one provider would
# otherwise report success having checked nothing.
roots=()
for arg in "$@"; do
  arg=${arg#"$REPO_ROOT/"}
  arg=${arg%/}
  if [ ! -d "$REPO_ROOT/$arg" ]; then
    echo "check: no such dir: $arg" >&2
    exit 2
  fi
  before=${#roots[@]}
  while IFS= read -r _root; do
    [ -n "$_root" ] || continue
    roots+=("$_root")
  done <<EOF
$(discover_roots "$arg")
EOF
  if [ "${#roots[@]}" -eq "$before" ]; then
    echo "check: no terraform root under $arg. A root has its own versions.tf; child" >&2
    echo "modules (modules/*/infra/modules/*) are checked via their parent root." >&2
    exit 2
  fi
done

# Skipped rather than failed, like tflint and shellcheck below and like
# plan-tests.sh. CI installs terraform, so this never passes a CI leg.
if ! command -v terraform >/dev/null 2>&1; then
  echo "   (terraform not installed, skipping validate and tflint)"
  if [ "$lint_all" -eq 1 ]; then
    check_scripts; exit $?
  fi
  exit 0
fi

# Provider dirs already handled, so tflint --init runs once per provider rather
# than per root. Space-delimited for bash 3.2 (no associative arrays).
tflint_inited=" "
status=0
# Raise status, never lower it, so a later failing check cannot mask a 2.
fail() { [ "$1" -le "$status" ] || status=$1; }

for rel in "${roots[@]}"; do
  dir="$REPO_ROOT/$rel"
  # Everything provider-scoped (the tflint config) hangs off the provider dir.
  provider=${rel#modules/}
  provider=${provider%%/*}
  provider_dir="$REPO_ROOT/modules/$provider"

  echo "== check $rel"

  if [ "$rel" = modules/aws/infra ]; then
    bash "$dir/scripts/test-quickstart.sh" || fail $?
  fi

  # Init every run, not only when .terraform is missing: one left from before a
  # child module was added fails validate with "Module not installed". With the
  # plugin cache warm, a re-init only relinks providers. -backend=false keeps
  # whatever backend the root was already initialized with. Stdout is dropped
  # as in plan-tests.sh, since it now repeats every run; errors go to stderr.
  (cd "$dir" && terraform init -backend=false -input=false -no-color >/dev/null) || {
    fail 2; continue; }

  (cd "$dir" && terraform validate -no-color) || fail 1

  if command -v tflint >/dev/null 2>&1; then
    # The provider plugin pin lives in modules/<provider>/.tflint.hcl. tflint
    # only looks for .tflint.hcl in its working directory (and then $HOME) --
    # it does NOT walk up the tree -- so with --chdir pointing at the root, the
    # config has to be passed explicitly or the provider ruleset silently never
    # loads and only the bundled terraform rules run.
    tflint_cfg="$provider_dir/.tflint.hcl"
    tflint_args=(--chdir="$dir" --call-module-type=all --format=compact
                 --minimum-failure-severity="$TFLINT_SEVERITY")
    if [ -f "$tflint_cfg" ]; then
      tflint_args+=(--config="$tflint_cfg")
      # Plugins install to ~/.tflint.d/plugins; idempotent once warm, and
      # required at least once per machine or tflint exits "plugin not found".
      case "$tflint_inited" in
        *" $provider "*) ;;
        *)
          tflint --init --config="$tflint_cfg" >/dev/null || {
            echo "   tflint --init failed for $provider" >&2; fail 2; }
          tflint_inited="$tflint_inited$provider "
          ;;
      esac
    else
      echo "   (no $provider/.tflint.hcl, bundled terraform rules only)"
    fi
    tflint "${tflint_args[@]}" || fail 1
  else
    echo "   (tflint not installed, skipping lint)"
  fi
done

for arg in "$@"; do
  check_charts "${arg#"$REPO_ROOT/"}" || fail $?
  check_values "${arg#"$REPO_ROOT/"}" || fail $?
done

if [ "$lint_all" -eq 1 ]; then
  check_scripts || fail $?
fi

exit "$status"
