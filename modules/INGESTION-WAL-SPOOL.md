# Opt in to ingestion WAL batching or object spooling

Neither feature is enabled by these Terraform modules. Use the examples below only with a released LangSmith chart on the deployment's supported chart line and matching platform-backend and ingest-queue images that implement the feature. Verify the keys in the exact chart you will deploy and render the merged values before applying them; an older chart may silently ignore the keys. This guide does not enable either feature on Azure Blob Storage.

## Prepare object storage and nodes

- Use S3, supported S3-compatible storage, or GCS. Check that the platform backend can upload batch objects and the ingest queue can read and delete them.
- Before enabling WAL, verify one-day expiration of `ttl_1d/` on the **LangSmith blob bucket**, not the SmithDB segment bucket. The default WAL batch path is `ttl_1d/wal-batches/`; the rule cleans up orphaned batches and also covers temporary raw redaction values. Verify the supported image's Redis run-state expiry is shorter than the bucket retention. The examples don't enable multi-tenant WAL batching or change the batch prefix; a custom prefix needs its own lifecycle rule and matching writer/worker settings.
- AWS and GCP already configure the `ttl_1d/` rule on their managed blob bucket. If Terraform does not manage lifecycle, merge the one-day rule into the existing policies yourself; account for noncurrent versions if the bucket is versioned.
- The bare-metal RustFS chart manages the blob bucket's rules on install and upgrade. Terraform adds the rule to a new external blob bucket it creates, but never modifies an existing external bucket. On OpenShift the storage module is a placeholder; the operator must configure the lifecycle rule on the customer-managed bucket.
- Budget kubelet-allocatable `ephemeral-storage` on the **application** nodes for the sum of the platform-backend and ingest-queue pod requests that can share a node, including rollout surge, plus existing workloads. Provision extra capacity for images, logs, and eviction headroom. Check the candidate nodes' reported allocatable storage and free space on the filesystem backing the pods; a large PVC or an unrelated local disk doesn't increase that space.

| Platform | Where to size the disk backing pod ephemeral storage |
|---|---|
| AWS EKS | In the application node groups, increase the root EBS mapping via `eks_managed_node_groups.<group>.block_device_mappings` (set `ebs.volume_size` for the root device of the selected AMI). Roll the nodes and check allocatable capacity. Don't resize the SmithDB-only group for ingestion pods. |
| GCP GKE | Increase `gke_disk_size` in `infra/terraform.tfvars` for the application node pool; review the planned node rotation before deploying. |
| Bare metal / OpenShift | Size the filesystem kubelet uses for pods and the container runtime on the eligible workers. The bare-metal Terraform budget does not account for these WAL/spool ephemeral-storage settings. |

## Apply Helm overrides

On AWS, GCP, and bare metal, edit `helm/values/langsmith-values-local.yaml` in your provider directory. On AWS and GCP, run `make init-values` after every edit to regenerate the merged values before rendering them or running `make deploy`. This applies to worker preparation, writer enablement, rollback, and object spooling. On bare metal, `make deploy` runs `make init-values` automatically. On OpenShift preview, edit `helm/values/values-overrides.yaml` and use `helm/scripts/deploy.sh`.

## Roll out WAL batching to one tenant

WAL batching requires SmithDB ingestion, disabled ClickHouse ingestion, and enabled ingest-queue workers. Verify the existing deployment values meet those requirements; do not use this example to switch a live trace store. With the chart's default `emptyDir`, acknowledged writes not yet uploaded can be lost on eviction, node loss, or forced termination. Keep the chart's graceful shutdown settings, and choose storage and a recovery approach appropriate to your durability requirements before enabling WAL.

1. Add the worker-only settings below to your Helm overrides. Deploy and wait for all ingest-queue workers to roll out with the compatible batch handlers.

   ```yaml
   ingestQueue:
     walWorker:
       enabled: true
   platformBackend:
     walBatching:
       enabled: false
       enabledTenants: []
       maxDiskGB: 20
   ```

2. Set `platformBackend.walBatching.enabled: true` and replace the empty `enabledTenants` with a list containing one real tenant UUID. Keep the worker setting enabled. Render the values and confirm the expected WAL volume, writer environment, and resource requests/limits. With the chart's default 2 GiB volume headroom and 1 GiB log headroom, the example needs a 22 GiB `emptyDir` and at least 23 GiB of ephemeral-storage request per writer pod. Check that any explicit requests and limits allow that budget.
3. Verify the canary's accepted runs are persisted, the queue drains, and the pods have disk headroom before adding tenants. To roll back, disable the writer with a graceful rollout and keep the compatible workers and lifecycle policy in place while outstanding batches drain. Do not roll back the workers first.

## Opt in to object spooling separately

Object spooling downloads eligible objects to the ingest-queue pod's local disk; it is independent of WAL and is not a durable queue. The switch applies to all organizations on that ingest queue. Example values (set `enabled: true` explicitly after reviewing disk capacity):

```yaml
ingestQueue:
  s3Spool:
    enabled: false
    diskLimitGB: "10"
  deployment:
    resources:
      requests:
        ephemeral-storage: 15Gi
      limits:
        ephemeral-storage: 20Gi
```

Merge these values into the same local Helm override without replacing existing CPU and memory settings. Size the request for the spool and other local usage; keep the limit above both, with space for logs and the writable layer. The application's spool budget is shared with upload spooling. Confirm the effective request, limit, and spool settings in the rendered ingest-queue Deployment, and check disk pressure and worker health after enabling it.
