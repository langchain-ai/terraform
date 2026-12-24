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
# app.kubernetes.io/managed-by=smithtop-reader. It stops if the namespace already
# exists, unless REUSE=1 says this script made it on an earlier run. Nothing
# smithtop does afterwards writes anything.
#
#   NAME=smithtop-reader LABEL=team=ops ./openshift-reader.sh [OUTPUT] [DURATION]
#
#   NAME      namespace, service account and binding prefix (default smithtop-reader)
#   LABEL     optional key=value put on everything created
#   OUTPUT    kubeconfig to write (default ~/.kube/langsmith-$NAME)
#   DURATION  token lifetime (default 720h, and the cluster may cap it lower)
#   REUSE=1   use the namespace an earlier run of this script made, e.g. for a new token.
#             Off by default: anyone who made the namespace first could mint tokens for
#             the service account in it, and a label can't prove who made it.
#   ALLOW_INSECURE=1  copy insecure-skip-tls-verify from the admin kubeconfig. Off by
#             default: without TLS checks anyone on the network path could take the token.
#   REMOVE=1  delete what an earlier run made: the two bindings first, then the namespace.
#             Always remove it this way. Deleting only the namespace leaves the cluster-wide
#             bindings, and whoever creates a namespace of that name later would get them.
set -euo pipefail

name="${NAME:-smithtop-reader}"
out="${1:-$HOME/.kube/langsmith-$name}"
duration="${2:-720h}"

label() {  # kind name [namespace]
  [ -n "${LABEL:-}" ] || return 0
  kubectl label --overwrite "$1" "$2" ${3:+-n "$3"} "$LABEL" >/dev/null
}

# Everything this script creates carries this label, for finding it later. It is
# not proof of who made a thing: whoever can create the namespace can label it.
mark="app.kubernetes.io/managed-by=smithtop-reader"
ours() {  # kind name [namespace]
  [ "$(kubectl get "$1" "$2" ${3:+-n "$3"} -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" = "smithtop-reader" ]
}
made() {  # kind name [namespace]: label what was just created
  kubectl label "$1" "$2" ${3:+-n "$3"} "$mark" >/dev/null
  label "$1" "$2" "${3:-}"
}

if [ "${REMOVE:-}" = "1" ]; then
  # --ignore-not-found tells "not there" from a failed read: an expired login, an
  # unreachable API or a refusal stops the script (set -e) instead of looking like
  # nothing to remove.
  context="$(kubectl config current-context)"
  server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  echo "removing $name from $server (context $context)"
  removed="" kept=""
  # Bindings first: they name the account by namespace and name, so they would grant
  # their roles to the next namespace of that name.
  for role in cluster-reader cluster-monitoring-view; do
    binding="$name-$role"
    found="$(kubectl get clusterrolebinding "$binding" --ignore-not-found -o name)"
    [ -n "$found" ] || continue
    if ours clusterrolebinding "$binding"; then
      kubectl delete clusterrolebinding "$binding"
      removed="$removed cluster role binding $binding,"
    else
      echo "warning: kept cluster role binding $binding: not made by this script (no $mark label)" >&2
      kept=1
    fi
  done
  found="$(kubectl get namespace "$name" --ignore-not-found -o name)"
  if [ -n "$found" ]; then
    if ours namespace "$name"; then
      kubectl delete namespace "$name" --wait=false
      removed="$removed namespace $name (its service account and token with it),"
    else
      echo "warning: kept namespace $name: not made by this script (no $mark label)" >&2
      kept=1
    fi
  fi
  if [ -z "$removed" ]; then
    echo "error: removed nothing: $server has nothing this script made named $name." >&2
    echo "       Is KUBECONFIG pointing at the right cluster, and NAME the one you used?" >&2
    exit 1
  fi
  echo "removed:${removed%,}"
  case "$removed" in
    *namespace*) echo "the token in $out no longer works: delete that file too" ;;
  esac
  [ -z "$kept" ] || exit 1
  exit 0
fi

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

# The namespace: created by this run, so nobody else administers it. An existing one
# is used only when REUSE=1 says an earlier run made it.
if kubectl get namespace "$name" >/dev/null 2>&1; then
  if [ "${REUSE:-}" != "1" ]; then
    echo "error: namespace $name already exists. If an earlier run of this script made it," >&2
    echo "       run again with REUSE=1. Otherwise choose another NAME." >&2
    exit 1
  fi
  if ! ours namespace "$name"; then
    echo "error: namespace $name was not made by this script (no $mark label)" >&2
    exit 1
  fi
else
  kubectl create namespace "$name"
  made namespace "$name"
fi
if ! kubectl -n "$name" get serviceaccount "$name" >/dev/null 2>&1; then
  kubectl -n "$name" create serviceaccount "$name"
  made serviceaccount "$name" "$name"
fi
# The bindings: only a cluster admin can make one, but an existing binding may grant
# its role to other subjects too, so it is reused only if it binds this account alone.
for role in cluster-reader cluster-monitoring-view; do
  binding="$name-$role"
  if kubectl get clusterrolebinding "$binding" >/dev/null 2>&1; then
    want="ClusterRole/$role ServiceAccount/$name/$name"
    have="$(kubectl get clusterrolebinding "$binding" -o jsonpath='{.roleRef.kind}/{.roleRef.name} {range .subjects[*]}{.kind}/{.namespace}/{.name} {end}')"
    if [ "${have% }" != "$want" ]; then
      echo "error: cluster role binding $binding exists and grants something else ($have); choose another NAME" >&2
      exit 1
    fi
  else
    kubectl create clusterrolebinding "$binding" --clusterrole "$role" --serviceaccount "$name:$name"
    made clusterrolebinding "$binding"
  fi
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
echo "to remove it all later: NAME=$name REMOVE=1 $0"
