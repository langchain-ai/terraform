#!/usr/bin/env bash
# Creates the NAT bridge the OCP guests live behind, with one DHCP reservation
# per guest, and forwards the host NIC's 6443/22623 -> API_VIP and 443/80 ->
# INGRESS_VIP (2026-12-09: previously forwarded everything to guest_nodes[0]
# only, which was a hard circular dependency — see k8s-cluster/variables.tf's
# api_vip/ingress_vip comment for the root-caused mechanism. OpenShift's own
# keepalived now owns these VIPs across all 3 masters, so forwarding to them
# instead of a single guest means external access survives any one master
# being down/rebooting, not just "distinct nodes for scheduling" as before).
# (NSG scoping is handled in Terraform — azure-host module — this is the
# host-internal hop from the VM's NIC to a guest's private IP.)
set -euo pipefail

: "${GUEST_NODES:?GUEST_NODES not set}"   # exported by k8s-cluster's remote-exec — see variables.tf's guest_nodes; space-separated "name,ip,mac" triples
: "${BRIDGE_NETWORK_CIDR:?BRIDGE_NETWORK_CIDR not set}"
: "${API_VIP:?API_VIP not set}"
: "${INGRESS_VIP:?INGRESS_VIP not set}"

BRIDGE_NAME="virbr1"
BRIDGE_NET="${BRIDGE_NETWORK_CIDR}"

DHCP_HOSTS=""
for node in ${GUEST_NODES}; do
  IFS=',' read -r node_name node_ip node_mac <<<"${node}"
  DHCP_HOSTS="${DHCP_HOSTS}      <host mac=\"${node_mac}\" ip=\"${node_ip}\"/>
"
done

# Bridge creation is a real kernel netlink operation (CAP_NET_ADMIN), not just a
# libvirt config write — needs root regardless of the calling user's libvirt group
# membership. Observed failing with "Operation not permitted" on net-start (net-define/
# net-autostart succeeded — those are just XML/config writes) when run without sudo.
if ! sudo virsh net-info "${BRIDGE_NAME}" >/dev/null 2>&1; then
  cat > "/tmp/${BRIDGE_NAME}.xml" <<EOF
<network>
  <name>${BRIDGE_NAME}</name>
  <bridge name="${BRIDGE_NAME}" stp="on" delay="0"/>
  <forward mode="nat"/>
  <ip address="192.168.126.1" netmask="255.255.255.0">
    <dhcp>
      <!-- Range shrunk from .2-254 to .2-252 (2026-12-09) to keep API_VIP/
           INGRESS_VIP (default .253/.254 — see k8s-cluster/variables.tf) out
           of the DHCP pool entirely, per Red Hat's own guidance: a VIP inside
           the DHCP range risks a real lease collision. -->
      <range start="192.168.126.2" end="192.168.126.252"/>
      <!-- Deterministic IP per guest via plain MAC-based DHCP reservations,
           instead of a static NMState network config in agent-config.yaml. The
           NMState route needs nmstatectl on this host to validate — which isn't
           packaged for Ubuntu 22.04 and needs a full meson/native-build toolchain
           to get via pip. This sidesteps that dependency entirely. One <host>
           entry per guest_nodes entry (was a single entry pre-2026-10-23 rebuild). -->
${DHCP_HOSTS}    </dhcp>
  </ip>
</network>
EOF
  sudo virsh net-define "/tmp/${BRIDGE_NAME}.xml"
  sudo virsh net-autostart "${BRIDGE_NAME}"
  sudo virsh net-start "${BRIDGE_NAME}"
else
  # Real bug hit during the 2026-10-23 rebuild: this branch used to just skip,
  # which on a network inherited from the old single-guest SNO build (one
  # pre-existing <host> reservation) silently left every OTHER guest in
  # GUEST_NODES with no reservation at all — only noticed by diffing
  # `net-dumpxml` against GUEST_NODES mid-apply. Reconcile instead of skipping:
  # add exactly the reservations that aren't already in the live config.
  echo "network ${BRIDGE_NAME} already defined — reconciling DHCP reservations"
  EXISTING_XML="$(sudo virsh net-dumpxml "${BRIDGE_NAME}")"
  for node in ${GUEST_NODES}; do
    IFS=',' read -r node_name node_ip node_mac <<<"${node}"
    if ! grep -qi "mac='${node_mac}'\|mac=\"${node_mac}\"" <<<"${EXISTING_XML}"; then
      echo "  adding missing reservation: ${node_name} ${node_mac} -> ${node_ip}"
      sudo virsh net-update "${BRIDGE_NAME}" add ip-dhcp-host \
        "<host mac='${node_mac}' ip='${node_ip}'/>" --live --config
    fi
  done
fi

sudo systemctl is-active --quiet firewalld || sudo systemctl start firewalld

# Without this, the forward-port rules below are dead configuration: they exist in
# the "public" zone, but firewalld's --get-active-zones showed NO interface actually
# bound to "public" (SSH still worked regardless, via the default-zone fallback that
# covers simple allow rules for unclassified interfaces — but that fallback does NOT
# extend to NAT/forward-port rules, which need a real zone-interface binding).
# Confirmed via `ip route get 1.1.1.1` that eth0 is the primary interface.
sudo firewall-cmd --zone=public --change-interface=eth0 --permanent

# 6443 (API) and 22623 (machine-config-server) follow the API VIP; 443/80
# (ingress) follow the ingress VIP. Neither is guest_nodes[0]-specific anymore
# — see the file header comment for why that was a circular dependency.
#
# Not idempotent across a VIP change (2026-12-10 bug, found live): firewalld's
# forward-port list is additive — `--add-forward-port` never replaces an
# existing entry for the same port, it just adds another one alongside it. If
# API_VIP/INGRESS_VIP ever differ from a previous run on the same host (e.g. a
# retried apply that picked a different address, or this script's pre-VIP-fix
# history of forwarding straight to guest_nodes[0]), BOTH the old and new
# target survive as separate rules for the same public port — confirmed live
# via `firewall-cmd --permanent --list-forward-ports` showing duplicate
# `port=443` entries pointing at two different addresses, which produced
# asymmetric/ambiguous NAT and made external access to the current (correct)
# target hang rather than connect. Reconcile instead of blindly adding: drop
# any existing forward-port for this exact port whose target isn't the
# current VIP, so a VIP change (or a rebuild onto a fresh API_VIP/INGRESS_VIP)
# never leaves a stale duplicate behind.
reconcile_forward_port() {
  local port="$1" vip="$2"
  local existing
  existing="$(sudo firewall-cmd --permanent --list-forward-ports | grep "^port=${port}:" || true)"
  while IFS= read -r rule; do
    [ -z "${rule}" ] && continue
    if [ "${rule}" != "port=${port}:proto=tcp:toport=${port}:toaddr=${vip}" ]; then
      echo "  removing stale forward-port: ${rule}"
      sudo firewall-cmd --permanent --remove-forward-port="${rule}"
    fi
  done <<<"${existing}"
  sudo firewall-cmd --permanent --add-forward-port="port=${port}:proto=tcp:toport=${port}:toaddr=${vip}"
}
for port in 6443 22623; do
  reconcile_forward_port "${port}" "${API_VIP}"
done
for port in 443 80; do
  reconcile_forward_port "${port}" "${INGRESS_VIP}"
done

# Also required, separately from the forward-port rules themselves: masquerade the
# return path. Forward-port alone DNATs inbound traffic to the guest, but without
# masquerade the guest's reply carries ITS OWN private IP as source — which the
# external client never recognizes as a reply to its own connection, since it
# expects a reply from the public IP it actually connected to. Confirmed via
# `firewall-cmd --zone=public --query-masquerade` returning "no" and external
# access failing until enabled — Red Hat's own docs note this is required whenever
# forward-port targets a DIFFERENT host, not the firewall's own host.
sudo firewall-cmd --permanent --zone=public --add-masquerade

sudo firewall-cmd --permanent --zone=trusted --add-source="${BRIDGE_NET}"
sudo firewall-cmd --reload

# firewalld's forward-port + masquerade above only cover DNAT/SNAT — they do NOT
# by themselves open libvirt's own forward-chain firewall for the NAT network.
# libvirt's default NAT-mode network (`forward mode="nat"` above) deliberately
# rejects any NEW unsolicited inbound connection into the guest subnet as its
# own security default: its auto-generated `LIBVIRT_FWI` chain only accepts
# `ctstate RELATED,ESTABLISHED` traffic, then REJECTs everything else — found
# live 2026-12-10 via `iptables -L LIBVIRT_FWI -n -v`, after confirming the Azure
# NSG and firewalld's own zone/forward-port config were both already correct.
# This means external access to 6443/22623/443/80 was structurally never
# possible on this host until these explicit ACCEPT rules exist, inserted
# ahead of libvirt's own reject rule.
#
# Idempotent by POSITION, not just presence — REAL OUTAGE HIT 2026-12-10, same
# day, see SESSION_LOG.md. The original version of this function only checked
# whether the rule existed anywhere in the chain (`iptables -C`) before
# deciding whether to `-I`nsert it. libvirt rewrites this chain's own rules
# (its ESTABLISHED/RELATED ACCEPT + catch-all REJECT) around whatever else is
# in it on a net-start/net-define/net-reload — including one triggered by an
# ordinary `systemctl restart firewalld` — and does NOT remove a rule it
# didn't add itself, but it CAN and DID end up re-inserting its own rules
# *above* this one, stranding this ACCEPT rule after the catch-all REJECT
# where it's dead code: present, matched by `-C`, but never actually reached.
# Every external connection to the API/ingress VIPs was silently rejected
# until the rule was manually deleted and reinserted at the top. A plain
# `-C`-then-`-I` re-run of this script after that kind of reorder would NOT
# have caught or fixed it, since `-C` only checks existence. Fixed here by
# always deleting (ignoring failure if not present) then reinserting at
# position 1 — this makes the function idempotent by position, guaranteeing
# the rule sits ahead of any default REJECT regardless of what libvirt has
# already done to the rest of the chain.
add_libvirt_inbound_accept() {
  local vip="$1" ports_csv="$2"
  sudo iptables -D LIBVIRT_FWI -o "${BRIDGE_NAME}" -d "${vip}/32" -p tcp -m multiport --dports "${ports_csv}" -j ACCEPT 2>/dev/null || true
  sudo iptables -I LIBVIRT_FWI 1 -o "${BRIDGE_NAME}" -d "${vip}/32" -p tcp -m multiport --dports "${ports_csv}" -j ACCEPT
}

# Inserting once is still not enough: libvirt reacts to the `firewall-cmd --reload`
# above ASYNCHRONOUSLY (it hears firewalld's reload over D-Bus and re-adds its own
# LIBVIRT_FWI rules at the top a moment later). Real bug hit 2026-12-10 on a re-run of
# Apply 1: this function ran right after the reload, then libvirt's re-add landed its
# catch-all REJECT above both ACCEPT rules, and the API/ingress went unreachable from
# outside (`iptables -L LIBVIRT_FWI -n -v` showed the REJECT counting every packet).
# So check the order after inserting, re-insert whenever the REJECT is ahead, and only
# move on once the order has held for 10 consecutive seconds (60s max).
_fwi_accepts_ahead() {
  sudo iptables -S LIBVIRT_FWI 2>/dev/null | awk -v br="${BRIDGE_NAME}" -v a="${API_VIP}/32" -v i="${INGRESS_VIP}/32" '
    index($0, "-o " br " -j REJECT") && !rej { rej = NR }
    index($0, "-d " a " ") && index($0, "-j ACCEPT") { pa = NR }
    index($0, "-d " i " ") && index($0, "-j ACCEPT") { pi = NR }
    END { exit !(pa && pi && (!rej || (pa < rej && pi < rej))) }'
}
_stable=0
for _ in $(seq 1 30); do
  if _fwi_accepts_ahead; then
    _stable=$((_stable + 1))
    [ "${_stable}" -ge 5 ] && break
  else
    _stable=0
    add_libvirt_inbound_accept "${API_VIP}" "6443,22623"
    add_libvirt_inbound_accept "${INGRESS_VIP}" "443,80"
  fi
  sleep 2
done
if ! _fwi_accepts_ahead; then
  echo "01-setup-kvm: LIBVIRT_FWI ACCEPT rules for the VIPs are not ahead of libvirt's REJECT — external API/ingress access will fail" >&2
  sudo iptables -L LIBVIRT_FWI -n -v --line-numbers >&2
  exit 1
fi

echo "01-setup-kvm: OK (bridge=${BRIDGE_NAME}, guest_nodes=${GUEST_NODES}, api_vip=${API_VIP}, ingress_vip=${INGRESS_VIP})"
