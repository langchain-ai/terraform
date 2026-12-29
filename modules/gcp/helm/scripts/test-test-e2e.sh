#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# test-test-e2e.sh — Checks that test-e2e.sh passes on a healthy install and fails on each kind of broken one.
# Runs the whole script against fake terraform, gcloud, kubectl, helm, dig, and curl. No cluster and no GCP calls.
#
# Usage: bash helm/scripts/test-test-e2e.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
for _var in $(compgen -e | grep '^TF_VAR_' || true); do unset "$_var"; done
unset LANGSMITH_URL NAMESPACE RELEASE_NAME INFRA_DIR
export KUBECONFIG="$TMP/users-own-kubeconfig"

mkdir -p "$TMP/bin" "$TMP/helm/scripts" "$TMP/infra/scripts" "$TMP/live"
cp "$SCRIPT_DIR/test-e2e.sh" "$TMP/helm/scripts/"
cp "$SCRIPT_DIR/../../infra/scripts/_common.sh" "$TMP/infra/scripts/"
export LIVE="$TMP/live"

# The fakes answer only the read commands listed here. Any other command, or one that uses the
# caller's own kubeconfig, is written to $LIVE/refused, and that fails the case.
cat > "$TMP/bin/refuse" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$LIVE/refused"
echo "refused: $*" >&2
exit 99
FAKE
cat > "$TMP/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
[[ $# -eq 4 && "$1" == -chdir=*/infra && "$2 $3" == "output -raw" ]] || exec refuse terraform "$@"
cat "$LIVE/outputs/$4" 2>/dev/null
FAKE
cat > "$TMP/bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
[[ -n "${KUBECONFIG:-}" && "$KUBECONFIG" != *users-own-kubeconfig \
  && "$*" == "container clusters get-credentials acme-dev-gke --region europe-west1 --project acme-project --quiet" ]] || exec refuse gcloud "$@"
[[ -f "$LIVE/credentials" ]] || { echo "ERROR: cluster not found" >&2; exit 1; }
FAKE
cat > "$TMP/bin/helm" <<'FAKE'
#!/usr/bin/env bash
[[ -n "${KUBECONFIG:-}" && "$KUBECONFIG" != *users-own-kubeconfig && -z "${HELM_KUBECONTEXT:-}" \
  && "$*" == "status langsmith -n langsmith -o json" ]] || exec refuse helm "$@"
cat "$LIVE/helm" 2>/dev/null
FAKE
cat > "$TMP/bin/dig" <<'FAKE'
#!/usr/bin/env bash
cat "$LIVE/dns" 2>/dev/null
FAKE
# kubectl reads whole objects from $LIVE/objects.json and applies the name, namespace, label,
# and jsonpath it is given, so a mistake in any of them changes the answer, as in a cluster.
cat > "$TMP/bin/kubectl" <<'FAKE'
#!/usr/bin/env python3
import json, os, re, sys

live, args = os.environ["LIVE"], sys.argv[1:]

def refuse():
    os.execvp("refuse", ["refuse", "kubectl"] + args)

def stop(message):
    print(message, file=sys.stderr)
    sys.exit(1)

words, options, rest = [], {}, list(args)
while rest:
    word = rest.pop(0)
    if word in ("-n", "-l", "-o"):
        options[word] = rest.pop(0)
    elif word != "--request-timeout=15s":
        words.append(word)
if os.environ.get("KUBECONFIG", "users-own-kubeconfig").endswith("users-own-kubeconfig") or words[0] != "get" or not 2 <= len(words) <= 3:
    refuse()
if not os.path.exists(live + "/namespace"):
    # Only --raw gives up after one timeout.
    if words != ["get", "--raw", "/api/v1/namespaces/langsmith"]:
        refuse()
    stop("Unable to connect to the server: i/o timeout")
if words[1] == "--raw":
    sys.exit(0)

kinds, name = words[1].split(","), (words + [None])[2]
state = json.load(open(live + "/objects.json"))
print("Warning: a harmless notice, as kubectl prints for old API versions", file=sys.stderr)
found = []
for kind in kinds:
    kind = {"deployment": "deployments", "gateway": "gateways", "configmap": "configmaps"}.get(kind, kind)
    if kind in state["forbidden"]:
        stop('Error from server (Forbidden): %s is forbidden: User "me" cannot list resource' % kind)
    if kind not in state["objects"]:
        stop('error: the server doesn\'t have a resource type "%s"' % kind)
    found += state["objects"][kind]
wanted = dict(pair.split("=") for pair in options.get("-l", "").split(",") if pair)
found = [o for o in found
         if o["metadata"]["namespace"] == options.get("-n")
         and wanted.items() <= o["metadata"].get("labels", {}).items()
         and name in (None, o["metadata"]["name"])]
if name and not found:
    stop('Error from server (NotFound): %s "%s" not found' % (kinds[0], name))

def text(value):
    return value if isinstance(value, str) else json.dumps(value)

def look_up(node, path):
    nodes = [node]
    for field, filter_field, filter_value, index in re.findall(r'\.(\w+)|\[\?\(@\.(\w+)=="([^"]*)"\)\]|\[(\*|\d+)\]', path):
        if field:
            nodes = [n[field] for n in nodes if isinstance(n, dict) and field in n]
        elif filter_field:
            nodes = [x for n in nodes for x in n if x.get(filter_field) == filter_value]
        else:
            nodes = [x for n in nodes for x in (n if index == "*" else n[int(index):int(index) + 1])]
    return nodes

def render(node, template):
    out, at = "", 0
    while at < len(template):
        end = template.index("}", at)
        item, at = template[at + 1:end], end + 1
        if item.startswith("range "):
            close = template.index("{end}", at)
            out += "".join(render(each, template[at:close]) for each in look_up(node, item[6:]))
            at = close + 5
        elif item.startswith('"'):
            out += json.loads(item)
        else:
            out += " ".join(map(text, look_up(node, item)))
        literal = re.match(r"[^{]*", template[at:]).group()
        out, at = out + literal, at + len(literal)
    return out

output = options.get("-o", "")
if output == "name":
    print("\n".join(kinds[0] + "/" + o["metadata"]["name"] for o in found))
elif output.startswith("jsonpath="):
    sys.stdout.write(render(found[0] if name else {"items": found}, output[9:]))
else:
    refuse()
FAKE
# curl fails as the real one does when the name does not resolve, or the install is not served there.
cat > "$TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
url="${!#}"
for _arg in "${@:1:$#-1}"; do
  case "$_arg" in
    -s|-sS|-sk|-skL|-o|/dev/null|-w|%{http_code}|'\n%{http_code}'|--connect-timeout|--max-time|5|15|30) ;;
    *) exec refuse curl "$@" ;;
  esac
done
[[ "$url" != *example.com* || -f "$LIVE/resolves" ]] || { echo "curl: (6) Could not resolve host" >&2; [[ "$*" != *http_code* ]] || printf 000; exit 6; }
if [[ -f "$LIVE/plain-http" && "$url" == http://langsmith.example.com/ ]]; then printf 200; exit 0; fi
[[ "$url" == "$(cat "$LIVE/serves")"/* ]] || { echo "curl: (7) Failed to connect" >&2; [[ "$*" != *http_code* ]] || printf 000; exit 7; }
if [[ -f "$LIVE/bad-certificate" && " $* " != *" -sk"* ]]; then
  echo "curl: (60) SSL certificate problem: self-signed certificate" >&2
  exit 60
fi
case "$url" in
  */api/v1/health) cat "$LIVE/health" ;;
  */api/v1/info/health) cat "$LIVE/clickhouse" ;;
  *) [[ "$*" != *http_code* ]] || cat "$LIVE/page" ;;
esac
FAKE
chmod +x "$TMP/bin/"*

# A healthy install with a domain and a certificate, next to an agent that a user deployed and broke.
cat > "$TMP/healthy.py" <<'PY'
import json, os

def meta(name, labels=None, namespace="langsmith"):
    return {"name": name, "namespace": namespace, "generation": 4,
            "labels": {"app.kubernetes.io/instance": "langsmith"} if labels is None else labels}

def conditions(**status):
    return [{"type": t, "status": s, "reason": "Reason", "message": "all good"} for t, s in status.items()]

def workload(name, count=1, ready=None, labels=None):
    return {"metadata": meta(name, labels), "spec": {"replicas": count}, "status": {
        "replicas": count, "updatedReplicas": count, "readyReplicas": count if ready is None else ready, "observedGeneration": 4}}

def hpa(name, active="True", labels=None):
    return {"metadata": meta(name, labels), "spec": {"minReplicas": 3, "maxReplicas": 10, "scaleTargetRef": {"kind": "Deployment", "name": name}},
            "status": {"currentReplicas": 3, "conditions": conditions(AbleToScale="True", ScalingActive=active)}}

def scaled(name, ready="True", labels=None):
    return {"metadata": meta(name, labels), "status": {"conditions": conditions(Ready=ready, Active="False")}}

def route(name, resolved="True", labels=None):
    return {"metadata": meta(name, labels), "status": {"parents": [{"conditions": conditions(Accepted="True", ResolvedRefs=resolved)}]}}

def listener(name):
    return {"name": name, "conditions": conditions(Programmed="True", Accepted="True", ResolvedRefs="True")}

agent = {"app.kubernetes.io/instance": "users-agent"}
core = ["frontend", "platform-backend", "queue", "ingest-queue"]
objects = {
    "deployments": [workload("langsmith-" + n) for n in core] + [workload("langsmith-backend", 3), workload("users-agent", ready=0, labels=agent)],
    "statefulsets": [workload("langsmith-clickhouse")],
    "hpa": [hpa("langsmith-backend"), hpa("users-agent", "False", agent)],
    "scaledobjects": [scaled("langsmith-queue"), scaled("users-agent", "False", agent)],
    "gateways": [{"metadata": meta("acme-dev-gateway", {}, "envoy-gateway-system"), "status": {
        "addresses": [{"type": "IPAddress", "value": "203.0.113.10"}],
        "conditions": conditions(Accepted="True", Programmed="True"), "listeners": [listener("http"), listener("https")]}}],
    "httproutes": [route("langsmith"), route("users-agent", "False", agent)],
    "configmaps": [{"metadata": meta("langsmith-config"), "data": {"LANGSMITH_PUBLIC_API_ENDPOINT": "https://langsmith.example.com/api"}}],
}
json.dump({"objects": objects, "forbidden": []}, open(os.environ["LIVE"] + "/objects.json", "w"))
PY
healthy() {
  rm -rf "$LIVE"; mkdir -p "$LIVE/outputs"
  cat > "$TMP/infra/terraform.tfvars" <<'TFVARS'
project_id             = "acme-project"
region                 = "europe-west1"
name_prefix            = "acme"
environment            = "dev"
langsmith_domain       = "langsmith.example.com" # comment
tls_certificate_source = "letsencrypt"
TFVARS
  touch "$LIVE/credentials" "$LIVE/namespace" "$LIVE/resolves"
  printf acme-dev-gke > "$LIVE/outputs/cluster_name"
  echo '{"name":"langsmith","info":{"status":"deployed"},"hooks":[{"status":"failed"}]}' > "$LIVE/helm"
  echo 203.0.113.10 > "$LIVE/dns"
  echo https://langsmith.example.com > "$LIVE/serves"
  printf 200 > "$LIVE/health"
  printf 200 > "$LIVE/clickhouse"
  printf '<title>LangSmith</title>\n200' > "$LIVE/page"
  python3 "$TMP/healthy.py"
}
# Changes the cluster with Python: objects, forbidden, get(kind, name), status(object, condition, value), and workload().
change() {
  python3 - "$TMP/healthy.py" "$1" <<'PY'
import json, os, sys
helpers = {}
exec(open(sys.argv[1]).read().split("agent = {")[0], helpers)
path = os.environ["LIVE"] + "/objects.json"
state = json.load(open(path))

def get(kind, name):
    return next(o for o in state["objects"][kind] if o["metadata"]["name"] == name)

def status(item, condition, value, **more):
    found = next(c for c in item["conditions"] if c["type"] == condition)
    found.update(status=value, **more)

helpers.update(state, get=get, status=status)
exec(sys.argv[2], helpers)
json.dump(state, open(path, "w"))
PY
}
no_tls_no_domain() {
  tfvar langsmith_domain '""'; tfvar tls_certificate_source '"none"'; rm "$LIVE/dns" "$LIVE/resolves"
  echo http://203.0.113.10 > "$LIVE/serves"
  change 'get("configmaps", "langsmith-config")["data"]["LANGSMITH_PUBLIC_API_ENDPOINT"] = "https://203.0.113.10/api"
get("gateways", "acme-dev-gateway")["status"]["listeners"] = [listener("http")]'
}

# expect <name> <exit code> <failures> <warnings> [text that must be printed]...
expect() {
  local name="$1" want_rc="$2" failures="$3" warnings="$4" out rc text problems=""
  shift 4
  out=$(PATH="$TMP/bin:$PATH" "$BASH" "$TMP/helm/scripts/test-e2e.sh" 2>&1)
  rc=$?
  [[ ! -f "$LIVE/refused" ]] || problems+=" ran a command that is not a known read: $(tr '\n' ';' < "$LIVE/refused")"
  [[ "$rc" == "$want_rc" ]] || problems+=" exit code $rc, not $want_rc;"
  [[ "$failures" == - ]] || grep -q " $failures failed, $warnings warning" <<< "$out" || problems+=" not $failures failed and $warnings warnings;"
  for text in "$@"; do
    if [[ "$text" == "! "* ]]; then
      ! grep -qF -- "${text#! }" <<< "$out" || problems+=" unexpected \"${text#! }\";"
      continue
    fi
    grep -qF -- "$text" <<< "$out" || problems+=" missing \"$text\";"
  done
  if [[ -z "$problems" ]]; then
    PASS=$((PASS + 1)); echo "  PASS  $name"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL  $name:$problems"; sed 's/^/          /' <<< "$out"
  fi
}
tfvar() { sed -i.bak -E "s|^$1 .*|$1 = $2|" "$TMP/infra/terraform.tfvars"; grep -q "^$1 " "$TMP/infra/terraform.tfvars" || echo "$1 = $2" >> "$TMP/infra/terraform.tfvars"; }

healthy
expect "a healthy install passes, whatever state a user's agent is in" 0 0 0 "langsmith-backend ready (3/3)" "langsmith-backend can scale" \
  "ScaledObject langsmith-queue is Ready" "The https listener is ready" "The certificate is valid and trusted" "ClickHouse answers" "The web page loads"
export HELM_KUBECONTEXT=another-cluster
expect "a Helm context set in the shell is not used" 0 0 0
unset HELM_KUBECONTEXT
_kubeconfig="$KUBECONFIG"; unset KUBECONFIG
expect "without KUBECONFIG set, ~/.kube/config is left alone" 0 0 0
export KUBECONFIG="$_kubeconfig"

healthy; no_tls_no_domain
expect "no domain and no TLS is tested on the Gateway IP, with a warning to turn TLS on" 0 0 1 "URL: http://203.0.113.10" "The http listener is ready" \
  "LangSmith is served without TLS, so this install is not finished" "advertises https://203.0.113.10/api, which works once TLS is on"
change 'get("configmaps", "langsmith-config")["data"]["LANGSMITH_PUBLIC_API_ENDPOINT"] = "http://203.0.113.10/api"'
expect "an http address that is advertised as http is still a warning" 0 0 1 "LangSmith advertises the address it is served on" "served without TLS"
change 'get("configmaps", "langsmith-config")["data"]["LANGSMITH_PUBLIC_API_ENDPOINT"] = "https://203.0.113.99/api"'
expect "another advertised host on an http install fails" 1 1 1 "LangSmith advertises https://203.0.113.99/api, but it is served on http://203.0.113.10"

healthy; tfvar install_ingress false; change 'objects["gateways"] = []; objects["httproutes"] = []'
expect "your own ingress needs LANGSMITH_URL" 1 1 0 "Set LANGSMITH_URL"
export LANGSMITH_URL=https://langsmith.example.com/
expect "your own ingress is tested through LANGSMITH_URL" 0 0 0 "The web page loads"
change 'get("configmaps", "langsmith-config")["data"]["LANGSMITH_PUBLIC_API_ENDPOINT"] = "https://LangSmith.Example.com/api"'
export LANGSMITH_URL=LangSmith.Example.com
expect "LANGSMITH_URL works in capitals and without https://" 0 0 0 "URL: https://langsmith.example.com" "The certificate is valid"
healthy; change 'objects["gateways"] = []; objects["httproutes"] = []'; printf 'not installed' > "$LIVE/outputs/ingress_type"
export LANGSMITH_URL=https://langsmith.example.com
expect "an ingress turned off outside terraform.tfvars is read from the Terraform output" 0 0 0
unset LANGSMITH_URL

healthy; sed -i.bak '/^langsmith_domain/d; /^tls_/d; /^region/d; /^name_prefix/d; /^project_id/d; /^environment/d' "$TMP/infra/terraform.tfvars"
for _pair in langsmith_domain=langsmith.example.com tls_certificate_source=letsencrypt region=europe-west1 name_prefix=acme environment=dev project_id=acme-project; do
  printf '%s' "${_pair#*=}" > "$LIVE/outputs/${_pair%%=*}"
done
expect "settings outside terraform.tfvars are read from the Terraform outputs" 0 0 0 "URL: https://langsmith.example.com"
healthy; no_tls_no_domain; tfvar langsmith_domain '"not-applied.example.com"'; : > "$LIVE/outputs/langsmith_domain"
expect "an empty domain output wins over terraform.tfvars" 0 0 1 "URL: http://203.0.113.10"

healthy; rm "$LIVE/outputs/cluster_name"
expect "no Terraform outputs stops the test" 1 - - "cluster_name from the Terraform outputs"
healthy; rm "$LIVE/credentials"
expect "no cluster credentials stops the test and prints the reason" 1 - - "ERROR: cluster not found"
healthy; rm "$LIVE/namespace"
expect "an unreachable cluster stops the test and names the allowlist" 1 - - "i/o timeout" "gke_master_authorized_cidrs"

healthy; echo '{"info":{"status":"uninstalling"},"hooks":[{"status":"deployed"}]}' > "$LIVE/helm"
expect "a stuck release fails" 1 1 0 "Release langsmith is uninstalling"
healthy; rm "$LIVE/helm"
expect "a missing release fails" 1 1 0 "Release langsmith is not installed"

healthy; change 'objects["deployments"].remove(get("deployments", "langsmith-queue"))'
expect "a missing core service fails" 1 1 0 "langsmith-queue is not installed"
healthy; change 'objects["statefulsets"] = []'
expect "a missing in-cluster ClickHouse fails" 1 1 0 "langsmith-clickhouse is not installed"
tfvar clickhouse_source '"external"'
expect "an external ClickHouse needs no workload" 0 0 0
healthy; tfvar clickhouse_source '"langsmith-managed"'
expect "an in-cluster ClickHouse in place of the managed one fails" 1 1 0 "traces go there"

# Each line: the flag, then the services it adds. The names are those the chart renders.
while read -r _flag _services; do
  healthy; tfvar "$_flag" true
  _wants=()
  for _service in $_services; do _wants+=("langsmith-$_service is not installed"); done
  expect "$_flag without its services fails" 1 "${#_wants[@]}" 0 "${_wants[@]}"
  change "objects['deployments'] += [workload('langsmith-' + n) for n in '$_services'.split()]"
  expect "$_flag with its services passes" 0 0 0
done <<'FLAGS'
enable_deployments host-backend listener operator
enable_agent_builder fleet-tool-server fleet-trigger-server
enable_fleet standalone-fleet-api-server standalone-fleet-queue host-backend fleet-tool-server fleet-trigger-server
enable_polly standalone-polly-api-server standalone-polly-queue
enable_standalone_polly standalone-polly-api-server standalone-polly-queue
enable_insights standalone-insights-api-server standalone-insights-queue
enable_standalone_insights standalone-insights-api-server standalone-insights-queue
enable_smithdb smithdb-cluster-manager smithdb-ingestion smithdb-query smithdb-compaction smithdb-compaction-worker
FLAGS
change 'get("deployments", "langsmith-smithdb-query")["spec"]["replicas"] = 0'
expect "an add-on scaled to zero fails" 1 1 0 "langsmith-smithdb-query is scaled to 0"
healthy; tfvar enable_deployments true; tfvar enable_fleet true
expect "a service two add-ons share is reported once" 1 7 0
healthy; tfvar enable_sandboxes true
expect "enable_sandboxes without sandbox-host fails" 1 1 0 "sandbox-host is not installed"
change 'objects["deployments"].append(workload("langsmith-host", labels={"app.kubernetes.io/instance": "langsmith", "app": "sandbox-host"}))'
expect "enable_sandboxes with sandbox-host passes" 0 0 0
healthy; tfvar enable_sandboxes true; tfvar sandbox_runtime_source '"external"'
expect "sandboxes in their own cluster are not looked for here" 0 0 0
healthy; change 'objects["deployments"] = []; objects["statefulsets"] = []'
expect "an empty namespace fails for each core service" 1 6 0 "langsmith-clickhouse is not installed"
healthy; change 'forbidden.append("deployments")'
expect "workloads that cannot be read fail once, with the reason" 1 1 0 "Could not read the workloads: Error from server (Forbidden)"
healthy; change 'w = workload("langsmith-fleet-tool-server"); del w["status"]["readyReplicas"]; objects["deployments"].append(w)'
expect "any service of the release that is not ready fails" 1 1 0 "langsmith-fleet-tool-server has 0 of 1 replicas ready"
healthy; change 'get("deployments", "langsmith-backend")["status"]["readyReplicas"] = 2'
expect "a partly ready service fails" 1 1 0 "langsmith-backend has 2 of 3 replicas ready. If it is still starting or scaling up"
healthy; change 'get("deployments", "langsmith-backend")["status"]["updatedReplicas"] = 1'
expect "an unfinished rollout fails" 1 1 0 "langsmith-backend has 1 of 3 replicas on the current version"
healthy; change 'get("deployments", "langsmith-ingest-queue")["status"]["replicas"] = 2'
expect "a broken new version behind a working old one fails" 1 1 0 "langsmith-ingest-queue has not finished its rollout"
healthy; change 'get("deployments", "langsmith-frontend")["status"]["observedGeneration"] = 3'
expect "a change the cluster has not acted on yet fails" 1 1 0 "langsmith-frontend has not finished its rollout"
healthy; change 'objects["deployments"].append(workload("langsmith-playground", 0))'
expect "an optional service scaled to zero passes" 0 0 0
healthy; change 'objects["deployments"].remove(get("deployments", "langsmith-queue")); objects["deployments"].append(workload("langsmith-queue", 0))'
expect "a core service scaled to zero fails" 1 1 0 "langsmith-queue is scaled to 0" "! langsmith-queue ready"
change 'objects["hpa"].append(hpa("langsmith-queue", "False")); status(get("hpa", "langsmith-queue")["status"], "ScalingActive", "False", reason="FailedGetResourceMetric")'
expect "its autoscaler, still without metrics, is not a second failure" 1 1 0 "langsmith-queue is paused"

healthy; change 'get("hpa", "langsmith-backend")["status"]["currentReplicas"] = 10'
expect "an autoscaler at its maximum is a warning" 0 0 1 "langsmith-backend is at its maximum of 10 replicas"
healthy; change 'status(get("hpa", "langsmith-backend")["status"], "ScalingActive", "False", reason="FailedGetResourceMetric")'
expect "an autoscaler without metrics fails" 1 1 0 "langsmith-backend cannot read its metrics" "FailedGetResourceMetric"
healthy; change 'status(get("hpa", "langsmith-backend")["status"], "ScalingActive", "False", reason="ScalingDisabled")'
expect "an autoscaler that has not noticed its service is back passes" 0 0 0 "langsmith-backend was not checked" "! langsmith-backend is paused"
healthy; change 'status(get("scaledobjects", "langsmith-queue")["status"], "Ready", "False")'
expect "a ScaledObject that is not Ready fails" 1 1 0 "ScaledObject langsmith-queue is not Ready"
healthy; change 'del objects["scaledobjects"]'
expect "a cluster without KEDA passes" 0 0 0
healthy; change 'forbidden += ["hpa", "scaledobjects"]'
expect "autoscalers that cannot be read fail" 1 2 0 "Could not read the autoscalers" "Could not read the ScaledObjects"

healthy; change 'status(get("gateways", "acme-dev-gateway")["status"], "Programmed", "False")'
expect "a Gateway that is not programmed fails" 1 1 0 "Gateway acme-dev-gateway is not programmed"
healthy; change 'l = get("gateways", "acme-dev-gateway")["status"]["listeners"][1]
status(l, "ResolvedRefs", "False", message="Certificate ref to secret langsmith/langsmith-tls not permitted")'
expect "a certificate the Gateway may not read fails with the reason" 1 1 0 "langsmith-tls not permitted"
healthy; change 'status(get("gateways", "acme-dev-gateway")["status"]["listeners"][1], "Programmed", "False")'
expect "a listener that is not programmed fails" 1 1 0 "The https listener is not ready"
healthy; change 'get("gateways", "acme-dev-gateway")["status"]["listeners"].pop()'
expect "TLS without an https listener fails" 1 1 0 "The Gateway has no https listener"
for _condition in Accepted ResolvedRefs; do
  healthy; change "status(get('httproutes', 'langsmith')['status']['parents'][0], '$_condition', 'False')"
  expect "a route whose $_condition is False fails" 1 1 0 "HTTPRoute langsmith is not accepted"
done
healthy; change 'get("httproutes", "langsmith")["status"]["parents"] = []'
expect "a route no Gateway has answered fails" 1 1 0 "HTTPRoute langsmith is not accepted"
healthy; change 'objects["httproutes"].pop(0)'
expect "a missing route fails" 1 1 0 "HTTPRoute langsmith is not installed"

healthy; change 'forbidden.append("httproutes")'
expect "routes that cannot be read fail once, with the reason" 1 1 0 "Could not read the HTTPRoutes: Error from server (Forbidden)"

healthy; rm "$LIVE/dns" "$LIVE/resolves"
expect "a domain with no DNS record fails and names the address to use" 1 5 0 "Point it at 203.0.113.10"
healthy; rm "$LIVE/dns"
expect "a domain only this machine can find is a warning" 0 0 1 "public DNS has no IPv4 address"
healthy; echo 198.51.100.7 > "$LIVE/dns"
expect "a domain that points elsewhere is a warning" 0 0 1 "not to the Gateway at 203.0.113.10"
healthy; touch "$LIVE/bad-certificate"
expect "an untrusted certificate fails, and the install is still tested" 1 1 0 "self-signed certificate" "The API is healthy"
healthy; touch "$LIVE/plain-http"
expect "an https install that also answers on http is a warning" 0 0 1 "http://langsmith.example.com also serves LangSmith"
healthy; printf 503 > "$LIVE/health"
expect "an unhealthy API fails" 1 1 0 "The API health check returned 503"
healthy; printf 500 > "$LIVE/clickhouse"
expect "an in-cluster ClickHouse that does not answer fails" 1 1 0 "The ClickHouse check returned 500"
tfvar clickhouse_source '"langsmith-managed"'; change 'objects["statefulsets"] = []'
expect "an external ClickHouse that does not show its disks is a warning, repeated at the end" 0 0 1 "ClickHouse was not confirmed to work"
healthy; printf '<title>404 Not Found</title>\n404' > "$LIVE/page"
expect "a missing web page fails" 1 1 0 "The web page does not load"
healthy; echo https://nothing.example.com > "$LIVE/serves"; tfvar gateway_load_balancer_type '"internal"'
expect "an internal install that does not answer fails and names the VPC" 1 4 0 "Failed to connect" "The API health check returned no answer" "from inside the VPC"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
