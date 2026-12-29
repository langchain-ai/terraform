#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# letsencrypt-issuer.sh — Applies or deletes the HTTP-01 ClusterIssuer on the
# EKS cluster that Terraform manages, never on whatever cluster the caller's
# kubectl happens to point at.
#
# Usage: letsencrypt-issuer.sh apply  <cluster_name> <region>   (manifest on stdin)
#        letsencrypt-issuer.sh delete <cluster_name> <region>
#
# Both actions use a dedicated kubeconfig (~/.kube/langsmith-<cluster>) that is
# refreshed first, so a KUBECONFIG or current context for another cluster is
# ignored. apply fails when it cannot select the cluster. delete skips, with a
# warning, when the cluster is unknown (state written before the cluster was
# recorded) or the refresh fails: deleting against the current context is the
# one outcome to rule out, and the apply that follows a replacement updates the
# issuer in place.
set -uo pipefail

action="${1:-}"
cluster="${2:-}"
region="${3:-}"

case "$action" in
  apply | delete) ;;
  *) echo "usage: $0 apply|delete <cluster_name> <region>" >&2; exit 2 ;;
esac

# $1 is the message. apply stops; delete warns and stops without an error.
_cannot_select() {
  echo "letsencrypt-issuer: $1" >&2
  if [[ "$action" == apply ]]; then
    exit 1
  fi
  echo "letsencrypt-issuer: skipping the delete; remove the ClusterIssuer letsencrypt-prod by hand if it is left behind." >&2
  exit 0
}

if [[ -z "$cluster" || -z "$region" ]]; then
  _cannot_select "no cluster or region recorded for this issuer, so no cluster to select."
fi

export KUBECONFIG="$HOME/.kube/langsmith-$cluster"
if ! aws eks update-kubeconfig --name "$cluster" --region "$region" --alias "$cluster" --kubeconfig "$KUBECONFIG" > /dev/null; then
  _cannot_select "could not refresh the kubeconfig for cluster $cluster in $region."
fi

if [[ "$action" == apply ]]; then
  kubectl apply -f -
else
  kubectl delete clusterissuer letsencrypt-prod --ignore-not-found=true \
    || echo "letsencrypt-issuer: kubectl delete failed on cluster $cluster; remove letsencrypt-prod by hand if it is left behind." >&2
fi
