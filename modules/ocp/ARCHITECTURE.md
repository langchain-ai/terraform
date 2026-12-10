---
title: "Architecture Reference"
description: "What this module actually builds and why — the real nested-virt-on-Azure design, the VIP/networking fix, module dependency order, and the datastore story."
provider: "ocp"
type: "reference"
---

# LangSmith on OCP — Architecture

This replaces the previous "Coming Soon" placeholder content (a ROSA/on-prem design that
was never built). Everything below describes `infra/` as it exists on disk today,
verified against the `.tf`/`.sh` files directly — not against `README.md`/
`QUICK_REFERENCE.md`/`TROUBLESHOOTING.md`/`TEARDOWN.md`, which are all still "Coming
Soon" stubs describing that different, unbuilt module. See `E2E_WALKTHROUGH.md` for the
step-by-step command sequence and `SESSION_LOG.md` for the chronological debugging
history behind every design choice below (cited inline, not repeated at length here).

## 1. System overview

**What gets built:** a compact (3-node, not single-node) OpenShift cluster, running as
KVM guests under nested virtualization on top of **one Azure VM**, bootstrapped with
namespaces/operators/datastores via Terraform, with LangSmith itself installed last via
Helm.

```
Your laptop
    │ SSH (22) · API (6443) · HTTPS (443) · HTTP (80)
    ▼
┌───────────────────────────────────────────────────────────────────────────┐
│ Azure VM ("Simulated Baremetal Host", Standard_D16s_v3 default/           │
│ Standard_D32s_v3 as actually sized — see CLAUDE.md's design-decisions)    │
│                                                                           │
│  virbr1 NAT bridge (192.168.126.0/24)                                    │
│  ┌───────────────┐  ┌───────────────┐  ┌───────────────┐                 │
│  │ master-0      │  │ master-1      │  │ master-2      │                 │
│  │ 192.168.126.10│  │ 192.168.126.11│  │ 192.168.126.12│                 │
│  │ rendezvous/   │  │ control-plane │  │ control-plane │                 │
│  │ bootstrap host│  │ + worker      │  │ + worker      │                 │
│  └───────────────┘  └───────────────┘  └───────────────┘                 │
│        all 3: OpenShift control-plane + worker (compute.replicas=0,      │
│        every node schedulable) — compact cluster, not SNO                │
│                                                                           │
│  Floating VIPs (keepalived, OpenShift-managed, across all 3 masters):    │
│    API_VIP     192.168.126.253  → api./api-int.<cluster>.<domain>:6443  │
│    INGRESS_VIP 192.168.126.254  → *.apps.<cluster>.<domain>:443/80      │
│                                                                           │
│  firewalld forward-port (host NIC → bridge):                            │
│    :6443,:22623 → API_VIP        :443,:80 → INGRESS_VIP                 │
└───────────────────────────────────────────────────────────────────────────┘
```

**Why nested-virt-on-one-Azure-VM, not real bare metal or a managed OpenShift
offering:** this is a same-day, disposable POC/lab pattern, not a production reference
architecture. CLAUDE.md's design-decisions section already captures the specific
reasoning behind each constraint this shape implies — cited, not re-derived, here:
PAYG `Standard_D16s_v3` (zero `Dsv5` quota, no self-service increase path), real Azure
DNS rather than `nip.io`, Let's Encrypt HTTP-01 rather than DNS-01 (no stored AD
service-principal secret needed), no air-gapped mode (LangSmith's license/billing check
needs `beacon.langchain.com` egress regardless), and an accepted single-VM resilience
model ("fails rarely, recovers via snapshot/redeploy," not real HA). The module's
internal naming (file names, some comments, the live `.tfvars`) still calls this "SNO"
in places — that's a naming leftover from the original single-node design, not current
reality: `infra/modules/k8s-cluster/variables.tf`'s `guest_nodes` default has been three
entries (`master-0/1/2`) since the 2026-10-23 rebuild, and a live `oc get nodes` shows
exactly that (confirmed in `E2E_WALKTHROUGH.md`). Don't trust "SNO"/"single node" in a
file name or comment as a statement about the current topology.

## 2. Module dependency graph and the three-apply sequence

```
azure_host ──► k8s_cluster ──► ┬─ k8s_bootstrap (namespaces, SCC, cert-manager —
                                │                 no standalone datastore modules;
                                │                 see §4)
                                ├─ scc
                                ├─ secrets
                                └─ dns
                                              │
                                              ▼
                            manual: helm/scripts/apply-cluster-issuer.sh
                            (needs k8s_bootstrap's cert-manager CRDs)
                                              │
                                              ▼
                              manual: helm upgrade --install langsmith
                              (LangSmith itself — never a Terraform resource; owns its
                               own bundled Postgres/Redis/RustFS/SmithDB — see §4)
```

**The standalone `postgres`/`postgres_smithdb_metastore`/`redis`/`minio`/`clickhouse`
modules this diagram used to show as Apply-3 targets are gone** — deleted outright on
2026-12-10 (§4, §5c). Apply 3 is a documented no-op now (see `CLAUDE.md`'s three-apply
sequence and `infra/main.tf`'s Apply-3 comment); nothing left to diagram there. The
Altinity ClickHouse operator install in `k8s_bootstrap` (shown in this diagram's
previous version as a dependency for the now-deleted `clickhouse` module) **has also
been removed**, same reasoning, same day — confirmed dead weight, no
`ClickHouseInstallation`/Keeper CR was ever created on this cluster. The `clickhouse`
namespace itself (and its ResourceQuota/NetworkPolicy) has been destroyed too —
`oc get namespace clickhouse` returns NotFound. Nothing in `k8s_bootstrap` references
ClickHouse anymore; this isn't a future-tense plan, it's done and verified.

This ordering is still forced, not arbitrary, for the one reason that's still live —
already spelled out in `CLAUDE.md`'s "three-apply sequence" section, summarized here:

- **Provider-configuration timing.** `k8s_cluster`'s kubeconfig is a *file* an
  SSH-driven `null_resource` writes (`infra/modules/k8s-cluster/main.tf`), not a
  provider-native attribute the way AKS's `kube_config` is. Terraform resolves every
  provider block before any resource in the *same* apply runs, so the `kubernetes`/
  `helm` providers (root-level, and the one `k8s_bootstrap` configures directly from
  `module.k8s_cluster.kubeconfig_path`) can't consume a file that same apply is still
  producing. Hence Apply 1 (host + cluster) has to finish and exit before Apply 2 can
  even start.
- The Let's Encrypt `ClusterIssuer` is deliberately a standalone script
  (`helm/scripts/apply-cluster-issuer.sh`), not a Terraform resource at all: a
  `kubernetes_manifest` for a `ClusterIssuer` needs cert-manager's CRDs to exist at plan
  time, and `k8s_bootstrap`'s cert-manager install is what creates them.

`scc`, `secrets`, and `dns` deliberately configure from the **root module's** default
`kubernetes`/`helm` provider blocks rather than from `module.k8s_cluster.kubeconfig_path`
directly, unlike `k8s_bootstrap`. This is intentional (documented in `infra/main.tf`'s
provider comment) — not an inconsistency to "fix."

LangSmith itself is a manual `helm upgrade --install`, never a Terraform resource,
because its own install is iterated on far more often (chart-version hops, values
tuning) than the infrastructure underneath it — see `LANGSMITH_INSTALL.md`.

## 3. Network and VIP architecture (current design, not a bug-hunt narrative)

**Bridge network.** `01-setup-kvm.sh` creates a libvirt NAT bridge (`virbr1`,
`192.168.126.0/24` by default) that all three KVM guests live behind, each with a
MAC-based DHCP reservation for a deterministic IP (`guest_nodes` in
`modules/k8s-cluster/variables.tf` — the single source of truth for name/IP/MAC, shared
across `01-setup-kvm.sh`, `03-generate-sno-iso.sh`, and `04-deploy-sno.sh` so editing one
can't silently desync the others).

**NAT/port-forwarding from the Azure public IP.** The Azure VM has exactly one public
IP; `01-setup-kvm.sh` configures `firewalld` forward-port rules on that NIC so external
traffic reaching the host's public IP on 6443/22623 (API, machine-config-server) and
443/80 (ingress) gets DNAT'd onto the bridge network, plus masquerade so return traffic
routes back out correctly. This is the only way external clients (`oc`, Terraform,
browsers) reach the cluster at all — there's no other network path in.

`firewalld`'s forward-port + masquerade handle the DNAT/SNAT translation, but they do
**not**, by themselves, open libvirt's own forward-chain firewall for the bridge
network — found live 2026-12-10, after ruling out the Azure NSG (already correctly
allowed `0.0.0.0/0` on 443/80) and firewalld's own zone config as the blocker. libvirt's
default NAT-mode network (`forward mode="nat"` in the `virbr1` definition) rejects any
*new* unsolicited inbound connection into the guest subnet as its own security default
— its auto-generated `LIBVIRT_FWI` chain only accepts `ctstate RELATED,ESTABLISHED`
traffic and REJECTs everything else, confirmed via `iptables -L LIBVIRT_FWI -n -v`.
`01-setup-kvm.sh` now also inserts explicit `ACCEPT` rules into that chain for exactly
the VIP:port combinations it forwards (`add_libvirt_inbound_accept`), ahead of
libvirt's own reject rule — without this, external HTTPS/API access was structurally
never possible on this host, not a configuration drift.

Separately-found on the same pass: firewalld's `--add-forward-port` is additive, not a
replace — if `API_VIP`/`INGRESS_VIP` ever differ between two applies against the same
host (a retried apply, or this script's pre-VIP-fix history of forwarding straight to
`guest_nodes[0]`), the old and new targets both survive as separate rules for the same
public port, producing ambiguous/asymmetric NAT that manifests as a hung connection
(not a clean refuse) from outside. `01-setup-kvm.sh`'s forward-port loop now reconciles
(removes any stale target for a port before adding the current one) instead of blindly
appending.

**The rendezvous host concept.** The agent-based/assisted installer requires exactly
one host to act as the discovery/bootstrap coordinator (`rendezvousIP` in
`agent-config.yaml`). `guest_nodes[0]` (`master-0`) always plays this role — that part
of the agent-install flow is unavoidable, one host has to coordinate discovery. What
changed is that `master-0`'s *address* is no longer also the sole external access point.

**The VIP fix — how external/API access actually works today.** `api`/`api-int` and
`*.apps` are served by **floating VIPs** (`API_VIP`/`INGRESS_VIP`, defaulting to
`192.168.126.253`/`.254`), configured via OpenShift's native `platform: baremetal` +
`apiVIPs`/`ingressVIPs` support in `install-config.yaml`
(`03-generate-sno-iso.sh`). Once told to use a VIP, the agent-based installer deploys
and manages `keepalived` itself across all three masters — this is OpenShift's own
standard VIP-management mechanism for a compact/non-SNO cluster with no external load
balancer, not anything hand-rolled. `firewalld`'s forward-port rules target these VIPs,
not any individual guest's address, and `00-check-prereqs.sh` points the host's own
`/etc/hosts` at them the same way. The VIPs are deliberately placed *outside*
`01-setup-kvm.sh`'s DHCP range (shrunk to `.2-.252` to make room) to avoid a lease
collision, per Red Hat's own guidance.

Without a VIP, `api-int` resolved directly to `master-0`'s own address — a real,
reproduced-twice structural deadlock (not a timing flake): `master-0` plays both the
bootstrap/rendezvous role and (before the fix) the sole externally-reachable node, so
its bootstrap teardown needed `api-int:6443` reachable to proceed, but the *permanent*
apiserver behind that address only came up after `master-0` rebooted onto its installed
disk — which itself waited on bootstrap teardown succeeding. See `SESSION_LOG.md` §8 for
the full diagnosis (including the two false leads ruled out first). **Don't "simplify"
this back to a bare per-host address for a single-VM setup** — per `CLAUDE.md`'s
design-decisions section, that is exactly the configuration that deadlocks.

Because `install-config.yaml`/`agent-config.yaml` are baked into the discovery ISO at
creation time, any future change to this network design (VIP addresses, bridge CIDR,
etc.) needs a full teardown-and-regenerate-ISO rebuild — there is no live-patch path
(`03-generate-sno-iso.sh` deliberately skips regeneration once a guest already exists,
for the non-idempotency reasons in `SESSION_LOG.md` §3).

## 4. The datastore story: resolved to Tier 1, chart-bundled, standalone modules deleted

**Resolved 2026-12-09, standalone modules deleted outright 2026-12-10 — this is now
permanent, not a maybe.** This module runs Tier 1 cleanly: the LangSmith Helm chart
(**0.18.23**, pinned exact — see "Chart versioning" in `CLAUDE.md`) deploys and owns
its **own** Postgres/Redis StatefulSets inside the `langsmith` namespace, plus its own
**RustFS** StatefulSet as default in-cluster blob storage. `values-v18.yaml` leaves
`external.enabled` at the chart's own default (`false`) for both. **ClickHouse is
disabled outright** (`clickhouse.enabled: false`) in favor of SmithDB — see §5b/§5c
below for that decision and its current status.

The standalone, Terraform-provisioned datastore modules that Tier 2/3 would have wired
in instead — `infra/modules/postgres`, `postgres_smithdb_metastore`, `redis`, `minio`,
`clickhouse`, and the `kubernetes_secret_v1.smithdb_config` resource that pointed
SmithDB at `minio` — were torn down (`terraform destroy -target=...`, 25 resources),
and, once the Tier 1 decision became permanent, their module **directories were
deleted outright on 2026-12-10** (not just commented out — `infra/main.tf`'s old
module blocks were replaced with a short explanatory comment; the removal is
confirmed clean: no remaining references outside historical docs, and
`terraform state list`/`terraform validate`/`terraform plan` all confirmed no drift
from the deletion itself). `k8s_bootstrap`, `scc`, `secrets`, and `dns` stay — they're
shared infrastructure, not part of the Tier 2/3-only datastore set; the
`postgres`/`redis`/`minio` namespaces k8s_bootstrap creates are now idle placeholders
(cost nothing, would need re-provisioning from scratch — plain
`Deployment`/`StatefulSet`, not a community chart — for a future Tier 2/3 test). The
Altinity ClickHouse Operator that used to also be part of `k8s_bootstrap`, along with
the `clickhouse` namespace itself, were **not** left idle like the others — both were
removed outright on 2026-12-10, permanently (see §5c). SmithDB's metastore Postgres is
carved out as a separate database/role inside the chart-bundled Postgres instance
instead of a dedicated module (see §5c).

`infra/modules/secrets` remains an intentional no-op placeholder (zero resources, by
design — the chart owns the `langsmith-secrets` Secret name itself) kept in
`infra/main.tf`'s module graph in case a future Tier 2/3 experiment needs a real
Terraform-managed secret here. It is not dead code to remove.

Getting a chart-bundled Tier 1 install to actually converge on this node needed real
resource-sizing and SCC fixes (ClickHouse's default request, RustFS's SCC +
`securityContext` admission, startup-probe budgets under CPU contention) — see
`SESSION_LOG.md`'s "Tier 1 clean install" entry (2026-12-09/10) for the full list with
root causes, and `LANGSMITH_INSTALL.md`'s install walkthrough for the concrete values.

**Every SCC/ServiceAccount fix across this module — Postgres, Redis, ClickHouse,
RustFS, sandbox-host, SmithDB (both its gaps), the standalone agent-store pairs
(Insights/Polly/Fleet), and `local-path-provisioner` itself — is consolidated in one
place, with copy-pasteable Terraform + `values-v18.yaml` snippets and a generalized
recipe for the next bundled component: [`SCC_PATTERNS.md`](./SCC_PATTERNS.md). Read
that first before adding a new chart-bundled component on this cluster — it'll save
rediscovering the same two-layer DAC/SELinux lesson again.**

## 5a. Sandboxes / Firecracker nested-virt requirement (resolved, not an open question)

**Resolved 2026-12-10, live-tested working.** LangSmith Sandboxes runs each sandbox as
a real Firecracker microVM, scheduled by a `sandbox-host` component. Firecracker is a
userspace VMM that opens `/dev/kvm` directly via ioctls — **there is no
software-emulation (TCG) fallback**, unlike full QEMU/KVM. Hardware nested
virtualization on whatever node `sandbox-host` runs on is a hard requirement, not a
tunable.

**No OpenShift Virtualization (CNV/KubeVirt) install is needed or relevant.** This was
investigated directly rather than assumed, because enterprise OCP customers may
reasonably ask "don't we already have CNV for this?":
- The `langsmith-sandbox` subchart's own `templates/validate.yaml` hard-fails unless
  `sandboxHost.deployment.securityContext.privileged: true` and a non-empty
  `sandboxHost.deployment.nodeSelector` are both set — this is the chart's own complete,
  self-sufficient mechanism for getting real `/dev/kvm` access to a plain pod. It
  expects to run as a privileged pod directly on a KVM-capable node, not inside a
  KubeVirt-managed VM (there is no documented or chart-supported "Firecracker nested one
  level inside a KubeVirt VM" pattern).
- If CNV/KubeVirt happens to be installed anyway, its `virt-handler` DaemonSet
  incidentally advertises a `devices.kubevirt.io/kvm` Kubernetes device-plugin resource
  that *any* pod can request — upstream KubeVirt's own issue tracker flags this as a
  security gap, not a feature (kubevirt/kubevirt#7504, #19288, #19641). It doesn't add
  real hardware virtualization capability and isn't what this chart's `validate.yaml`
  checks for anyway.
- Either way, CNV itself still needs the same underlying hardware nested-virt support
  one layer up — it has no software-emulation fallback of its own either. Installing it
  doesn't change the real requirement; it would just be an unnecessary extra operator.

**Confirmed live on this module's topology** (Azure VM → KVM guest = OCP node — one
layer deeper than LangSmith's typically-documented cloud-VM → OCP-node topology):
`oc debug node/<name> -- chroot /host` on all 3 guest nodes (master-0/1/2) showed
`/dev/kvm` present (`crw-rw-rw-`), the `vmx` CPU flag present, and `kvm_intel`'s
`nested=Y`. `virsh dumpxml master-0` on the Azure host VM shows
`<cpu mode='host-passthrough' check='none' migratable='on'/>` was already in effect —
apparently auto-selected by `virt-install`'s `--os-variant rhel9.0` osinfo-db policy,
even though `infra/scripts/04-deploy-sno.sh` never passes an explicit `--cpu` flag. No
VM-level script change was needed on this cluster.

With `sandboxes.external.enabled: false` (this release deploys its own `sandbox-host`
in-cluster — see `LANGSMITH_INSTALL.md`'s Sandboxes section for the full values and the
SCC/LimitRange/JuiceFS-credentials fixes that were needed to get it scheduled), a real
`sandbox-host` pod came up and logged `"sandbox host ready"` with
`"runtime":"firecracker"` — confirmed from its own logs, not inferred.

**Enterprise OCP guidance (the generalizable answer, this is the point of this
section):**
- **Bare-metal OCP** gets real hardware nested-virt support natively on every node —
  nothing extra needed, no CNV, no special instance type.
- **Cloud-hosted OCP** needs its worker-node pool on a nested-virt-capable instance
  type: Azure Dv3+/Ensv3+, GCP N2/N2D with nested virtualization enabled, or AWS
  bare-metal (`.metal`) instance types — regular non-metal AWS instances do not expose
  nested KVM to the guest at all. This is a node-pool/instance-type capacity-planning
  decision for the customer's platform team, the same kind of decision as sizing CPU/
  memory for the rest of the stack — **not** a LangSmith-specific platform gap, and not
  something that needs CNV/KubeVirt to work around. Pin `sandbox-host` to that node pool
  with a label + `sandboxHost.deployment.nodeSelector` (same mechanism used here via
  `sandbox.langsmith.com/kvm-capable=true`), same as any other node-pool-affine
  workload.

## 5b. SmithDB + Fleet — evaluation history (superseded by §5c's final decision)

**This section is the as-evaluated snapshot from earlier on 2026-12-10 — the
conclusion below ("not enabled this pass") was superseded later the same day once
the user explicitly decided to accept data loss and skip the staged migration (see
§5c). Kept here for the architectural detail (what SmithDB actually is, the staged
cutover the chart documents, the CPU-headroom math methodology) which is still
accurate and useful; only the final "not enabled" conclusion is stale.**

**What SmithDB actually is.** It is not a cache or index in front of ClickHouse — it's
a fully independent trace-storage engine built into the chart
(`templates/smithdb/*.yaml`), with two deployment shapes:

- **`cluster` topology (default):** five separate workloads — `ingestion` (accepts
  writes), `compaction` + `compaction-worker` (merge/compact the LSM-style data in the
  background), `query` (serves reads), and `cluster-manager` (coordinates the above).
  Each scales independently; this is the shape for real production trace volume.
- **`unified` topology:** all of the above collapsed into one `smithdb all` pod/
  process, one replica, one cache volume split between query/ingestion/compaction
  scratch. No `mutations`/`runRules`/`statsQuery` support in this mode. This is the
  shape this module evaluated, for its much lighter footprint.

SmithDB's actual data lives in two places, **neither of which is ClickHouse**:
- **Object store** (`smithdb.config.objectStore`, type `s3`/`gcs`/`azure`) — the trace
  data itself. S3-compatible, so the chart-bundled RustFS (already the default blob
  backend as of chart 0.18, see §4) works here directly.
- **Metastore** — a Postgres database holding SmithDB's own catalog/compaction-state
  metadata (`smithdb.config.metastore.*`: host/database/username/password, all via an
  **existing** Secret). The chart does **not** provision this Postgres instance for
  you — unlike the migration Job's own separate, chart-bundled `taskdb` Postgres
  StatefulSet (used only to track in-flight migration progress, not SmithDB's
  permanent catalog).

ClickHouse and SmithDB are two **independent, parallel** ingestion+query backends for
the same logical run/trace data, toggled by orthogonal booleans:
`clickhouse.enabled`, `smithdb.enabled`, `smithdb.langsmith.ingestion.enabled`,
`smithdb.langsmith.query.enabled`. `templates/validate.yaml` only hard-requires
`clickhouse.enabled: true` while `smithdb.langsmith.migration.enabled: true` (the
one-shot backfill Job reads ClickHouse's existing history and writes it into
SmithDB); outside of an active migration, running SmithDB-only
(`clickhouse.enabled: false`) is an explicitly supported end state. The chart's own
`docs/GET-CLICKHOUSE-READS.md` documents the staged cutover for an install with real
existing trace history (this cluster has one):

1. `smithdb.enabled: true` + `smithdb.langsmith.ingestion.enabled: true` — **dual
   writes** to both ClickHouse and SmithDB, nothing reads SmithDB yet. Safe,
   additive, no cutover risk.
2. `smithdb.langsmith.migration.enabled: true` — one-shot Job backfills
   ClickHouse's historical trace data into SmithDB (needs `clickhouse.enabled: true`
   and its own `taskdb` Postgres, both chart-bundled for this step).
3. `smithdb.langsmith.query.enabled: true` — reads now come from SmithDB.
4. Watch each workspace's **Settings → Deprecated API Usage** until no caller still
   reads ClickHouse directly; set `CLICKHOUSE_QUERY_ENABLED=false`; confirm zero
   ClickHouse reads for 7 consecutive days via the chart's `get_clickhouse_reads.sh`
   or **Settings → Instance**.
5. Only then `clickhouse.enabled: false`.

This is why dual-write-first (not an immediate cutover) is the only sane order on an
install with real history — steps 2-5 above are a documented follow-up, not something
to rush.

**Fleet's footprint, for comparison:** every Fleet component (`apiServer`, `queue`,
its own dedicated `postgres` and `redis` StatefulSets) ships with `resources: {}` in
the chart's own `values.yaml` — no explicit request/limit. On this cluster, that means
each of Fleet's 4 pods gets whatever `k8s_bootstrap`'s namespace `LimitRange` injects
as its default (100m CPU / 256Mi memory request, 1 CPU / 1Gi limit) — **400m CPU /
1024Mi memory total**, confirmed via a real `helm template` dry-run against this
cluster's actual values files, not assumed from the chart's docs.

**Combined headroom check, done for real (not assumed) via `helm template` + live
node data, 2026-12-10:**

| | CPU requested |
|---|---|
| Cluster allocatable (3 × 8500m) | 25500m |
| Currently requested (live, `oc describe node`) | 24259m |
| **Free right now** | **1241m (1.24 vCPU)** |
| SmithDB, `unified`/`small` tier (rendered, not estimated) | 4000m |
| Fleet, all 4 pods (rendered, LimitRange defaults) | 400m |
| **Combined need** | **4400m** |
| **Shortfall** | **≈3159m (3.16 vCPU)** |

Memory is not the constraint (≈33.7Gi free of ≈102.4Gi allocatable; SmithDB+Fleet
need only ≈17Gi) — this is purely a CPU-request problem.

**Trim candidates checked, and why most don't actually help:**
- `langsmith-queue`'s 2nd replica (1000m) is HPA-driven by real current CPU
  utilization (`105%/50%` target in `oc get hpa`), not a static over-provision —
  forcing it down would degrade an actively-loaded component, which is exactly the
  destabilization this pass was told to avoid.
- The `langsmith-standalone-insights-*` pods (400m total) looked like a free trim at
  first glance (`insights.enabled: false` in `values-v18.yaml`), but they're actually
  rendered by `engine.enabled: true` (the shared `engineInsightsAgent` deployment
  backs Engine too, under the same `standalone-insights` name prefix) — Engine was a
  deliberately-enabled feature earlier this session; killing its backing store isn't
  a safe trim either.
- Everything else in the `langsmith` namespace is already single-replica (this
  module's own prior sizing passes already trimmed the chart's 3x defaults down to
  1-2 — see `SESSION_LOG.md`'s Tier 1 entry) — there is no further "obvious"
  over-provisioning left to cut.
- Roughly 8 of the cluster's 24.26 vCPU requested total is OpenShift's own
  control-plane/system components (not in the `langsmith` namespace at all) — not
  something this module manages or should trim.

**Conclusion: does not fit, even after reasonable trims, without one of:**
1. Running SmithDB's `unified` pod well below the chart's documented `small`-tier
   minimum (an explicit `smithdb.unified.deployment.resources` override, which the
   chart supports per its README — "Explicit component resources... replace the tier
   values") — real risk of probe failures/instability under real ingestion load,
   which is the exact failure mode this pass was told to avoid forcing.
2. Adding real cluster capacity (bigger VM size or an additional worker node) — this
   module deliberately defaults to `Standard_D16s_v3` for subscription-quota reasons
   (see root `CLAUDE.md`'s design-decision notes) and the "separate VM as an
   additional OCP worker" option was explicitly scoped as fallback-only, not
   something to provision without being asked directly.

**Decision as of this snapshot: not enabled.** Neither SmithDB nor Fleet was turned
on — the ~3.16 vCPU shortfall was too large to close safely with in-namespace trims
alone, and forcing it via a sub-minimum SmithDB override risked exactly the
crash-loop this pass was told to avoid. **This decision was revisited and reversed
later the same day — see §5c.**

## 5c. SmithDB + Fleet — final decision: enabled, data-loss accepted, SmithDB sizing deferred (2026-12-10)

**The user's updated, explicit decision changed the plan in §5b materially: this is
a POC, and they are explicitly okay losing ClickHouse's existing trace history. The
careful staged dual-write → one-shot migration → 7-day-validation cutover §5b
describes was deliberately skipped — not an oversight, a conscious choice given this
context.** What actually happened, in order:

1. **ClickHouse disabled directly** (`clickhouse.enabled: false`), no migration Job,
   no dual-write, accepting loss of its existing trace history. Confirmed
   `templates/validate.yaml` is fine with this combination: it only hard-requires
   `clickhouse.enabled: true` while `smithdb.langsmith.migration.enabled: true` —
   with migration left `false`, the only remaining guard is "at least one ingestion
   backend, at least one query backend enabled," which SmithDB alone satisfies.
2. **A full CPU-request audit** (`oc adm top pods` vs. every component's
   `requests.cpu`, live, not guessed) found real trim room across the namespace —
   Postgres 2000m→750m, Redis 2000m→300m, RustFS 500m→150m, `engineInsightsAgent`
   Postgres 100m→50m, plus explicit trims on `backend`/`platformBackend`/
   `ingestQueue`/`operator`/`aceBackend`/`frontend`/`playground` — while explicitly
   **not** touching `langsmith-queue`/`langsmith-listener`, which were already
   genuinely CPU-starved and crash-looping pre-existing (confirmed via `oc describe
   pod` "Liveness probe failed: command timed out" against real usage exceeding
   their limit) — trimming those further would have made a real, pre-existing
   instability worse, not better.
3. **SmithDB's metastore Postgres carved out of the existing chart-bundled app
   Postgres** (new database + role on `langsmith-postgres-0`, not a dedicated
   instance) — lowest-effort, matches the resource-constrained environment, per
   explicit instruction. A new RustFS bucket (`smithdb`) backs its object store.
4. **Two separate SCC/ServiceAccount admission gaps found and fixed** — see
   `SCC_PATTERNS.md`'s SmithDB section for both (the migration Job's chart-bug
   empty `serviceAccountName`, and the `unified` Deployment's own `fsGroup: 1001`
   rejection) and the new `kubernetes_cluster_role_binding.langsmith_smithdb_deployment_privileged`
   Terraform resource.
5. **Fleet enabled**, and hit a real CPU-starvation crash loop of its own
   (apiServer/queue restarting on startup-probe timeouts, ~1329m real usage against
   a 1-CPU limit) — fixed by raising `fleet.apiServer`/`fleet.queue`
   `resources.limits.cpu` to 2000m with `startupProbe.failureThreshold: 30`. A
   second-order bug surfaced from that fix: setting only `limits.cpu` with no
   explicit `requests.cpu` makes Kubernetes default the request to equal the
   limit — silently consuming 4000m of scheduling headroom instead of the intended
   400m (LimitRange default) and starving SmithDB out of scheduling entirely. Fixed
   by adding explicit `requests.cpu: 500m` alongside the `2000m` limit for both.
6. **A stale-ReplicaSet fragmentation issue** from an earlier *failed* `helm
   upgrade` attempt (Helm doesn't auto-rollback without `--atomic`) left old,
   never-healthy pods holding node-level CPU reservations alongside the new
   revision's pods — fixed by manually scaling the stale ReplicaSets to 0.

**Current status (2026-12-10), documented clearly rather than left ambiguous:**
- **Fleet: fully healthy.** `apiServer`/`queue` both `1/1 Running`, 0 restarts,
  confirmed via logs (not just pod status) — the "could not reach the agent
  runtime"/"503 Service Unavailable" errors reported live during this rollout are
  resolved.
- **SmithDB: was blocked on memory, not CPU — scheduled on its own once headroom
  freed up, now `Running` and stable.** SmithDB's `unified`/`small` tier (the
  chart's **smallest documented tier**) requires **4000m CPU / 16Gi memory**
  per pod (confirmed via `helm template`, not estimated). At the time this was
  first diagnosed, CPU technically fit on one node (master-1, ~3.7 vCPU free) after
  the Fleet request fix, but memory did not fit anywhere: measured free memory per
  node was master-0 ≈8.4Gi, master-1 ≈15.0Gi, master-2 ≈5.7Gi against a ~34.9Gi
  allocatable per node — the best case was short of SmithDB's 16Gi floor by roughly
  1Gi, so the pod sat `Pending` and the decision at the time was to leave it that
  way rather than squeeze a memory-trim pass out of the live cluster. **As of
  2026-12-10, confirmed via `oc get pods -n langsmith -o wide`: the pod is
  `1/1 Running` on master-1, 0 restarts, 60+ minutes stable** — enough memory freed
  up elsewhere on master-1 (most likely as other components' pods settled after the
  chart-version rollout below) for the scheduler to place it without any manual
  intervention. This was not a forced fix — no resources were trimmed or overridden
  to make it fit; it scheduled on its own. Worth revisiting at the next full
  teardown + fresh rebuild whether to size the node pool with this headroom in mind
  up front, rather than relying on this margin again, but it is no longer an open
  blocker.
- **SmithDB's arrival surfaced a new, distinct finding: `queue`/`listener` CPU
  contention, substantially mitigated but not fully resolved.** "Converged
  cleanly" above was not the complete picture — once SmithDB landed on
  master-1 and the namespace settled into running SmithDB + Fleet + Insights
  simultaneously, `langsmith-queue` (both replicas) and `langsmith-listener`
  started crash-looping. Root-caused via `oc logs`/`oc describe pod`/`oc adm
  top`, not guessed: all 3 nodes were sitting at **88-99% real CPU usage**
  against only **8.5 allocatable vCPU per node**; `queue`/`listener` each had
  `limits.cpu: 2000m` but no explicit `requests.cpu` sized to real usage, so
  under node-wide contention their CFS share was too thin. Both components run
  an **exec-based liveness probe** (`saq ... --check`, needs to fork a fresh
  Python interpreter) with a 60s timeout — under CPU throttling that probe
  couldn't complete in time, so kubelet killed the container
  (`exitCode: 0`/`"Completed"` — a graceful SIGTERM-driven restart, **not**
  OOMKilled, confirmed no OOM/eviction events anywhere in the cluster).
  Restarts recurred roughly every 8-10 minutes per pod before the fix.

  **Fix applied (`values-v18.yaml`):** explicit `requests.cpu: 1500m`/
  `limits.cpu: 3000m` for both `queue` and `listener` (sized toward observed
  real usage, up to ~2176m on one `queue` replica), plus a loosened
  `livenessProbe` (`timeoutSeconds: 90`, `failureThreshold: 8`) so transient
  throttling doesn't trip a false-positive restart. **Verified via a
  ~73-minute post-upgrade watch, not just `--wait` exit status:** the
  `listener` replica and one `queue` replica (both scheduled onto master-2
  that rollout) ran the entire window at 0 restarts — fully stable. The other
  `queue` replica (master-0, the more CPU-saturated node) still restarted 4
  times in that window — **roughly once per 18 minutes, a ~2x improvement
  over the pre-fix baseline, but not a full resolution.**

  **This is a genuine remaining node-capacity limit, not a flaw in the fix —
  explicitly not chasing a per-replica resource override to fully eliminate
  it.** Same judgment call as the SmithDB memory floor above: report the real
  numbers, don't force a trim on the live cluster to squeeze out the last bit
  of margin. This is one more concrete data point for the next full
  teardown + rebuild's sizing work — SmithDB + Fleet + Insights all running
  together on 3 nodes with only 8.5 allocatable vCPU each leaves too little
  real headroom, independent of any single component's own request/limit
  tuning. See `SESSION_LOG.md` §12's dated update for the chronological
  narrative.
- **Everything else in the namespace converged cleanly** after the chart-version
  surprise below, confirmed pod-by-pod and via logs, not just `--wait` exit status.

**One more thing worth flagging for whoever picks this up next:** the `helm
upgrade` that enabled SmithDB/Fleet was run with an unpinned `~0.18.0` chart
version range, which silently resolved to **0.18.23** instead of the **0.18.10**
every prior revision had actually run (`helm history` confirms the jump). This
caused more simultaneous ReplicaSet churn across the namespace than a values-only
change would have, and briefly destabilized `langsmith-host-backend` mid-rollout
(self-recovered, not a lasting issue). `0.18.23` — the version now actually live and
verified stable except for the SmithDB memory item above — is kept as the pin going
forward rather than rolled back, since another live upgrade "to fix the version"
would be strictly more disruptive than being deliberate about the one already
running. See `CLAUDE.md`'s "Chart versioning" section and `helm/scripts/deploy.sh`'s
`CHART_VERSION` default.

## 5d. Open design questions (carried over from the retired `TERRAFORM_CLEANUP_PLAN.md`)

These two were flagged by a one-time code-quality audit and never resolved; they
involve modules that are still live (unlike the already-deleted standalone
datastore modules, which made the audit's other findings about them moot). Worth a
live check before either is acted on:

- **`infra/modules/scc/` may be entirely vestigial.** It creates a custom,
  restrictive `SecurityContextConstraints` (`langsmith-scc`, `MustRunAsNonRoot`)
  plus a ClusterRole/ClusterRoleBinding granting it to a ServiceAccount named
  exactly `"langsmith"`. Nothing else in this codebase creates a ServiceAccount
  with that exact name — every real admission problem this module has actually hit
  was solved by granting the **built-in `privileged`** SCC to the chart's real
  per-component ServiceAccounts instead (all bound directly in `infra/main.tf`, not
  via this module). This suggests `scc` predates the "all bundled services, grant
  `privileged` everywhere" design that actually shipped. **Before removing it**,
  confirm live (`oc get scc langsmith-scc -o yaml`, and whether any pod's
  `spec.serviceAccountName` is actually `langsmith` on a built cluster) that it's
  truly unused — don't remove on code-reading inference alone.
- **Two Route-creation paths may be pointed at the same hostname.**
  `infra/modules/dns/main.tf` creates an OpenShift `Route` (`langsmith`) with its
  own hostname/TLS/cert-manager-issuer config. Separately, `values-v18.yaml`'s
  `route.enabled: true` has the LangSmith chart create and own **its own** Route —
  confirmed as the module's actual, working ingress path per
  `E2E_WALKTHROUGH.md`/`LANGSMITH_INSTALL.md` (`kubectl get route -n langsmith` is
  the documented verification step). If both create a Route with the same
  `metadata.name`/`spec.host` in the same namespace, either one was effectively
  abandoned in practice (the `dns` module predates the chart's own `route.enabled`
  convention) or there's a live ownership conflict nobody has hit yet. Needs a live
  check (`oc get route -n langsmith`, comparing both Routes' names/hosts/owners)
  before deciding whether to remove `module.dns`'s Route, rename it to a
  non-colliding hostname, or confirm it's already dead code.

## 5. Known structural limitations

Pulled from `CLAUDE.md`'s existing design-decisions list — not re-derived, and nothing
new was found while reading the code that isn't already captured there or in §3 above:

- **Single-VM resilience model** — accepted "fails rarely, recovers via
  snapshot/redeploy," not real multi-VM HA. Don't add multi-VM failover without
  confirming the ask changed.
- **No air-gapped mode** — LangSmith's license/billing check needs egress to
  `beacon.langchain.com` and can't be disabled in a normal self-hosted install.
- **VM size is a tight fit, not comfortable headroom** — `Standard_D16s_v3` (the code
  default) vs. the originally-planned `Standard_D32s_v5` (zero quota in this
  subscription); the live `.tfvars` actually runs `Standard_D32s_v3` — see
  `E2E_WALKTHROUGH.md`'s Prerequisites section.
- **Real DNS, not `nip.io`** — `dns_zone_name` doubles as the cluster's `base_domain`
  and must be a zone you actually control; there is no zero-config DNS path in this
  design (unlike the stale architecture doc this file replaces claimed).
- **Datastore decision resolved to Tier 1** — see §4; the standalone Apply-3 datastore
  modules were torn down, not left idle.
