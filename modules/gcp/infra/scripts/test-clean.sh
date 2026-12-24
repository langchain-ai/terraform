#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-clean.sh — Checks what clean.sh deletes, and when it refuses to.
# Runs the whole script in a temporary module against fake gcloud and terraform. No GCP project, credentials, or real state.
#
# Usage: bash infra/scripts/test-clean.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
unset TF_VAR_project_id TF_VAR_name_prefix TF_VAR_environment TF_WORKSPACE TF_DATA_DIR LANGSMITH_INFRA_DIR LANGSMITH_VALUES_DIR

mkdir "$TMP/bin"
# SECRETS lists the secrets in the fake project.
cat > "$TMP/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "secrets list --project test-project "*)
    [[ -z "$LOOKUP_ERROR" ]] || { echo "ERROR: $LOOKUP_ERROR" >&2; exit 1; }
    for s in $SECRETS; do echo "$s"; done ;;
  *) echo "unexpected: gcloud $*" >> "$FAKE/unexpected"; exit 1 ;;
esac
FAKE
# Like the real one, state pull prints nothing when the selected state does not exist, and fails before terraform init.
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "-chdir="*" workspace show") echo "${SELECTED:-default}" ;;
  "-chdir="*" state pull")
    case "$PULL" in
      LOCAL) cat "${1#-chdir=}/${SELECTED:+terraform.tfstate.d/$SELECTED/}terraform.tfstate" 2>/dev/null || true ;;
      UNINITIALIZED) echo "Error: Module not installed" >&2; exit 1 ;;
      *) printf '%s' "$PULL" ;;
    esac ;;
  *) echo "unexpected: terraform $*" >> "$FAKE/unexpected"; exit 1 ;;
esac
FAKE
chmod +x "$TMP/bin/"*

EMPTY_STATE='{"version": 4, "resources": []}'
instances='"instances": [{"attributes": {"password": "state-only-value"}}]'
LIVE_STATE='{"version": 4, "resources": [{"module": "module.redis", "mode": "managed", "type": "google_redis_instance", "name": "this", '"$instances"'}]}'
DEPOSED_STATE='{"version": 4, "resources": [{"mode": "managed", "type": "google_redis_instance", "name": "this", "instances": [{"deposed": "a1", "attributes": {}}]}]}'
DATA_STATE='{"version": 4, "resources": [{"mode": "data", "type": "google_client_config", "name": "this", '"$instances"'}]}'

REMOVED="infra/terraform.tfvars infra/terraform.tfstate infra/terraform.tfstate.backup infra/terraform.tfstate.1700000000.backup
  infra/tfplan infra/plan.out infra/.pg_password helm/values/langsmith-values.yaml helm/values/langsmith-values-overrides.yaml
  helm/values/langsmith-values-local.yaml helm/values/langsmith-sandbox-values-overrides.yaml helm/values/values-overrides.yaml"
KEPT="infra/terraform.tfvars.example infra/terraform.tfvars.minimum infra/backend.tf infra/main.tf infra/.terraform/providers
  helm/values/langsmith-values-local.yaml.example helm/values/examples/langsmith-values-ha.yaml"

# setup [state] [tfvars] makes a module as it looks after teardown.
setup() {
  M="$TMP/gcp"
  rm -rf "$M" "$TMP/unexpected"
  mkdir -p "$M/infra/scripts" "$M/infra/.terraform" "$M/helm/values/examples"
  cp "$SCRIPT_DIR/clean.sh" "$SCRIPT_DIR/_common.sh" "$M/infra/scripts/"
  local f
  for f in $REMOVED $KEPT; do echo "# placeholder" > "$M/$f"; done
  printf '%s' "${1:-$EMPTY_STATE}" > "$M/infra/terraform.tfstate"
  printf '%b' "${2:-project_id = \"test-project\"\nname_prefix = \"acme\" # note\nenvironment = \"dev\"\n}" > "$M/infra/terraform.tfvars"
}

# run <name> <want exit> <want message> <all|none: which files are removed> [answers]
# Reads PULL, SELECTED (the workspace), SECRETS, and LOOKUP_ERROR.
run() {
  local name="$1" want="$2" message="$3" removes="$4" got=0 f problem="" before
  before="$(cd "$M" && find . -type f | sort)"
  printf '%b' "${5:-}" | PATH="$TMP/bin:$PATH" FAKE="$TMP" PULL="${PULL:-LOCAL}" SELECTED="${SELECTED:-}" SECRETS="${SECRETS:-}" LOOKUP_ERROR="${LOOKUP_ERROR:-}" \
    bash ${TRACE:+-x} "$M/infra/scripts/clean.sh" > "$TMP/out" 2>&1 || got=$?
  [[ "$got" == "$want" ]] || problem="exit $got, want $want"
  grep -qF -- "$message" "$TMP/out" || problem="$problem; missing message: $message"
  ! grep -q state-only-value "$TMP/out" || problem="$problem; printed a credential from state"
  [[ ! -e "$TMP/unexpected" ]] || problem="$problem; $(cat "$TMP/unexpected")"
  if [[ "$removes" == all ]]; then
    for f in $REMOVED; do [[ ! -e "$M/$f" ]] || problem="$problem; left $f"; done
    for f in $KEPT; do [[ -e "$M/$f" ]] || problem="$problem; deleted $f"; done
  elif [[ "$before" != "$(cd "$M" && find . -type f | sort)" ]]; then
    problem="$problem; deleted files"
  fi
  if [[ -z "$problem" ]]; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name ($problem)"; tail -15 "$TMP/out" | sed 's/^/        /'
  fi
}

setup; run "a finished teardown is cleaned, and templates stay" 0 "Removed: infra/terraform.tfvars" all "y\n"
run "a second run has nothing to do" 0 "No local generated files" none
setup; run "it lists the files before asking" 0 "helm/values/langsmith-values-local.yaml" none "n\n"
setup; run "no answer deletes nothing" 0 "Aborted" none
setup "$DATA_STATE"; run "data sources do not block it" 0 "Removed: infra/terraform.tfvars" all "y\n"

setup "$LIVE_STATE"; run "live resources block it" 1 "module.redis.google_redis_instance.this" none "y\ny\n"
setup "$LIVE_STATE"; TRACE=1 run "bash -x does not print the state" 1 "still tracks resources" none "y\ny\n"
many="$(for i in 1 2 3 4 5 6 7 8 9 10 11 12; do printf ', {"mode": "managed", "type": "terraform_data", "name": "r%s", "instances": [{}]}' "$i"; done)"
setup "{\"resources\": [${many#, }]}"; run "a long list of live resources is shortened" 1 "... and 2 more" none "y\ny\n"
setup "$DEPOSED_STATE"; run "a deposed resource blocks it" 1 "still tracks resources" none "y\ny\n"
setup; PULL="$LIVE_STATE" run "live resources in remote state block it" 1 "still tracks resources" none "y\ny\n"
setup "$LIVE_STATE"; PULL="$EMPTY_STATE" run "a live local state blocks it when another state is selected" 1 "infra/terraform.tfstate" none "y\ny\n"
setup "$LIVE_STATE"; PULL=UNINITIALIZED run "a live local state blocks it before init" 1 "still tracks resources" none "y\ny\n"

setup; printf 'terraform {\n  backend "gcs" {}\n}\n' > "$M/infra/backend.tf"
PULL=UNINITIALIZED run "unreadable remote state stops by default" 0 "Could not read Terraform state" none "\n"
PULL=UNINITIALIZED run "unreadable remote state can be overridden" 0 "Removed: infra/terraform.tfvars" all "y\ny\n"
setup "not json"; PULL="$EMPTY_STATE" run "a damaged local state stops by default" 0 "Could not read infra/terraform.tfstate" none "\n"

setup; rm "$M/infra/terraform.tfstate"
run "a plain yes does not delete backups without a state" 0 "No Terraform state found here" none "y\ny\n"
run "backups without a state need the typed confirmation" 0 "Removed: infra/terraform.tfstate.backup" all "DELETE BACKUPS\ny\n"

# setup-env.sh decides which secrets exist, so each key it can store must block the cleanup.
keys="$(sed -nE 's/^[[:space:]]*_sm_secret "([a-z-]+)".*/\1/p' "$SCRIPT_DIR/setup-env.sh")"
[[ -n "$keys" ]] || { echo "  FAIL  found no secret keys in setup-env.sh"; FAIL=$((FAIL + 1)); }
for key in $keys; do
  setup; SECRETS="langsmith-acme-dev-$key" run "a remaining $key blocks it" 1 "gcloud secrets delete langsmith-acme-dev-$key --project test-project" none "y\ny\n"
done
setup; SECRETS="langsmith-acme-dev-jwt-secret" run "the delete commands come with a warning about live deployments" 1 "still running needs these secrets" none "y\ny\n"
setup; SECRETS="acme-dev-langsmith" run "a remaining Terraform secret blocks it" 1 "gcloud secrets delete acme-dev-langsmith " none "y\ny\n"
setup; SECRETS="langsmith-acme-dev-two-jwt-secret langsmith-acme-jwt-secret other-acme-dev-langsmith" run "similar deployments' secrets do not block it" 0 "Removed: infra/terraform.tfvars" all "y\n"
setup "" 'project_id = "test-project"\n'; SECRETS="langsmith-ls-prod-jwt-secret" run "unset names use the Terraform defaults" 1 "langsmith-ls-prod-jwt-secret" none "y\ny\n"
setup; LOOKUP_ERROR="PERMISSION_DENIED: no access" run "a failed secret check blocks it" 1 "PERMISSION_DENIED: no access" none "y\ny\n"
setup; rm "$M/infra/terraform.tfvars"
run "missing terraform.tfvars blocks it" 1 "terraform.tfvars not found" none "y\ny\n"

# setup_workspaces [state of the selected workspace, feature] also adds another workspace, which is still in use.
setup_workspaces() {
  local d
  setup
  for d in feature other; do mkdir -p "$M/infra/terraform.tfstate.d/$d"; echo "$LIVE_STATE" > "$M/infra/terraform.tfstate.d/$d/terraform.tfstate.backup"; done
  echo "$LIVE_STATE" > "$M/infra/terraform.tfstate.d/other/terraform.tfstate"
  echo "${1:-$EMPTY_STATE}" > "$M/infra/terraform.tfstate.d/feature/terraform.tfstate"
}
feature="infra/terraform.tfstate.d/feature/terraform.tfstate infra/terraform.tfstate.d/feature/terraform.tfstate.backup"
other="infra/terraform.tfstate.d/other/terraform.tfstate infra/terraform.tfstate.d/other/terraform.tfstate.backup"
setup_workspaces; SELECTED=feature REMOVED="$REMOVED $feature" KEPT="$KEPT $other" run "the selected workspace's state is removed, and others are kept" 0 "Removed: infra/terraform.tfstate.d/feature/terraform.tfstate.backup" all "y\n"
setup_workspaces; KEPT="$KEPT $feature $other" run "the default workspace leaves the others, and lists them" 0 "     infra/terraform.tfstate.d/feature/terraform.tfstate.backup" all "y\n"
setup_workspaces "$LIVE_STATE"; SELECTED=feature run "live resources in the selected workspace block it" 1 "still tracks resources" none "y\ny\n"
setup_workspaces "$LIVE_STATE"; SELECTED=feature PULL="$EMPTY_STATE" run "a live local workspace state blocks it when the state is remote" 1 "infra/terraform.tfstate.d/feature/terraform.tfstate still tracks" none "y\ny\n"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
