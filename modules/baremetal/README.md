# Reference example: LangSmith with SmithDB on self-managed Kubernetes

**Status: Example.** Tested on kubeadm and k3s. Not a supported deployment path.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/overview-dark.png">
  <img alt="What you give: terraform.tfvars, the secrets file from make setup-env, and optionally your own Postgres, Redis or S3 by Secret. make apply, by Terraform: the values module computes sizes and Helm values with no cluster, the budget gate refuses a plan that outgrows the nodes, and Terraform sets SmithDB and sandbox node labels and taints, installs Envoy Gateway, MetalLB, storage and pod metrics, the datastores chart (two Postgres, Redis, RustFS and its buckets), every store's Secret and smithdb-config, and optionally KEDA, CloudNativePG, OpsTree, cloudflared, the Sandboxes' JuiceFS store and a ClickHouse migration. make deploy, by Helm: init-values writes helm/values from Terraform's outputs, then the LangSmith chart with SmithDB, then the stream routes with no timeout." src="diagrams/overview-light.png">
</picture>

## What this example is, and what it is not

- It **is** one tested way to run self-hosted LangSmith with SmithDB (and, for a migration, ClickHouse beside it) on an existing Kubernetes cluster,
  with no cloud provider. Terraform deploys what a cloud would otherwise provide, then Helm installs LangSmith.
- It is **not** an installer that LangChain supports, and it is **not** a production blueprint. The sizes, IP addresses
  and settings in it are examples to adapt.
- **Support boundary:** LangChain supports the LangSmith application under your agreement. You own every layer this
  example adds: load balancing, ingress, storage, Postgres, Redis, object storage, backups and upgrades.

## What LangSmith needs, and how this example meets it

| Need | This example | For production |
|---|---|---|
| LoadBalancer IPs | MetalLB (L2): one dedicated IP for the gateway, a pool for other Services | your existing load balancer (BGP, F5, kube-vip) |
| Ingress | Envoy Gateway (Gateway API), 60 s route timeout | your ingress controller or Gateway, through the chart's `ingress` or `gateway` values |
| Volumes | local-path: node-local, no replication | a replicated StorageClass (Ceph, Longhorn, SAN CSI) |
| Postgres (LangSmith and SmithDB metastore) | one pod each | managed or HA Postgres with point-in-time recovery, through `postgres.external` and `smithdb.config.metastore` |
| Redis | one pod | managed or HA Redis or Valkey, through `redis.external` |
| S3-compatible storage | one RustFS pod (SmithDB data and payload blobs) | a replicated object store (Ceph RGW, an enterprise S3, AWS S3) |
| Pod metrics for autoscaling | metrics-server | your cluster's metrics-server |
| Autoscaling for agent deployments (only with LangSmith Deployments) | KEDA | your cluster's KEDA |
| TLS | none by default; an optional HTTPS listener (`gateway_tls_secret`) or Cloudflare Tunnel | TLS at your load balancer or Gateway |
| Backups | not covered | metastore and bucket backups taken at the same point in time |

What carries over to any Kubernetes deployment, whatever you swap: the Helm values layering, the SmithDB settings
([SMITHDB.md](SMITHDB.md)), the sizing method ([SIZING.md](SIZING.md)) and the checks in
[TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Tested

| Distribution | Kubernetes | Runtime | CNI | Nodes | Chart | Tested |
|---|---|---|---|---|---|---|
| kubeadm on Ubuntu 22.04 | v1.36.5 | containerd 2.4.1 | Calico v3.33.0 | 4 (1 control plane, 3 workers) | langsmith 0.17.11 (app and SmithDB 0.17.38); earlier load tests on 0.17.6 | install, upgrade, deploy, load test, blob offload, an agent deployment |
| k3s | v1.34.5+k3s1 | containerd (k3s) | flannel (k3s) | 5 (1 amd64 server holding all state, 4 arm64 agents with 16K pages, so SmithDB is pinned to the server) | langsmith 0.17.20 | SmithDB-only install, load tests to saturation, an hour's soak with every trace stored, blob expiry applied |

On a k3s cluster on 2026-11-01, Sandboxes and an external object store also ran, passing a design rate of 95 traces/s,
with one module per store, before the datastores chart and the later taint changes.

[What you get](#what-you-get) says, layer by layer, what is proven on a cluster and what by the plan tests only.

Add-ons as tested: MetalLB 0.16.1, Envoy Gateway v1.9.2, metrics-server chart 3.14.0, KEDA 2.21.0.

**Other distributions need changes.** k3s ships servicelb, local-storage and metrics-server by default
([packaged components](https://docs.k3s.io/installation/packaged-components)), which collide with the MetalLB, local-path
and metrics-server this example installs: start k3s with `--disable servicelb --disable local-storage --disable
metrics-server --disable traefik` (Traefik would otherwise take a MetalLB address), or keep `--disable traefik` only and set `install_metallb`, `install_local_path` and `install_metrics_server` to `false`
to use k3s's own (covered by plan tests, not yet run live). k3s's own `local-path` class is reclaimPolicy Delete,
which `make plan` refuses for the datastores: give `storage_class` a copy of it with `reclaimPolicy: Retain`. RKE2
ships its own metrics-server, so the same collision applies there: disable it, or set `install_metrics_server = false`.

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/architecture-dark.png">
  <img alt="Three layers. Cluster add-ons installed by Terraform: Envoy Gateway, MetalLB, local-path, metrics-server and KEDA. The namespace langsmith, installed by the LangSmith Helm chart: frontend, backend, platform-backend, ingest-queue and SmithDB. The namespace langsmith-data, installed by Terraform from charts/datastores: Postgres, Redis, RustFS and SmithDB's metastore, any of which can be external instead. backend uses Postgres, platform-backend Redis, ingest-queue RustFS, SmithDB its metastore." src="diagrams/architecture-light.png">
</picture>

How a trace moves through it, every component, and why each piece is there: [ARCHITECTURE.md](ARCHITECTURE.md).
SmithDB specifics and tuning: [SMITHDB.md](SMITHDB.md). Sizing formulas: [SIZING.md](SIZING.md).

## What you get

One module installs every layer a cloud would provide, and each optional layer is one input. The last column says
how far each is proven: on a live cluster, or by the plan tests only.

| Layer | What, and the inputs that change it | Managed by | Proven |
|---|---|---|---|
| Cluster add-ons | metrics-server (for HPAs), local-path StorageClasses (`local-path`, `local-path-retain`); each skipped when the cluster has its own (`install_metrics_server`, `install_local_path` with `storage_class`) | Terraform | installed: live; skipped: plan tests |
| Load balancing | MetalLB in L2 mode: the gateway IP in its own pool (never auto-assigned), a pool for other Services; skipped for the cluster's own load balancer (`install_metallb`) | Terraform | installed: live; skipped: plan tests |
| Ingress | Envoy Gateway (Gateway API): one Gateway, a 60 s request timeout on the chart's route and the LAN route, none on Fleet, Deployments and agent run streams, an optional HTTPS listener (`gateway_tls_secret`); or the cluster's own Gateway (`install_envoy_gateway`, `existing_gateway`), whose listener must allow routes from the `langsmith` namespace and whose timeouts are its own | Terraform + `deploy.sh` | the Gateway: live; HTTPS, an existing Gateway: plan tests; stream routes: not yet run |
| Public access (optional) | Cloudflare Tunnel connector (`cloudflared`, 2 replicas) | Terraform | plan tests |
| Datastores | Postgres 18 ×2 (LangSmith, SmithDB metastore), Redis 7, RustFS (S3 API) with buckets, blob storage on by default with the cloud modules' expiry (`blob_storage_ttl_days`): one release of the local chart [charts/datastores](charts/datastores/README.md), as StatefulSets or through operators (`datastore_runtime`); each can be an external one instead (`<store>_source`) | Terraform + Helm | live with one module per store, the layout before this chart, and with an external object store (2026-11-01, k3s); as this chart, plan tests and `helm template` in both runtimes |
| Trace store | SmithDB alone by default. For a migration from ClickHouse: the chart's ClickHouse in the cluster, dual ingest, the backfill and the read switch, one Helm change each (`clickhouse_source`, `enable_smithdb`, `smithdb_*_enabled`, [SMITHDB.md](SMITHDB.md)). SmithDB's tier from the load (`smithdb_tier`) | Terraform + Helm | SmithDB alone: live; ClickHouse and the migration steps: plan tests |
| Secrets | Datastore credentials as Kubernetes Secrets; app secrets in a local `infra/.secrets.env` (mode 600); the first admin's email in `terraform.tfvars` | Terraform + scripts | credentials and the secrets file: live; the email from `terraform.tfvars`: not yet run |
| Application | LangSmith chart on the 0.18 line (line-pinned) | Helm (`deploy.sh`) | 0.17: live; 0.18: not yet run |
| Agent deployments (optional) | KEDA, plus the chart's host-backend, listener and operator (`enable_deployments`) | Terraform + Helm | live |
| Fleet, Insights, Polly, SSO (optional) | the cloud modules' flags (`enable_fleet`, `enable_standalone_insights`, `enable_standalone_polly`, `enable_sso_oidc`) | Terraform + Helm | Fleet, Insights, Polly: plan tests; SSO: not yet tested |
| LLM Gateway (optional) | the chart's `agentGateway` (`enable_llm_gateway`), and `/gateway` on the no-timeout streams route ([below](#llm-gateway-optional)) | Terraform + Helm | plan tests |
| Sandboxes and Engine (optional) | Sandboxes on KVM nodes, JuiceFS on its own Redis and bucket; Engine on them ([below](#sandboxes-and-engine-optional)) | Terraform + Helm | Sandboxes: live once (2026-11-01, k3s, 95 traces/s design rate), before the later taint changes; Engine: plan tests |
| Guardrails | Budget gate: requested CPU, memory and disk checked against your nodes before anything is applied; the `pods` output lists what it counted | Terraform | budget gate: live; `pods` output: plan tests |

## Assumptions

This module is opinionated. It assumes:

- **A working Kubernetes cluster** you can reach with `kubectl`, with at least three schedulable worker nodes. It doesn't
  create the cluster. Tested on kubeadm and k3s; other distributions need the changes under [Tested](#tested).
- **One Layer 2 network** for the nodes, with unused IP addresses outside your DHCP pool: one for the gateway, and a
  range for MetalLB that doesn't include it. MetalLB's speakers find each other on 7946/tcp and 7946/udp: open both
  between nodes on a host firewall (firewalld, ufw), or a failed node's addresses are never taken over.
- **metrics-server skips kubelet certificate checks** (`metrics_server_kubelet_insecure_tls = true`), since kubeadm's
  kubelets serve self-signed certificates. With serving certificates signed by the cluster (`serverTLSBootstrap`), set
  it `false`; a security review will ask.
- **Node-local storage.** local-path volumes are directories on one node's disk: fast (NVMe recommended), but each volume
  is pinned to its node and has **no replication**. Back up Postgres and the object store yourself.
- **Single-instance datastores.** Postgres, Redis and RustFS each run as one pod. That fits evaluation, development and
  small production. For high availability, run managed or HA services and point the chart at them instead
  (`<store>_source = "external"`), or run Postgres and Redis through operators with `datastore_runtime = "operator"`
  and `datastore_replicas = 3`: a primary and two replicas of each, failed over by CloudNativePG and by three Redis
  Sentinels, every replica counted by the budget with its own volume. Volumes stay node-local, so a replica is what
  survives a lost node. RustFS stays one pod.
- **A fresh install of the datastores.** An install made before the datastores became one chart, with a module per store
  (`module.postgres_langsmith` and its siblings), does not upgrade in place: the next apply deletes their namespaces, and with them the claims on
  their volumes, and generates new passwords. Back up the LangSmith and SmithDB Postgres, the JuiceFS Redis and the
  object store first, apply, then restore into the new stores.
- **Containers can open enough files:** containerd `LimitNOFILE=1048576` on every node (the default soft limit of 1,024
  silently breaks the SmithDB disk cache).
- **Memory set aside for what else a node runs.** Kubernetes schedules against what kubelet reports, which counts
  nothing outside it. On a node that also runs other work, set kubelet's `system-reserved` and a memory eviction
  threshold (`eviction-hard=memory.available<…`). Without them a node out of memory has the kernel choose, and it kills
  pod processes first: they score 853 to 1,000 for it, a login session 0.
- **At most three nameservers for kubelet.** It passes on the first three of the node's resolv.conf and warns
  `DNSConfigForming` on every pod there. Give it a file with your LAN's resolvers only (k3s `--resolv-conf`, kubeadm
  `resolvConf` in the KubeletConfiguration), or keep Tailscale from adding its own (`tailscale set --accept-dns=false`).
- **SmithDB is the trace store.** By default it is the only one; `clickhouse_source = "in-cluster"` adds the chart's
  ClickHouse for dual ingest and a backfill ([SMITHDB.md](SMITHDB.md)).

Not covered: building the cluster or its OS, issuing the certificate (TLS ends at the gateway from a Secret you
provide, `gateway_tls_secret`, or in front of it, e.g. with the Cloudflare Tunnel), backups, multi-cluster setups, and high availability for RustFS and the add-ons.

## Prerequisites

| Tool | Version |
|---|---|
| Terraform | ≥ 1.11 |
| kubectl | matching your cluster |
| Helm | ≥ 3.12 (Helm 4 works) |
| python3 | any 3.x (scripts use the standard library only) |
| openssl | any (`make setup-env` generates keys with it) |

A LangSmith Enterprise license key, and cluster-admin access to the target cluster (the module installs cluster-wide
add-ons: MetalLB, Envoy Gateway, metrics-server, local-path).

## Network requirements

The install reaches the internet in three places, each from a different machine:

| From | To | For |
|---|---|---|
| where you run `make` | each chart's repository: `terraform output third_party_charts`, and `https://langchain-ai.github.io/helm` for LangSmith | `make apply`, `make deploy` |
| every node | `docker.io`, `quay.io`, `ghcr.io`, and each third-party chart's registry | images: `terraform output images` lists the module's own; the LangSmith chart's are in [Mirror images](https://docs.langchain.com/langsmith/self-host-mirroring-images) |
| LangSmith's pods | `beacon.langchain.com:443`, unless the license is offline | license verification and usage reporting ([egress](https://docs.langchain.com/langsmith/self-host-egress)); Engine adds its endpoint ([below](#sandboxes-and-engine-optional)) |

**Behind a proxy**, give LangSmith's pods the proxy through `common_env` in `terraform.tfvars`, never as `commonEnv` in
`langsmith-values-local.yaml`: Helm replaces a list whole, so that would drop the entries the module writes there.
`NO_PROXY` must cover the cluster (`.svc`, `.cluster.local`, the pod and Service CIDRs) and an external object store's
endpoint, or LangSmith sends its own datastore traffic to the proxy. The nodes' container runtime takes the proxy
separately (k3s and RKE2 read `HTTPS_PROXY` and `NO_PROXY` from their service's environment file).

**Air-gapped installs are not supported yet.** The module installs metrics-server, MetalLB, Envoy Gateway, KEDA and the
datastore operators from their public repositories, and `make deploy` adds LangSmith's, with no input to point any of
them at a mirror; each chart also pulls controller images the module does not set. A mirror would need every chart in
`third_party_charts` and the LangSmith chart, every image they render (`helm template` each at its version), the
module's `images`, and the LangSmith chart's images. Engine with `engine_intelligence_base_url = ""` is the one piece
already made for no egress.

## Quick start

From `modules/baremetal/`:

```bash
# 1. Describe your cluster
cp infra/terraform.tfvars.example infra/terraform.tfvars
$EDITOR infra/terraform.tfvars        # kube context, nodes, IP range, sizing profile

# 2. Secrets (license key, admin login, generated keys, your object store's keys when the module
#    writes their Secret) -> infra/.secrets.env (the admin email from tfvars when set)
make setup-env

# 3. Cluster add-ons and datastores (with a store of your own and its Secret: see below first)
make init
make plan                             # read the budget output: requests vs your nodes
make apply

# 4. Back up infra/.secrets.env and infra/terraform.tfstate, now and after every apply

# 5. Install LangSmith + SmithDB (writes helm/values/ from Terraform outputs first, as make init-values)
make deploy
```

Step 4 is not optional. `infra/.secrets.env` holds the salt every API key is hashed with and the key every session is
signed with, and `terraform.tfstate` holds the datastore passwords it generated: lose either and every API key, login
and datastore connection has to be remade. Keep both in your secrets manager or an encrypted backup, never in git.
Running Terraform from your own pipeline: keep the state in a remote backend (`infra/backend.tf`) and give the
pipeline the same `TF_VAR_` values `make plan` passes.

**With a store of your own.** `postgres_secret`, `redis_secret`, `smithdb_metastore_secret` and (unless
`object_store_secret_managed = true`) `object_store_secret` are Secrets you create in the `langsmith` namespace, which
the same apply creates. On the first install, create the namespace alone, then your Secrets, then everything:

```bash
make apply ARGS="-target=kubernetes_namespace_v1.langsmith"
kubectl -n langsmith create secret generic <name> --from-literal=...   # each Secret, with the keys in Configuration
make apply
```

`make deploy` prints the URL when every component is ready. Log in with `langsmith_admin_email` (or, when it is empty,
the `INITIAL_ORG_ADMIN_EMAIL` `make setup-env` asked for) and `INITIAL_ORG_ADMIN_PASSWORD` from `infra/.secrets.env`. `make setup-env` also makes the signing JWKS (`langsmith_signing_jwks`), which turns on OAuth login
(`langsmith auth login`), Remote MCP, the LLM auth proxy and sandbox service URLs; keep it with the secrets file, since
the docs require it stable across upgrades.

## Sizing profiles

`sizing_profile` selects both the app sizing and the SmithDB tier. Before anything is applied, the budget gate sums
every pod's requests and rejects a profile that doesn't fit your `cluster_nodes`.

| Profile | App sizing | SmithDB tier | Use for |
|---|---|---|---|
| `minimum` | smallest replicas and requests | minimal | trying it out |
| `lab` | dev | minimal | a small cluster (~18 vCPU, ~48 GiB of workers) with real load |
| `dev` | dev | small (chart tier) | shared dev or staging |
| `production` | production | medium (chart tier) | production |
| `production-large` | production-large | medium (chart tier) | high-volume production |

How to size for a specific workload (traces/s, payload size, users): [SIZING.md](SIZING.md).

## Configuration

All settings are in `infra/terraform.tfvars`; [terraform.tfvars.example](infra/terraform.tfvars.example) shows each one a first install sets and most others, commented.

| Variable | Required | Purpose |
|---|---|---|
| `kube_context` | yes | the cluster's context, required so the module never acts on your current one |
| `kubeconfig_path` | no (`~/.kube/config`) | the kubeconfig that holds it |
| `cluster_nodes` | yes | node names, allocatable CPU/memory/disk and roles, for the budget gate and optional SmithDB node pools |
| `envoy_gateway_lb_ip`, `metallb_addresses` | with `install_metallb` | the gateway's IP (its own pool, needed when the module also installs Envoy Gateway), and a separate range for other LoadBalancer Services. Without both add-ons ours, `langsmith_domain` is required instead |
| `sizing_profile` | no (`minimum`) | see above |
| `langsmith_domain`, `langsmith_url_scheme` | without both add-ons ours | hostname and scheme (default `http://<gateway IP>`) |
| `langsmith_admin_email` | no | the first org admin's email, written to `initialOrgAdminEmail` as on the cloud modules; empty: `make setup-env` asks |
| `gateway_tls_secret` | no | a `kubernetes.io/tls` Secret in the `langsmith` namespace: adds an HTTPS listener for `langsmith_domain` beside HTTP (needs `langsmith_url_scheme = "https"`) |
| `clickhouse_source`, `enable_smithdb`, `smithdb_ingestion_enabled`, `smithdb_migration_enabled`, `smithdb_query_enabled`, `smithdb_migration_parallelism` | no (SmithDB only) | the trace store, with the cloud modules' names (the parallelism is this module's own): ClickHouse in the cluster, dual ingest, the backfill and the read switch, one Helm change each ([SMITHDB.md](SMITHDB.md)) |
| `smithdb_tier` | no (the profile's) | SmithDB's tier (`minimal`, `small`, `medium`) when the load, not the profile, should set it: the medium tier asks 28 cores a query pod at any load |
| `postgres_source`, `postgres_secret` | no (`in-cluster`) | `external`: an external Postgres, through a Secret in LangSmith's namespace with `connection_url` (user:password@host:port/db), and `langsmith-<product>-postgres` for each product; the module builds none |
| `redis_source`, `redis_secret` | no (`in-cluster`) | `external`: an external Redis (`noeviction`), through a Secret with `connection_url` (redis://:password@host:port/0), and `langsmith-<product>-redis` for each product |
| `smithdb_metastore_source`, `smithdb_metastore_secret`, `smithdb_metastore_port`, `smithdb_metastore_tls` | no (`in-cluster`) | `external`: a dedicated, empty external PostgreSQL 18 database, its keys `smithdb_metastore_host`, `_db`, `_user`, `_password` copied into `smithdb-config` |
| `object_store_source`, `object_store_endpoint`, `object_store_region`, `object_store_path_style`, `object_store_buckets`, `object_store_secret`, `object_store_secret_managed`, `object_store_access_key_id`, `object_store_secret_access_key` | no (`in-cluster`) | `external`: an S3-compatible store outside the cluster for SmithDB's bucket and the blob bucket ([below](#an-external-object-store)) |
| `datastore_namespace` | no (`langsmith-data`) | the one namespace every in-cluster store runs in, each named for its instance (`postgres-langsmith`, `postgres-smithdb`, `redis-langsmith`, `redis-juicefs`, `rustfs`), so a shared cluster gets one data namespace per environment beside LangSmith's |
| `datastore_replicas` | no (`1`) | with `datastore_runtime = "operator"`, pods per Postgres and Redis instance: 1, 2 or 3 (a primary and replicas the operator fails over to; Redis adds three Sentinels above 1); the budget counts each with its volume, and the Sentinels and both operators' controllers. Refused above 1 with StatefulSets |
| `datastore_runtime` | no (`statefulset`) | how the in-cluster Postgres and Redis run: `statefulset`, one pod each; `operator`, through CloudNativePG and the OpsTree Redis operator, which the module installs and the budget counts ([ARCHITECTURE.md](ARCHITECTURE.md#datastores-in-each-runtime)) |
| `datastore_requests` | no (the profile's) | CPU (millicores) and memory (MiB) requests for `postgres_langsmith`, `postgres_smithdb` and `rustfs_smithdb` measured under load; limits stay the profile's. On a fixed set of machines the profile's requests reserve what the stores never use |
| `envoy_proxy_node_selector` | no (`{}`) | The nodes the Envoy proxy pods run on. Set with `metallb_l2_node_selector` to the same node, so requests arrive and are proxied on one node |
| `clickhouse_storage_gi` | no (50, the chart's) | the in-cluster ClickHouse's volume when the retained traces set it (docs self-host-scale: about 60 GiB a day of TTL at 100 traces/s); the budget counts it against the node's disk |
| `redis_memory_gi`, `object_store_gi` | no (the profile's) | Redis's memory (request and limit) and the object store's volume when the load sets them ([SIZING.md](SIZING.md), Redis and Object storage): the profile's fixed Redis limit caps the rate every install can take, and the budget counts the volume against the node's disk. A running store keeps its claim |
| `values_local_file` | no (`helm/values/langsmith-values-local.yaml` when it exists) | The values overlay `deploy.sh` applies last. The budget counts the requests and replica floors set there over the sizing file's, so it counts what Helm deploys |
| `install_metrics_server`, `install_local_path` (+ `storage_class`), `install_metallb`, `install_envoy_gateway` (+ `existing_gateway`) | no (all `true`) | skip each add-on a cluster already has; the budget counts only what is installed |
| `enable_sandboxes`, `sandbox_hosts`, `sandbox_source_cidrs`, `sandbox_juicefs_cache_gi` | `sandbox_hosts` and `sandbox_source_cidrs` with `enable_sandboxes` | Sandboxes on KVM nodes ([below](#sandboxes-and-engine-optional)) |
| `sandbox_host_taint`, `sandbox_host_memory_gi` | no (`true`, the chart's 2Gi) | `false` labels the sandbox nodes and leaves them untainted, so a node that also runs LangSmith's stateful pods can host sandboxes; the memory is each sandbox-host pod's request and limit, in GiB ([below](#sandboxes-and-engine-optional)) |
| `sandbox_runtime_source`, `sandbox_namespace`, `langsmith_helm_chart_version` | `langsmith_helm_chart_version`, an exact version, with `external` | the runtime in the langsmith release (`in-cluster`, the default) or in its own `langsmith-sandbox` release and namespace (`external`), named as on the cloud modules ([below](#sandboxes-and-engine-optional)) |
| `enable_engine`, `engine_sandbox_tenant_id`, `engine_intelligence_base_url` | no | Engine, on Sandboxes ([below](#sandboxes-and-engine-optional)) |
| `blob_storage_ttl_days` | no (`{short = 14, long = 400}`) | days before the blob bucket deletes `ttl_s/` and `ttl_l/` payloads, as the cloud modules expire them |
| `envoy_gateway_route_timeout` | no (`60s`) | with this module's Envoy Gateway, the request timeout on the chart's route and the LAN route; Envoy's own default of 15 s cuts off slow trace reads. Fleet, Deployments and LLM Gateway streams have none: with any of them on, `deploy.sh` applies the `langsmith-fleet-streams` route, and the operator writes `0s` on its agent routes (`HTTPROUTE_REQUEST_TIMEOUT` in the agent-deploys example values) |
| `enable_llm_gateway` | no | the LLM Gateway ([below](#llm-gateway-optional)) |
| `enable_deployments` (installs KEDA), `enable_fleet`, `enable_standalone_insights`, `enable_standalone_polly`, `enable_sso_oidc`, `enable_usage_telemetry` | no | features, same flags as the cloud modules; with SSO, `make setup-env` asks the OIDC client ID, secret and issuer, and `deploy.sh` turns basic auth off |
| `enable_cloudflare_tunnel` + `TF_VAR_cloudflare_tunnel_token` | no | public HTTPS through a Cloudflare Tunnel |
| `node_reserved`, `max_request_ratio` | no | budget gate headroom |
| `common_env` | no (`[]`) | environment variables for every LangSmith component, appended to the module's `commonEnv`: a corporate proxy ([Network requirements](#network-requirements)) |
| `*_image`, `*_chart_version` | no | pinned versions |

### An external object store

With `object_store_source = "external"`, SmithDB's segments and the blobs go to `object_store_endpoint`, in the two
buckets of `object_store_buckets`, and the store's keys (`access_key_id`, `secret_access_key`) are copied into
`smithdb-config`. They come from one of two places, chosen by `object_store_secret_managed`:

- `false` (the default): a Secret named `object_store_secret` you create in the `langsmith` namespace before the
  first apply ([With a store of your own](#quick-start)). The keys stay out of `terraform.tfvars` and the environment;
  like every Secret the module copies, they are in Terraform state either way.
- `true`: the module writes that Secret from `object_store_access_key_id` and `object_store_secret_access_key`, which
  `make setup-env` keeps and `make plan` and `make apply` pass as `TF_VAR_`. A pipeline must export both on every
  run; a run without them stops at plan. Changing it from `true` to `false` deletes the Secret the module wrote:
  create yours after that apply, then apply again.

A missing bucket is created, the blob bucket with its expiry. A bucket that exists is left as it is, lifecycle rules
included: on a blob bucket you made, add the two expiry rules yourself (prefixes `ttl_s/` and `ttl_l/`, days from
`blob_storage_ttl_days`), or payloads are kept forever. With Sandboxes, RustFS stays in the cluster for the JuiceFS
bucket alone.

### Helm values layering

`make deploy` passes these files to Helm in order (last wins):

| File | Source |
|---|---|
| `helm/values/values.yaml` | committed base: external Postgres/Redis, ClickHouse off (the trace-store inputs turn it on), gateway on |
| `langsmith-values-overrides.yaml` | Terraform output: hostname, gateway |
| `langsmith-values-admin.yaml` | initial admin email |
| `langsmith-values-sizing-<profile>.yaml` | written from `helm/values/examples/` on every `make init-values`, the file the budget gate counted; never edited (tune in `langsmith-values-local.yaml`) |
| `langsmith-values-<feature>.yaml` | one per enabled feature |
| `langsmith-values-smithdb.yaml` | Terraform output: SmithDB sizing, cache, object store and metastore wiring |
| `langsmith-values-local.yaml` | **optional**, yours: your tuning; start from [langsmith-values-local.yaml.example](helm/values/langsmith-values-local.yaml.example) |

Generated files are gitignored. Secrets never go into values files: `deploy.sh` builds the `langsmith-config` Secret from
`infra/.secrets.env` and passes it to `kubectl` on stdin. Which keys it holds, and where each value comes from, is the
Terraform output `config_secret`: an install that applies the chart with its own Helm or Argo CD makes the same keys.

## Tuning for your workload

The defaults fit a small cluster. Everything that sizes LangSmith for a real workload is a setting you own, in one of
two places, and a redeploy applies it:

| What to tune | Where | Guide |
|---|---|---|
| Overall size: replicas and requests of every service, SmithDB tier | `sizing_profile` in `infra/terraform.tfvars` | [Sizing profiles](#sizing-profiles) |
| Nodes, headroom kept free for the OS, share of capacity pods may request | `cluster_nodes`, `node_reserved`, `max_request_ratio` | [ARCHITECTURE.md](ARCHITECTURE.md#the-budget-gate) |
| Large payloads out of Redis, and the size threshold | `enable_blob_storage`, `blob_storage_min_size_kb` | [SIZING.md](SIZING.md#redis) |
| How long runs stay in Redis (Redis memory) | `config.settings.redisRunsExpirySeconds` in `langsmith-values-local.yaml` | [SIZING.md](SIZING.md#redis) |
| Ingest throughput (workers per pod, pods) | `ingestQueue` in `langsmith-values-local.yaml` | [SIZING.md](SIZING.md#ingest-workers-ingest-queue) |
| Read capacity | `smithdb.query` replicas in `langsmith-values-local.yaml` | [SIZING.md](SIZING.md#reads-smithdb-query) |
| SmithDB memory, cache and scratch volumes, replicas | `smithdb.<component>.deployment` in `langsmith-values-local.yaml` | [SMITHDB.md](SMITHDB.md), [SIZING.md](SIZING.md#smithdb-memory) |
| Any other chart value | `langsmith-values-local.yaml` (applied last, overrides everything generated) | the LangSmith Helm chart's `values.yaml` |
| Request timeout at the gateway | `envoy_gateway_route_timeout` | [TROUBLESHOOTING.md](TROUBLESHOOTING.md#networking-and-ingress) |

Start from the recommended settings in the example values file. Each one carries its reason and the assumption behind
its value:

```bash
cp helm/values/langsmith-values-local.yaml.example helm/values/langsmith-values-local.yaml
$EDITOR helm/values/langsmith-values-local.yaml     # size the values for your load with SIZING.md
make deploy                                          # Terraform settings: make plan && make apply first
```

To tune with confidence, measure: send traces shaped like your production ones (runs per trace, payload sizes) at your
expected rate, and watch Redis memory, the ingest queue backlog, and pod CPU and memory (`kubectl top`). The formulas in
[SIZING.md](SIZING.md) tell you which setting moves which number.

## LangSmith Deployments (optional)

With `enable_deployments = true` (and the Deployments entitlement in your license), `make apply` installs KEDA and
`make deploy` turns on host-backend, listener and operator. Agent deployments then run in the `langsmith` namespace:

- **Image:** build your agent with `langgraph build` (we recommend the Wolfi base: `"image_distro": "wolfi"` in
  `langgraph.json`) and push it to a registry your nodes can pull from. Create the deployment from that image in the UI
  or with the `/api-host/v2/deployments` API (`source: "external_docker"`).
- **Routing:** the operator adds an HTTPRoute per deployment on the module's Gateway, at
  `<LangSmith URL>/lgp/<deployment>`, and KEDA ScaledObjects for the agent and its queue worker.
- **Resources:** with the operator's defaults, each deployment requests about **3.2 CPU and 8.25 GiB**: the agent
  (200m/512Mi), a queue worker (1 CPU/2 GiB), Redis (1 CPU/2 GiB) and a Postgres StatefulSet (1 CPU/3.75 GiB, named
  `lg-<id>`) with a 20 GiB volume on the default StorageClass. `expected_agent_deployments` reserves that much each in
  the budget gate.

## LLM Gateway (optional)

`enable_llm_gateway = true` deploys the chart's `agentGateway`, the
[LLM Gateway](https://docs.langchain.com/langsmith/llm-gateway-self-hosted) (beta, chart 0.17.1 or later). One
LangSmith API key calls models across the providers an organization configures, every call is traced, and spend and
rate policies apply centrally. It uses LangSmith's own Postgres and Redis and adds one Deployment:

| Client format | Base URL |
|---|---|
| OpenAI Chat Completions, Responses | `<LangSmith URL>/gateway/v1` |
| Anthropic Messages | `<LangSmith URL>/gateway` |

Run `make apply` (the budget gate counts the gateway at the chart's requests, 1 CPU and 1 GiB; 250m and 512 MiB on
`minimum` and `lab`), then `make deploy`. Then an organization admin turns the gateway on for workspaces, adds provider
secrets and grants access, as in [Admin setup](https://docs.langchain.com/langsmith/llm-gateway-admin-setup).

- **Timeouts.** A model call lasts as long as the model takes, and the chart's frontend allows 900 s on `/gateway`.
  `deploy.sh` adds `/gateway` to the `langsmith-fleet-streams` route on the Gateway LangSmith uses, which has no
  request timeout; without it, calls longer than `envoy_gateway_route_timeout` fail.
- **Egress.** The gateway calls the providers' APIs from the cluster, so the app nodes need a route to them, or to the
  proxy in front of them.

## Sandboxes and Engine (optional)

`enable_sandboxes = true` runs Sandboxes on the nodes named in `sandbox_hosts`: amd64 machines with `/dev/kvm`, TUN
and FUSE, each from `cluster_nodes`. The module labels and taints them `sandbox.langsmith.com/host=true:NoSchedule`, so
only the sandbox runtime lands there (the budget counts them as a pool of their own, never as worker capacity; the
shared-node case is below), and gives JuiceFS a Redis of its own (AOF, `noeviction`) and a `sandbox-juicefs` bucket on the same RustFS. The runtime
uses the host network, which no NetworkPolicy namespace selector matches, so `sandbox_source_cidrs`, required, names
the addresses its traffic comes from: each sandbox node's own, and the pod CIDR (`10.42.0.0/16` on k3s, for
instance). With Sandboxes on, the namespace that runs sandbox-host (`langsmith`, or the runtime's own, below) is at the
privileged Pod Security level, and `make setup-env` makes the callback signing key. Needs the Sandboxes entitlement, and LangSmith 0.17.35 or later (the application version, not the chart's) for S3-compatible storage with static
keys; the [self-hosted changelog](https://docs.langchain.com/langsmith/self-hosted-changelog) names the chart that
ships it.

**On shared nodes.** A cluster of a few machines has no node to give Sandboxes alone, and the taint above would strand
LangSmith's stateful pods on a node's next restart. `sandbox_host_taint = false` labels the nodes and leaves them
untainted: sandbox-host shares each with LangSmith's pods, the nodes must have `role = "worker"`, and the budget counts
it with the workers (against the workers' total and their largest node, not the node it lands on). Changing the input
later makes the next apply set or clear the taint. A node's memory is what a microVM and the pods share, and a
sandbox-host's small request does not reserve its VMs' memory, so Kubernetes packs the node past what the VMs use.
`sandbox_host_memory_gi` sets each sandbox-host pod's memory request and limit, so the scheduler accounts for the
VMs (size it for the memory of the VMs a host runs at once) and the budget counts the same number; unset, the chart's 2Gi
request stands and the pod has no limit. Because it is a limit too, VMs that together reach it meet the kernel's OOM
killer inside the pod.

**A runtime of its own.** `sandbox_runtime_source = "external"` runs sandbox-host from the separate `langsmith-sandbox`
chart, as `modules/aws` and `modules/azure` do in a second cluster, here in `sandbox_namespace` (default
`langsmith-sandbox`, never LangSmith's) of the same cluster. The module creates that namespace at the privileged Pod
Security level, so the `langsmith` namespace needs none, and writes the JuiceFS Secret in it; the `langsmith` release
runs no sandbox-host (`sandboxes.external.enabled`). `make setup-env` makes a service-auth key for the runtime, so it
holds that key and the callback signing key and never the API key salt: `make deploy` copies those two keys from
`langsmith-config` into a Secret in the runtime's namespace (the `sandbox_runtime` output names it and them). It
needs `langsmith_helm_chart_version` set to one exact version on 0.18 or later, such as `"0.18.5"`, since `deploy.sh`
installs the runtime chart whose appVersion is that chart's; it stops before changing either release when none
exists. The runtime is installed after the langsmith release, from `helm/values/langsmith-sandbox-values-overrides.yaml`
(`make init-values` writes it). Moving an install from `in-cluster` copies the egress proxy CA (`smithbox-proxy-ca`)
into the new namespace first, so sandboxes that resume from saved memory keep trusting it; running sandboxes stop
during the move, and LangSmith accepts the new hosts a few minutes after the old ones stop reporting. Moving back is
not tested: remove the `langsmith-sandbox` release first.

Two things on the sandbox hosts the module does not set up, since it does not build the hosts:

- **TCP 19190 from every cluster node.** platform-backend calls the sandbox runtime on its node's own address at
  port 19190, and the CNI sends that from the calling node's address, not a pod's, so a firewall rule for the pod
  network does not admit it. Blocked, every sandbox request times out while the runtime reports ready.
- **A CPU with at least 40 physical address bits** (`grep -m1 "address sizes" /proc/cpuinfo`). Firecracker 1.16
  places the tools image's pmem region at 512 GiB (2^39); on a 39-bit CPU, common on Intel desktop parts, the
  microVM cannot map it and never boots.

`enable_engine = true` adds Engine on the shared Insights deployment, with its two keys in the app Secret. It needs
Sandboxes, the Engine entitlement, and `https` with a domain, which its callbacks reach it on; `make plan` refuses it
otherwise. Engine calls its models with provider keys, through your own LLM gateway (`engine_gateway_*_base_url`), or
through LangSmith Intelligence (`engine_intelligence_base_url`): [ENGINE.md](ENGINE.md). What each choice sends out
of the cluster is in [ENGINE.md](ENGINE.md#what-leaves-the-cluster).

## Verify

```bash
kubectl --context <ctx> -n langsmith get pods           # all Running / Completed
kubectl --context <ctx> top pods -n langsmith            # metrics-server works
curl -s -o /dev/null -w '%{http_code}\n' http://<gateway IP>/api/v1/info   # 200
```

Then send a test trace with the LangSmith SDK (`LANGSMITH_ENDPOINT=http://<gateway IP>/api/v1`) and open it in the UI.

## First use

What a new install needs before its features work, from the
[self-hosted usage docs](https://docs.langchain.com/langsmith/self-host-usage):

| Address | What |
|:--|:--|
| `https://<domain>/` (or `http://<gateway IP>/`) | the UI |
| `<host>/api/v1` | the API: `LANGSMITH_ENDPOINT` for the SDKs and the `langsmith` CLI |
| `<host>/api/v1/otel` | OpenTelemetry ingest (`OTEL_EXPORTER_OTLP_ENDPOINT`) |
| `<host>/api-host` | the Deployments control plane API, with `enable_deployments` |

1. **An API key for applications.** Create it in this instance's UI under **Settings > API Keys**; a LangSmith Cloud
   key is not valid here. Over HTTPS with a private CA, an application must trust that CA, and Python's SDK reads its
   own roots, not the system's (`SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE`, set to a bundle with the public roots and
   your CA).
2. **Models for the features that call one.** The Playground, evaluators, Insights, Polly, Chat and Fleet call a model
   provider with the workspace's credentials: add provider keys under **Settings > Workspace > Secrets**, or a model
   that points at your own OpenAI-compatible endpoint or gateway under **Settings > Model configurations**, enabled
   for each feature. Fleet reads a `FLEET_`-prefixed key (`FLEET_OPENAI_API_KEY`) before the plain name
   ([Fleet workspace secrets](https://docs.langchain.com/langsmith/fleet/workspace-admin#workspace-secrets)). Engine
   has its own settings: [ENGINE.md](ENGINE.md).
3. **OAuth login and Remote MCP.** On from the first deploy: `make setup-env` made the signing JWKS. Log in with
   `langsmith auth login --api-url https://<domain>`.
4. **Agent images for Deployments.** Push them to a registry the nodes can pull from, then create the deployment in the
   UI ([deploy with the control plane](https://docs.langchain.com/langsmith/deploy-with-control-plane)).

## Repository layout

```
modules/baremetal/
├── Makefile                       # make help
├── README.md, ARCHITECTURE.md, SMITHDB.md, SIZING.md, ENGINE.md, TROUBLESHOOTING.md, TEARDOWN.md
├── infra/                         # Terraform root
│   ├── main.tf, values.tf, variables.tf, outputs.tf, helm_values.tf, budget.tf, smithdb_nodes.tf,
│   │   platform.tf, trace_store.tf, sandboxes.tf, datastores.tf, backend.tf, providers.tf, versions.tf
│   ├── terraform.tfvars.example
│   ├── modules/                   # metrics-server, local-path, metallb, envoy-gateway, cloudflared, and
│   │                              # values: every size, name and Helm value, with no provider
│   │                              # (datastore-sizes.yaml: each profile's datastores)
│   ├── scripts/                   # setup-env.sh, terraform.sh (make plan/apply/destroy), _common.sh
│   └── tests/                     # plan tests (mocked providers): bash scripts/plan-tests.sh modules/baremetal
├── diagrams/                      # the docs' figures, PNG, light and dark
├── charts/datastores/             # Postgres, Redis and RustFS as one chart, installed by datastores.tf
│                                  # or by your own Helm or Argo CD (its README)
└── helm/
    ├── scripts/                   # init-values.sh, deploy.sh
    └── values/                    # values.yaml, examples/, langsmith-values-local.yaml.example
```

## More

- [ARCHITECTURE.md](ARCHITECTURE.md): components, namespaces, request and write paths, storage
- [SMITHDB.md](SMITHDB.md): SmithDB on bare metal, recommended settings, known issues
- [ENGINE.md](ENGINE.md): Engine, its keys, and how it reaches its models (provider keys, your gateway, LangSmith Intelligence)
- [SIZING.md](SIZING.md): assumptions and formulas for Redis, ingest workers, query and storage
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md): symptoms, causes and fixes
- [TEARDOWN.md](TEARDOWN.md): removing LangSmith and the module, and what data survives
