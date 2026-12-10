#!/usr/bin/env bash
# Verifies the cluster is actually reachable, then stages the kubeconfig where
# k8s-cluster's null_resource.fetch_kubeconfig (a local-exec scp) expects it.
set -euo pipefail

WORK_DIR="${HOME}/sno-install"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

test -f "${WORK_DIR}/auth/kubeconfig" || { echo "kubeconfig not found at ${WORK_DIR}/auth/kubeconfig" >&2; exit 1; }
test -f "${WORK_DIR}/auth/kubeadmin-password" || { echo "kubeadmin-password not found at ${WORK_DIR}/auth/kubeadmin-password" >&2; exit 1; }

export KUBECONFIG="${WORK_DIR}/auth/kubeconfig"

oc get clusterversion || { echo "cluster API not reachable via kubeconfig" >&2; exit 1; }
oc get nodes

cp "${WORK_DIR}/auth/kubeconfig" "${SCRIPT_DIR}/kubeconfig"
chmod 600 "${SCRIPT_DIR}/kubeconfig"

# kubeadmin-password: the one-time bootstrap admin login for the web console
# (oc/kubectl already work via the kubeconfig alone — this is only needed for
# browser access, or for anyone logging in without a kubeconfig file).
cp "${WORK_DIR}/auth/kubeadmin-password" "${SCRIPT_DIR}/kubeadmin-password"
chmod 600 "${SCRIPT_DIR}/kubeadmin-password"

CONSOLE_URL="$(oc whoami --show-console 2>/dev/null || echo "console-openshift-console.apps.${CLUSTER_NAME}.${BASE_DOMAIN}")"

echo "05-post-install: OK — kubeconfig + kubeadmin-password staged at ${SCRIPT_DIR}/"
echo "Web console: ${CONSOLE_URL}  (user: kubeadmin, password: see kubeadmin-password)"
