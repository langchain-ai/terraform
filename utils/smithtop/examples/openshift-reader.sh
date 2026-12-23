#!/usr/bin/env bash
# Creates a read-only service account for smithtop on an OpenShift or OKD
# cluster, and writes a kubeconfig that uses its token. Needs only kubectl.
#
#   cluster-reader            pods, workloads, events, ConfigMaps, routes, pod logs
#   cluster-monitoring-view   the cluster's Prometheus (Thanos querier)
#
# Run it as a cluster admin (KUBECONFIG pointing at an admin kubeconfig), with
# the API reachable. It changes the cluster: one namespace, one service
# account and two cluster role bindings, all named $NAME and labelled
# app.kubernetes.io/managed-by=smithtop-reader. It stops if any of them already
# exists without that label. Nothing smithtop does afterwards writes anything.
#
#   NAME=smithtop-reader LABEL=team=ops ./openshift-reader.sh [OUTPUT] [DURATION]
#
#   NAME      namespace, service account and binding prefix (default smithtop-reader)
#   LABEL     optional key=value put on everything created
#   OUTPUT    kubeconfig to write (default ~/.kube/langsmith-$NAME)
#   DURATION  token lifetime (default 720h, and the cluster may cap it lower)
#   ALLOW_INSECURE=1  copy insecure-skip-tls-verify from the admin kubeconfig. Off by
#             default: without TLS checks anyone on the network path could take the token.
set -euo pipefail

name="${NAME:-smithtop-reader}"
out="${1:-$HOME/.kube/langsmith-$name}"
duration="${2:-720h}"

label() {  # kind name [namespace]
  [ -n "${LABEL:-}" ] || return 0
  kubectl label --overwrite "$1" "$2" ${3:+-n "$3"} "$LABEL" >/dev/null
}

# Everything this script creates carries this label. Anything of the same name
# without it belongs to someone else: whoever administers an existing namespace
# could mint tokens for a service account in it, and an existing binding may
# already grant its role to other subjects, so neither is reused.
mark="app.kubernetes.io/managed-by=smithtop-reader"
ours() {  # kind name [namespace]
  [ "$(kubectl get "$1" "$2" ${3:+-n "$3"} -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" = "smithtop-reader" ]
}
own() {  # kind name [namespace] -- create arguments
  local kind="$1" obj="$2" ns="${3:-}"
  shift 3
  if kubectl get "$kind" "$obj" ${ns:+-n "$ns"} >/dev/null 2>&1; then
    if ! ours "$kind" "$obj" "$ns"; then
      echo "error: $kind $obj${ns:+ in $ns} already exists and was not made by this script; choose another NAME" >&2
      exit 1
    fi
  else
    kubectl create "$kind" "$obj" ${ns:+-n "$ns"} "$@"
    kubectl label "$kind" "$obj" ${ns:+-n "$ns"} "$mark" >/dev/null
  fi
  label "$kind" "$obj" "$ns"
}

# Settle TLS before creating anything, so a refusal leaves the cluster unchanged.
server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
# A cluster entry holds its CA as data, as a file path, or not at all (insecure-skip-tls-verify).
# Writing an empty CA used to look like success and fail at the first read.
cluster_field() {
  kubectl config view --raw --minify -o jsonpath="{.clusters[0].cluster.$1}"
}
ca="$(cluster_field certificate-authority-data)"
if [ -z "$ca" ]; then
  ca_file="$(cluster_field certificate-authority)"
  [ -z "$ca_file" ] || ca="$(base64 <"$ca_file" | tr -d '\n')"
fi
tls="certificate-authority-data: $ca"
if [ -z "$ca" ]; then
  insecure="$(cluster_field insecure-skip-tls-verify)"
  if [ "$insecure" != "true" ]; then
    echo "error: the admin kubeconfig has no CA for this cluster. Add one and run again." >&2
    exit 1
  fi
  # The new token is long-lived and reads the whole cluster. Without TLS checks anyone on
  # the network path could take it, so copying that choice needs saying out loud.
  if [ "${ALLOW_INSECURE:-}" != "1" ]; then
    echo "error: the admin kubeconfig turns off TLS checks, and the new one would too." >&2
    echo "       Anyone on the network path could then take its token." >&2
    echo "       Add the cluster's CA to the admin kubeconfig, or run again with ALLOW_INSECURE=1." >&2
    exit 1
  fi
  echo "warning: ALLOW_INSECURE=1, so the new kubeconfig turns off TLS checks too" >&2
  tls="insecure-skip-tls-verify: true"
fi

own namespace "$name" ""
own serviceaccount "$name" "$name"
for role in cluster-reader cluster-monitoring-view; do
  own clusterrolebinding "$name-$role" "" --clusterrole "$role" --serviceaccount "$name:$name"
done

token="$(kubectl -n "$name" create token "$name" --duration "$duration")"

# A new owner-only file moved into place: writing over an existing kubeconfig would keep
# its old permissions, which may let others read the token.
umask 077
mkdir -p "$(dirname "$out")"
tmp="$(mktemp "$(dirname "$out")/.$(basename "$out").XXXXXX")"
trap 'rm -f "$tmp"' EXIT
cat >"$tmp" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: $name
  cluster:
    server: $server
    $tls
users:
- name: $name
  user:
    token: $token
contexts:
- name: $name
  context: {cluster: $name, user: $name}
current-context: $name
EOF
chmod 600 "$tmp"
mv -f "$tmp" "$out"
trap - EXIT
echo "wrote $out (a token for $name, valid for up to $duration)"
echo "next: export KUBECONFIG=$out"
echo "      smithtop"
