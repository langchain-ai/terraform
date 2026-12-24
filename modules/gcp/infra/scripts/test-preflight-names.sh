#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-preflight-names.sh — Checks that preflight.sh stops on a deployment name that is already in use.
# Runs the whole script against fake gcloud, terraform, and curl. No GCP project, credentials, or Terraform state.
#
# Usage: bash infra/scripts/test-preflight-names.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
unset TF_VAR_name_prefix TF_VAR_environment

mkdir -p "$TMP/bin" "$TMP/infra/scripts"
cp "$SCRIPT_DIR/preflight.sh" "$TMP/infra/scripts/"

# EXISTING lists the resources in the fake project, and LOOKUP_ERROR replaces every "not found" answer.
cat > "$TMP/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
has() { case " $EXISTING " in *" $1 "*) return 0 ;; esac; return 1; }
missing() { echo "ERROR: ${LOOKUP_ERROR:-$1}" >&2; exit 1; }
case "$*" in
  "container clusters list"*)
    [[ -z "$LOOKUP_ERROR" ]] || missing
    [[ -z "$PARTIAL" ]] || echo "WARNING: The following zones did not respond: us-west2-a. List results may be incomplete." >&2
    for r in $EXISTING; do case "$r" in *-gke) printf '%s\tus-west2\n' "$r" ;; esac; done ;;
  "compute networks describe"*) has "$4" && echo "$4" || missing "(gcloud.compute.networks.describe) Could not fetch resource: The resource 'projects/test-project/global/networks/$4' was not found" ;;
  "iam service-accounts describe"*) has "${4%%@*}" && echo "$4" || missing "(gcloud.iam.service-accounts.describe) NOT_FOUND: Unknown service account" ;;
  "secrets describe"*) has "$3" && echo "$3" || missing "(gcloud.secrets.describe) NOT_FOUND: Secret not found" ;;
  *access*latest*|*"secrets create"*|"services enable"*) echo "unexpected: $*" >> "$FAKE/unexpected" ;;
  "auth print-access-token"*) echo token ;;
  "config get-value project"*) echo test-project ;;
  "billing projects describe"*) echo True ;;
esac
FAKE
# Like the real one, it fails before terraform init, whether or not any state exists.
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"state pull"*)
    case "$STATE" in
      UNINITIALIZED) echo "Error: Module not installed" >&2; exit 1 ;;
      EMPTY) ;;
      *) printf '%s' "$STATE" ;;
    esac ;;
  *) echo '{"terraform_version":"1.9.0"}' ;;
esac
FAKE
# Grants every permission it is asked about.
cat > "$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
for arg in "$@"; do case "$arg" in '{"permissions"'*) printf '%s' "$arg" ;; esac; done
FAKE
printf '#!/usr/bin/env bash\n' | tee "$TMP/bin/kubectl" > "$TMP/bin/helm"
chmod +x "$TMP/bin/"*

# state <mode> <type>=<id>... prints a state with one resource per pair.
# Each resource also carries a credential, and nested objects that must not be read as the resource itself.
state() {
  local mode="$1" pair sep=""
  shift
  printf '{"version": 4, "resources": ['
  for pair in "$@"; do
    printf '%s{"mode": "%s", "type": "%s", "instances": [{"attributes": {"access": [{"mode": "audit"}], "id": "%s", "password": "state-only-value"}}]}' "$sep" "$mode" "${pair%%=*}" "${pair#*=}"
    sep=,
  done
  printf ']}\n'
}

DEFAULT_TFVARS='name_prefix = "acme" # note\nenvironment = "dev"\n'

# An empty <state> is a checkout before terraform init.
# run <name> <want exit> <want message> <existing> <state> [lookup error] [extra tfvars]
run() {
  local name="$1" want="$2" message="$3" got=0
  printf 'project_id = "test-project"\n%b' "${7:-$DEFAULT_TFVARS}" > "$TMP/infra/terraform.tfvars"
  rm -f "$TMP/unexpected"
  PATH="$TMP/bin:$PATH" FAKE="$TMP" HOME="$TMP" PARTIAL="${PARTIAL:-}" EXISTING="$4" STATE="${5:-UNINITIALIZED}" LOOKUP_ERROR="${6:-}" \
    bash ${TRACE:+-x} "$TMP/infra/scripts/preflight.sh" -y > "$TMP/out" 2>&1 || got=$?
  if [[ "$got" == "$want" && ! -e "$TMP/unexpected" ]] && grep -qF -- "$message" "$TMP/out" && ! grep -q state-only-value "$TMP/out"; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name (exit $got, want $want, message: $message)"; tail -15 "$TMP/out" | sed 's/^/        /'
  fi
}

P=projects/test-project
OWN_ALL="$(state managed "google_container_cluster=$P/locations/us-west2/clusters/acme-dev-gke" "google_compute_network=$P/global/networks/acme-dev-vpc" "google_service_account=$P/serviceAccounts/acme-langsmith@test-project.iam.gserviceaccount.com")"
ALL="acme-dev-gke acme-dev-vpc acme-langsmith langsmith-acme-dev-postgres-password"

run "an unused name passes" 0 "Deployment name 'acme-dev' is free" "" ""
run "another deployment's similar name passes" 0 "Deployment name 'acme-dev' is free" "acme-dev-two-gke acme-dev-two-vpc langsmith-acme-dev-two-postgres-password" ""
run "a cluster outside the state fails" 1 "GKE cluster 'acme-dev-gke' already exists" "acme-dev-gke" ""
run "a network outside the state fails" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" ""
run "a service account from another environment fails" 1 "Service account 'acme-langsmith' already exists" "acme-langsmith" ""
run "a taken name warns against setup-env.sh" 1 "Do not source setup-env.sh" "$ALL" ""
run "a deployment that owns its resources passes" 0 "belongs to this deployment" "$ALL" "$OWN_ALL"
run "a partly applied deployment still fails on the taken name" 1 "GKE cluster 'acme-dev-gke' already exists" "$ALL" "$(state managed "google_compute_network=$P/global/networks/acme-dev-vpc")"
run "the same name in another project's state fails" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" "$(state managed "google_compute_network=projects/other/global/networks/acme-dev-vpc")"
run "a data source does not count as owned" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" "$(state data "google_compute_network=$P/global/networks/acme-dev-vpc")"
run "secrets alone warn" 0 "setup-env.sh will reuse them" "langsmith-acme-dev-postgres-password" ""
run "a taken name fails after init with nothing applied" 1 "GKE cluster 'acme-dev-gke' already exists" "$ALL" EMPTY
printf '%s' "$OWN_ALL" > "$TMP/infra/terraform.tfstate"
run "local state counts before init" 0 "belongs to this deployment" "$ALL" ""
rm "$TMP/infra/terraform.tfstate"
printf '# backend "gcs" {}\n' > "$TMP/infra/backend.tf"
run "a commented-out backend still fails on a taken name" 1 "GKE cluster 'acme-dev-gke' already exists" "$ALL" ""
printf 'terraform {\n  backend "gcs" {}\n}\n' > "$TMP/infra/backend.tf"
run "a remote backend before init warns" 0 "before you source setup-env.sh" "$ALL" ""
rm "$TMP/infra/backend.tf"
mkdir "$TMP/infra/terraform.tfstate.d"
run "other workspaces before init warn" 0 "before you source setup-env.sh" "$ALL" ""
rmdir "$TMP/infra/terraform.tfstate.d"
run "a denied lookup warns" 0 "Could not check whether" "" "" "PERMISSION_DENIED: denied on resource (or it was not found)"
run "a disabled API warns" 0 "because its API is disabled" "" "" "SERVICE_DISABLED: API has not been used in project"
run "unset names use the Terraform defaults" 1 "VPC network 'ls-prod-vpc' already exists" "ls-prod-vpc" "" "" 'region = "us-west2"\n'
run "the service account is ignored when its module is off" 0 "Deployment name 'acme-dev' is free" "acme-langsmith" "" "" 'name_prefix = "acme"\nenvironment = "dev"\nenable_gcp_iam_module = false\n'
PARTIAL=1 run "an incomplete cluster list warns" 0 "lookup was incomplete" "" ""
PARTIAL=1 run "a taken name in an incomplete list fails" 1 "GKE cluster 'acme-dev-gke' already exists" "acme-dev-gke" ""
run "an ID nested in another resource does not count as owned" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" "{\"resources\": [{\"mode\": \"managed\", \"type\": \"google_compute_network\", \"instances\": [{\"attributes\": {\"target\": {\"id\": \"$P/global/networks/acme-dev-vpc\"}}}]}]}"
run "an ID on another resource type does not count as owned" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" "$(state managed "terraform_data=$P/global/networks/acme-dev-vpc")"
run "a deposed object does not count as owned" 1 "VPC network 'acme-dev-vpc' already exists" "acme-dev-vpc" "{\"resources\": [{\"mode\": \"managed\", \"type\": \"google_compute_network\", \"instances\": [{\"deposed\": \"a1\", \"attributes\": {\"id\": \"$P/global/networks/acme-dev-vpc\"}}]}]}"
run "state that does not parse warns" 0 "state could not be read" "$ALL" "not json"
TRACE=1 run "bash -x does not print the state" 0 "belongs to this deployment" "$ALL" "$OWN_ALL"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
