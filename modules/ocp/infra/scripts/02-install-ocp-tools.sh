#!/usr/bin/env bash
# Downloads openshift-install, oc, and helm onto the host. Internet access is
# available (air-gapped path was dropped for this build), so this pulls directly
# from Red Hat's mirror and Helm's release channel rather than an internal registry.
set -euo pipefail

OCP_VERSION="${OCP_VERSION:-4.14.35}"
HELM_VERSION="${HELM_VERSION:-v3.14.4}"
BIN_DIR="/usr/local/bin"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "Downloading openshift-install + oc ${OCP_VERSION}..."
curl -fsSL -o "${TMP_DIR}/ocp-tools.tar.gz" \
  "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${OCP_VERSION}/openshift-client-linux-${OCP_VERSION}.tar.gz"
curl -fsSL -o "${TMP_DIR}/ocp-install.tar.gz" \
  "https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${OCP_VERSION}/openshift-install-linux-${OCP_VERSION}.tar.gz"

tar -xzf "${TMP_DIR}/ocp-tools.tar.gz" -C "${TMP_DIR}" oc kubectl
tar -xzf "${TMP_DIR}/ocp-install.tar.gz" -C "${TMP_DIR}" openshift-install

sudo install -m 0755 "${TMP_DIR}/oc" "${BIN_DIR}/oc"
sudo install -m 0755 "${TMP_DIR}/kubectl" "${BIN_DIR}/kubectl"
sudo install -m 0755 "${TMP_DIR}/openshift-install" "${BIN_DIR}/openshift-install"

echo "Downloading helm ${HELM_VERSION}..."
curl -fsSL -o "${TMP_DIR}/helm.tar.gz" \
  "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"
tar -xzf "${TMP_DIR}/helm.tar.gz" -C "${TMP_DIR}" linux-amd64/helm
sudo install -m 0755 "${TMP_DIR}/linux-amd64/helm" "${BIN_DIR}/helm"

oc version --client
openshift-install version
helm version

echo "02-install-ocp-tools: OK"
