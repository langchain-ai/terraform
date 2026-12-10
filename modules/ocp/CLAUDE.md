# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Terraform + shell tooling that builds a **3-node compact OpenShift cluster** (three
KVM guests, each control-plane+worker — not Single Node OpenShift; the module's
internal naming and some comments still say "SNO" in places as a holdover from an
earlier single-node design, but it has not been single-node since the 2026-10-23
rebuild, confirmed live via `oc get nodes`) on a nested-virtualization Azure VM
("simulated baremetal"), then bootstraps namespaces, in-cluster datastores, and
cert-manager for a self-hosted LangSmith POC. As of this session's work, the
top-level `*.md` docs have been brought up to date (`README.md` is now a short
landing page, `E2E_WALKTHROUGH.md` is the current build guide, `TEARDOWN.md`/
`TROUBLESHOOTING.md`/`QUICK_REFERENCE.md` describe the real module) — they are no
longer "Coming Soon" stubs. `SESSION_LOG.md` (chronological build/debug log with
every bug hit and its root cause) and the comments in the `.tf` files remain the most
granular, blow-by-blow source of truth for anything the guides summarize.

`infra-parallel-a/` and `infra-parallel-b/` are ad hoc copies of `infra/` (different
`terraform.auto.tfvars`, own `generated/`) used to run parallel builds without state
collisions — not separate modules. Changes to module code under `infra/modules/` need
to be mirrored there manually if those copies are still in use.

## The three-apply sequence (do not try to collapse this)

Terraform resolves provider configuration before any resource in the same `apply` runs.
Because the cluster's kubeconfig is a *file* written by a `null_resource`
(`infra/modules/k8s-cluster`, SSH-driven), not a provider-native attribute like AKS's
`kube_config`, the `kubernetes`/`helm` providers can't consume it until a **later**
apply. Same reasoning applies to cert-manager's `ClusterIssuer` — it needs CRDs that
only exist once an earlier apply has actually run. (The Altinity ClickHouse operator
used to be a second example of this — its CRs needed CRDs from its own Apply-2 Helm
release — but the operator itself was removed outright on 2026-12-10; see §5c in
ARCHITECTURE.md and the module-layout note below.)

```bash
cd infra
terraform init

# Apply 1 — host + cluster (SSH-drives infra/scripts/00-05-*.sh on the VM)
terraform apply -target=module.azure_host -target=module.k8s_cluster

# Apply 2 — everything downstream of a running cluster (namespaces, SCC, secrets,
# DNS, cert-manager)
terraform apply

# Manual: apply the Let's Encrypt ClusterIssuer (deliberately not Terraform —
# kubernetes_manifest needs cert-manager's CRDs at *plan* time)
KUBECONFIG=./generated/kubeconfig LETSENCRYPT_EMAIL=you@example.com \
  ../helm/scripts/apply-cluster-issuer.sh

# Apply 3 — Tier 1 decision (2026-12-09, permanent): the standalone postgres/redis/
# minio/clickhouse modules this step used to apply were deleted outright on
# 2026-12-10 (see SESSION_LOG.md) — the chart manages its own bundled Postgres/
# Redis/RustFS inside the `langsmith` namespace instead, and ClickHouse itself is
# disabled in favor of SmithDB (see ARCHITECTURE.md §5b/§5c). This step is now a
# no-op for datastores; k8s_bootstrap's postgres/redis/minio namespaces and SCC
# bindings from Apply 2 are left in place regardless (cost nothing idle). The
# clickhouse namespace and the Altinity ClickHouse operator release were removed
# outright on 2026-12-10, not just left idle — see §5c in ARCHITECTURE.md.
terraform apply

# Deploy LangSmith via Helm — see LANGSMITH_INSTALL.md §3 for the actual command
# (pin the exact chart version, not a `~` range — see "Chart versioning" below).
# `helm/scripts/deploy.sh` predates the all-bundled values-vNN.yaml convention and
# is NOT the path actually used for this install; see its own header comment.
```

Never run a bare `terraform apply` expecting it to converge in one shot on a fresh
environment — it won't, by design (see comments at the top of `infra/main.tf`).

## Module layout (`infra/modules/`)

- **`azure-host`** — resource group, VNet/subnet, NSG (rules split by IPv4/IPv6 —
  mixing address families in one `azurerm_network_security_rule` is rejected by Azure),
  public IP, data disk for the KVM pool, `api./api-int./*.apps.` DNS A records.
- **`k8s-cluster`** — one `null_resource` drives the whole SSH bootstrap
  (`infra/scripts/00-05-*.sh`), then scp's back `kubeconfig` + `kubeadmin-password`.
  The SSH private key is materialized to disk via `local_sensitive_file` (not
  `local_file`) so it never lands in the `.tfstate` plan diff; content is
  `trimspace()`'d and re-terminated with exactly one newline because OpenSSH rejects a
  key file with no trailing newline, and shell `$(cat ...)` substitution silently
  strips it.
- **`k8s-bootstrap`** — namespaces (`postgres`/`redis`/`minio`/`langsmith`),
  per-namespace `ResourceQuota`+`LimitRange`, default-deny `NetworkPolicy` (opened only
  to the `langsmith` namespace + self), the **Rancher local-path-provisioner** as the
  default `StorageClass` (this cluster ships with none — every PVC sat
  `FailedScheduling` otherwise; needs the built-in `system:openshift:scc:privileged`
  SCC bound to its own service account, plus `runAsUser: 0` on its helper pod to get
  admission to actually pick that SCC), and cert-manager (Helm; `ClusterIssuer`
  deferred to the script above). The `postgres`/`redis`/`minio` namespaces themselves
  are kept even though the standalone modules that used to populate them are gone (see
  below) — they cost nothing idle and would just need reinstalling for a future Tier
  2/3 test. **The `clickhouse` namespace and the Altinity ClickHouse Operator (Helm)
  install that used to live here were both removed outright on 2026-12-10** (not left
  idle like the others) — `oc get namespace clickhouse` returns NotFound; see §5c in
  ARCHITECTURE.md for why, and don't re-add either without confirming that decision has
  changed.
- **`postgres` / `redis` / `minio` / `clickhouse` modules — deleted 2026-12-10.** These
  used to be plain `Deployment`/`StatefulSet` + `Service` + `Secret` resources
  (deliberately not community Helm charts — Bitnami's 2025 catalog changes moved
  pinned images behind a paid tier / `bitnamilegacy`; upstream MinIO was archived in
  2026 in favor of a licensed product) backing a Tier 2/3-style standalone-datastore
  test. Once the Tier 1 decision (chart-bundled Postgres/Redis/RustFS, ClickHouse
  replaced by SmithDB) became permanent, these were torn down live and their module
  directories deleted outright — not just commented out. See `infra/main.tf`'s Apply-3
  comment and `SESSION_LOG.md` for the removal record; don't re-add a Bitnami or
  `minio/minio` chart here if a Tier 2/3 test is ever revisited — write a plain
  StatefulSet instead, per the original (now-removed) modules' own reasoning.
- **`scc`, `secrets`, `dns`** — configure providers from the root module's default
  `kubernetes`/`helm` blocks (`infra/main.tf`), unlike every apply-3 datastore module
  and `k8s_bootstrap`, which configure their own provider directly from
  `module.k8s_cluster.kubeconfig_path`. Root-level providers read
  `var.kubeconfig_path` (default `./generated/kubeconfig`), which doesn't exist yet on
  a true first-ever apply.

## Design decisions worth knowing before "fixing" something

- **VM size defaults to `Standard_D16s_v3`, not `Standard_D32s_v5`.** The build
  subscription had zero `Dsv5` quota with no self-service increase path; `D16s_v3` is a
  tight fit for 3 OCP nodes plus the chart-bundled Postgres/Redis/RustFS, SmithDB, and
  Fleet — this session's CPU-request audit trimmed several components' requests for
  exactly this reason. SmithDB's 16Gi-memory floor (the chart's smallest tier) briefly
  didn't fit live memory headroom on any node and sat `Pending`, but it has since
  scheduled on its own as other components' memory usage settled — confirmed `Running`
  on master-1, 0 restarts, stable as of 2026-12-10. The margin is thin, not
  comfortable — see `ARCHITECTURE.md`'s SmithDB section for the real numbers.
- **Real DNS via an existing Azure DNS zone, not `nip.io`.** `enable_dns_record`
  defaults `true`; `dns_zone_name` doubles as the cluster's `base_domain` and must be a
  zone you actually control.
- **Let's Encrypt HTTP-01, not DNS-01** — avoids needing a stored Azure AD
  service-principal secret on a bare VM with no OIDC Workload Identity to federate
  against.
- **No air-gapped mode** — LangSmith's license/billing check needs egress to
  `beacon.langchain.com` and can't be disabled in a normal self-hosted install, so
  plain internet egress is used instead of registry mirroring.
- **Single-VM resilience model** — accepted "fails rarely, recovers via
  snapshot/redeploy," not real HA. Don't add multi-VM failover without confirming the
  ask changed.
- **`api`/`api-int` use a floating VIP (`platform: baremetal` + `apiVIPs`/`ingressVIPs`
  in `install-config.yaml`), managed by OpenShift's own keepalived — not hand-rolled,
  and not optional complexity to strip out.** `master-0` plays a dual role (bootstrap +
  rendezvous host, and the module's sole externally-reachable node), and without a VIP,
  `api-int` resolved straight to master-0's own address. That created a real
  circular dependency: master-0's bootstrap teardown needs `api-int:6443` reachable to
  proceed, but the permanent apiserver behind that address only comes up after
  master-0 reboots onto its installed disk — which itself waits on bootstrap teardown
  succeeding. The VIP (a `keepalived-master-0` pod in `openshift-kni-infra`) breaks
  that cycle by giving `api-int` an address that isn't tied to master-0's own boot
  state. See `SESSION_LOG.md` §8 for the full diagnosis. Don't "simplify" this back to
  a bare per-host address for a single-VM setup — that is exactly the configuration
  that deadlocks.
- **`infra/main.tf` pins `hashicorp/kubernetes` to exactly `2.38.0`, not a `~>`
  range — this looks like an anti-pattern next to every other provider's range in
  the same file, but isn't one.** It's a deliberate response to a real "Unexpected
  Identity Change" failure when state written under 2.38.0's newer resource-identity
  schema was read back by an older provider version (see `SESSION_LOG.md` §7). Don't
  loosen this to `~> 2.38.0` or similar as a routine "modernize the version
  constraints" pass without first confirming no in-flight state predates 2.38.0's
  schema.

## Secrets and state

- `infra/pull-secret.txt`, `infra/.pg_password`, `infra/.api_key_salt`,
  `infra/.jwt_secret`, `infra/.license_key`, `infra/.admin_password`,
  `infra/.admin_email`, `**/helm/values/langsmith-values*.yaml`,
  `**/values-overrides.yaml`, `*.tfvars` (except `.example`), kubeconfig/kubeadmin
  files, and `**/.ssh_key` are all gitignored — never commit real values for these.
- `terraform.tfstate*` files are gitignored but may currently exist untracked/staged in
  a working copy of this repo; treat any `*.tfstate*` or `pull-secret.txt` you see on
  disk as live secret material, not sample data — don't cat their contents into chat
  output or commit messages.
- Configure a real backend from `infra/backend.tf.example` (S3 or S3-compatible) before
  any apply that matters — the example ships commented out.

## Chart versioning

**Pin an exact chart patch (e.g. `0.18.23`), never a `~`/`^` range, for any
install/upgrade** — a `~0.18.0` range silently resolved to a newer patch than what was
actually running on 2026-12-10, causing more simultaneous rollout churn than intended
and briefly destabilizing an unrelated component mid-upgrade. `0.18.23` is the
version actually live and verified stable on this cluster as of that date (see
`helm/scripts/deploy.sh`'s `CHART_VERSION` default and `SESSION_LOG.md` for the full
incident). `LANGSMITH_INSTALL.md` §3 has the exact, current install/upgrade command;
use that, not `helm/scripts/deploy.sh`, for the all-bundled values-vNN.yaml
convention this module actually uses.
