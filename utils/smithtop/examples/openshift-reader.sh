#!/usr/bin/env bash
# Creates a read-only service account for smithtop on an OpenShift or OKD
# cluster, and writes a kubeconfig that uses its token. Needs only kubectl.
#
#   cluster-reader            pods, workloads, events, ConfigMaps, routes, pod logs
#   cluster-monitoring-view   the cluster's Prometheus (Thanos querier)
#
# Run it as a cluster admin (KUBECONFIG pointing at an admin kubeconfig), with
# the API reachable. It changes the cluster: one namespace, one service
# account and two cluster role bindings, all named $NAME. Nothing smithtop
# does afterwards writes anything.
#
#   NAME=smithtop-reader LABEL=team=ops ./openshift-reader.sh [OUTPUT] [DURATION]
#
#   NAME      namespace, service account and binding prefix (default smithtop-reader)
#   LABEL     optional key=value put on everything created
#   OUTPUT    kubeconfig to write (default ~/.kube/langsmith-$NAME)
#   DURATION  token lifetime (default 720h; the cluster may cap it lower)
set -euo pipefail

name="${NAME:-smithtop-reader}"
out="${1:-$HOME/.kube/langsmith-$name}"
duration="${2:-720h}"

label() {  # kind name [namespace]
  [ -n "${LABEL:-}" ] || return 0
  kubectl label --overwrite "$1" "$2" ${3:+-n "$3"} "$LABEL" >/dev/null
}

kubectl get namespace "$name" >/dev/null 2>&1 || kubectl create namespace "$name"
label namespace "$name"
kubectl -n "$name" get serviceaccount "$name" >/dev/null 2>&1 \
  || kubectl -n "$name" create serviceaccount "$name"
label serviceaccount "$name" "$name"
for role in cluster-reader cluster-monitoring-view; do
  kubectl get clusterrolebinding "$name-$role" >/dev/null 2>&1 \
    || kubectl create clusterrolebinding "$name-$role" --clusterrole "$role" \
         --serviceaccount "$name:$name"
  label clusterrolebinding "$name-$role"
done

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
    echo "error: the current kubeconfig cluster has no CA (certificate-authority-data, certificate-authority or insecure-skip-tls-verify); fix the admin kubeconfig and run again" >&2
    exit 1
  fi
  echo "warning: the admin kubeconfig skips TLS verification; the new kubeconfig will too" >&2
  tls="insecure-skip-tls-verify: true"
fi
token="$(kubectl -n "$name" create token "$name" --duration "$duration")"

umask 077
mkdir -p "$(dirname "$out")"
cat >"$out" <<EOF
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
echo "wrote $out (a token for $name, valid for up to $duration)"
echo "next: export KUBECONFIG=$out"
echo "      smithtop"
