#!/usr/bin/env bash
# Renders install-config.yaml + agent-config.yaml and builds the agent ISO.
# CLUSTER_NAME / BASE_DOMAIN come in as env vars from the k8s-cluster module's
# remote-exec `environment` block; pull-secret.json was uploaded alongside this script.
#
# 2026-10-23 rebuild: was a single-host (SNO) agent-config; now renders one
# `hosts` entry per GUEST_NODES node and a real controlPlane.replicas count,
# using the agent-based installer's native multi-node support — one shared
# discovery ISO, every host identified by its own MAC, coordinated via a single
# rendezvousIP (guest_nodes[0]). See k8s-cluster/variables.tf's guest_nodes
# comment for why this is a 3-node *compact* cluster, not SNO.
set -euo pipefail

: "${CLUSTER_NAME:?CLUSTER_NAME not set}"
: "${BASE_DOMAIN:?BASE_DOMAIN not set}"
: "${GUEST_NODES:?GUEST_NODES not set}"   # space-separated "name,ip,mac" triples
: "${BRIDGE_NETWORK_CIDR:?BRIDGE_NETWORK_CIDR not set}"
: "${API_VIP:?API_VIP not set}"
: "${INGRESS_VIP:?INGRESS_VIP not set}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${HOME}/sno-install"

RENDEZVOUS_IP=""
HOSTS_YAML=""
NUM_NODES=0
ALL_GUESTS_EXIST=1
for node in ${GUEST_NODES}; do
  IFS=',' read -r node_name node_ip node_mac <<<"${node}"
  [ -z "${RENDEZVOUS_IP}" ] && RENDEZVOUS_IP="${node_ip}"
  NUM_NODES=$((NUM_NODES + 1))
  HOSTS_YAML="${HOSTS_YAML}  - hostname: ${node_name}
    interfaces:
      - name: enp1s0
        macAddress: \"${node_mac}\"
"
  sudo virsh dominfo "${node_name}" >/dev/null 2>&1 || ALL_GUESTS_EXIST=0
done

# Real bug, found the hard way (pre-rebuild, single-guest era): this script used
# to unconditionally rm -rf and regenerate install-config/agent-config/the ISO/
# auth/kubeconfig on EVERY retry, even once the guest already existed and was
# already fully installed (04 already skips virt-install in that case). Every
# retry was silently overwriting the real, already-running cluster's kubeconfig
# with credentials for a different, never-booted hypothetical cluster — the
# actual cluster was healthy for 20+ hours the whole time we thought kubeconfig
# auth was broken. Skip entirely once ALL guests already exist, matching 04's
# own idempotency check (now a loop, not a single dominfo call).
if [ "${ALL_GUESTS_EXIST}" = "1" ]; then
  echo "all ${NUM_NODES} guests already exist — skipping regeneration, auth/kubeconfig is already the real cluster's"
  exit 0
fi

rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}"

PULL_SECRET_JSON="$(cat "${SCRIPT_DIR}/pull-secret.json")"
SSH_PUB_KEY="$(cat "${HOME}/.ssh/authorized_keys" | head -n1)"

cat > "${WORK_DIR}/install-config.yaml" <<EOF
apiVersion: v1
baseDomain: ${BASE_DOMAIN}
metadata:
  name: ${CLUSTER_NAME}
compute:
  - name: worker
    replicas: 0
controlPlane:
  name: master
  replicas: ${NUM_NODES}
networking:
  networkType: OVNKubernetes
  clusterNetwork:
    - cidr: 10.128.0.0/14
      hostPrefix: 23
  serviceNetwork:
    - 172.30.0.0/16
  machineNetwork:
    - cidr: ${BRIDGE_NETWORK_CIDR}
# platform: baremetal + apiVIPs/ingressVIPs (not "none") — 2026-12-09, replacing
# a real circular dependency: with platform:none there is no VIP at all, so
# api-int had to be pinned to guest_nodes[0] (master-0) directly everywhere
# (Azure DNS, this host's /etc/hosts, firewalld forward-port). Since master-0
# also plays the bootstrap role, there's a window where its temporary bootstrap
# control plane has torn down but its permanent one hasn't started yet
# (pending its own reboot) — during that window nothing could ever serve
# api-int, and api-int being down is exactly what blocks that reboot from
# happening (root-caused via assisted-service + bootkube.sh log evidence: see
# k8s-cluster/variables.tf's api_vip/ingress_vip comment). `platform.baremetal`
# with apiVIPs/ingressVIPs set is the documented, supported fix for a compact/
# non-SNO cluster with no external load balancer: the installer deploys
# keepalived + CoreDNS static pods across all masters itself, so any master
# that's up can serve api-int — no hand-rolled keepalived needed. No `hosts:`
# list here (that's for IPI-style BMC/Redfish auto-provisioning) — hosts are
# already fully described in agent-config.yaml below, which is how agent-based
# install expects it when there's no BMC.
platform:
  baremetal:
    apiVIPs:
      - ${API_VIP}
    ingressVIPs:
      - ${INGRESS_VIP}
pullSecret: '${PULL_SECRET_JSON}'
sshKey: '${SSH_PUB_KEY}'
EOF

# No networkConfig block: that's NMState YAML, and openshift-install shells out to
# nmstatectl to validate it — not packaged for Ubuntu 22.04 (confirmed: not in apt,
# and pip's build needs a native meson toolchain we don't want to carry just for
# this). Plain DHCP instead, made deterministic via 01-setup-kvm.sh's libvirt
# network reserving GUEST_IP for GUEST_MAC_ADDRESS — same resulting IP, no
# nmstatectl dependency at all.
cat > "${WORK_DIR}/agent-config.yaml" <<EOF
apiVersion: v1beta1
kind: AgentConfig
metadata:
  name: ${CLUSTER_NAME}
rendezvousIP: ${RENDEZVOUS_IP}
hosts:
EOF
# HOSTS_YAML appended separately (not inside the heredoc above): its content
# ends with a trailing newline per host entry, and the heredoc terminator
# must be alone on its own line in the literal script text — bash matches it
# textually, before any variable expansion, so "${HOSTS_YAML}EOF" on one line
# would never actually terminate the heredoc (confirmed via `bash -n`'s
# "here-document ... delimited by end-of-file" warning).
printf '%s' "${HOSTS_YAML}" >> "${WORK_DIR}/agent-config.yaml"

openshift-install agent create image --dir "${WORK_DIR}" --log-level=info

test -f "${WORK_DIR}/agent.x86_64.iso" || { echo "agent ISO was not produced" >&2; exit 1; }

echo "03-generate-sno-iso: OK (${WORK_DIR}/agent.x86_64.iso)"
