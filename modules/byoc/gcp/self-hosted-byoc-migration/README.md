# Self-hosted to BYOC migration (GCP, Beta)

> **Beta:** GCP BYOC is in beta. This module's inputs and outputs may change between releases. Pin a release tag, and check the release notes before upgrading.

Customer-run Terraform that connects a self-hosted LangSmith installation on GCP to the SmithDB
metastore of a GCP BYOC data plane for the duration of a migration.

The module runs in the project of the self-hosted VPC. It creates:

| Resource | Purpose |
| --- | --- |
| Internal address and forwarding rule `<name>-metastore` | A Private Service Connect endpoint in the self-hosted VPC that targets the metastore's service attachment. |
| Private DNS zone and A record `<name>-metastore` | Resolves the metastore's DNS name to the endpoint inside the self-hosted VPC. The zone covers only that name, so other Cloud SQL names in the VPC resolve as before. |
| `roles/cloudsql.client` and `roles/cloudsql.instanceUser` for each writer | Only with `writer_service_accounts`, for BYOIAM data planes. Granted on the data plane project, limited to the metastore instance by an IAM condition. Without BYOIAM, LangSmith makes these grants. |
| `roles/storage.objectViewer` on the self-hosted blob bucket | Only with `source_blob_bucket`. Lets the data plane workload copy run attachments. |

The self-hosted SmithDB migration Job connects with the Cloud SQL Auth Proxy, using automatic IAM
authentication and Private Service Connect. It logs in as the Google service account bound to the
self-hosted SmithDB Kubernetes service account, so no database password is needed.

LangChain allows the self-hosted project on the metastore's Private Service Connect allowlist,
creates each writer's IAM database user, and grants the writers access to the data plane SmithDB
bucket from the data plane side.

## Requirements

- The endpoint's subnet must be in the data plane's region. Cloud SQL Private Service Connect
  endpoints must be in the instance's region; the module fails at plan otherwise. Set
  `allow_global_access` if the self-hosted cluster runs in another region of the same VPC.
- The self-hosted pods must be able to reach the endpoint IP on TCP 3307. GCP allows all egress
  by default; if the self-hosted VPC uses egress firewall rules or policies, allow that destination
  before starting the SmithDB migration.
- If your organization enforces domain restricted sharing (`iam.allowedPolicyMemberDomains`),
  the data plane project must accept the self-hosted writers, and the self-hosted bucket project
  must accept the data plane workload service account.
- Terraform >= 1.11 and the Google provider 6, 7 or 8, authenticated with permission to create
  addresses, forwarding rules, and DNS zones in the self-hosted project. With
  `writer_service_accounts`, also project IAM admin on the data plane project. With
  `source_blob_bucket`, also bucket IAM admin on that bucket.

## Usage

1. Give LangChain the Google service accounts that write during the migration, and say which one
   the self-hosted SmithDB Kubernetes service account runs as. LangChain returns the metastore's
   service attachment, DNS name, and instance connection name, and the data plane workload
   service account.
2. Fill those in, plus the self-hosted VPC network and a subnet in the data plane's region. On a
   BYOIAM data plane, also set `writer_service_accounts` and `metastore_connection_name`. If run
   attachments live in a self-hosted bucket, set `source_blob_bucket` and
   `data_plane_workload_service_account`.
3. Run `terraform apply`. Share the `self_hosted_project_id` output with LangChain. Once
   LangChain allows the project, `psc_connection_status` reports `ACCEPTED` on the next plan or
   apply.
4. After the migration completes, wait for LangChain to confirm that the data plane has removed
   the self-hosted project and writers from its configuration. Only then run `terraform destroy`
   here.

```hcl
module "byoc_migration" {
  source = "github.com/langchain-ai/terraform//modules/byoc/gcp/self-hosted-byoc-migration?ref=main"

  project_id = "sh-project"
  network    = "projects/sh-project/global/networks/langsmith"
  subnetwork = "projects/sh-project/regions/us-west1/subnetworks/langsmith"

  metastore_psc_service_attachment = "projects/a1b2c3-tp/regions/us-west1/serviceAttachments/a-0123456789ab-psc-service-attachment-abcd"
  metastore_dns_name               = "0123456789ab.abcdef.us-west1.sql.goog."

  # BYOIAM data planes only.
  metastore_connection_name = "dp-project:us-west1:langsmith-abc-smithdb-metastore"
  writer_service_accounts   = ["sh-smithdb@sh-project.iam.gserviceaccount.com"]

  # Only when run attachments live in a self-hosted bucket.
  source_blob_bucket                  = "sh-langsmith-blobs"
  data_plane_workload_service_account = "langsmith-workload@dp-project.iam.gserviceaccount.com"
}
```

| Input | Purpose |
| --- | --- |
| `project_id` | Project of the self-hosted VPC. The endpoint and DNS zone are created here. |
| `network` | Self-hosted VPC network. |
| `subnetwork` | Subnet in the data plane's region that the endpoint takes its IP from. |
| `allow_global_access` | Optional. Lets clients in other regions of the VPC use the endpoint. |
| `metastore_psc_service_attachment` | Metastore service attachment, from LangChain. |
| `metastore_dns_name` | Metastore DNS name, from LangChain. |
| `metastore_connection_name` | Metastore instance connection name, from LangChain. Required with `writer_service_accounts`. |
| `writer_service_accounts` | BYOIAM only. Writers that get the Cloud SQL roles on the metastore instance. At most 5. |
| `source_blob_bucket` | Optional. Self-hosted bucket of run attachments that the data plane reads. |
| `data_plane_workload_service_account` | Data plane workload service account, from LangChain. Required with `source_blob_bucket`. |
| `name` | Name prefix for the created resources. |
| `labels` | Extra labels. `managed_by` is set to `customer`. |

| Output | Purpose |
| --- | --- |
| `self_hosted_project_id` | Give to LangChain to allow the endpoint. |
| `psc_connection_status` | `ACCEPTED` once LangChain allows the project. |
| `endpoint_ip` | Internal IP of the endpoint. |
