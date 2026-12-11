# SmithDB on GCP

This module provides GCP reference infrastructure and Helm values for SmithDB on
LangSmith chart 0.17. SmithDB is optional and runs alongside ClickHouse, in the
same namespace and Helm release. To upgrade an install that ran SmithDB on chart
0.16, read [Version upgrades](#version-upgrades) first.

## What is provisioned

With `enable_smithdb = true`, the infrastructure pass creates:

- a dedicated PostgreSQL 18 Cloud SQL metastore on a private IP, with a tier
  that follows the size, or wiring for dedicated BYO Postgres (including
  AlloyDB);
- a dedicated GCS object-store bucket with uniform bucket-level access and
  public access prevention;
- a GCP service account for SmithDB, bound through Workload Identity, with
  `roles/storage.objectAdmin` on that bucket only;
- one general-purpose GKE SmithDB pool, separate from LangSmith (with an
  explicit `local-ssd` cache, the two legacy cache and compute pools instead);
- a Hyperdisk Balanced cache StorageClass in `network-disk` mode;
- the `smithdb-metastore` Kubernetes Secret;
- the output `smithdb_helm_values`, which `make init-values` merges into
  `helm/values/langsmith-values-overrides.yaml`.

Object-store traffic uses Private Google Access, not Cloud NAT. SmithDB requires
GKE Standard: `enable_smithdb = true` with `gke_use_autopilot = true` fails at
plan time.

## Configure infrastructure

New GKE Standard setups created by `make quickstart` enable SmithDB and
ingestion (dual write) automatically. SmithDB queries start disabled. Regenerating an existing file preserves its SmithDB settings.

QuickStart asks for SmithDB's size, cache mode, and minimum/maximum node counts,
independently of LangSmith. The machine type follows the selected SmithDB size
or sizing profile automatically. For example:

```hcl
enable_smithdb            = true
smithdb_ingestion_enabled = true
smithdb_query_enabled     = false
smithdb_sizing            = "small"
smithdb_node_min_count    = 2
smithdb_node_max_count    = 5
```

Network-backed cache volumes are the default. Run `make deploy-all` after
changing infrastructure settings. Explicit `smithdb_cache_storage = "local-ssd"`
retains the previous cache and compute pools.

For BYO Postgres:

```hcl
smithdb_metastore_source            = "external"
smithdb_external_metastore_host     = "10.20.0.5"
smithdb_external_metastore_username = "smithdb"
```

Supply `TF_VAR_smithdb_external_metastore_password` outside the tfvars file. The
Postgres database and the GCS bucket must both be dedicated to SmithDB. Do not
use the LangSmith application database or blob-storage bucket.

## Sizing

`smithdb_sizing` selects the chart `resourceTier`, baseline replicas, node
shape, and default metastore tier. An unset value follows `sizing_profile`:
`minimum`, `dev`, and `default` use Small; `production` uses Medium;
`production-large` uses Large. `minimal` remains a compatibility name for Small,
without reduced service resource overrides.

| Chart tier | SmithDB machine | Minimum nodes | Maximum nodes |
|---|---|---|---|
| Small | `c3-standard-22` | 2 | 5 |
| Medium | `c3-standard-44` | 2 | 10 |
| Large | `c3-standard-88` | 2 | 10 |

Counts apply across all zones, not per zone. Set `smithdb_node_machine_type`,
`smithdb_node_min_count`, and `smithdb_node_max_count` to override them.
The existing network-mode boot disk default stays 300 GB. `resourceTier`
controls service requests and limits; TaskDB keeps chart-default or customer
CPU and memory.

For a created metastore, the existing defaults remain `db-custom-4-16384`,
`db-custom-6-32768`, and `db-custom-10-65536` for Small, Medium, and Large.
`minimal` keeps `db-custom-2-8192`. An explicit `smithdb_metastore_tier` wins;
an external metastore does not use it.

## Cache storage

### network-disk

Each cache pod gets its own temporary PVC through
`smithdb.cache.storageClassName`. The class `smithdb-cache` uses
`pd.csi.storage.gke.io`, Hyperdisk Balanced, 7000 provisioned IOPS,
1000 MiB/s throughput, `WaitForFirstConsumer`, and volume expansion. The chart
sets cache capacity from `resourceTier`. C3 and C3D general-purpose nodes
support these volumes; N2 does not. Volumes on one node share its throughput
limit.

SmithDB services, TaskDB, and the metastore hook use
`langsmith-nodepool/smithdb=true` with a matching `NoSchedule` toleration.
Migration and TaskDB settings that you add are preserved.

### local-ssd

An explicit `smithdb_cache_storage = "local-ssd"` keeps the existing cache and
compute pools and their `smithdb_instance_store_*` / `smithdb_compute_*`
settings. Cache pods use `emptyDir` on Local SSD with the required explicit
resource requests and limits. These are the only service resource overrides.
Use GKE's `ephemeral_storage_local_ssd_config`, rather than raw-block Local
SSD, so kubelet reports the capacity as node `ephemeral-storage`.

## Move an existing deployment to the new pool

Finish any running historical migration first. Keep the prior cache mode,
size, and legacy pool settings for the first step.

1. Set `smithdb_transition_mode = true`, then run `make apply`. This adds the
   general-purpose pool and retains the old pools and their shapes.
2. Run `make init-values`, then `make deploy`. Network mode replaces old
   selectors, tolerations, local-SSD cache volumes, and service resource
   overrides while preserving unrelated volumes and migration/TaskDB settings.
3. Set `smithdb_cache_storage = "network-disk"` and
   `smithdb_transition_mode = false`, then run `make apply`.

`make apply` checks the exact plan before removing the old pools. It stops
unless SmithDB and TaskDB have completed their rollout onto the new pool,
cache volumes use the generated StorageClass, and no application pod still
uses an old pool. Keep TaskDB and its data until migration finishes. These
checks run through `make apply`; direct Terraform commands bypass them.

## Metastore TLS on GCP

### Why a direct TLS connection fails

SmithDB cannot verify a Cloud SQL server certificate. With direct TLS
(`smithdb_metastore_use_ssl = true`) to an `ENCRYPTED_ONLY` instance, the query,
ingestion, and compaction pods crash in a loop on
`InvalidCertificate(UnknownIssuer)`. Cloud SQL presents a per-instance
self-signed CA, SmithDB has no CA path setting, and the server certificate has
no IP SAN. The metastore migration hook uses libpq with `sslmode=require`, which
does not verify, so the hook succeeds while the services fail.

### Mode 1: Cloud SQL Auth Proxy sidecar (default)

For `smithdb_metastore_source = "create"`, the proxy is the default: an unset
`smithdb_metastore_use_auth_proxy` resolves to `true`, and an unset
`smithdb_metastore_use_ssl` resolves to `false`. Terraform rejects
`smithdb_metastore_use_ssl = true` with the proxy. You can pin the image with
`smithdb_auth_proxy_image`.

The sidecar holds the TLS session to Cloud SQL as the pod's Workload Identity
principal, and SmithDB connects to it on `127.0.0.1`. Terraform grants
`roles/cloudsql.client`. `make init-values` writes the sidecar into
`smithdb.commonInitContainers`, so it is in every SmithDB Deployment and both
Jobs, including the pre-install hook. It uses `--private-ip`, because the
metastore has no public IP, and a `startupProbe`, so SmithDB starts after the
proxy listens. Its argument is the instance connection name, so the proxy
requires a created metastore. For an external instance, see [AlloyDB](#alloydb).

### Mode 2: relaxed instance, no TLS (test and staging only)

```hcl
smithdb_metastore_use_auth_proxy = false
smithdb_metastore_ssl_mode       = "ALLOW_UNENCRYPTED_AND_ENCRYPTED"
smithdb_metastore_use_ssl        = false
```

The metastore hop is not encrypted. On a created metastore, Terraform rejects
`smithdb_metastore_use_auth_proxy = false` without the other two values.

### AlloyDB

This module creates Cloud SQL, not AlloyDB. Use the external metastore path and
add the AlloyDB proxy to the Helm values yourself:

```hcl
smithdb_metastore_source            = "external"
smithdb_external_metastore_host     = "127.0.0.1"
smithdb_external_metastore_database = "smithdb"
smithdb_external_metastore_username = "smithdb"
smithdb_metastore_use_ssl           = false
```

Add the sidecar to `smithdb.commonInitContainers` in
`helm/values/langsmith-values-local.yaml`, then run `make init-values`. The chart example
`examples/smithdb_alloydb_auth_proxy.yaml` has the container, the probes, and the
security context. Its positional argument is the full instance path
`projects/PROJECT/locations/REGION/clusters/CLUSTER/instances/INSTANCE`. The
SmithDB service account needs `roles/alloydb.client`, which Terraform does not
grant for an external instance.

## Deploy

`make deploy-all` runs `make apply`, `make init-values`, and `make deploy`.
`make init-values` merges three SmithDB sources into
`helm/values/langsmith-values-overrides.yaml`, in this order, and a later
source wins:

1. `terraform output smithdb_helm_values`: the tier, resources, HPA minimum
   replicas, cache volumes, and node placement. Change it through
   `smithdb_sizing` and `smithdb_cache_storage`.
2. `helm/values/examples/langsmith-values-smithdb.yaml`, the SmithDB example.
3. The bucket, Workload Identity, metastore mapping, Auth Proxy, and gates,
   from the other Terraform outputs.

`helm/values/langsmith-values-local.yaml` merges after all three, so your own
SmithDB changes go there. Helm replaces lists, so write a complete `volumes`
list. `make deploy` stops before Helm when a values file is missing, was
edited by hand, or was written for other inputs; the message tells you to run
`make init-values`.

For network mode, `make deploy` then replaces pool selectors and tolerations,
removes legacy service resource and local-cache volume overrides, and keeps
unrelated customer settings. Manual Helm commands must supply equivalent
values themselves.

## Staged rollout

Keep ClickHouse enabled in every stage. Set the gates in
`infra/terraform.tfvars`, and run `make deploy-all` after each stage.

| Stage | How | ingestion / query |
|---|---|---|
| Off | The defaults | false / false |
| Dual write | Set `smithdb_ingestion_enabled = true` | true / false |
| Cutover | Set `smithdb_query_enabled = true` | true / true |

`smithdb_ingestion_enabled` defaults to `false`, so a chart upgrade does not
start dual write. `make quickstart` writes `true` for a new install.

1) Dual write. LangSmith writes to ClickHouse and SmithDB, and reads stay on
ClickHouse. The query Deployment serves the mutations path, so it must be
healthy. Confirm that segments arrive in the bucket.

Historical backfill is customer-managed, including Helm values, TaskDB, and
source-storage permissions. Follow the
[SmithDB migration guide](https://docs.langchain.com/langsmith/self-host-smithdb-migrate)
before switching queries.

2) Cutover. Set `smithdb_query_enabled = true`, then run `make deploy-all`.
Reads move to SmithDB.

3) Rollback. Set `smithdb_query_enabled = false` to move reads back to
ClickHouse, which has all the data. Set `smithdb_ingestion_enabled = false` to
stop the writes to SmithDB. SmithDB then misses the traces written while it is
off, so run a backfill before the next cutover.

## Verification

```sh
kubectl get pods,jobs,pvc -n langsmith | grep -E '^NAME|smithdb'
kubectl get nodes -L langsmith-nodepool/smithdb,smithdb-local/instance-store,smithdb-local/compute
kubectl get pvc -n langsmith
kubectl exec -n langsmith deploy/langsmith-smithdb-query -- df -h /data

# After dual write starts, segments arrive at the bucket root.
gcloud storage ls "gs://$(terraform -chdir=infra output -raw smithdb_object_store_bucket)/**"
```

- `local-ssd`: no `*-cache` PVCs, and `df -h /data` shows about the Local SSD
  capacity. Do the check in `ingestion` and `compaction-worker` too. A size near
  the boot disk means raw block Local SSD.
- `network-disk`: one `<pod>-cache` PVC for each cache pod, on
  `smithdb-cache`.

## Version upgrades

For version upgrades, follow the [official LangSmith upgrade guide](https://docs.langchain.com/langsmith/self-host-upgrades) and contact [LangChain Support](https://support.langchain.com) for assistance.

For existing chart 0.16 installations, check these GCP module settings before
applying Terraform or deploying the chart:

- **Node pools.** An unset `smithdb_sizing` follows `sizing_profile`, as in
  [Sizing](#sizing). Network cache is now the default, with one general-purpose
  SmithDB pool and Hyperdisk Balanced volumes. For an existing deployment,
  follow the [transition steps](#move-an-existing-deployment-to-the-new-pool)
  before the old pools are removed. To keep local SSD and the 0.16 pool
  configuration, explicitly set `smithdb_cache_storage = "local-ssd"` and
  `smithdb_sizing = "small"`.
- **Metastore.** An unset `smithdb_metastore_tier` follows the selected
  SmithDB size for a module-created metastore. A tier change briefly takes
  the metastore offline. To retain the old tier, set
  `smithdb_metastore_tier = "db-custom-2-8192"` explicitly. Review the
  [metastore TLS settings](#metastore-tls-on-gcp) if you previously configured
  TLS explicitly. The Cloud SQL Auth Proxy is now the default for a
  module-created metastore.
- **Helm values.** Chart 0.16 overlays can contain stale cache volume and
  mount settings and the obsolete `smithdb.migration.deployment` key.
  Review existing overrides against the generated values, including the
  cache configuration for query, ingestion, and compaction.

### Direct Helm upgrades

A direct `helm upgrade` does not run the cleanup and checks in `make deploy`.
From saved values, remove old SmithDB selectors, tolerations, service resource
overrides, cache volumes and mounts, and `smithdb.migration.deployment`.
Keep migration and TaskDB resources and credentials. Helm merges maps, so
passing new values alone does not remove old keys. Pass the generated output
last to apply the selected [cache and scheduling settings](#cache-storage):

```sh
terraform -chdir=infra output -raw smithdb_helm_values > smithdb-sizing.yaml
helm upgrade langsmith langchain/langsmith -n langsmith --version <chart version> -f current-values.yaml -f smithdb-sizing.yaml
```

## Troubleshooting

### taskdb Pending on a zonal PVC

The taskdb PVC is a zonal disk. The taskdb stays `Pending` with `volume node
affinity conflict` when the SmithDB pool cannot add a node in that zone. A PVC
from chart 0.16 can be in any zone of the general pool.

```sh
kubectl get pvc -n langsmith | grep taskdb-postgres
kubectl describe pv <VOLUME> | grep -A4 'Node Affinity'
```

Add that zone to `smithdb_node_locations`, or increase
`smithdb_node_max_count` (or `smithdb_compute_max_nodes` for local SSD), then
run `make apply`.

### UnknownIssuer

The rendered values have `useSsl: true` without the Auth Proxy. Terraform
rejects that mode for a created metastore, so run `make apply`,
`make init-values`, and `make deploy`. For a direct Helm upgrade, apply
`helm/values/langsmith-values.yaml` and `helm/values/langsmith-values-overrides.yaml`
after `make init-values`. For an external Cloud SQL instance, use mode 2, or add a proxy as in
[AlloyDB](#alloydb). See [Metastore TLS on GCP](#metastore-tls-on-gcp).

### Shared Cloud SQL instance: cloudsqlsuperuser

Every BUILT_IN user of a Cloud SQL instance is a member of `cloudsqlsuperuser`,
so `REVOKE ... FROM PUBLIC` does not isolate the SmithDB user on a shared
instance. Make the SmithDB user the owner of its database, run
`REVOKE cloudsqlsuperuser FROM smithdb;`, and test access in both directions.

### Cache volumes grow with HPA replicas

In `network-disk` mode, each HPA replica of a cache component gets its own PVC
at the tier cache size. Each PVC adds disk cost, and the replicas on a node
share its throughput limit. `large` starts with 10 cache PVCs, 7200Gi in total.


## Node pools outside this module

For SmithDB on a GKE cluster that something else provisions, create pools with
the labels and taints that the sizing file selects. Without them, the SmithDB
pods stay `Pending`. The `small` cache pool in `local-ssd` mode:

```sh
gcloud container node-pools create smithdb-lssd \
  --cluster CLUSTER --region REGION --project PROJECT \
  --machine-type n2-standard-16 \
  --ephemeral-storage-local-ssd count=2 \
  --enable-autoscaling --num-nodes 0 --min-nodes 0 --max-nodes 3 \
  --workload-metadata=GKE_METADATA \
  --node-labels smithdb-local/instance-store=true \
  --node-taints smithdb-local/instance-store=true:NoSchedule
```

- Use `--ephemeral-storage-local-ssd`, not `--local-nvme-ssd-block`. With raw
  block Local SSD, the cache goes to the boot disk.
- For `network-disk`, use a C3 or C3D type with a 300 GB boot disk and no Local
  SSD. Create the class from [network-disk](#network-disk), and set
  `smithdb.cache.storageClassName`, with the label
  `langsmith-nodepool/smithdb=true` and matching `NoSchedule` taint.
- The compute pool has no Local SSD, a smaller type, and the label and taint
  `smithdb-local/compute`.
- This module requires GKE Standard.

## Production notes

- Network cache volumes are the default; local SSD remains an explicit option.
- Keep Cloud SQL deletion protection and backups enabled.
- Keep `smithdb_bucket_force_destroy = false`.
- Set `smithdb_bucket_kms_key` to use CMEK. The module grants the Cloud Storage
  service agent `roles/cloudkms.cryptoKeyEncrypterDecrypter` on that key.
- Do not put object-store credentials in Helm values. Pods use Workload Identity.
- Terraform writes the metastore password only into a Kubernetes
  Secret. It is not a root output.
