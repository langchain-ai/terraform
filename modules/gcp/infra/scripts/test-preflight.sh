#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-preflight.sh — Checks what preflight.sh fails on, warns about, and passes.
# Runs the whole script against fake gcloud, gsutil, terraform, and curl. No GCP project, credentials, or Terraform state.
# test-preflight-names.sh covers the deployment name check.
#
# Usage: bash infra/scripts/test-preflight.sh
set -uo pipefail
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
# A variable set in the caller's shell must not change a case. ZONE is a common one for GCP users.
unset CI TF_VAR_name_prefix TF_VAR_environment TF_VAR_postgres_source TF_VAR_redis_source
unset AUTH PROJECT ACTIVE BILLING SDK APIS_OFF DENY IAM QUOTAS ZONE BUCKET ANSWER WANT_REGION

mkdir -p "$TMP/bin" "$TMP/infra/scripts"
cp "$SCRIPT_DIR/preflight.sh" "$TMP/infra/scripts/"

# ── Fake commands ─────────────────────────────────────────────────────────────
# Each case overrides these through the environment:
#   AUTH=fail  PROJECT=<denied|offline|disabled>  ACTIVE=<project>  BILLING=<True|False|"">  SDK=<version>
#   APIS_OFF="<api> ..." or "fail"  DENY="<permission> ..."  IAM=<a reply in the fake curl>  WANT_REGION=<region>
#   QUOTAS="<metric> <limit> <usage>" lines
#   ZONE=<dns zone>  BUCKET=<create-fails|delete-fails>
# A command the fakes do not know is recorded, and fails the case: preflight must not change anything by default.
cat > "$TMP/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  version*) echo "Google Cloud SDK ${SDK:-500.0.0}" ;;
  "auth print-access-token"*)
    [[ "${AUTH:-}" != fail ]] || exit 1
    echo secret-token-value ;;
  "config get-value project"*) echo "${ACTIVE:-test-project}" ;;
  "projects describe test-project"*)
    case "${PROJECT:-}" in
      denied) echo "ERROR: (gcloud.projects.describe) [me@example.com] does not have permission to access projects instance [test-project] (or it may not exist): The caller does not have permission." >&2; exit 1 ;;
      offline) echo "ERROR: gcloud crashed (ProxyError): HTTPSConnectionPool(host='cloudresourcemanager.googleapis.com', port=443): Max retries exceeded with url: /v1/projects/test-project?alt=json" >&2; exit 1 ;;
      disabled) echo "WARNING: Python 3.9 is no longer supported." >&2; echo "ERROR: (gcloud.projects.describe) PERMISSION_DENIED: Cloud Resource Manager API has not been used in project quota-project before or it is disabled." >&2; exit 1 ;;
    esac ;;
  "billing projects describe test-project"*) echo "${BILLING-True}" ;;
  "services list --enabled --project test-project --format=value(config.name)")
    [[ "${APIS_OFF:-}" != fail ]] || exit 1
    for api in $MAIN_APIS notredis.googleapis.com; do
      case " ${APIS_OFF:-} " in *" $api "*) ;; *) echo "$api" ;; esac
    done ;;
  "container clusters list"*) ;;
  "compute networks describe"*) echo "ERROR: The resource 'projects/test-project/global/networks/$4' was not found" >&2; exit 1 ;;
  "iam service-accounts describe"*) echo "ERROR: (gcloud.iam.service-accounts.describe) NOT_FOUND: Unknown service account" >&2; exit 1 ;;
  "secrets describe"*) echo "ERROR: (gcloud.secrets.describe) NOT_FOUND: Secret not found" >&2; exit 1 ;;
  "compute regions describe ${WANT_REGION:-us-west2} --project test-project --flatten=quotas[] --format=value(quotas.metric,quotas.limit,quotas.usage)") printf '%s\n' "$QUOTAS" ;;
  "dns managed-zones list"*"dnsName:example.com."*) echo "${ZONE:-}" ;;
  "dns managed-zones describe"*) echo ns1.example.net. ;;
  *) echo "gcloud $*" >> "$FAKE/unexpected" ;;
esac
FAKE
cat > "$TMP/bin/gsutil" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "mb -p test-project -l us-west2 gs://langsmith-preflight-test-"* | "rb gs://langsmith-preflight-test-"*) ;;
  *) echo "gsutil $*" >> "$FAKE/unexpected" ;;
esac
echo "$1" >> "$FAKE/gsutil"
case "$1:${BUCKET:-}" in mb:create-fails | rb:delete-fails) exit 1 ;; esac
FAKE
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *"state pull"*) ;;
  version) printf 'Terraform v1.9.8\non linux_amd64\n' ;;
  *) echo "terraform $*" >> "$FAKE/unexpected" ;;
esac
FAKE
# Answers like testIamPermissions: the requested permissions the caller holds, or an error for a request Google would refuse.
# Records the permissions it was asked about.
cat > "$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
case "${IAM:-}" in
  disabled) echo '{"error": {"code": 403, "message": "Cloud Resource Manager API has not been used in project 1 before or it is disabled.", "status": "PERMISSION_DENIED"}}'; exit 0 ;;
  text) echo '{"error": "blocked"}'; exit 0 ;;
  echoed) printf '{"error": {"message": "refused: %s"}}' "$*" | tr -d '\n' | sed 's/{"permissions.*/"}}/'; exit 0 ;;
  offline) exit 7 ;;
  cutoff) echo '{"permissions": ["container.clusters.create"]}'; exit 18 ;;
  html) echo '<html>Blocked by proxy</html>'; exit 0 ;;
  other) echo '{"status": "blocked"}'; exit 0 ;;
  none) echo '{}'; exit 0 ;;
esac
python3 - "$@" <<'PY'
import json, os, sys
args = sys.argv[1:]
want = ["-s", "-X", "POST", "https://cloudresourcemanager.googleapis.com/v1/projects/test-project:testIamPermissions",
        "-H", "Authorization: Bearer secret-token-value", "-H", "Content-Type: application/json", "-d"]
try:
    assert args[:-1] == want
    asked = json.loads(args[-1])["permissions"]
except Exception:
    print(json.dumps({"error": {"message": "the fake refused this request"}}))
    sys.exit()
with open(os.environ["FAKE"] + "/asked", "a") as f:
    f.write(" ".join(asked) + "\n")
denied = os.environ.get("DENY", "").split()
print(json.dumps({"permissions": [p for p in asked if p not in denied]}))
PY
FAKE
printf '#!/usr/bin/env bash\n' | tee "$TMP/bin/kubectl" > "$TMP/bin/helm"
chmod +x "$TMP/bin/"*

PLENTY='CPUS 3000.0 0.0
N2_CPUS 5000.0 0.0
C3_CPUS 5000.0 0.0
LOCAL_SSD_TOTAL_GB 500000.0 0.0'

# The APIs that Terraform enables. The fake gcloud lists them as enabled, except the ones in APIS_OFF.
MAIN_APIS=$(sed -n '/"google_project_service" "apis"/,/^  \])/s/^ *"\([a-z]*\.googleapis\.com\)".*/\1/p' "$SCRIPT_DIR/../main.tf" | sort | tr '\n' ' ')

# ── Test helpers ──────────────────────────────────────────────────────────────
pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL  $1: $2"; tail -15 "$TMP/out" | sed 's/^/        /'; }

# run <name> <want exit> <want message> <tfvars> [preflight args...]
# The tfvars go after project_id, or replace the whole file when they set project_id. "none" writes no file.
run() {
  local name="$1" want="$2" message="$3" tfvars="$4" got=0
  shift 4
  rm -f "$TMP/unexpected" "$TMP/gsutil" "$TMP/asked" "$TMP/infra/terraform.tfvars"
  case "$tfvars" in
    none) ;;
    *project_id*) printf '%b\n' "$tfvars" > "$TMP/infra/terraform.tfvars" ;;
    *) printf 'project_id = "test-project"\n%b\n' "$tfvars" > "$TMP/infra/terraform.tfvars" ;;
  esac
  PATH="$TMP/bin:$PATH" FAKE="$TMP" HOME="$TMP" QUOTAS="${QUOTAS-$PLENTY}" MAIN_APIS="$MAIN_APIS" \
    bash "$TMP/infra/scripts/preflight.sh" ${@+"$@"} > "$TMP/out" 2>&1 <<< "${ANSWER:-}" || got=$?
  if [[ "$got" != "$want" ]]; then
    fail "$name" "exit $got, want $want"
  elif [[ -e "$TMP/unexpected" ]]; then
    fail "$name" "unexpected command: $(head -1 "$TMP/unexpected")"
  elif grep -qF secret-token-value "$TMP/out"; then
    fail "$name" "the access token was printed"
  elif ! grep -qF -- "$message" "$TMP/out"; then
    fail "$name" "missing message: $message"
  else
    pass "$name"
  fi
}

# These three check the last run.
says()     { if grep -qF -- "$2" "$TMP/out"; then pass "$1"; else fail "$1" "missing message: $2"; fi; }
not_says() { if grep -qF -- "$2" "$TMP/out"; then fail "$1" "unwanted message: $2"; else pass "$1"; fi; }
buckets()  {
  local got
  got=$(cat "$TMP/gsutil" 2>/dev/null | tr '\n' ' ')
  if [[ "${got% }" == "$2" ]]; then pass "$1"; else fail "$1" "gsutil calls '${got% }', want '$2'"; fi
}

CORE="container.clusters.create container.clusters.delete compute.networks.create compute.subnetworks.create compute.routers.create compute.firewalls.create iam.serviceAccounts.create iam.serviceAccounts.setIamPolicy storage.buckets.create resourcemanager.projects.getIamPolicy resourcemanager.projects.setIamPolicy serviceusage.services.enable"
SQL="cloudsql.instances.create cloudsql.databases.create"
REDIS="redis.instances.create"
PEERING="servicenetworking.services.addPeering compute.globalAddresses.create"
ZONES="dns.managedZones.create"
IN_CLUSTER='postgres_source = "in-cluster"\nredis_source = "in-cluster"\n'

# asks_for <name> <tfvars> <permissions besides the core ones>
asks_for() {
  local got want
  run "$1" 0 "all required permissions granted" "$2"
  got=$(tr ' ' '\n' < "$TMP/asked" | sort)
  # shellcheck disable=SC2086 # One permission per word.
  want=$(printf '%s\n' $CORE $3 | sort)
  if [[ "$got" == "$want" ]]; then
    pass "$1: the exact permissions"
  else
    fail "$1: the exact permissions" "$(diff <(echo "$want") <(echo "$got") | grep '^[<>]' | tr '\n' ' ')"
  fi
}

# ── Arguments and tools ───────────────────────────────────────────────────────
echo "Arguments and tools"
run "an unknown option fails" 1 "Unknown option: --nope" "" --nope
run "--domain without a value fails" 1 "--domain requires an argument" "" --domain
mkdir "$TMP/off"
mv "$TMP/bin/helm" "$TMP/bin/curl" "$TMP/off/"
# Only the fakes are on this PATH, so tools installed on the machine are not found. There is no fake python3.
got=0
PATH="$TMP/bin" "$BASH" "$TMP/infra/scripts/preflight.sh" > "$TMP/out" 2>&1 || got=$?
mv "$TMP/off/"* "$TMP/bin/"
if [[ "$got" == 1 ]]; then pass "a missing tool fails"; else fail "a missing tool fails" "exit $got, want 1"; fi
says "the missing tools are named" "Missing required tools: helm curl python3"
SDK=449.0.0 run "an old gcloud warns" 0 "gcloud SDK version may be outdated" ""
run "a current gcloud passes" 0 "Preflight complete!" ""
not_says "a current gcloud does not warn" "may be outdated"
says "the full Terraform version is shown" "Terraform version: 1.9.8"

# ── terraform.tfvars ──────────────────────────────────────────────────────────
echo "terraform.tfvars"
run "a missing terraform.tfvars fails" 1 "terraform.tfvars not found" none
run "an unset project_id fails" 1 "project_id not set" '# project_id = "test-project"'
run "the placeholder project_id fails" 1 "project_id not set" 'project_id = "your-gcp-project-id"'
run "comments after values are ignored" 0 "Project : test-project" 'project_id = "test-project" # ours\nregion = "us-west2" # closest'

# ── Project ───────────────────────────────────────────────────────────────────
echo "Project"
AUTH=fail run "no gcloud login fails" 1 "Not authenticated" ""
ACTIVE=other PROJECT=denied run "an inaccessible project fails" 1 "Project 'test-project' not found" ""
says "gcloud's own error is shown" "gcloud: ERROR: (gcloud.projects.describe) [me@example.com] does not have permission"
not_says "an inaccessible project is not suggested as the active one" "gcloud config set project"
PROJECT=offline run "a network failure is not blamed on the project" 1 "Could not reach Google to read project" ""
says "the network failure is shown" "gcloud crashed (ProxyError)"
not_says "a network failure is not a missing project" "not found or you don't have"
PROJECT=disabled run "a disabled Resource Manager API fails with the reason" 1 "The Cloud Resource Manager API is disabled" ""
says "gcloud's error names the project to enable it in" "has not been used in project quota-project"
not_says "a disabled API is not a missing project" "not found or you don't have"
ACTIVE=other run "another active gcloud project warns" 0 "gcloud active project ('other') differs" ""
BILLING=False run "disabled billing fails" 1 "Billing is not enabled" ""
BILLING="" run "unreadable billing warns" 0 "Could not verify billing status" ""
run "enabled APIs pass" 0 "All required APIs already enabled" ""
APIS_OFF="redis.googleapis.com sqladmin.googleapis.com" run "disabled APIs are counted, and pass" 0 "2 API(s) not yet enabled" ""
says "a disabled API is named" "API not yet enabled: redis.googleapis.com"
APIS_OFF="$MAIN_APIS" run "a project with no APIs enabled passes" 0 "Preflight complete!" ""
got=$(sed -n 's/.*API not \(yet \)\{0,1\}enabled: \([a-z]*\.googleapis\.com\) .*/\2/p' "$TMP/out" | sort | tr '\n' ' ')
if [[ -n "$MAIN_APIS" && "$got" == "$MAIN_APIS" ]]; then pass "the APIs match main.tf"; else fail "the APIs match main.tf" "preflight checks '$got', main.tf has '$MAIN_APIS'"; fi
APIS_OFF=cloudresourcemanager.googleapis.com run "Resource Manager must be enabled by hand" 0 "Terraform cannot enable this one" ""
says "the command to enable it is shown" "gcloud services enable cloudresourcemanager.googleapis.com --project test-project"
not_says "Terraform is not said to enable Resource Manager" "Terraform will enable"
not_says "with Resource Manager off, not all APIs are enabled" "All required APIs already enabled"
APIS_OFF=fail run "an unreadable API list warns" 0 "Could not list the enabled APIs" ""
not_says "an unreadable API list does not pass" "All required APIs already enabled"

# ── IAM permissions ───────────────────────────────────────────────────────────
echo "IAM permissions"
asks_for "unset sources use the Terraform defaults" "" "$SQL $REDIS $PEERING"
asks_for "external sources" 'postgres_source = "external" # Cloud SQL\nredis_source = "external"' "$SQL $REDIS $PEERING"
asks_for "in-cluster sources need no extra permissions" "$IN_CLUSTER" ""
asks_for "external Postgres only" 'postgres_source = "external"\nredis_source = "in-cluster"' "$SQL $PEERING"
asks_for "external Redis only" 'postgres_source = "in-cluster"\nredis_source = "external"' "$REDIS $PEERING"
asks_for "sandboxes" "${IN_CLUSTER}enable_sandboxes = true" "$REDIS $PEERING"
asks_for "Secret Manager" "${IN_CLUSTER}enable_secret_manager_module = true" "secretmanager.secrets.create"
asks_for "DNS with a certificate" "${IN_CLUSTER}enable_dns_module = true" "$ZONES compute.sslCertificates.create"
asks_for "DNS without a certificate" "${IN_CLUSTER}enable_dns_module = true\ndns_create_certificate = false" "$ZONES"
asks_for "DNS in an existing zone" "${IN_CLUSTER}enable_dns_module = true\ndns_create_zone = false" "compute.sslCertificates.create"
TF_VAR_postgres_source=in-cluster TF_VAR_redis_source=in-cluster asks_for "sources set through TF_VAR_*" "" ""
TF_VAR_postgres_source=in-cluster TF_VAR_redis_source=in-cluster asks_for "terraform.tfvars wins over TF_VAR_*" 'postgres_source = "external"\nredis_source = "external"' "$SQL $REDIS $PEERING"
asks_for "a created SmithDB metastore" "${IN_CLUSTER}enable_smithdb = true" "$SQL $PEERING"
asks_for "an external SmithDB metastore" "${IN_CLUSTER}enable_smithdb = true\nsmithdb_metastore_source = \"external\"" ""
EVERYTHING='enable_smithdb = true\nenable_sandboxes = true\nenable_secret_manager_module = true\nenable_dns_module = true'
asks_for "everything on asks once for each" "$EVERYTHING" "$SQL $REDIS $PEERING $ZONES secretmanager.secrets.create compute.sslCertificates.create"

DENY=container.clusters.create run "a denied permission fails" 1 "Preflight failed: 1 required IAM permission(s) missing" ""
says "the denied permission is named" "✗ container.clusters.create"
not_says "a granted permission is not listed" "✗ container.clusters.delete"
DENY=compute.globalAddresses.create run "a denied permission at the end of the list fails" 1 "✗ compute.globalAddresses.create" "$EVERYTHING"
DENY=$REDIS run "a denied permission for a feature that is off passes" 0 "all required permissions granted" "$IN_CLUSTER"
IAM=disabled run "an error reply fails with its message" 1 "Could not check IAM permissions: Cloud Resource Manager API has not been used" ""
says "the failure says the check did not run" "Preflight failed: the IAM permissions could not be checked"
not_says "a check that did not run lists no missing permissions" "Missing IAM permissions"
not_says "a check that did not run does not pass" "all required permissions granted"
IAM=offline run "no reply fails with the reason" 1 "Could not check IAM permissions: no valid reply" ""
IAM=html run "a reply that is not JSON fails with the reason" 1 "Could not check IAM permissions: no valid reply" ""
IAM=cutoff run "a reply that was cut off fails" 1 "Could not check IAM permissions: no valid reply" ""
IAM=other run "JSON that is not an answer fails" 1 "Could not check IAM permissions: no valid reply" ""
IAM=text run "an error without details is shown" 1 "Could not check IAM permissions: blocked" ""
IAM=echoed run "the token is hidden when a proxy echoes the request" 1 "Authorization: Bearer <token>" ""
IAM=none run "holding no permissions lists them all" 1 "Missing IAM permissions (12 total)" "$IN_CLUSTER"

# ── Quotas ────────────────────────────────────────────────────────────────────
echo "Quotas"
QUOTAS="CPUS 10.0 4.0" run "low CPU quota warns" 0 "Low CPUS in us-west2: 6 available, need ~8" ""
QUOTAS="CPUS 12.0 4.0" run "just enough CPU quota passes" 0 "CPUS: 8 available" ""
QUOTAS="CPUS 9.223372036854775807E18 0.0" run "an unmetered quota passes" 0 "CPUS: unmetered in us-west2" ""
WANT_REGION=europe-west4 run "the quota is read in the configured region" 0 "available in europe-west4" 'region = "europe-west4"'
QUOTAS="" run "an unreadable quota warns" 0 "Could not read CPUS quota" ""
run "SmithDB off says its quotas were skipped" 0 "SmithDB is disabled" ""

SDB='enable_smithdb = true\n'
run "minimal SmithDB has no node pools" 0 "no SmithDB node pools" "${SDB}sizing_profile = \"minimum\""
# 16 vCPU + 8 vCPU, at 3 nodes in each of 3 zones.
run "SmithDB pools in one family are added up" 0 "N2_CPUS: 5000 available in us-west2 (need ~216 " "$SDB"
says "SmithDB Local SSD is counted" "LOCAL_SSD_TOTAL_GB: 500000 available in us-west2 (need ~6750 "
QUOTAS="N2_CPUS 200.0 0.0" run "quota for one pool but not both warns" 0 "Low N2_CPUS in us-west2: 200 available, need ~216" "$SDB"
run "pinned zones and node counts are used" 0 "(need ~48 " "${SDB}smithdb_node_locations = [\"us-west2-a\", \"us-west2-b\"]\nsmithdb_instance_store_max_nodes = 1\nsmithdb_compute_max_nodes = 1"
run "a machine type with a suffix is counted" 0 "C3_CPUS: 5000 available in us-west2 (need ~72 " "${SDB}smithdb_instance_store_machine_type = \"c3-standard-8-lssd\""

# preflight.sh repeats the SmithDB defaults from locals.tf, because terraform output only shows the last apply.
# local_default <size> <key>
local_default() {
  awk -v size="$1" -v key="$2" '
    /smithdb_pool_defaults = \{/ { on = 1; next }
    on && /^  \}/ { exit }
    on && $1 == size { if (match($0, key " *= *\"?[a-z0-9-]+")) { v = substr($0, RSTART, RLENGTH); sub(/.*= *"?/, "", v); print v } }
  ' "$SCRIPT_DIR/../locals.tf"
}
for pair in default:small production:medium production-large:large; do
  profile="${pair%%:*}"
  size="${pair##*:}"
  # An empty default would match anything below.
  for key in local_ssd_type local_ssd_count network_disk_type compute_type; do
    [[ -n "$(local_default "$size" "$key")" ]] || fail "$size $key in locals.tf" "not found in locals.tf"
  done
  if ! grep -qE "^ *\"?$profile\"? *= \"$size\"" "$SCRIPT_DIR/../locals.tf"; then
    fail "$profile gives $size SmithDB in locals.tf" "not found in locals.tf"
  fi
  run "$profile uses the $size SmithDB from locals.tf" 0 "instance-store=3x3z-$(local_default "$size" local_ssd_type) + " "${SDB}sizing_profile = \"$profile\""
  says "$profile: compute machine type" "compute=3x3z-$(local_default "$size" compute_type))"
  says "$profile: Local SSD count" "for $(local_default "$size" local_ssd_count) x 375GB per node"
  run "$profile on network disk uses the machine type from locals.tf" 0 "instance-store=3x3z-$(local_default "$size" network_disk_type))" "${SDB}sizing_profile = \"$profile\"\nsmithdb_cache_storage = \"network-disk\""
  not_says "$profile on network disk needs no Local SSD" "LOCAL_SSD_TOTAL_GB"
done

# ── Cloud DNS zone ────────────────────────────────────────────────────────────
echo "Cloud DNS zone"
ZONE=my-zone run "a matching DNS zone is found" 0 "Cloud DNS zone found: my-zone (covers example.com)" "" --domain langsmith.example.com
run "no matching DNS zone warns" 0 "No Cloud DNS zone found for 'example.com'" "" --domain langsmith.example.com

# ── Test bucket ───────────────────────────────────────────────────────────────
echo "Test bucket"
run "read-only by default" 0 "Read-only checks passed" ""
buckets "read-only makes no bucket" ""
run "the test bucket is made and deleted" 0 "GCS bucket deleted" "" -y --create-test-resources
buckets "one bucket made, one deleted" "mb rb"
ANSWER=n run "answering no cancels" 0 "Cancelled." "" --create-test-resources
buckets "answering no makes no bucket" ""
ANSWER=y run "answering yes makes the bucket" 0 "GCS bucket created" "" --create-test-resources
CI=true run "CI makes the bucket without asking" 0 "GCS bucket deleted" "" --create-test-resources
BUCKET=create-fails run "a bucket that cannot be made fails" 1 "Failed to create GCS bucket" "" -y --create-test-resources
BUCKET=delete-fails run "a bucket that cannot be deleted warns" 0 "Could not delete the test bucket gs://langsmith-preflight-test-" "" -y --create-test-resources
not_says "a bucket left behind is not reported as deleted" "GCS bucket deleted"
not_says "a bucket left behind is not all passed" "All checks passed"
buckets "a failed delete is tried again on exit" "mb rb rb"
DENY=storage.buckets.create run "a denied permission stops before the bucket" 1 "Preflight failed" "" -y --create-test-resources
buckets "no bucket after a failed check" ""

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
