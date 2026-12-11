#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Applies the Let's Encrypt HTTP-01 ClusterIssuer once cert-manager's CRDs exist.
# Run after `terraform apply` on infra/modules/k8s-bootstrap (which installs cert-manager
# itself but deliberately does not create this ClusterIssuer via kubernetes_manifest —
# see the comment in k8s-bootstrap/main.tf for why).
#
# Usage:   make cluster-issuer
#     or:  KUBECONFIG=./generated/kubeconfig LETSENCRYPT_EMAIL=you@example.com \
#            helm/scripts/apply-cluster-issuer.sh
#
# LETSENCRYPT_EMAIL defaults to letsencrypt_email in infra/terraform.auto.tfvars;
# KUBECONFIG defaults to generated/kubeconfig (the file Apply 1 writes).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../infra/scripts/_common.sh
source "$SCRIPT_DIR/../../infra/scripts/_common.sh"

LETSENCRYPT_EMAIL="${LETSENCRYPT_EMAIL:-$(_parse_tfvar letsencrypt_email)}"
KUBECONFIG="${KUBECONFIG:-$GENERATED_DIR/kubeconfig}"
export KUBECONFIG

if [[ "$(_parse_tfvar tls_certificate_source)" == "none" ]]; then
  echo "tls_certificate_source = none — cert-manager isn't installed; nothing to do."
  exit 0
fi
if [[ ! "$LETSENCRYPT_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
  echo "set LETSENCRYPT_EMAIL (or letsencrypt_email in infra/terraform.auto.tfvars) to the address for expiry/revocation notices" >&2
  exit 1
fi

oc get crd clusterissuers.cert-manager.io >/dev/null 2>&1 || {
  echo "cert-manager CRDs not found — run terraform apply on k8s-bootstrap first" >&2
  exit 1
}

# Right after Apply 2 the cert-manager webhook may not be serving yet, and the apply
# is rejected until it is. Retry for up to ~2.5 minutes.
for attempt in 1 2 3 4 5 6; do
  if cat <<EOF | oc apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${LETSENCRYPT_EMAIL}
    privateKeySecretRef:
      name: letsencrypt-prod-account-key
    solvers:
      - http01:
          ingress:
            class: openshift-default
EOF
  then
    break
  fi
  [[ "$attempt" == 6 ]] && { echo "ClusterIssuer apply kept failing — check the cert-manager webhook pods." >&2; exit 1; }
  echo "  apply rejected (cert-manager webhook not ready?); retrying in 25s ($attempt/6)"
  sleep 25
done

# Ready means the ACME account registered (needs egress to Let's Encrypt).
oc wait --for=condition=Ready clusterissuer/letsencrypt-prod --timeout=180s
oc get clusterissuer letsencrypt-prod
echo "ClusterIssuer letsencrypt-prod applied."
