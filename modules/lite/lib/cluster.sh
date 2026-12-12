#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# A cluster's verbs: many Lites on one Kubernetes cluster, each a tenant (cluster/). Sourced by bin/lite,
# which calls cmd_cluster_<verb> for the cluster's Makefile. What a box and a cluster share (Terraform with
# the secrets, the versions, the license key, a confirmation by name) is common.sh's and deploy.sh's.

#--- The cluster's own Terraform, on AWS, Azure and Google Cloud ----------------------------------------------
# A cluster Lite makes is cluster/<cloud>'s own Terraform (cluster/main.tf says why). This root says what
# it needs (cluster_request, read with terraform console, which configures no provider: this root's
# kubernetes and helm providers cannot plan before the cluster exists); that Terraform makes it and hands
# back what it made (provider_cluster.auto.tfvars.json) and its kubeconfig (build/<name>.kubeconfig, mode
# 600), each written from an output, never by hand.
PROVIDER_PLAN_FILE="$BUILD/cluster-provider.plan.out"

provider_tf() {
  local dir="$ROOT/$CLOUD"
  if [[ ! -f "$dir/.terraform/terraform.tfstate" ]]; then
    mkdir -p "$BUILD"
    terraform -chdir="$dir" init -input=false >"$BUILD/cluster-provider-init.log" 2>&1 ||
      fail "terraform init failed for cluster/$CLOUD" "its output: build/cluster-provider-init.log"
  fi
  terraform -chdir="$dir" "$@"
}

cluster_context() {
  CLOUD="$(tf_eval var.cloud)" || fail "could not read the configuration" "check cluster/terraform.tfvars."
  CLUSTER_NAME="$(tf_eval var.name)"
  if [[ "$CLOUD" == existing ]]; then
    KUBECONFIG="$(tf_eval var.kubeconfig)"
    KUBE_CONTEXT="$(tf_eval 'var.kube_context == null ? "" : var.kube_context')"
  else
    KUBECONFIG="$BUILD/$CLUSTER_NAME.kubeconfig"
    KUBE_CONTEXT=""
    export TF_VAR_kubeconfig="$KUBECONFIG"
  fi
  # GKE's kubeconfig signs in through gcloud's plugin: without it every kubectl and Helm call fails after
  # the cluster is made, with an exec error that does not name what is missing.
  [[ "$CLOUD" != gcp ]] || need gcloud gke-gcloud-auth-plugin
  export KUBECONFIG
}

kube() {
  if [[ -n "$KUBE_CONTEXT" ]]; then kubectl --context "$KUBE_CONTEXT" "$@"; else kubectl "$@"; fi
}

plan_provider() {
  local unknown
  unknown="$(tf_eval 'join(", ", local.unknown_tenant_settings)')"
  [[ -z "$unknown" ]] || fail "unknown tenant settings: $unknown" "see install/variables.tf and cluster/variables.tf."
  tf_eval local.cluster_request | python3 -c 'import json,sys; json.dump({"request": json.load(sys.stdin)}, open(sys.argv[1], "w"), indent=2)' "$ROOT/$CLOUD/request.auto.tfvars.json" ||
    fail "could not read the cluster's request" "check cluster/terraform.tfvars."
  run provider "plan the $CLOUD cluster and its node pools" provider_tf plan -input=false -out="$PROVIDER_PLAN_FILE"
  local json
  json="$(provider_tf show -json "$PROVIDER_PLAN_FILE")"
  plan_changes PROVIDER_CHANGES <<<"$json"
  field "cluster" "cluster/$CLOUD: $( ((PROVIDER_CHANGES)) && echo "$PROVIDER_CHANGES to make or change" || echo "as it is")"
}

apply_provider() {
  local facts="$ROOT/provider_cluster.auto.tfvars.json"
  ((PROVIDER_CHANGES == 0)) || run provider-apply "make the $CLOUD cluster (15 to 25 minutes the first time)" provider_tf apply -input=false "$PROVIDER_PLAN_FILE"
  rm -f "$PROVIDER_PLAN_FILE"
  provider_tf output -json cluster | python3 -c 'import json,sys; json.dump({"provider_cluster": json.load(sys.stdin)}, open(sys.argv[1], "w"), indent=2)' "$facts" ||
    fail "cluster/$CLOUD has no cluster output" "make up again: it picks up where it stopped."
  (umask 077 && provider_tf output -raw kubeconfig >"$KUBECONFIG") ||
    fail "cluster/$CLOUD has no kubeconfig output" "make up again: it picks up where it stopped."
}

#--- plan, up, down ------------------------------------------------------------------------------------------

# Every tenant is planned against the cluster: on AWS, Azure and Google Cloud that needs the cluster, so the
# first up plans the cluster alone, asks, makes it, then plans and applies the tenants.
cluster_plan() {
  license
  need helm curl kubectl
  start_log "$BUILD/logs"
  resolve_versions
  cluster_context
  umask 077
  rm -f "$PLAN_FILE"
  PLAN_CHANGES=0 PROVIDER_CHANGES=0 TENANTS_PLANNED=0
  reset_guard
  [[ "$CLOUD" == existing ]] || plan_provider
  if [[ "$CLOUD" == existing || -s "$KUBECONFIG" ]]; then
    plan_tenants
  else
    field "tenants" "planned once the cluster exists, after the question below"
  fi
}

plan_tenants() {
  local json
  run plan "plan every tenant and its ingress" plan_install
  json="$(tf show -json "$PLAN_FILE")"
  python3 "$LITE/lib/summary.py" --cluster <<<"$json"
  plan_changes PLAN_CHANGES <<<"$json"
  TENANTS_PLANNED=1
}

cmd_cluster_plan() {
  heading "plan" "the cluster and its tenants; nothing is changed"
  cluster_plan "$@"
  rm -f "$PLAN_FILE" "$PROVIDER_PLAN_FILE"
  next "make up"
}

cmd_cluster_up() {
  heading "up" "plan, then make the cluster and install every tenant"
  cluster_plan "$@"
  confirm_destructive "$CLUSTER_NAME" "$PROVIDER_PLAN_FILE"
  if [[ "${YES:-}" != 1 ]]; then
    local answer
    [[ -t 0 ]] || { rm -f "$PLAN_FILE" "$PROVIDER_PLAN_FILE"; fail "no terminal to ask: nothing changed" "YES=1 make up applies without asking."; }
    printf '\n'
    read -r -p "  Apply this plan? [y/N] " answer
    [[ "$answer" == [yY]* ]] || { rm -f "$PLAN_FILE" "$PROVIDER_PLAN_FILE"; fail "nothing changed." "make plan shows every change."; }
  fi
  printf '\n'
  [[ "$CLOUD" == existing ]] || apply_provider
  # The tenants are planned again against the cluster as it now is: on a first up they were not planned at
  # all, and a cluster made or changed hands back new facts.
  if ((TENANTS_PLANNED == 0 || PROVIDER_CHANGES > 0)); then
    plan_tenants
    confirm_destructive "$CLUSTER_NAME"
  fi
  begin_upgrade
  ((PLAN_CHANGES == 0)) || run apply "install every tenant and its ingress" tf apply -input=false "$PLAN_FILE"
  save_upgraded_versions
  rm -f "$PLAN_FILE"
  tenant_records
  cluster_dns
  next "make access, then make verify TENANT=<name>"
}

#--- Each tenant's record (dns_zone) ---------------------------------------------------------------------------
# A tenant's load balancer has an address only once its Traefik Service exists, after the tenants are installed,
# so cluster/<cloud> is applied a second time with tenant_addresses (lib/records.py). That pass asks nothing, so
# it changes records and nothing else: a plan holding anything more stops here. A record a tenant gets or moves
# is waited for, then its Traefik restarted: it asked Let's Encrypt for its certificate as it started, before
# the record existed, and a failed challenge is not asked again until it restarts (aws-s, 2026-12-03).
RECORDS_PLAN_FILE="$BUILD/cluster-records.plan.out"

tenant_records() {
  [[ "$CLOUD" != existing && -n "$(tf_eval var.dns_zone)" ]] || return 0
  local out moved name
  run addresses "read each tenant's load balancer address (5 minutes at most for a new one)" write_tenant_addresses
  run records "plan each tenant's record" provider_tf plan -input=false -out="$RECORDS_PLAN_FILE"
  out="$(provider_tf show -json "$RECORDS_PLAN_FILE" | python3 "$LITE/lib/records.py" changes)" ||
    { rm -f "$RECORDS_PLAN_FILE"; fail "the records' pass would change more than records: nothing was applied" "make plan shows the cluster's changes; make up applies them with a question."; }
  moved="$(sed 1d <<<"$out")"
  [[ "$(head -n1 <<<"$out")" != apply ]] || run records-apply "write, move or delete each tenant's record" provider_tf apply -input=false "$RECORDS_PLAN_FILE"
  rm -f "$RECORDS_PLAN_FILE"
  for name in $moved; do
    run "dns-$name" "wait for $name's domain to resolve to its load balancer, then restart its Traefik" restart_when_resolved "$name"
  done
}

# Each tenant's Traefik Service: "<name> <address>", "<name> -" while the cloud has given it none, or
# "<name> gone" when it no longer exists (a tenant removed by make down TENANT=<name>).
tenant_lb_addresses() {
  local name ns svc out
  while read -r name ns svc; do
    if ! out="$(kube -n "$ns" get svc "$svc" -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>&1)"; then
      [[ "$out" == *NotFound* ]] && echo "$name gone" || echo "$name -"
    else
      echo "$name ${out:--}"
    fi
  done < <(tf_output ingress | python3 -c '
import json, sys
for name, i in sorted(json.load(sys.stdin).items()):
    if i: print(name, i["namespace"], i["service"])
')
}

write_tenant_addresses() {
  local file="$ROOT/$CLOUD/addresses.auto.tfvars.json" seen deadline=$((SECONDS + 300))
  until seen="$(tenant_lb_addresses)" && ! grep -q ' -$' <<<"$seen"; do
    ((SECONDS < deadline)) || { echo "still without an address, kept as before: $(grep ' -$' <<<"$seen" | cut -d' ' -f1 | tr '\n' ' ')"; break; }
    sleep 10
  done
  echo "$seen"
  python3 "$LITE/lib/records.py" addresses "$file" <<<"$seen" >"$file.new" && mv "$file.new" "$file"
}

restart_when_resolved() {
  local name="$1" domain address ns deadline=$((SECONDS + 900))
  read -r domain address ns < <(python3 -c '
import json, sys
t, i, a = json.loads(sys.argv[1]), json.loads(sys.argv[2]), json.load(open(sys.argv[3]))["tenant_addresses"]
n = sys.argv[4]
print(t[n]["url"].removeprefix("https://"), a[n], i[n]["namespace"])
' "$(tf_output tenants)" "$(tf_output ingress)" "$ROOT/$CLOUD/addresses.auto.tfvars.json" "$name")
  until dns_points "$domain" "$address"; do
    ((SECONDS < deadline)) || { echo "$domain does not resolve to $address after 15 minutes"; return 1; }
    sleep 10
  done
  kube -n "$ns" rollout restart deployment/traefik && kube -n "$ns" rollout status deployment/traefik --timeout=300s
}

# Whether a tenant's domain resolves to its load balancer, as text for its line: its Traefik is installed before
# the load balancer has an address, so this can only report, and the record is set once the address is known.
# With dns_zone (DNS_ZONE) the record is Lite's, and a domain not there yet is resolvers holding the old answer.
tenant_dns() {
  local have
  [[ -n "$2" ]] || return 0
  if have="$(dns_points "$1" "$2")"; then
    echo ", which it resolves to"
  elif [[ -n "$DNS_ZONE" ]]; then
    echo "; it resolves to ${have:-nothing} until resolvers see the record make up wrote in $DNS_ZONE"
  else
    echo "; it resolves to ${have:-nothing}: set its record there before Let's Encrypt can issue its certificate"
  fi
}

# Each tenant's domain is reached through its own ingress: its A record (a CNAME on EKS) must point at that
# ingress's load balancer, or Let's Encrypt cannot issue its certificate. A tenant on the cluster's own
# controller points where that controller says.
cluster_dns() {
  local name ns svc url address DNS_ZONE
  DNS_ZONE="$(tf_eval var.dns_zone)"
  printf '\n'
  while read -r name ns svc url; do
    address=""
    [[ "$ns" == - ]] || address="$(kube -n "$ns" get svc "$svc" -o jsonpath='{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    field "$name" "${url#https://} -> ${address:-$([[ "$ns" == - ]] && echo "the cluster's ingress controller" || echo "not assigned yet: make access shows it once the cloud gives one")}$(tenant_dns "${url#https://}" "$address")"
  done < <(python3 -c '
import json, sys
tenants, ingress = json.loads(sys.argv[1]), json.loads(sys.argv[2])
for name, t in sorted(tenants.items()):
    i = ingress.get(name) or {}
    print(name, i.get("namespace", "-"), i.get("service", "-"), t["url"])
' "$(tf_output tenants)" "$(tf_output ingress)")
}

# TENANT=<name> removes that tenant, its releases and its namespaces (its volumes are kept by their
# storage class, Retain); without it, every tenant and, on AWS, Azure and Google Cloud, the cluster itself.
cmd_cluster_down() {
  need terraform python3
  cluster_context
  start_log "$BUILD/logs"
  if [[ -n "${TENANT:-}" ]]; then
    heading "down" "remove tenant $TENANT from $CLUSTER_NAME"
    confirm_delete "$TENANT" "tenant $TENANT: its releases, its namespaces and its credentials" \
      "its volumes (Retain: delete them with the cluster's own tools), every other tenant, and the cluster" ||
      fail "nothing deleted" "the name did not match."
    run destroy "remove tenant $TENANT" tf destroy -input=false -auto-approve -target="module.tenant[\"$TENANT\"]"
    tenant_records
    printf '\n'
    next "take $TENANT out of tenants in cluster/terraform.tfvars, then make plan"
    return
  fi
  heading "down" "delete $CLUSTER_NAME and every tenant in it"
  if [[ "$CLOUD" == existing ]]; then
    confirm_delete "$CLUSTER_NAME" "every tenant's releases, namespaces, credentials and ingress" \
      "the cluster, its nodes and the tenants' volumes (Retain)" || fail "nothing deleted" "the name did not match."
  else
    # The tenants' volumes are Retain, made by the cluster's CSI driver and never in Terraform's state: they
    # may outlive the cluster, in the account, until deleted by hand.
    confirm_delete "$CLUSTER_NAME" "every tenant, and the $CLOUD cluster with its node pools" \
      "the tenants' volumes (Retain), and on Azure the backup snapshots in a snapshot group you gave, which may remain in the account: OPERATE.md, A cluster, says how to find them" || fail "nothing deleted" "the name did not match."
  fi
  printf '\n'
  run destroy "remove every tenant and its ingress" tf destroy -input=false -auto-approve
  if [[ "$CLOUD" != existing ]]; then
    # The tenants' backups outlive the cluster, as a box's snapshots outlive it on AWS: AWS Backup refuses to
    # delete a vault that holds recovery points, so the vault leaves this state and keeps them until they expire.
    if [[ "$CLOUD" == aws ]] && provider_tf state list 2>/dev/null | grep -qx 'aws_backup_vault.tenants\[0\]'; then
      provider_tf state rm 'aws_backup_vault.tenants[0]' >/dev/null
      warn "the tenants' backups are kept in AWS Backup vault $CLUSTER_NAME-tenants until they expire: aws backup list-recovery-points-by-backup-vault --backup-vault-name $CLUSTER_NAME-tenants"
    fi
    run provider-destroy "destroy the $CLOUD cluster" provider_tf destroy -input=false -auto-approve
    rm -f "$ROOT/$CLOUD/request.auto.tfvars.json" "$ROOT/$CLOUD/addresses.auto.tfvars.json" "$ROOT/provider_cluster.auto.tfvars.json" "$KUBECONFIG"
  fi
  rm -f "$PLAN_FILE" "$ROOT/resolved.auto.tfvars.json"
  printf '\n'
}

#--- Using it --------------------------------------------------------------------------------------------------

cmd_cluster_access() {
  need terraform python3 kubectl
  cluster_context
  heading "access" "every tenant's login, where it answers, and where its domain must point"
  tf_output logins | python3 -c '
import json, sys
dim, off = sys.argv[1], sys.argv[2]
for name, l in sorted(json.load(sys.stdin).items()):
    print("  %s%-16s%s %-40s %-26s %s" % (dim, name, off, l["url"], l["user"], l["password"]))
' "$DIM" "$OFF"
  cluster_dns
  printf '\n'
}

cmd_cluster_status() {
  need terraform python3 kubectl
  cluster_context
  heading "status" "$CLUSTER_NAME, read-only"
  echo "## nodes (a dedicated tenant's carry its name)"
  kube get nodes -L langsmith-lite/tenant
  local name
  for name in $(tf_output instance | json_get tenants | python3 -c 'import json,sys; print(" ".join(json.load(sys.stdin)))'); do
    echo "## $name"
    # Each namespace in turn: kubectl keeps only the last -n, and two showed the stores alone.
    kube get pods -n "$name" -o wide && kube get pods -n "$name-data" -o wide
  done
}



# verify and soak, for one tenant: through its own domain, as its users reach it, so the path measured is the
# tenant's own ingress, its load balancer and its certificate, not a tunnel of ours.
cluster_prove() {
  local mode="$1" tenant="${TENANT:-}" t logins work context=()
  shift
  [[ -n "$tenant" ]] || fail "TENANT is needed" "make $mode TENANT=<name>: one of $(tf_output instance | json_get tenants)."
  need terraform python3 kubectl uv
  cluster_context
  t="$(tf_output tenants | json_get "$tenant")" || fail "no tenant $tenant" "one of $(tf_output instance | json_get tenants)."
  logins="$(tf_output logins | json_get "$tenant")"
  work="${OUT:-$BUILD/$mode/$tenant-$(date -u +%Y%m%dT%H%M%SZ)}"
  umask 077
  mkdir -p "$work"
  start_log "$BUILD/logs"
  # The load test reads the tenant's pods as kube() does: without the context it read whichever cluster was
  # current, on a kubeconfig holding several (Robin, @robin-agent, terraform#591).
  [[ -z "$KUBE_CONTEXT" ]] || context=(--kube-context "$KUBE_CONTEXT")
  # With a sender (sender = true) the load test runs in a pod on the sender's node, reading the cluster as the
  # sender's ServiceAccount; without one, from here.
  local sender status=0
  sender="$(tf output -json sender 2>/dev/null || echo null)"
  if [[ -n "$sender" && "$sender" != null ]]; then
    field "sender" "a pod on the cluster's sender node"
    cluster_sender_prove "$sender" "$tenant" "$work" "$mode" "$logins" "$(json_get url <<<"$t")" -- \
      --namespace "$(json_get namespaces langsmith <<<"$t")" --data-namespace "$(json_get namespaces data <<<"$t")" "$@" || status=$?
  else
    LITE_ADMIN_EMAIL="$(json_get user <<<"$logins")" LITE_ADMIN_PASSWORD="$(json_get password <<<"$logins")" \
      python3 "$LITE/lib/prove.py" "$mode" --endpoint "$(json_get url <<<"$t")" \
      --namespace "$(json_get namespaces langsmith <<<"$t")" --data-namespace "$(json_get namespaces data <<<"$t")" \
      --loadtest "$LITE/../../utils/langsmith-load-test" --out "$work" ${context[@]+"${context[@]}"} "$@" || status=$?
  fi
  field "results" "${work#"$LITE"/}"
  return "$status"
}

cmd_cluster_verify() {
  heading "verify" "tenant ${TENANT:-?}: traces go in, and come back out, through its own domain"
  cluster_prove verify --traffic "${TRAFFIC:-simple}"
}

cmd_cluster_soak() {
  heading "soak" "tenant ${TENANT:-?}: its rated load through its own domain"
  local rate plans
  plans="$(tf_output plans)"
  rate="${RATE:-$(json_get "${TENANT:-}" runs_per_second <<<"$plans" 2>/dev/null)}"
  # The tenant plan's extended share, as a box's soak passes its own (lib/prove.sh, cmd_soak).
  cluster_prove soak --runs-per-second "$rate" --readers "$(json_get "${TENANT:-}" readers <<<"$plans")" \
    --extended-share-pct "$(json_get "${TENANT:-}" retention extended_pct <<<"$plans")" \
    --duration "${DURATION:-900}" --ramp "${RAMP:-120}" --traffic "${TRAFFIC:-application}"
}
