#!/usr/bin/env bash
# Creates the KVM guests, boots them off the shared agent ISO, and waits for the
# OCP install to finish across the whole cluster. This is the long-running step
# (30-60+ min typical).
#
# 2026-10-23 rebuild: was one 28-vCPU/112-GiB "sno-master" guest; now loops over
# GUEST_NODES to create N smaller guests (same total vCPU/RAM budget, split
# across real separate nodes) that all boot the SAME discovery ISO — the
# agent-based installer's native multi-node flow coordinates them via the
# rendezvousIP baked into agent-config.yaml by 03-generate-sno-iso.sh, not
# anything this script does directly. All guests install in parallel, so the
# "wait for shut off, detach cdrom, reboot into disk" dance has to wait for
# EVERY guest to finish writing RHCOS before detaching/restarting any of them —
# doing it per-guest sequentially would leave later guests sitting mid-write
# while earlier ones reboot into a still-cdrom-first boot order for no reason,
# and offers no actual speedup since virt-install itself returns immediately.
set -euo pipefail

: "${GUEST_NODES:?GUEST_NODES not set}"   # space-separated "name,ip,mac" triples

WORK_DIR="${HOME}/sno-install"
POOL_PATH="/var/lib/libvirt/images/pool"

# Total budget unchanged from the prior single-guest sizing (Standard_D32s_v3,
# 32 vCPU/128 GiB host, ~4 vCPU/16 GiB left for host OS + libvirt overhead) —
# just split across 3 guests instead of granted to one. 9 vCPU/36 GiB per node
# is comfortably above OpenShift's documented hard minimum for a control-plane
# node (4 vCPU/16 GiB) though tight vs. the "recommended" sizing — acceptable
# for POC/testing, which is the entire point of this rebuild. Disk split
# similarly (600GB total budget -> ~190GB/guest, still inside the Terraform
# data_disk_size_gb default of 1024GB for 3 guests).
GUEST_VCPUS=9
GUEST_RAM_MB=36864 # 36 GiB
GUEST_DISK_GB=190

# Real bug hit during the 2026-10-23 rebuild's first live run: classifying by
# "did THIS run's virt-install create it" breaks on any retry after a partial
# failure — a guest that was created successfully in an earlier (failed) run
# still needs the wait-for-shutoff/detach/start dance, but a naive "already
# exists -> skip" check would silently never do that, leaving it stuck forever
# cdrom-booting on every subsequent rerun. Classify instead by whether the
# INSTALL CDROM IS STILL ATTACHED (sda) — true for both a brand-new guest and
# one left mid-install by a prior failed run, false only once a guest has
# actually been detached and booted from its installed disk.
PENDING_GUEST_NAMES=()
ISO_COPIED=0
for node in ${GUEST_NODES}; do
  IFS=',' read -r node_name node_ip node_mac <<<"${node}"

  # Same reasoning as 01-setup-kvm.sh's virsh calls: qemu:///system operations
  # and writes under /var/lib/libvirt/images/pool (root-owned — created via
  # sudo mkdir/mount in 00-check-prereqs.sh) need root, not just libvirt group
  # membership.
  if sudo virsh dominfo "${node_name}" >/dev/null 2>&1; then
    if sudo virsh domblklist "${node_name}" 2>/dev/null | grep -q "agent\.x86_64\.iso"; then
      echo "guest ${node_name} already exists but still has the install cdrom attached — resuming the wait/detach/start dance"
      PENDING_GUEST_NAMES+=("${node_name}")
    else
      echo "guest ${node_name} already exists and already booted from disk, skipping virt-install"
    fi
    continue
  fi
  PENDING_GUEST_NAMES+=("${node_name}")

  sudo qemu-img create -f qcow2 "${POOL_PATH}/${node_name}.qcow2" "${GUEST_DISK_GB}G"

  # Copy the ISO into the pool once per run (shared by every guest, so only on
  # the first new guest) rather than pointing --cdrom at $HOME/sno-install
  # directly: observed the qemu process (runs as the unprivileged libvirt-qemu
  # user, per Ubuntu's libvirt security model) unable to open it there with
  # "Permission denied" — home directories aren't a path libvirt/AppArmor
  # expect VM-accessible files to live under, unlike the pool, which already
  # works for the qcow2 disk right above this. Always overwrite (not `cp -n`):
  # a stale ISO already sitting in the pool from a prior install (e.g. the old
  # single-node agent.x86_64.iso before this 2026-10-23 rebuild) must NOT be
  # silently kept — it would boot every new guest off the WRONG agent-config
  # (wrong host list/rendezvousIP) with no error, just a cluster that never
  # forms. Guarded on ISO_COPIED rather than re-copying per guest since this is
  # a 1+ GB file and identical for all of them.
  if [ "${ISO_COPIED}" = "0" ]; then
    sudo cp -f "${WORK_DIR}/agent.x86_64.iso" "${POOL_PATH}/agent.x86_64.iso"
    ISO_COPIED=1
  fi

  sudo virt-install \
    --name "${node_name}" \
    --vcpus "${GUEST_VCPUS}" \
    --memory "${GUEST_RAM_MB}" \
    --disk "path=${POOL_PATH}/${node_name}.qcow2,format=qcow2,bus=virtio" \
    --cdrom "${POOL_PATH}/agent.x86_64.iso" \
    --network "network=virbr1,mac=${node_mac},model=virtio" \
    --os-variant rhel9.0 \
    --boot cdrom,hd \
    --noautoconsole
done

# The agent live installer environment writes RHCOS to disk, then POWERS OFF —
# documented agent-based KVM/libvirt install behavior, not a crash. Nothing
# continues from here on its own: with boot order cdrom-then-hd still in place,
# simply restarting would just boot back into the live installer ISO again
# instead of the freshly-written disk.
#
# Real bug hit live on 2026-10-23, on the FIRST multi-node run: the original
# single-guest SNO script waited once for ALL guests to reach "shut off" before
# detaching/restarting any of them — correct for SNO (bootstrap-in-place: the
# one host writes disk, powers off, reboots into it, done), but wrong for a
# multi-node compact cluster. The rendezvous host (guest_nodes[0]) does NOT
# power off on the same timeline as the others — it stays live on the
# discovery ISO running the assisted-service coordinator for the whole
# cluster, and only powers off to reboot into its own disk MUCH LATER, after
# the other masters have already booted from disk and joined. A single
# "wait for ALL to shut off, timeout at 45min" loop either wrongly includes
# the rendezvous host (which may not shut off for a long time, falsely timing
# out) or, if excluded, misses the rendezvous host's OWN later reboot request
# — confirmed live: master-1/master-2 finished and powered off within ~7min,
# but then sat stuck ("installing-pending-user-action", stage "Rebooting",
# status_info "Host timed out when pulling the configuration files") for over
# an hour because nothing detached their cdrom and restarted them — the
# original wait loop was blocked on master-0 (the rendezvous host), which
# never shuts off until much later in the process.
#
# Fixed design: run `wait-for install-complete` in the background, and
# concurrently poll the assisted-service REST API (reachable at
# rendezvousIP:8090 — the agent-based installer's own coordinator, same one
# `oc`/openshift-install itself would otherwise poll silently) for ANY host
# reporting status "installing-pending-user-action" with stage "Rebooting" —
# and whenever BOTH that AND a live `virsh domstate` of "shut off" are true
# for a given guest, detach its cdrom and restart it right then. This
# reconciles correctly regardless of which guest needs it or when, including
# the rendezvous host's own later reboot, instead of assuming a single
# synchronized round.
RENDEZVOUS_IP=""
for node in ${GUEST_NODES}; do
  IFS=',' read -r node_name node_ip node_mac <<<"${node}"
  [ -z "${RENDEZVOUS_IP}" ] && RENDEZVOUS_IP="${node_ip}"
done

reconcile_pending_reboots() {
  # Maps assisted-service host UUIDs back to guest names via the libvirt domain
  # UUID — confirmed live on 2026-10-23 that the assisted-service host `id` IS
  # the same UUID libvirt assigned the domain (virt-install didn't pin one
  # explicitly; libvirt generates it, and the agent running inside the guest
  # reports its own system UUID, which for a KVM guest is exactly libvirt's
  # domain UUID). Far more reliable than matching on `inventory`'s MAC list,
  # which is empty/absent entirely once a host moves past the discovery phase
  # into installing — confirmed live (keys: [...] has no "inventory" entry at
  # all for 2 of 3 hosts mid-install).
  #
  # First, independent of assisted-service: a guest that is `shut off` with its
  # cdrom already EMPTY (`virsh domblklist` shows `sda -`) has ejected the install
  # media itself and powered off to reboot into its installed disk — start it.
  # Real bug hit live on 2026-12-10: every guest (master-1/master-2 first, then the
  # rendezvous host master-0) ejected the ISO on its own, so the ISO-still-attached
  # check below never matched and all three sat `shut off` until started by hand.
  # For master-0 the API check can't work at all: assisted-service runs ON master-0,
  # so the API is gone the moment it powers off. Nothing else powers a guest off
  # during the install, so shut off + empty cdrom means "waiting to be started".
  for node in ${GUEST_NODES}; do
    IFS=',' read -r node_name node_ip node_mac <<<"${node}"
    if [ "$(sudo virsh domstate "${node_name}" 2>/dev/null || true)" = "shut off" ] \
      && sudo virsh domblklist "${node_name}" 2>/dev/null | grep -Eq '^[[:space:]]*sda[[:space:]]+-[[:space:]]*$'; then
      echo "  reconcile: ${node_name} is shut off with its install media ejected — starting it from disk"
      sudo virsh start "${node_name}" || true
    fi
  done

  [ -z "${1:-}" ] && return 0
  local hosts_json
  hosts_json="$(curl -sk --max-time 5 "http://${RENDEZVOUS_IP}:8090/api/assisted-install/v2/clusters/${1}/hosts" 2>/dev/null || true)"
  [ -z "${hosts_json}" ] && return 0

  for node in ${GUEST_NODES}; do
    IFS=',' read -r node_name node_ip node_mac <<<"${node}"
    local dom_uuid
    dom_uuid="$(sudo virsh domuuid "${node_name}" 2>/dev/null || true)"
    [ -z "${dom_uuid}" ] && continue

    # hosts_json piped via stdin, not interpolated into the python source —
    # embedding raw JSON inside a python string literal via bash substitution
    # breaks the moment the JSON contains a quote or backslash (status_info
    # strings from the installer do, e.g. "pci-0000:04:00.0"/apostrophes).
    local needs_reboot
    needs_reboot="$(printf '%s' "${hosts_json}" | python3 -c "
import json, sys
uuid = '${dom_uuid}'.lower()
try:
    hosts = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for h in hosts:
    stage = (h.get('progress') or {}).get('current_stage', '')
    status = h.get('status', '')
    if h.get('id', '').lower() == uuid and status == 'installing-pending-user-action' and stage == 'Rebooting':
        print('yes')
        break
" 2>/dev/null || true)"
    if [ "${needs_reboot}" = "yes" ]; then
      state="$(sudo virsh domstate "${node_name}" 2>/dev/null || echo unknown)"
      if [ "${state}" = "shut off" ] && sudo virsh domblklist "${node_name}" 2>/dev/null | grep -q "agent\.x86_64\.iso"; then
        echo "  reconcile: ${node_name} is pending-user-action/Rebooting and shut off — detaching cdrom and restarting"
        sudo virsh detach-disk "${node_name}" sda --config
        sudo virsh start "${node_name}"
      fi
    fi
  done
}

fetch_cluster_id() {
  curl -sk --max-time 10 "http://${RENDEZVOUS_IP}:8090/api/assisted-install/v2/clusters" 2>/dev/null \
    | python3 -c "import json,sys; d=json.load(sys.stdin); print(d[0]['id'])" 2>/dev/null || true
}

# The wait + reconcile loop runs in a detached session (setsid nohup), not in this
# SSH session. Real failure, recurring (SESSION_LOG.md, "Terraform SSH-session drops
# during long silent waits"): Terraform's remote-exec session drops mid-wait with
# "remote command exited without exit status or exit signal", which used to kill the
# reconcile loop with it, stranding hosts `shut off` with their cdrom already detached
# and never restarted. Detached, the loop keeps reconciling after a drop, the install
# finishes on its own, and a re-run of `make apply-cluster` re-attaches to the same
# runner (or, if it already finished, sees its exit code) instead of starting over.
BOOTSTRAP_TIMEOUT="${BOOTSTRAP_TIMEOUT:-90m}"
RUN_DIR="${WORK_DIR}/.deploy-runner"
RUNNER_PID_FILE="${RUN_DIR}/pid"
RUNNER_LOG="${RUN_DIR}/runner.log"
RUNNER_RC_FILE="${RUN_DIR}/rc"

run_wait_and_reconcile() {
  echo "waiting for install to complete (timeout ${BOOTSTRAP_TIMEOUT}), reconciling any host's reboot-from-disk request as it happens..."
  timeout "${BOOTSTRAP_TIMEOUT}" openshift-install agent wait-for install-complete --dir "${WORK_DIR}" --log-level=info &
  INSTALL_PID=$!

  # Real bug hit live on 2026-10-23's second attempt: fetching CLUSTER_ID once,
  # right as this loop starts, races the assisted-service's own cluster record
  # creation — at that exact moment no host has registered yet ("Waiting for
  # cluster install to initialize" hadn't even printed), so the lookup silently
  # returned empty and the reconcile loop did NOTHING for the entire run (the
  # `[ -n "${CLUSTER_ID}" ]` guard skipped every iteration) — master-1/master-2
  # sat stuck "Rebooting"/shut-off for 30+ min with nothing watching, requiring
  # manual intervention again. Fixed: re-fetch every iteration until it resolves
  # (cheap single GET; stop re-fetching once we have it, cluster id doesn't
  # change mid-install). Harmless when no guest is pending: it only acts on a host
  # that is both reported Rebooting and shut off with the install cdrom attached.
  CLUSTER_ID=""
  while kill -0 "${INSTALL_PID}" 2>/dev/null; do
    [ -z "${CLUSTER_ID}" ] && CLUSTER_ID="$(fetch_cluster_id)"
    # Always reconcile: the empty-cdrom restart needs no cluster id (and the id can
    # never resolve once master-0, which serves the API, is itself shut off).
    reconcile_pending_reboots "${CLUSTER_ID}"
    sleep 20
  done
  wait "${INSTALL_PID}"
}

if [ "${1:-}" = "--runner" ]; then
  set +e
  run_wait_and_reconcile
  rc=$?
  echo "${rc}" > "${RUNNER_RC_FILE}"
  exit "${rc}"
fi

if [ "${#PENDING_GUEST_NAMES[@]}" -eq 0 ]; then
  echo "no pending guests (all already past cdrom boot)"
fi

mkdir -p "${RUN_DIR}"
RUNNER_PID=""
if [ -f "${RUNNER_PID_FILE}" ]; then
  _pid="$(cat "${RUNNER_PID_FILE}")"
  if kill -0 "${_pid}" 2>/dev/null && grep -q "04-deploy-sno" "/proc/${_pid}/cmdline" 2>/dev/null; then
    echo "re-attaching to the install runner already in progress (pid ${_pid}; started by an earlier, dropped session)"
    RUNNER_PID="${_pid}"
  fi
fi
if [ -z "${RUNNER_PID}" ]; then
  rm -f "${RUNNER_RC_FILE}"
  : > "${RUNNER_LOG}"
  setsid nohup "$(readlink -f "$0")" --runner >"${RUNNER_LOG}" 2>&1 </dev/null &
  RUNNER_PID=$!
  echo "${RUNNER_PID}" > "${RUNNER_PID_FILE}"
  echo "started detached install runner (pid ${RUNNER_PID}, log ${RUNNER_LOG})"
fi

# Stream the runner's log until it exits. Only this tail dies if the SSH session drops.
tail -n +1 -f --pid="${RUNNER_PID}" "${RUNNER_LOG}"
for _ in 1 2 3 4 5; do [ -f "${RUNNER_RC_FILE}" ] && break; sleep 1; done
if [ ! -f "${RUNNER_RC_FILE}" ]; then
  echo "04-deploy-sno: install runner exited without writing ${RUNNER_RC_FILE} — see ${RUNNER_LOG}" >&2
  exit 1
fi
rc="$(cat "${RUNNER_RC_FILE}")"
if [ "${rc}" != "0" ]; then
  echo "04-deploy-sno: install wait failed (exit ${rc}) — see ${RUNNER_LOG}" >&2
  exit "${rc}"
fi

echo "04-deploy-sno: OK"
