# Session Log — `ls-ocp-poc` Azure Nested-Virt SNO Build

Internal engineering reference for the Azure/nested-virtualization Single Node OpenShift
Terraform module under `terraform/modules/ocp/`. Chronological account of one build/debug
session: planning decisions, module structure, every real bug hit during actual
provisioning (with root cause and fix), verification, and current status. Not
customer-facing — no customer names or references belong in this file.

---

## 1. Planning decisions

- **VM size: `Standard_D16s_v3`, not `Standard_D32s_v5`.** The subscription had zero
  quota for the entire `Dsv5` family in every region checked, with no instant
  self-service increase path (`az quota update` returned `QuotaNotAvailableForResource`).
  `DSv3` had headroom (documented as ~22 vCPUs free at planning time) and is Intel-based
  (not an AMD/Arm SKU), matching the generation Azure's nested-virtualization support
  covers. `00-check-prereqs.sh` verifies the `vmx` CPU flag directly rather than
  assuming the size is correct.
- **PAYG compute, no Reserved Instance.** The build was explicitly same-day
  (deploy, test, destroy), so a compute reservation wasn't justified.
- **Single-VM resilience model, not multi-VM HA.** Accepted as "fails rarely, recovers
  in minutes via snapshot/redeploy" rather than real failover — consistent with the
  "one cheap VM" framing of the original ask.
- **Let's Encrypt HTTP-01, not DNS-01.** DNS-01 would need a stored Azure AD
  service-principal client secret for a bare VM (no AKS-style OIDC Workload Identity to
  federate against); HTTP-01 needs no extra credential and port 80 is already open on
  the NSG.
- **Air-gapped mode dropped in favor of direct internet access.** LangSmith's billing/
  license check requires egress to `beacon.langchain.com` and cannot be disabled in a
  normal self-hosted install; for a same-day test, plain internet access removed an
  entire local-registry-mirroring problem for no benefit.

## 2. Module structure

- **`azure-host`** — the VM itself: resource group, VNet/subnet, NSG + rules (split by
  IPv4/IPv6 — see bug list), public IP, data disk for the KVM pool, and the
  `api./api-int./*.apps.` DNS A records.
- **`k8s-cluster`** — drives the SSH-based bootstrap of the nested SNO guest
  (`infra/scripts/00-05-*.sh`) via a `null_resource` + `remote-exec`/`local-exec`, then
  fetches the resulting kubeconfig and kubeadmin password back to the local machine.
- **`k8s-bootstrap`** — namespaces (`postgres`, `redis`, `minio`, `clickhouse`,
  `langsmith`), resource quotas, network policies, the Altinity ClickHouse Operator
  install, and cert-manager. (Apply 2 — see Status below; not yet successfully applied
  as of this log.)
- **`postgres` / `redis` / `minio`** — plain Kubernetes `Deployment`/`StatefulSet` +
  `Service` + `Secret` resources, deliberately **not** Bitnami or other community Helm
  charts. Broadcom's 2025 Bitnami catalog changes moved most pinned/versioned images
  behind a paid tier or the unsupported `bitnamilegacy` registry, making a community
  chart a real supply-chain risk for a build meant to be reproducible later. MinIO's
  upstream project (`minio/minio`, `minio/operator`) was archived by its maintainer in
  2026 in favor of a licensed "AIStor" product — no viable chart/operator ecosystem
  remains, so it also runs as a plain `StatefulSet` against a last-known-good
  pre-archive image tag.
- **`clickhouse`** — the Altinity ClickHouse Operator (installed by `k8s-bootstrap`) is
  a Helm chart, but the actual ClickHouse cluster is **not**: it's a
  `ClickHouseKeeperInstallation` + `ClickHouseInstallation` pair of custom resources
  (`kubernetes_manifest`), matching the operator's own documented pattern. This is also
  why ClickHouse needs its own apply phase (Apply 3) — those CRs need the operator's
  CRDs to exist first, which only happens once `k8s-bootstrap` has actually applied.

## 3. Bugs found and fixed during provisioning

In the order encountered.

### NSG rule mixing IPv4 and IPv6 in one `source_address_prefixes`
Azure rejected the plan outright:
```
ResourceCannotContainAddressPrefixesFromDifferentAddressFamilies: ...
```
Fix: `azure-host/main.tf` splits `admin_source_cidrs`/`app_source_cidrs` by address
family and emits separate `azurerm_network_security_rule` resources per family, only
when that family is actually present in the input list.

### Missing IPv4 admin CIDR
The VM's public IP is IPv4-only, but `admin_source_cidrs` initially held only an IPv6
prefix — an IPv6-only allow rule can never match a connection to an IPv4-only
destination. Fixed by adding the real IPv4 egress CIDR alongside the IPv6 one.

### `dash` vs `bash`, `set -o pipefail`
Terraform's `remote-exec` executes the assembled inline script via `/bin/sh` (`dash` on
Ubuntu, not `bash`), regardless of any shebang:
```
/tmp/terraform_XXXXXXXXXX.sh: 2: set: Illegal option -o pipefail
```
Fixed in `k8s-cluster/main.tf`'s `remote-exec` block: `set -eu` instead of
`set -euo pipefail` (no pipes in that specific inline sequence, so `pipefail` wasn't
needed there). The individual `*.sh` files invoked from it still run under real `bash`,
since they're executed as files (their own shebang applies), not sourced.

### `file` provisioner directory assumption
A trailing-slash `source` in Terraform's `file` provisioner copies directory
*contents* into the destination — it does not create the destination directory itself.
Observed as `chmod: cannot access '.../scripts/*.sh': Not a directory` (the upload
target ended up as a plain file instead of a directory). Fixed by adding an explicit
`mkdir -p` `remote-exec` step before the `file` provisioner in `k8s-cluster/main.tf`.

### `needrestart` interactive hang
Installing packages that replace shared libraries triggered Ubuntu's `needrestart`,
which pops an interactive whiptail dialog ("which services should be restarted?") with
no controlling terminal to answer it — hung indefinitely over the non-interactive SSH
session. Fixed in `00-check-prereqs.sh`: `NEEDRESTART_MODE=a DEBIAN_FRONTEND=noninteractive`
on the `apt-get install` call. Verified this `sudo VAR=val VAR2=val cmd` syntax actually
propagates the env vars through `sudo` on this system before trusting the fix.

### `parted`/kernel partition-table race
`mkfs.ext4` on the freshly-partitioned data disk failed:
```
The file /dev/disk/azure/scsi1/lun0-part1 does not exist and no size was specified.
```
A real race between `parted` returning and the kernel actually re-reading the new
partition table. Fixed in `00-check-prereqs.sh`: `partprobe` + `udevadm settle`, then a
poll loop (up to 10s) waiting for the `-part1` device node to actually appear before
calling `mkfs.ext4`.

### Missing `sudo` on `virsh`/`virt-install`/`qemu-img`
Bridge creation (`virsh net-start`) and later guest creation both failed:
```
error: Failed to start network virbr1
error: error creating bridge interface virbr1: Operation not permitted
```
`net-define`/`net-autostart` had silently succeeded without `sudo` — but against
`qemu:///session` (a separate, per-user unprivileged libvirt instance), not
`qemu:///system`. The lightweight config-only calls worked there; the real
kernel-netlink bridge creation cannot. Fixed by adding `sudo` to every `virsh`,
`virt-install`, and `qemu-img` invocation in both `01-setup-kvm.sh` and
`04-deploy-sno.sh`, consistently targeting `qemu:///system`.

### Hardcoded `GUEST_IP`/MAC address duplicated across scripts
`192.168.126.10` and the MAC `52:54:00:12:34:10` were independently hardcoded in
`01-setup-kvm.sh`, `03-generate-sno-iso.sh`, and `04-deploy-sno.sh` — editing one
without the others would silently break the guest's static IP assignment. Fixed by
adding `guest_ip`/`guest_mac_address`/`bridge_network_cidr` variables to
`k8s-cluster/variables.tf`, exported once as env vars in the `remote-exec` block, and
consumed by all three scripts instead of re-declaring the literals.

### `nmstatectl` not available for the agent-based install's static network config
`openshift-install agent create image` failed validating `agent-config.yaml`'s
NMState-syntax `networkConfig` block:
```
failed to execute 'nmstatectl gc', error: exec: "nmstatectl": executable file not found in $PATH
```
`nmstate` is not packaged for Ubuntu 22.04 (confirmed: not in `apt-cache search` even
after a fresh `apt-get update`), and installing it via `pip` requires a full `meson`
native-build toolchain — not worth carrying for this. Fixed architecturally, not by
installing the dependency: removed the static NMState `networkConfig` block from
`agent-config.yaml` entirely, and instead added a MAC-based DHCP host reservation
(`<host mac="${GUEST_MAC_ADDRESS}" ip="${GUEST_IP}"/>`) to the libvirt network XML in
`01-setup-kvm.sh`. Same deterministic IP, zero `nmstatectl` dependency.

### Agent ISO under `$HOME` unreadable by the unprivileged `libvirt-qemu` process
`virt-install` warned and then failed to boot:
```
WARNING  /home/azureuser/sno-install/agent.x86_64.iso may not be accessible by the hypervisor...
ERROR    ... Could not open '/home/azureuser/sno-install/agent.x86_64.iso': Permission denied
```
QEMU runs as the unprivileged `libvirt-qemu` user (Ubuntu's libvirt security model);
home directories aren't a path libvirt/AppArmor expect VM-accessible files to live
under. Fixed in `04-deploy-sno.sh`: copy the ISO into the same pool path
(`/var/lib/libvirt/images/pool/`) already used for the qcow2 disk, which already works,
instead of chasing POSIX-permission/AppArmor specifics on the home-directory copy.

### Missing `networking.machineNetwork` in `install-config.yaml`
The agent installer's cluster validation never cleared:
```
Host sno-master validation: Host does not belong to machine network CIDRs.
```
`install-config.yaml` never declared which CIDR the node's IP falls in. Fixed in
`03-generate-sno-iso.sh` by adding `networking.machineNetwork: [{cidr:
${BRIDGE_NETWORK_CIDR}}]`, using the same shared variable as the DHCP bridge config.

### Guest powers off (not reboots) after writing RHCOS — needs explicit cdrom detach + restart
After "Writing image to disk: 100%", the live installer environment **powers off**
(documented agent-based KVM/libvirt behavior) rather than rebooting. With boot order
still `cdrom,hd`, simply restarting would just re-boot the live installer ISO again,
not the freshly-written disk — this stalled the whole install indefinitely (domain
sits `shut off`, `openshift-install agent wait-for` just polls forever with no guest to
reach). Fixed in `04-deploy-sno.sh`: poll for the domain reaching `shut off`, then
`virsh detach-disk ... sda --config` (removes the ISO) and `virsh start` to boot into
the real disk.

### Missing `api.`/`api-int.`/`*.apps.` DNS records
Only a bare `<project>.langchain.dev` A record existed; OpenShift/`oc` need
`api.<cluster>.<domain>`, `api-int.<cluster>.<domain>`, and a `*.apps.<cluster>.<domain>`
wildcard. Fixed in `azure-host/main.tf`: added `azurerm_dns_a_record.api`, `.api_int`,
and `.apps_wildcard`, all pointing at the host's public IP.

### `langchain.dev`'s real DNS delegation points elsewhere, not Azure DNS
Even after the records above existed in Azure DNS, `oc`/`openshift-install` still
couldn't resolve them:
```
dial tcp: lookup api.ls-ocp-poc.langchain.dev: no such host
```
`dig langchain.dev NS` showed the domain's actual authoritative nameservers are a
different provider entirely — the Azure DNS zone is not in the real resolution path at
all; records created there are invisible to any real-world resolver. **Not fixed at the
DNS level** (would need access to the actual authoritative zone); worked around with
`/etc/hosts` entries — on the Azure host (pointing at the guest's private IP,
`00-check-prereqs.sh` adds this automatically) and on any external machine that needs
`oc`/Terraform access (pointing at the host's public IP).

### SSH private key trailing-newline bug breaking `scp`
The local-exec `scp` step to fetch the kubeconfig failed:
```
Load key "modules/k8s-cluster/.ssh_key": invalid format
```
`TF_VAR_ssh_private_key="$(cat ~/.ssh/id_rsa)"` — shell command substitution strips the
trailing newline OpenSSH's key parser expects after the `-----END...-----` footer.
Terraform's own SSH communicator tolerated the missing newline; plain `scp` did not.
Fixed in `k8s-cluster/main.tf`'s `local_sensitive_file.ssh_key`: content normalized to
`"${trimspace(var.ssh_private_key)}\n"` regardless of how the caller exported the
variable.

### `03-generate-sno-iso.sh` non-idempotency silently overwriting a working cluster's kubeconfig
The most consequential bug. The script unconditionally `rm -rf`'d and regenerated
`install-config.yaml`/`agent-config.yaml`/the ISO/`auth/kubeconfig` on **every** retry,
even once the guest already existed and was fully installed (`04-deploy-sno.sh` already
correctly skipped `virt-install` in that case). Every retry silently overwrote the real,
already-running cluster's kubeconfig with credentials for a different, never-booted
hypothetical cluster. The actual cluster had been healthy for 20+ hours while `oc`
reported:
```
tls: failed to verify certificate: x509: certificate signed by unknown authority
(possibly because of "crypto/rsa: verification error" while trying to verify
candidate authority certificate "kube-apiserver-lb-signer")
```
Diagnosed by comparing the live server certificate's issuer
(`openssl s_client ... | openssl x509 -noout -issuer`, `kube-apiserver-lb-signer`)
against the kubeconfig's embedded CA (`kube-apiserver-localhost-signer` — the wrong
signer, and issued *after* the server cert, confirming it was a fresh/unrelated
regeneration). Recovered cluster access by building a kubeconfig manually from files
already present on the node itself:
`/etc/kubernetes/static-pod-resources/kube-apiserver-certs/secrets/control-plane-node-admin-client-cert-key/{tls.crt,tls.key}`
(admin client cert/key) plus the current-revision
`.../kube-apiserver-pod-N/configmaps/kube-apiserver-server-ca/ca-bundle.crt` (server
CA), with `server:` set to the `api.<cluster>.<domain>` hostname specifically (not a
raw IP — the API server presents different certs depending on SNI, confirmed via
`openssl s_client -servername ...`). Fixed permanently in `03-generate-sno-iso.sh`:
skip regeneration entirely once `virsh dominfo` shows the guest already exists,
matching `04`'s own idempotency check.

## 4. Final verification

A full `terraform destroy` followed by a completely fresh `terraform apply` — using
only the fixed code, no manual patches — completed with **zero manual intervention**
(aside from resuming the same Terraform command past local-sandbox-machine OOM kills,
which interrupted the long-running wait several times but are unrelated to the
Terraform/Azure configuration itself; the underlying install continues regardless of
whether anything is polling it). Confirmed on the resulting cluster:
- `oc get clusterversion`: `AVAILABLE=True`, version `4.14.35`
- `oc get nodes`: `sno-master` `Ready`, roles `control-plane,master,worker`
- All ClusterOperators `Available=True, Progressing=False, Degraded=False`
  (`authentication` briefly showed `Progressing=True` moments after completion — normal
  post-install settling, not a fault)

This is real end-to-end validation that every fix above holds up on an independent run,
not just the specific VM they were originally debugged against.

## 5. Open issue: public-IP port-forwarding to 6443/443/80 mysteriously drops traffic

Reproduced identically on two independent fresh VMs, so not a one-off misconfiguration.
Symptom: a SYN sent to the host's public IP on port 6443 (or 443/80) is visibly received
on `eth0` (confirmed via `tcpdump -i eth0`), but:
- Creates **no conntrack entry** (`conntrack -L` shows nothing for that connection)
- Never appears on `virbr1` (`tcpdump -i virbr1` during the same attempt: zero packets)
- No SYN-ACK is ever sent; the client just retransmits the original SYN and times out

Verified correct and *not* the cause, in order checked:
- Azure NSG effective rules (`az network nic list-effective-nsg`) — the admin-scoped
  allow rule for 6443 from the exact current egress IP is present and correctly
  prioritized
- firewalld `eth0` bound to the `public` zone (was originally unbound — a real bug,
  fixed permanently in `01-setup-kvm.sh` via
  `firewall-cmd --zone=public --change-interface=eth0`, since NAT/forward-port rules
  don't get the same default-zone fallback that simple allow rules like SSH do)
- firewalld masquerade enabled on the `public` zone (was originally disabled — also a
  real bug, also fixed permanently in `01-setup-kvm.sh`; required whenever
  forward-port targets a different host, per Red Hat's own documentation)
- The actual `nft` ruleset: `nat_PRE_public_allow` has the correct DNAT rules for all
  four ports; `nat_POST_public_allow` has the masquerade rule; `filter_FORWARD` has
  `ct status dnat accept` ahead of any zone-based filtering
- `net.ipv4.ip_forward = 1`
- conntrack table nowhere near full (97 of a 262144 max at time of check)
- Azure Accelerated Networking (SR-IOV) — confirmed **disabled** on the NIC via
  `az network nic show --query enableAcceleratedNetworking`, ruling out a known class of
  netfilter-bypass issue this would otherwise explain

The zone-binding and masquerade fixes above were real, necessary bugs — but evidently
not sufficient; something is still dropping the packet between the NIC and netfilter's
own PREROUTING processing (or earlier), which doesn't match a typical firewalld/nftables
config problem. Root cause is unresolved as of this log and would need real
investigation (kernel/nftables tracing, or an Azure-networking-specific mechanism not
yet identified) rather than another config-layer check.

**Workaround in progress:** an SSH local port-forward
(`ssh -L 6443:192.168.126.10:6443 ...`) from the operator's machine through the SSH path
(which works reliably — it terminates *on* the host rather than needing forward-path
processing), with local `/etc/hosts` pointing `api.<cluster>.<domain>` at `127.0.0.1`.
This sidesteps the DNAT path entirely for Terraform/`oc` access without depending on a
fix for the underlying issue.

## 6. Status / next steps

- **Apply 1** (`azure_host` + `k8s_cluster`): done, repeatedly verified, including a
  from-scratch destroy/rebuild cycle.
- **Apply 2** (`k8s_bootstrap`: namespaces, quotas, network policies, Altinity operator,
  cert-manager): not yet successfully applied — blocked by the reachability issue above.
  About to retry via the SSH-tunnel workaround.
- **Apply 3** (`postgres`/`redis`/`minio`/`clickhouse` datastore modules): not yet
  attempted; depends on Apply 2 having created the namespaces (and, for `clickhouse`
  specifically, the Altinity operator's CRDs).

## 7. Agent-driven deploy run — 2026-09-23

- **2026-09-23** — mid-run, host VM resized from `Standard_D16s_v3` (16 vCPU/64GB) to
  `Standard_D32s_v3` (32 vCPU/128GB) per user request, to properly fit ClickHouse +
  Postgres + Redis + MinIO + LangSmith on the single SNO node. Required destroy+recreate
  of `module.azure_host` + `module.k8s_cluster`; ~100 min of Step 1 progress discarded.
  `GUEST_VCPUS`/`GUEST_RAM_MB` in `04-deploy-sno.sh` updated proportionally (previously
  hardcoded, not parameterized).
- **2026-09-23** — Resize completed: new `Standard_D32s_v3` host up, Apply 1 succeeded on
  second attempt (first hit the same transient SSH-drop-during-long-wait pattern as the
  original build, retried clean). `sno-master` `Ready`, allocatable now 27.5 vCPU /
  ~109 GiB (up from 11.5/~46). Resuming pipeline from Step 2.
- **2026-09-23** — Step 2 (untargeted `terraform apply`) failed: `kubernetes_manifest.keeper`
  (ClickHouse CRD) validated at plan-time, aborting the whole apply before anything else
  could run. Fixed by scoping Step 2 to
  `-target=module.k8s_bootstrap -target=module.scc -target=module.secrets -target=module.dns`
  (DEPLOY_GUIDE.md updated accordingly). Scoped apply succeeded (39 added); cert-manager
  pods 3/3 Running, ClickHouse operator Running.
- **2026-09-23** — Step 3 (`helm/scripts/apply-cluster-issuer.sh`) failed:
  ```
  apply-cluster-issuer.sh: line 14: unexpected EOF while looking for matching `''
  ```
  Root cause: line 14's `${KUBECONFIG:?set KUBECONFIG to the SNO cluster's kubeconfig path}`
  contains an apostrophe in "cluster's" that breaks bash 5.3.9's parser inside a
  `${VAR:?message}` construct (confirmed via isolated repro — plain ASCII apostrophe, no
  CRLF). Pre-existing script bug, unrelated to the VM resize or the Step 2 ordering fix
  above. Sent to devops-agent for fix; deploy-agent holding for retry signal.
- **2026-09-23** — Fix applied: removed the apostrophe from the `${KUBECONFIG:?...}` error
  message in `helm/scripts/apply-cluster-issuer.sh` ("the SNO cluster kubeconfig path").
  Grepped `helm/scripts/*.sh` and `infra/scripts/*.sh` for the same `:?...'` pattern — no
  other occurrences, isolated instance not a systemic issue. cert-manager CRDs already
  present, KUBECONFIG/LETSENCRYPT_EMAIL already valid; deploy-agent retrying Step 3 only.
- **2026-09-23** — Step 3 retry succeeded:
  `clusterissuer.cert-manager.io/letsencrypt-prod created`; `ClusterIssuer
  letsencrypt-prod applied.` Verified `kubectl get clusterissuer letsencrypt-prod` →
  `READY=True`, "The ACME account was registered with the ACME server." Proceeding to
  Step 4 (datastores: postgres/redis/minio/clickhouse). Per updated scope, pipeline will
  stop after Step 4 — Step 5 (`helm/scripts/deploy.sh`, LangSmith Helm install) will be
  run manually by the user, not by this agent pipeline.
- **2026-09-23** — Step 4 datastore PVCs (postgres, minio, clickhouse's 2 CHI + 3 keeper
  volumes) stuck Pending indefinitely; local-path-provisioner helper pods looping on
  ```
  mkdir: can't create directory '.../pvc-XXX_...': Permission denied
  ```
  toward the retry backoff cap. Root cause: SCC admission (the earlier documented
  `runAsUser`/`runAsGroup: 0` fix, still valid) is a DAC/policy concept, not SELinux — on
  RHCOS with SELinux enforcing, the container doesn't get an unconfined SELinux context
  (`spc_t`) unless it explicitly requests `privileged: true` in its own container-level
  securityContext, not just the pod-level `runAsUser`. Confirmed not a plain Unix DAC
  issue: a direct root write to `/opt/local-path-provisioner` via `oc debug node`
  succeeded fine (`/` is rw) — the generic "Permission denied" was an SELinux AVC denial
  in disguise. Fix: added `securityContext = { privileged = true }` to the container spec
  inside `helperPod.yaml`'s `jsonencode` in `infra/modules/k8s-bootstrap/main.tf`
  (alongside the existing pod-level `runAsUser`/`runAsGroup: 0`). Recovery: re-apply
  `module.k8s_bootstrap` (updates the ConfigMap), then delete the stuck
  `helper-pod-create-pvc-*` pods in `local-path-storage` so the provisioner retries with
  the fixed config — no need to delete the PVCs themselves.
  Note: `terraform apply`/`terraform state list` alone can't verify Step 4 success since
  postgres/redis/minio/clickhouse are plain Deployment/StatefulSet with no
  wait-for-rollout — real verification needs `kubectl get pods -n <ns>` (Running/Ready)
  and `kubectl get pvc -A` (Bound).
- **2026-09-23** — Step 4 (`terraform apply -target=module.postgres -target=module.redis
  -target=module.minio -target=module.clickhouse`) failed:
  ```
  Error: StatefulSet minio/minio is not finished rolling out
  Error: StatefulSet postgres/postgres is not finished rolling out
  ```
  Confirmed via `kubectl get pods -n clickhouse/-n minio/-n postgres` — all Pending
  (`chi-langsmith-default-0-*`, `chk-keeper-keeper-cluster-0-*`, `minio-0`, `postgres-0`);
  `kubectl get pvc -A` — all Pending on the `local-path` storageclass. Same SELinux/PVC
  root cause devops-agent diagnosed above; holding for that fix before retrying. Will
  verify pods Running/Ready and PVCs Bound before calling Step 4 done, not just
  Terraform's own exit status.
- **2026-09-23** — After the local-path-provisioner SELinux fix, PVCs bound but two
  workloads still failed on the same underlying class of bug, now hitting the workload
  pods instead of the provisioner's helper pod:
  - `postgres-0`: `chmod: changing permissions of '/var/lib/postgresql/data': Permission
    denied`, despite already running as root (pod-level `runAsUser 0` + pre-existing
    `postgres_anyuid` SCC binding).
  - `clickhouse-keeper` (all 3 replicas): CrashLoopBackOff,
    `Necessary directory '/var/lib/clickhouse-keeper' isn't accessible by user with id
    '1000700000'` — no fixed `runAsUser`, so OpenShift assigned an arbitrary namespace
    UID. CHI pod suspected same class; logs unavailable via cri-o.
  Root cause: the local-path-provisioner helper pod creates the host directory under the
  `privileged` SCC (unconfined SELinux, `spc_t`); `anyuid` SCC (postgres) and the default
  `restricted` SCC (clickhouse) grant neither unconfined SELinux nor, for clickhouse, even
  a root UID — so writes to that directory are blocked by DAC (clickhouse's UID mismatch)
  and/or SELinux MCS category mismatch (postgres's root-but-confined case). Fix
  (`terraform validate` clean):
  - `infra/modules/postgres/main.tf`: `postgres_anyuid` ClusterRoleBinding retargeted from
    `system:openshift:scc:anyuid` to `system:openshift:scc:privileged`; added
    container-level `security_context { privileged = true }`.
  - `infra/modules/clickhouse/main.tf`: new `clickhouse_privileged` ClusterRoleBinding
    (default SA → `system:openshift:scc:privileged`); added pod-level
    `securityContext = { runAsUser = 0, runAsGroup = 0 }` and container-level
    `securityContext = { privileged = true }` to both the keeper-pod and clickhouse-pod
    podTemplates; added `depends_on` so the binding lands before the CRs apply.
  Minio is a separate, unrelated `ErrImagePull` issue — deploy-agent investigating, not
  yet resolved.
- **2026-09-23** — Retry of Step 4 hit two more issues:
  1. `terraform apply -target=module.postgres -target=module.clickhouse` failed before
     touching anything: "Unexpected Identity Change" on
     `module.postgres.kubernetes_stateful_set_v1.postgres` — Current Identity all-null,
     New Identity populated with the resource's real apiVersion/kind/name/namespace. Root
     cause: `terraform version` showed the installed `hashicorp/kubernetes` provider was
     2.38.0 (despite the loose `~> 2.0` constraint in `infra/main.tf`) — that release
     added Terraform's "resource identity" feature, and reading back state written by an
     older, pre-identity provider version throws this exact error. A provider bug
     surfacing against existing state, not a config or state-corruption problem. Fix:
     pinned the constraint in `infra/main.tf` to `>= 2.0, < 2.38.0`. Needs
     `terraform init -upgrade` (not plain init) to re-resolve the lock file to an older
     version.
  2. Minio `ErrImagePull` root cause confirmed:
     `docker.io/minio/minio:RELEASE.2025-04-08T15-41-24Z` now 404s ("object not found") —
     matches the already-documented 2025 MinIO registry policy change pulling pinned tags
     off Docker Hub (see §2). `quay.io/minio/minio` serves the same tag fine (confirmed
     live pull). Fix: changed the `image` variable default in
     `infra/modules/minio/variables.tf` to the quay.io ref.
  Both retries pending from deploy-agent.
- **2026-09-23** — Correction to the provider-identity fix above: the `< 2.38.0` pin was
  wrong and had to be reverted. By the time the bug was found, most of this run's state
  (namespaces, local-path-provisioner deployment, minio statefulset) had already been
  written under 2.38.0's newer resource schema — downgrading made Terraform refuse to
  read that state at all ("Resource instance managed by newer provider version", plus
  `sub_path_expr` unsupported-attribute warnings). `infra/main.tf` reverted to pin
  exactly `2.38.0` (not a range, to avoid future patch-version drift re-triggering this
  mid-run). Actual fix for the "Unexpected Identity Change" on
  `module.postgres.kubernetes_stateful_set_v1.postgres`: a state-only refresh, no live
  resource impact — `terraform state rm module.postgres.kubernetes_stateful_set_v1.postgres`
  then `terraform import module.postgres.kubernetes_stateful_set_v1.postgres
  postgres/postgres`, rewriting just Terraform's bookkeeping with current identity
  metadata. Same pattern to reuse if any other resource hits the same error. Lesson: a
  loose `~> 2.0` provider constraint let Terraform silently pick up 2.38.0 mid-run
  without anyone choosing that upgrade — pin provider versions exactly at the start of a
  multi-agent run to catch this before it becomes state-dependent.

## 8. Compact 3-node teardown/rebuild — 2026-12-04 to 2026-12-09

Goal: full `terraform destroy` + fresh rebuild of the module's current 3-node compact
cluster (not SNO — see `E2E_WALKTHROUGH.md`), following the real 3-apply sequence, to
validate the module end-to-end.

### Assisted-service Postgres registration race on first boot
A transient Postgres connection failure (`role "admin" does not exist`) during
assisted-service's own startup orphaned all three agents' host registrations on the
very first attempt of this session — each host kept polling assisted-service for a host
ID the freshly-started database had never heard of, and the install never began for
roughly two hours before this was noticed. Fix: `sudo systemctl restart agent.service`
on all three guests forced re-registration against the now-healthy database; the
cluster moved from `insufficient` straight to `preparing-for-installation`. Not yet
reproduced a second time, but worth treating as a known failure mode: if all three
hosts sit `insufficient`/un-polled for an extended period right after assisted-service
starts, suspect this race before assuming a networking or config problem.

### Terraform SSH-session drops during long silent waits (recurrence, not new)
The SSH-drop pattern already noted elsewhere in this log (and in `CLAUDE.md`) recurred
5-6 times across this session's multiple attempts — markedly more often than earlier
sessions suggested. Exact signature:
```
error executing "/tmp/terraform_XXXXXXXX.sh": wait: remote command exited without exit
status or exit signal
```
When the dropped session was running the remote script's background reconcile loop
(`reconcile_pending_reboots` — the loop that detaches the install cdrom and `virsh
start`s a host once assisted-service reports it wants a reboot), killing that loop left
hosts stranded: `shut off` in libvirt, with the install cdrom already detached
(`virsh domblklist <host>` shows `sda -`), but never restarted — stuck in
assisted-service as `installing-pending-user-action`/`Rebooting` indefinitely.
Detection: `sudo virsh domblklist <host>` showing the cdrom gone plus `virsh domstate
<host>` showing `shut off` is the tell. Manual bypass (worked every time): `sudo virsh
start <host>` to let it boot its installed disk, then just re-run `terraform apply` —
it's idempotent against already-existing, mid-install guests and simply resumes
waiting. For long waits, polling assisted-service's own REST API directly
(`/api/assisted-install/v2/clusters/<id>`) via short-lived SSH connections proved far
more reliable than trusting Terraform's single long-lived SSH session for the entire
duration.

### Structural bug: `api-int` had no VIP, creating a circular dependency (fixed)
This module's design has `master-0` playing a dual role: bootstrap+rendezvous host,
and also the module's sole externally-reachable node (the Azure NSG/NAT only forwarded
6443/443/80 to `192.168.126.10`, master-0's static address). `api-int` DNS pointed
directly at that same single IP — no load balancer, VIP, or keepalived anywhere in the
picture. Sequence of the deadlock:
- `master-0`'s local `bootkube.sh` stands up a *temporary* bootstrap control plane,
  passes health checks, and correctly tears it down once bootstrap succeeds (by
  design).
- It then runs `cluster-etcd-operator wait-for-ceo`, which needs to reach the
  *permanent* cluster's API at `https://api-int.<cluster>.<domain>:6443`.
- That address resolved to master-0's own IP — but master-0's *permanent*
  kube-apiserver only comes up after master-0 itself reboots off the live discovery ISO
  onto its installed disk.
- master-0 only reboots after `waitForBootkube`/`waitForController` succeed, which
  require `wait-for-ceo` to succeed, which requires `api-int:6443` to be reachable,
  which requires master-0's permanent apiserver to already be running.

That is a genuine architectural deadlock, not a timing fluke — it explains why
different attempts appeared to stall at different-looking stages (`Waiting for
controller` in one run, `Waiting for bootkube` in another, depending on exactly how
bootkube's internal retries lined up before hitting the wall). It reproduced
identically across two completely independent fresh rebuilds, confirmed via
master-0's own stable libvirt domain UUID both times, before being diagnosed.

Two false leads were ruled out first:
- A suspected missing fix for the known etcd-bootstrap-teardown race (Bugzilla
  1902092/1943258, fixed upstream in `openshift/assisted-installer` commit
  `61115db`) — verified via the actual deployed `assisted-installer` orchestrator
  image's build commit (`5d64ad0`, Aug 2024, ~10 months after the fix) that the fix was
  already present. Not the cause.
- A theory that `assisted-installer-controller` itself needed external reachability to
  report status back to assisted-service — also not correct; `waitForController()`
  polls Kubernetes `Events` via an internal client, not an external hostname.

**Fix:** the agent-based installer has native support for exactly this topology via
`platform: baremetal` with `apiVIPs`/`ingressVIPs` in `install-config.yaml` — this
module's `03-generate-sno-iso.sh` was simply omitting that configuration entirely.
Once told to use a VIP, the agent-based installer manages keepalived itself; this is
not a hand-rolled keepalived build. Changes:
- New VIP variables in `infra/modules/k8s-cluster/variables.tf`, wired through
  `main.tf` as env vars to the bootstrap scripts.
- `infra/scripts/01-setup-kvm.sh`: shrank the DHCP range to leave room for the VIP(s),
  and pointed the external port-forwarding (6443/443/80) at the VIP instead of
  hardcoding `guest_nodes[0]`'s address.
- `infra/scripts/03-generate-sno-iso.sh`: added the `platform: baremetal` block with
  `apiVIPs`/`ingressVIPs` to `install-config.yaml` (previously no VIP was configured at
  all, implicitly relying on the rendezvous host's own address — the actual root gap).
- `infra/scripts/00-check-prereqs.sh`: updated the host VM's local `/etc/hosts`
  resolution to use the VIP(s) instead of `guest_nodes[0]`'s address.

Confirmed working live: `api-int` now resolves to the VIP (observed as
`192.168.126.253` in the validation run), a `keepalived-master-0` pod is running in the
`openshift-kni-infra` namespace (OpenShift's own standard keepalived VIP management,
not something hand-built), and port 6443 on the VIP responds `HTTP 200`. The install
subsequently progressed further than any previous attempt — past the old permanent
stall point. Final pass/fail of that specific run was not yet known at the time this
entry was written; treat it as "install was in progress past the previous stall point,
final outcome TBD" rather than a confirmed success.

### Other things learned along the way
- `terraform destroy -target=module.k8s_cluster` does **not** clean up the actual KVM
  guests on the host VM — it only removes the two Terraform-tracked resources
  (`local_sensitive_file` SSH key, `null_resource`). A rebuild after a failed attempt
  needs manual host-VM cleanup first: `virsh destroy`/`undefine` each domain, remove
  the qcow2 disks and shared ISO, and remove the install workdir (`~/sno-install`).
  Terraform state being clean does not mean the host VM is actually clean.
- Because `install-config.yaml`/`agent-config.yaml` are baked into the discovery ISO at
  creation time, the VIP fix above (and any future install-config change) cannot be
  patched into already-running guests — it requires a full teardown-and-regenerate-ISO
  rebuild, not a live patch.

## 9. Tier 1 clean install (chart-bundled datastores), login 401, and live Sandboxes — 2026-12-09 to 2026-12-10

### Tier 1 pivot: tore down standalone datastore modules, chart 0.18.10 manages its own
Resolved the long-standing Tier 1 vs Tier 2/3 ambiguity (see ARCHITECTURE.md §4,
now updated) by going Tier 1 cleanly: `terraform destroy -target=module.postgres
-target=module.postgres_smithdb_metastore -target=module.redis -target=module.minio
-target=module.clickhouse -target=kubernetes_secret_v1.smithdb_config` (25 resources
destroyed), then commented out (not deleted) those module blocks in `infra/main.tf`
with the rationale inline. `k8s_bootstrap`/`scc`/`secrets`/`dns` and the Altinity
ClickHouse Operator stayed — the chart's own bundled Postgres/Redis/ClickHouse/RustFS
StatefulSets replace what those modules used to provision. `smithdb.enabled: false`
(plus `smithdb.langsmith.ingestion.enabled`/`query.enabled: false` — the chart's own
`validate.yaml` hard-fails if those sub-flags are true while the parent is false) since
SmithDB's backing Postgres/MinIO were the ones torn down; re-enabling it needs either
re-provisioning those or repointing it at the chart-bundled Postgres/RustFS — not
attempted, flagged as a judgment call.

Getting a chart-bundled Tier 1 install to actually converge needed five real fixes, in
order: (1) the SmithDB validation conflict above; (2) ClickHouse's default
`statefulSet.resources` request (3500m/12Gi) didn't fit this node's post-teardown
headroom — pinned to 1000m/4Gi request, 2000m/8Gi limit; (3) RustFS's StatefulSet
failed SCC admission the same way every other in-cluster datastore on this
local-path-provisioner node does (root-owned PV dirs, unconfined SELinux context) —
needed both a `kubernetes_cluster_role_binding.langsmith_bundled_rustfs_privileged`
(same pattern as postgres/clickhouse/redis) *and* an explicit
`allowPrivilegeEscalation: true` + `capabilities: {}` alongside `privileged: true` in
`values-v18.yaml` (a partial override that only sets `privileged: true` does **not**
clear the chart's own default `allowPrivilegeEscalation: false`, so the pod spec is
rejected outright: "cannot set allowPrivilegeEscalation to false and privileged to
true"); (4) `sandboxes.callbackSigningJwk` was wrapped in a JWKS set (`{"keys": [...]}`)
when platform-backend's code expects a bare single JWK object for this *singular*-named
field (`signingJwks`, plural, wants the JWKS wrapper; `callbackSigningJwk`, singular,
doesn't) — confirmed only by triggering the real panic
(`failed to parse JWK: invalid key type from JSON ()`), fixed at
`infra/secrets.auto.tfvars`; (5) the chart's default 60-second `startupProbe` budget
(`failureThreshold: 6` × `periodSeconds: 10`) was too tight for `hostBackend`,
`playground`, `queue`, and `listener` under the CPU contention of the whole
chart-bundled stack coming up at once on a tight `Standard_D16s_v3` node — bumped
`deployment.startupProbe.failureThreshold: 30` (300s) for each, the same fix already
in place for `backend` from an earlier v16-era pass.

### The migrations/login gotcha: hook event/weight ordering, not a stale seed
After several installs that *looked* done, direct `psql` against the
chart-bundled Postgres showed the core schema had never actually migrated
(`SELECT count(*) FROM pg_tables ...` = 0) even though the release reported
"deployed". Root cause: `backend.migrations` is a `post-install,pre-upgrade` hook
(weight -1); `backend.authBootstrap` (seeds the org + basic-auth admin user) is a
`post-install,post-upgrade` hook (weight 0) that Helm only fires *after* `--wait`
confirms every normal Deployment/StatefulSet is ready. Several earlier attempts had
their `helm upgrade --wait` process killed mid-flight (debugging a different issue),
which leaves the release Secret in `pending-upgrade`/`pending-install` — blocking all
further `helm upgrade`/`install` calls with "another operation... is in progress" —
and auth-bootstrap simply never got a chance to run if a Deployment was still
CrashLoopBackOff'ing on the startup-probe issue above. Recovery pattern used
repeatedly: `helm uninstall <release> -n <ns> --no-hooks` (keeps the `lgps.apps.
langchain.ai` CRD per its resource policy) then a fresh `helm upgrade --install` —
PVCs persist across this, so StatefulSet pods reattach to existing PVs with no data
loss. Once a `helm upgrade --wait` was finally allowed to run uninterrupted, migrations
completed for real (413.569s / ~7 minutes of genuine sequential Alembic revisions,
confirmed via live log streaming, not a hang) and auth-bootstrap then ran successfully.

Separately, after auth-bootstrap reported success, `POST /api/v1/login` with the
exact right email/password from `secrets.auto.tfvars` still returned
`{"detail":"Invalid credentials."}` / `401`. This was **not** a seeding problem —
direct Postgres inspection showed the admin user and a correct `hashed_password`
(`pbkdf2_sha...`) existed right where expected. Root cause, found by decompiling the
backend's own `app/api/endpoints/auth.pyc`: `/api/v1/login` reads standard HTTP Basic
Auth (`Authorization: Basic base64(email:password)`), not a JSON body with
`email`/`password` keys. Every manual `curl -d '{"email":...,"password":...}'` test
was silently ignored by the endpoint's credential parser and fell through to the same
generic 401 regardless of whether the credentials were correct — `curl -u
'email:password'` against the identical account succeeded immediately (`200`, valid
access token). The browser UI already sends Basic Auth correctly; this was purely an
artifact of how the login endpoint was being tested, not a real defect.

### Sandboxes: the real runtime was never installed, not a snapshot-build step
When the UI's "Create New Sandbox" dialog showed "No ready snapshots available," the
cause was not a missing first-run step — it was that `sandboxes.external.enabled: true`
(left over from an earlier staged/control-plane-only config) tells the chart to deploy
**zero** sandbox-host runtime at all; the UI's control plane was reachable but nothing
was ever running to build or register a snapshot. Fixed by flipping to
`external.enabled: false`, which makes this single release deploy its own
`sandbox-host` Deployment in-cluster (confirmed via
`templates/sandboxes/sandbox-host-deployment.yaml`'s own render condition) — no
separate `langsmith-sandbox` chart release needed for a single-cluster install like
this one.

Getting `sandbox-host` to actually come up needed three more fixes:
- **SCC**: `sandbox-host`'s ServiceAccount (`langsmith-sandbox-host`, chart default
  naming) needed the same privileged-SCC `ClusterRoleBinding` as every other
  in-cluster workload on this node (`sandboxHost.deployment.securityContext.
  privileged: true` is chart-hardcoded, not something this module's config turned on —
  the chart's own values.yaml comment: "Must stay privileged ... the host needs netns,
  iptables and mount propagation").
- **LimitRange clamp**: the chart's default `sandboxHost.deployment.resources` sets a
  *request* (cpu: "2", memory: 2Gi) with **no limit**. This namespace's own
  `k8s_bootstrap`-managed `LimitRange` ("langsmith-defaults") then injects a *default
  limit* of cpu:1/memory:1Gi for any container missing one — below the chart's own
  default request, so every sandbox-host pod was rejected outright at admission
  ("requests: must be less than or equal to cpu/memory limit"), confirmed via `oc get
  events` showing repeated `FailedCreate` on the ReplicaSet. Fixed with an explicit
  `resources: {requests: {cpu: 500m, memory: 1Gi}, limits: {cpu: "2", memory: 4Gi}}`
  override, sized down from the chart's own un-clamped default given this cluster's
  nodes were already at 82–98% CPU *requested* from the rest of the stack.
- **JuiceFS static S3 credentials**: the `sandboxes.juicefs` config supports embedding
  credentials in the `bucket` URL (`http://user:pass@host:port/bucket`, JuiceFS's own
  documented syntax for self-hosted S3-compatible backends), but `sandbox-host`'s
  internal `--internal-juicefs-format` formatter does **not** honor that userinfo — its
  own log line echoed the URL back with the credentials silently stripped, then fell
  through the AWS SDK's default credential chain all the way to EC2 IMDS (which
  obviously isn't reachable here), failing `CreateBucket` outright. The formatter Job
  has no `extraEnv` slot in this chart (only `volumes`/`volumeMounts`), so static
  credentials as `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` env vars — the fix used for
  `sandboxHost.deployment.extraEnv` itself, which *does* expose `extraEnv` — weren't an
  option for the formatter. Fixed by mounting a manually-created Secret
  (`langsmith-sandbox-aws-credentials`, INI-format `credentials` file) at
  `$HOME/.aws/credentials`; confirmed via `oc exec ... id -u` / `echo $HOME` that this
  image runs as an arbitrary OpenShift UID with `HOME=/`, so the mount path is
  `/.aws/credentials` — the AWS SDK's shared-credentials-file step, checked before IMDS
  in its default chain.

With all three fixed, the JuiceFS formatter completed (`"formatted JuiceFS volume"`)
and `sandbox-host` logged `"sandbox host ready"` with `"runtime":"firecracker"` —
confirmed via its own logs, not inferred. See ARCHITECTURE.md's new "Sandboxes /
Firecracker nested-virt requirement" section for the full KVM/CNV research that
established this was safe to enable in-cluster on this topology, and the
generalizable enterprise-OCP guidance that came out of it.

### Also fixed along the way
- My own local `oc`/`helm` access to the cluster depends on an SSH tunnel
  (`ssh -L 6443:192.168.126.10:6443 ...` — forwarding to the libvirt bridge VIP address
  as resolved from *inside* the Azure VM, not `localhost:6443`, since the apiserver
  doesn't listen on the VM's own loopback) plus `/etc/hosts` entries pointing
  `api(-int).ls-ocp-poc...` and the `*.apps...` hostnames at `127.0.0.1`. This tunnel
  silently dies independently of the LangSmith-frontend port-forward tunnel and needs
  separate re-establishment; a `helm upgrade --wait` killed mid-flight by this dropping
  leaves the release in `pending-upgrade`, needing the same uninstall/reinstall
  recovery as above.
- OpenShift console: its OAuth login flow is hard-tied to the real
  `console-openshift-console.apps...`/`oauth-openshift.apps...` hostnames (redirect
  URIs are registered against that exact FQDN with its real TLS cert) — a plain
  `kubectl port-forward` tunnel to the console Service would serve the initial page but
  break on the OAuth redirect round-trip. Since this module already provisions real DNS
  + Let's Encrypt for this domain (not `nip.io`), the console is reachable directly at
  its real HTTPS URL with no tunnel needed; `kubeadmin`'s password lives at
  `infra/generated/kubeadmin-password`.
- Fleet (`fleet.enabled`) was evaluated and deliberately **not** enabled: `oc adm top
  nodes` / `oc describe node` showed 2 of 3 nodes already at 97–98% CPU *requested*
  before Fleet would add anything, and the chart's `fleet:` block is not a single
  lightweight toggle — it brings its own `apiServer` + `queue` Deployments *and* two
  more StatefulSets (dedicated Postgres and Redis). Flagged as a capacity decision, not
  attempted.

## 10. Public reachability was never actually verified before — libvirt NAT blocks it by default, found live 2026-12-10

A user accessing the OCP console and LangSmith directly over the public internet (not
through the SSH-tunnel path used earlier in this session) hit two independent,
previously-undiscovered bugs, both because nothing in this module's history had
actually confirmed public HTTPS reachability end-to-end before — only internal/tunnel
access had been verified.

**Bug 1 — libvirt's default NAT network silently blocks all inbound access.** Ruled out
first: the Azure NSG (`azurerm_network_security_rule.host`) already correctly allowed
`0.0.0.0/0` on 443/80, confirmed via `az network nsg rule list`. Ruled out second:
firewalld's own zone/forward-port config on the host VM. The actual blocker was one
level deeper — libvirt's `virbr1` network (`forward mode="nat"` in `01-setup-kvm.sh`)
auto-generates its own `LIBVIRT_FWI` forward-chain rule that only accepts
`ctstate RELATED,ESTABLISHED` traffic into the guest subnet and REJECTs any new
unsolicited inbound connection — this is libvirt's own default security posture for a
NAT network, not something this module configured, and not something firewalld's
`add-forward-port`/masquerade touches. Confirmed via `iptables -L LIBVIRT_FWI -n -v`
showing a `reject-with icmp-port-unreachable` catching exactly this traffic. **This
means external HTTPS/API access was structurally never possible on this host from day
one**, regardless of how many times the NSG or firewalld forward-port config was
checked — fixed live with explicit `iptables -I LIBVIRT_FWI` ACCEPT rules for the VIP:
port combinations, then made permanent in `01-setup-kvm.sh`.

**A second, related bug found while fixing the first:** firewalld's
`--permanent --list-forward-ports` showed *duplicate* `port=443`/`port=6443`/etc. rules
— one set pointing at the current `INGRESS_VIP`/`API_VIP` (`.254`/`.253`), another
stale set pointing at `192.168.126.10` (`master-0`'s static address, this script's
pre-VIP-fix behavior). `firewall-cmd --add-forward-port` is additive, not a replace, so
a VIP value differing between two applies against the same host leaves both targets as
live rules for the same public port — ambiguous/asymmetric NAT that manifested as a
*hung* connection from outside (not a clean refuse), which is a harder symptom to
diagnose than an outright block. Removed the stale `.10` rules live, then made
`01-setup-kvm.sh`'s forward-port setup reconcile (drop any existing rule for a port
whose target isn't the current VIP) instead of blindly appending.

With both fixed, `https://console-openshift-console.apps.ls-ocp-poc.ocp.ingenai.xyz/`
and other VIP-forwarded ports are now reachable from the real public internet,
confirmed via `curl --resolve ...` from outside the VM/VNet (not just from inside it).
Note: a plain `curl https://console-...` without `-k` fails with "self signed
certificate in certificate chain" — that's expected and not a reachability bug. The
console/OAuth Route has always used OpenShift's own `ingress-operator` self-signed
wildcard cert (`CN=*.apps.ls-ocp-poc.ocp.ingenai.xyz`), not a Let's Encrypt one; this
module never pointed cert-manager at the console. Browsers show this as a
click-through warning, not a hard connection failure — don't mistake curl's strict
default verification for the server being down.

**Bug 2 — the browser's `wss://` sandbox-terminal failure: the LangSmith Route had no
TLS termination configured (now fixed).** `oc describe route langsmith-ingress-c26d6`
showed `TLS Termination: <none>` — this chart-created Route was plain HTTP-only.
OpenShift's router only matches a hostname against its HTTPS/SNI listener (port 443)
for a Route that actually has TLS configured (edge/passthrough/reencrypt); an insecure
Route is only ever reachable on port 80.

The first fix attempted — telling the user to load the app via `http://` instead of
`https://`, on the theory that browsers derive `ws://`/`wss://` from the page's own
`location.protocol` — **was wrong and did not work** (user confirmed the terminal still
failed to connect even over `http://`). Direct inspection of the deployed frontend
bundle (`/usr/share/nginx/html/build/assets/*.js` inside the `langsmith-frontend`
pod, via `oc exec ... grep -o '.\{80\}execute/ws.\{80\}'`) showed the websocket URL is
built as `${dataplaneUrl.replace(/^http/,'ws')}/execute/ws`, where `dataplaneUrl` comes
from the **backend's** sandbox API response (`k.dataplane_url`), itself constructed
server-side from `config.hostname` as an **absolute `https://...` URL** — not derived
from the page's own load protocol at all. So the client always requests `wss://`
regardless of how the page itself was loaded; the `http://` workaround could never
have fixed it.

**Real fix:** `helm/values/values-v18.yaml`'s `ingress:` block now sets
`annotations: {cert-manager.io/cluster-issuer: letsencrypt-prod}` plus a `tls:` entry
for `langsmith.apps.ls-ocp-poc.ocp.ingenai.xyz` / `secretName: langsmith-tls`. The
`letsencrypt-prod` `ClusterIssuer` was already `Ready` in-cluster from the earlier
`apply-cluster-issuer.sh` step (used for the console/API VIP), so this just needed the
chart's Ingress to actually request a cert against it. After `helm upgrade`:
- `oc get certificate -n langsmith` → `langsmith-tls` `READY: True` (issued via HTTP-01,
  `NotAfter` 2027-03-10).
- `oc get route -n langsmith` → `langsmith-ingress-kj2cx` now shows
  `TERMINATION: edge/Redirect` (was `<none>`), `PORT: http` (OpenShift's
  ingress-to-route controller converted the k8s `Ingress`'s `tls:` block into an
  edge-terminated Route + HTTP→HTTPS redirect automatically).
- Confirmed externally: `curl -v https://langsmith.apps.ls-ocp-poc.ocp.ingenai.xyz/`
  shows `SSL certificate verify ok`, `issuer: C=US; O=Let's Encrypt; CN=YR2`, `HTTP/1.1
  200`. `http://` now `302`-redirects to `https://`.
- Confirmed the websocket path itself is reachable through the real TLS Route: an
  unauthenticated websocket-upgrade request to
  `https://langsmith.apps.../api/v2/sandboxes/<id>/execute/ws` (the actual nginx
  location block that proxies to `langsmith-platform-backend:1986` with
  `proxy_set_header Upgrade $http_upgrade` / `Connection $connection_upgrade` already
  configured — this plumbing was already correct and was never the bug) completes a
  real `TLSv1.3` handshake and gets a clean app-level `401 Unauthorized` JSON response
  (with real `nginx`/Datadog-trace/HSTS headers) rather than a connection failure —
  exactly the behavior expected without a valid session token. The full TLS/ingress/
  proxy/Upgrade-header chain is confirmed working end-to-end; only a real logged-in
  session is needed to open an actual terminal, which is outside what this fix needed
  to prove.
- `sandbox-host` pod logs independently show multiple complete real Firecracker
  lifecycles around this window (`firecracker sandbox create` → `outcome: ok` →
  `daemon ready` on `guestd_port: 8888` → `idle timeout; stopping` →
  `firecracker sandbox stop_discard` → `outcome: ok`), confirming sandbox creation
  itself continued working fine throughout.

## 11. SmithDB + Fleet evaluated together — not enabled, genuine CPU shortfall found live — 2026-12-10

User's ask: drop ClickHouse in favor of SmithDB (chart 0.18's built-in trace store) and
separately enable Fleet, having already been told (same session, see §5b of
`ARCHITECTURE.md`) that the cluster had no obvious headroom for either alone. Decision
was to attempt both together, with real measurement rather than blind toggling.

**SmithDB research (full detail now in `ARCHITECTURE.md` §5b):** confirmed it's an
independent trace-storage engine (ingestion/compaction/query/cluster-manager, or one
`unified` pod), backed by an S3-compatible object store (RustFS-compatible out of the
box) plus a Postgres "metastore" that the chart does **not** provision — would need a
new database carved out of the existing chart-bundled app Postgres, per the user's
own stated preference, if this is ever enabled. `clickhouse.enabled: false` +
`smithdb.enabled: true` is chart-supported outside of an active migration
(`templates/validate.yaml` only forces ClickHouse on *during*
`smithdb.langsmith.migration.enabled`). The documented cutover for an install with
real trace history (this one has it) is dual-write first, migrate, switch queries,
watch for 7 days of zero ClickHouse reads, then disable ClickHouse — not attempted
here since nothing was enabled.

**Headroom math, done for real via `helm template` dry-run against this cluster's
actual values files plus live `oc describe node` data (not estimated from chart
docs):**

- SmithDB `unified`/`small` tier renders to exactly **4000m CPU / 16384Mi memory**
  requested (matches the chart README's sizing table exactly — confirmed, not
  assumed).
- Fleet's 4 pods (`apiServer`, `queue`, its own `postgres`, its own `redis`) ship with
  empty `resources: {}` in the chart's values — real footprint comes entirely from
  this namespace's `LimitRange` default (100m CPU / 256Mi memory per container) =
  **400m CPU / 1024Mi memory total**.
- Cluster-wide CPU: 3 nodes × 8500m allocatable = 25500m. `oc describe node` showed
  24259m already requested right now (97%/93%/93% per node) — **only 1241m (1.24
  vCPU) free across the entire cluster**.
- Combined ask: 4400m. **Shortfall: ≈3159m (3.16 vCPU)** — not a close call.
- Memory was never the constraint (≈33.7Gi free of ≈102.4Gi allocatable).

**Trim candidates checked and ruled out, not just assumed away:**
- `langsmith-queue`'s 2nd replica (1000m): confirmed via `oc get hpa` to be
  HPA-driven by real current load (`105%/50%` CPU target), not a static
  over-provision — forcing it to 1 would degrade an actively-loaded component.
- The `langsmith-standalone-insights-*` pods (400m total) looked like free capacity
  at first (`insights.enabled: false` in `values-v18.yaml`), but logs and the chart's
  own values.yaml comment ("Shared Engine/Insights deployment. Rendered when either
  is enabled") confirmed they're actually backing `engine.enabled: true` (Engine, a
  deliberately-enabled feature earlier this session) under the same
  `standalone-insights` name prefix — not a safe thing to kill either.
- Everything else in the namespace is already single-replica from this module's
  earlier sizing passes (§9) — no further "obvious" over-provisioning exists to cut.
- ~8 of the 24.26 vCPU requested cluster-wide belongs to OpenShift's own
  control-plane/system components outside the `langsmith` namespace — not this
  module's to trim.

**Decision: neither SmithDB nor Fleet was enabled this pass.** The shortfall (≈3.16
vCPU) is too large to close safely with in-namespace trims alone. The only paths that
would actually make both fit are (1) running SmithDB's `unified` pod explicitly
below its documented minimum sizing — real risk of probe failures/instability under
real ingestion load, exactly the crash-loop risk this pass was told to avoid forcing,
or (2) adding real cluster CPU capacity (bigger VM size or an additional worker node)
— the latter was explicitly scoped earlier this session as a fallback-only option,
not something to provision without being asked directly. Flagged back for a capacity
decision before either feature is attempted again. No helm values were changed; no
`helm upgrade` was run for this.

## 12. ClickHouse disabled directly, SmithDB + Fleet actually enabled, CPU trims applied, two SCC gaps fixed, Terraform cleanup, chart-version incident — 2026-12-10

**Pivot from §11: the user's updated, explicit decision was to accept losing
ClickHouse's existing trace history (this is a POC) and skip the staged
dual-write/migration/7-day-validation cutover §5b/§11 describe entirely.** This
entry is the full record of what actually happened once that decision was made —
see `ARCHITECTURE.md` §5c for the architectural write-up; this is the chronological
build log.

**ClickHouse + SmithDB + Fleet:**
- `clickhouse.enabled: false` set directly in `values-v18.yaml` — no migration Job,
  no dual-write. Confirmed `templates/validate.yaml` is fine with this combination
  (`migration.enabled: false` means the only guard left is "at least one
  ingestion/query backend enabled," which SmithDB alone satisfies).
- Full CPU-request audit against real `oc adm top pods` usage (not guessed): Postgres
  2000m→750m, Redis 2000m→300m, RustFS 500m→150m, `engineInsightsAgent` Postgres
  100m→50m, plus `backend`/`platformBackend`/`ingestQueue`/`operator`/`aceBackend`/
  `frontend`/`playground` all given explicit, trimmed `requests.cpu` matching
  measured usage with a buffer. Explicitly did **not** touch `langsmith-queue`/
  `langsmith-listener` — both already genuinely CPU-starved and crash-looping
  pre-existing (confirmed via `oc describe pod`), trimming them further would have
  made a real, pre-existing instability worse.
- SmithDB's metastore Postgres carved out of the existing chart-bundled
  `langsmith-postgres-0` instance (new database + role, created via `oc exec psql`,
  credentials piped directly into shell vars and a new `smithdb-config` Secret,
  never echoed to stdout) rather than a dedicated instance — lowest-effort, matches
  the resource-constrained environment. A new RustFS bucket (`smithdb`) backs its
  object store, alongside the pre-existing `langsmith`/`sandbox-juicefs` buckets.
- **Two separate SCC/ServiceAccount admission gaps**, found and fixed (full detail
  in `SCC_PATTERNS.md`'s SmithDB section): the migration `taskdb` Postgres
  StatefulSet template never references `smithdb.serviceAccount` at all (a real
  chart bug, falls back to `default`); the `unified` Deployment's own
  `langsmith-smithdb` ServiceAccount was separately rejected on its chart-default
  `podSecurityContext.fsGroup: 1001`, outside this namespace's allocated UID/GID
  range. Fixed with a new Terraform `kubernetes_cluster_role_binding.langsmith_smithdb_deployment_privileged`
  plus `values-v18.yaml`'s `smithdb.unified.deployment.podSecurityContext`/
  `securityContext` overrides (root + privileged, every conflicting key restated
  explicitly per the Helm deep-merge lesson from earlier components).
- Fleet enabled (`fleet.enabled: true`) and hit a real CPU-starvation crash loop
  (apiServer/queue restarting on startup-probe timeouts, ~1329m real usage against a
  1-CPU limit — same failure class as `langsmith-queue`/`listener` above, just newly
  triggered by Fleet's own chart defaults). Fixed by raising
  `fleet.apiServer`/`fleet.queue` `resources.limits.cpu` to 2000m with
  `startupProbe.failureThreshold: 30`. **That fix itself introduced a second bug**:
  setting only `limits.cpu` with no explicit `requests.cpu` makes Kubernetes default
  the request to equal the limit, silently consuming 4000m of scheduling headroom
  instead of the intended 400m (LimitRange default) and starving SmithDB out of
  scheduling entirely — confirmed directly via `oc get pods -o json` showing
  `requests.cpu: 2000m` on both Fleet pods. Fixed by adding explicit
  `requests.cpu: 500m` alongside the `2000m` limit for both.
- A **stale-ReplicaSet fragmentation** issue from an earlier *failed* `helm upgrade`
  attempt (Helm doesn't auto-rollback without `--atomic`) left old, never-healthy
  pods holding node-level CPU reservations alongside the new revision's pods —
  diagnosed via `oc get rs` showing both old and new ReplicaSets simultaneously at
  `desired=1/current=1`, fixed by `oc scale rs <stale-rs> --replicas=0` on each.

**Current status, documented explicitly rather than left ambiguous:**
- Fleet: fully healthy, confirmed via logs not just pod status (`apiServer`/`queue`
  both `1/1 Running`, 0 restarts). The live "could not reach the agent runtime" /
  "503 Service Unavailable" errors reported during this rollout are resolved.
- SmithDB: **left `Pending` on purpose.** Even after every CPU trim, its
  `unified`/`small` tier (the chart's smallest) needs 4000m CPU / 16Gi memory per
  pod. CPU now fits on one node after the Fleet request fix, but memory does not fit
  on any of the 3 nodes (best case ~15.0Gi free vs. a 16Gi floor, measured via
  `oc describe node`). This is a hard capacity ceiling, not a request-tuning
  problem. Decision: don't squeeze a memory-trim pass out of the live cluster —
  defer proper SmithDB sizing to the next full teardown + fresh rebuild (already
  planned). See `ARCHITECTURE.md` §5c for the full numbers.

**Chart-version incident:** the `helm upgrade` that enabled SmithDB/Fleet was run
with an unpinned `~0.18.0` range, which silently resolved to **0.18.23** instead of
the **0.18.10** every prior revision had run (`helm history` confirms). This caused
more simultaneous ReplicaSet churn than a values-only change would have, and briefly
destabilized `langsmith-host-backend` mid-rollout (self-recovered). Decision:
`0.18.23` — verified live and stable except for the SmithDB memory item — is kept as
the new pin going forward (`helm/scripts/deploy.sh`'s `CHART_VERSION` default,
`CLAUDE.md`'s "Chart versioning" section, `LANGSMITH_INSTALL.md` §3 all updated to
match) rather than rolled back, since another live upgrade "to fix the version"
would be strictly more disruptive.

**Terraform/infra cleanup, same session:**
- Moved 33 stray one-off log files (`apply*.log`, `destroy*.log`,
  `helm-install*.log` — some sitting in `infra/`, some in `helm/values/`) into a new
  `infra/logs/`, added to `.gitignore`. Nothing deleted; `infra/pull-secret.txt`,
  `.smithdb_taskdb_password`, `secrets.auto.tfvars`, `terraform.tfstate*` all
  confirmed untouched at their original paths. `terraform plan` re-run afterward as
  a sanity check (same pre-existing drift as before the move, confirming the file
  move itself changed nothing).
- Deleted `infra/modules/{clickhouse,minio,postgres,redis}` outright (not just
  commented out — the Tier 1 decision is now permanent). Verified safe first: no
  active `.tf`/`.sh` file outside the old commented block in `infra/main.tf`
  referenced them; `terraform state list` showed zero resources under any of these
  module paths; `infra-parallel-a`/`infra-parallel-b` don't exist in this checkout.
  `terraform validate` passes; `terraform plan` shows identical drift to before the
  deletion.
- Documentation consolidation: merged `DEPLOY_GUIDE.md` into `E2E_WALKTHROUGH.md`
  (kept the 3-strikes escalation rule, dropped the literal three-named-agents
  framing as aspirational/unused — this session itself ran as one agent + a human
  coordinator, not three parallel agents) and retired `DEPLOY_GUIDE.md`; retired
  `TERRAFORM_CLEANUP_PLAN.md` (its applied items folded in here, its two genuinely
  open design questions — `scc` module relevance, `dns` module vs. the chart's own
  `route.enabled` — moved into `ARCHITECTURE.md` §5d, its one now-moot item about
  the deleted datastore modules' SCC-naming dropped entirely); rewrote `README.md`
  as a short landing page; fixed `TEARDOWN.md`/`TROUBLESHOOTING.md`/
  `QUICK_REFERENCE.md` from stale "Coming Soon" stubs to real, current content;
  fixed `CLAUDE.md`'s long-standing "Single Node OpenShift (SNO)" wording to the
  real 3-node-compact topology.
