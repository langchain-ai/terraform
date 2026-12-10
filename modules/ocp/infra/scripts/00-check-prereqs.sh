#!/usr/bin/env bash
# Ensures the host is actually ready for nested virtualization — self-healing,
# not just a check. Originally this logic lived in cloud-init (disk_setup +
# packages), but cloud-init runs at first boot BEFORE the data disk attachment
# API call is guaranteed to have completed, and its package install raced with
# unattended-upgrades holding the dpkg lock — both observed failing in practice.
# Doing it here instead, over SSH after the VM is fully up, is reliable: the disk
# is guaranteed attached by the time Terraform gets this far.
set -euo pipefail

: "${CLUSTER_NAME:?CLUSTER_NAME not set}"
: "${BASE_DOMAIN:?BASE_DOMAIN not set}"
: "${GUEST_NODES:?GUEST_NODES not set}"   # space-separated "name,ip,mac" triples — see k8s-cluster/variables.tf's guest_nodes
: "${API_VIP:?API_VIP not set}"
: "${INGRESS_VIP:?INGRESS_VIP not set}"

fail() {
  echo "PREREQ FAILED: $1" >&2
  exit 1
}

# api./api-int./*.apps.<cluster>.<domain> DNS records exist in Azure DNS
# (azure-host's apply), but BASE_DOMAIN's real-world delegation points
# elsewhere (confirmed via `dig <domain> NS` — a different provider's
# nameservers, not Azure's), so they're invisible to any real resolver.
# Deferred fix: delegate the subdomain or add the records at the real DNS
# provider. For now, /etc/hosts on THIS host (not the guests — they resolve
# these themselves internally once keepalived is up, same as any OpenShift
# node) is what lets oc/openshift-install run here at all.
#
# 2026-12-09: these used to point at guest_nodes[0] (master-0) directly — a
# real circular dependency, root-caused via assisted-service + bootkube.sh log
# evidence (see k8s-cluster/variables.tf's api_vip/ingress_vip comment). Now
# point at the floating API/ingress VIPs that OpenShift's own keepalived
# manages across all 3 masters instead, matching 01-setup-kvm.sh's
# firewalld forward-port targets.
HOSTS_MARKER="# ocp-poc: ${CLUSTER_NAME}.${BASE_DOMAIN} — real DNS not delegated yet, see ARCHITECTURE.md"
if ! grep -qF "${HOSTS_MARKER}" /etc/hosts; then
  {
    echo "${HOSTS_MARKER}"
    echo "${API_VIP} api.${CLUSTER_NAME}.${BASE_DOMAIN} api-int.${CLUSTER_NAME}.${BASE_DOMAIN}"
    echo "${INGRESS_VIP} console-openshift-console.apps.${CLUSTER_NAME}.${BASE_DOMAIN} oauth-openshift.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
  } | sudo tee -a /etc/hosts >/dev/null
fi

grep -qm1 vmx /proc/cpuinfo || fail "no vmx flag in /proc/cpuinfo — host VM size does not expose nested virtualization"

REQUIRED_PACKAGES=(qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst bridge-utils firewalld)
MISSING=()
for pkg in "${REQUIRED_PACKAGES[@]}"; do
  dpkg -l "${pkg}" 2>/dev/null | grep -q "^ii" || MISSING+=("${pkg}")
done
if [ "${#MISSING[@]}" -gt 0 ]; then
  echo "Installing missing packages: ${MISSING[*]}"
  sudo apt-get update
  # NEEDRESTART_MODE=a (automatic): without it, needrestart pops up an interactive
  # whiptail dialog ("which services should be restarted?") after installing anything
  # that replaces a shared library — observed hanging indefinitely with no controlling
  # terminal to answer it over a non-interactive SSH remote-exec session.
  sudo NEEDRESTART_MODE=a DEBIAN_FRONTEND=noninteractive apt-get install -y "${MISSING[@]}"
fi

MOUNT_POINT="/var/lib/libvirt/images/pool"
sudo mkdir -p "${MOUNT_POINT}"

if ! mountpoint -q "${MOUNT_POINT}"; then
  DATA_DISK="/dev/disk/azure/scsi1/lun0"
  test -e "${DATA_DISK}" || fail "${DATA_DISK} does not exist — data disk not attached (check azure_host's azurerm_virtual_machine_data_disk_attachment)"

  # Idempotent: only partition/format if there's no partition table yet.
  if ! sudo blkid "${DATA_DISK}-part1" >/dev/null 2>&1; then
    echo "Partitioning and formatting ${DATA_DISK}..."
    sudo parted -s "${DATA_DISK}" mklabel gpt mkpart primary ext4 0% 100%
    sudo partprobe "${DATA_DISK}"
    sudo udevadm settle

    # partprobe + udevadm settle usually suffices, but observed the -part1 device
    # node genuinely not existing yet immediately after — a real race between parted
    # returning and the kernel actually re-reading the new partition table. Poll
    # rather than assume either of the above was sufficient.
    for _ in $(seq 1 10); do
      test -e "${DATA_DISK}-part1" && break
      sleep 1
    done
    test -e "${DATA_DISK}-part1" || fail "${DATA_DISK}-part1 never appeared after partitioning"

    sudo mkfs.ext4 -F "${DATA_DISK}-part1"
  fi

  sudo mount "${DATA_DISK}-part1" "${MOUNT_POINT}"
  grep -q "${MOUNT_POINT}" /etc/fstab || echo "${DATA_DISK}-part1 ${MOUNT_POINT} ext4 defaults,nofail 0 2" | sudo tee -a /etc/fstab >/dev/null
fi

sudo systemctl enable --now libvirtd
sudo systemctl enable --now firewalld

available_kb="$(df --output=avail "${MOUNT_POINT}" | tail -n1 | tr -d ' ')"
min_kb=$((300 * 1024 * 1024)) # 300 GiB — SNO disk image + headroom for in-cluster PVs
if [ "${available_kb}" -lt "${min_kb}" ]; then
  fail "${MOUNT_POINT} has less than 300 GiB free (${available_kb} KiB) — increase data_disk_size_gb"
fi

echo "00-check-prereqs: OK"
