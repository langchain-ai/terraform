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
#   OUTPUT    kubeconfig to write (default ~/.kube/$NAME)
#   DURATION  token lifetime (default 720h; the cluster may cap it lower)
set -euo pipefail

name="${NAME:-smithtop-reader}"
out="${1:-$HOME/.kube/$name}"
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
ca="$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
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
    certificate-authority-data: $ca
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
echo "next: smithtop add   (cloud openshift, API server ${server#https://}, kubeconfig $out)"
