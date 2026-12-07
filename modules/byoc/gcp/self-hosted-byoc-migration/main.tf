locals {
  region            = regex("/regions/([^/]+)/", var.metastore_psc_service_attachment)[0]
  subnetwork_region = regex("/regions/([^/]+)/subnetworks/", var.subnetwork)[0]

  metastore = var.metastore_connection_name == null ? null : {
    project  = split(":", var.metastore_connection_name)[0]
    region   = split(":", var.metastore_connection_name)[1]
    instance = split(":", var.metastore_connection_name)[2]
  }

  labels = merge(var.labels, { managed_by = "customer" })

  writer_grants = {
    for pair in setproduct(var.writer_service_accounts, ["roles/cloudsql.client", "roles/cloudsql.instanceUser"]) :
    "${pair[0]}/${pair[1]}" => { member = pair[0], role = pair[1] }
  }
}

resource "google_compute_address" "metastore" {
  project      = var.project_id
  name         = "${var.name}-metastore"
  region       = local.region
  subnetwork   = var.subnetwork
  address_type = "INTERNAL"
  description  = "Private Service Connect endpoint for the LangSmith BYOC data plane SmithDB metastore"
  labels       = local.labels

  lifecycle {
    precondition {
      condition     = local.subnetwork_region == local.region
      error_message = "The subnet is in ${local.subnetwork_region}, but the metastore is in ${local.region}. Cloud SQL Private Service Connect endpoints must be in the instance's region."
    }
  }
}

resource "google_compute_forwarding_rule" "metastore" {
  project                 = var.project_id
  name                    = "${var.name}-metastore"
  region                  = local.region
  network                 = var.network
  ip_address              = google_compute_address.metastore.id
  target                  = var.metastore_psc_service_attachment
  load_balancing_scheme   = ""
  allow_psc_global_access = var.allow_global_access
  description             = "Private Service Connect endpoint for the LangSmith BYOC data plane SmithDB metastore"
}

# A zone for the metastore's own name, rather than for sql.goog, so other Cloud
# SQL names in the self-hosted VPC keep resolving as before.
resource "google_dns_managed_zone" "metastore" {
  project     = var.project_id
  name        = "${var.name}-metastore"
  dns_name    = var.metastore_dns_name
  visibility  = "private"
  description = "LangSmith BYOC data plane SmithDB metastore, through Private Service Connect"
  labels      = local.labels

  private_visibility_config {
    networks {
      network_url = var.network
    }
  }
}

resource "google_dns_record_set" "metastore" {
  project      = var.project_id
  managed_zone = google_dns_managed_zone.metastore.name
  name         = var.metastore_dns_name
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_address.metastore.address]
}

resource "google_project_iam_member" "writer" {
  for_each = local.writer_grants

  project = local.metastore.project
  role    = each.value.role
  member  = "serviceAccount:${each.value.member}"

  condition {
    title       = "${local.metastore.instance}-migration"
    description = "The SmithDB metastore of a LangSmith BYOC data plane, during a self-hosted migration"
    expression  = "resource.name == \"projects/${local.metastore.project}/instances/${local.metastore.instance}\" && resource.service == \"sqladmin.googleapis.com\""
  }

  lifecycle {
    precondition {
      condition     = local.metastore.region == local.region
      error_message = "metastore_connection_name is in ${local.metastore.region}, but metastore_psc_service_attachment is in ${local.region}. Both come from the same data plane."
    }
  }
}

resource "google_storage_bucket_iam_member" "data_plane_read" {
  count = var.source_blob_bucket == null ? 0 : 1

  bucket = var.source_blob_bucket
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${var.data_plane_workload_service_account}"
}
