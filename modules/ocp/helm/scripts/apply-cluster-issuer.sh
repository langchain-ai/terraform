#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Applies the Let's Encrypt HTTP-01 ClusterIssuer once cert-manager's CRDs exist.
# Run after `terraform apply` on infra/modules/k8s-bootstrap (which installs cert-manager
# itself but deliberately does not create this ClusterIssuer via kubernetes_manifest —
# see the comment in k8s-bootstrap/main.tf for why).
set -euo pipefail

LETSENCRYPT_EMAIL="${LETSENCRYPT_EMAIL:?set LETSENCRYPT_EMAIL to the address for expiry/revocation notices}"
KUBECONFIG="${KUBECONFIG:?set KUBECONFIG to the SNO cluster kubeconfig path}"

oc get crd clusterissuers.cert-manager.io >/dev/null 2>&1 || {
  echo "cert-manager CRDs not found — run terraform apply on k8s-bootstrap first" >&2
  exit 1
}

cat <<EOF | oc apply -f -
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

oc get clusterissuer letsencrypt-prod
echo "ClusterIssuer letsencrypt-prod applied."
