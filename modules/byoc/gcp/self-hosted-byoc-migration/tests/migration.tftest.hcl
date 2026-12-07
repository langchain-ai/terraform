# Plan tests with a mocked provider: no credentials and no state. Run with
# terraform init -backend=false && terraform test in the module directory.

mock_provider "google" {
  mock_resource "google_compute_address" {
    defaults = {
      id      = "projects/sh-project/regions/us-west1/addresses/langsmith-byoc-migration-metastore"
      address = "10.10.0.5"
    }
  }
}

variables {
  project_id                       = "sh-project"
  network                          = "projects/sh-project/global/networks/langsmith"
  subnetwork                       = "projects/sh-project/regions/us-west1/subnetworks/langsmith"
  metastore_psc_service_attachment = "projects/dp-tenant/regions/us-west1/serviceAttachments/a-1234"
  metastore_dns_name               = "abc.def.us-west1.sql.goog."
}

run "endpoint_and_dns" {
  command = apply

  assert {
    condition     = google_compute_forwarding_rule.metastore.target == var.metastore_psc_service_attachment && google_compute_forwarding_rule.metastore.region == "us-west1"
    error_message = "The endpoint targets the metastore attachment in the attachment's region."
  }

  assert {
    condition     = google_compute_forwarding_rule.metastore.load_balancing_scheme == "" && google_compute_forwarding_rule.metastore.allow_psc_global_access == false
    error_message = "A Private Service Connect endpoint has no load balancing scheme, and global access is off by default."
  }

  assert {
    condition     = google_dns_managed_zone.metastore.dns_name == var.metastore_dns_name && google_dns_managed_zone.metastore.visibility == "private"
    error_message = "A private zone covers only the metastore's name."
  }

  assert {
    condition     = google_dns_record_set.metastore.name == var.metastore_dns_name && google_dns_record_set.metastore.rrdatas == tolist(["10.10.0.5"])
    error_message = "The metastore name resolves to the endpoint IP."
  }

  assert {
    condition     = length(google_project_iam_member.writer) == 0 && length(google_storage_bucket_iam_member.data_plane_read) == 0
    error_message = "No grants without writers or a blob bucket."
  }
}

run "byoiam_writers_and_blob_bucket" {
  command = plan

  variables {
    metastore_connection_name           = "dp-project:us-west1:langsmith-abc-smithdb-metastore"
    writer_service_accounts             = ["sh-smithdb@sh-project.iam.gserviceaccount.com", "sh-queue@sh-project.iam.gserviceaccount.com"]
    source_blob_bucket                  = "sh-blob"
    data_plane_workload_service_account = "langsmith-workload@dp-project.iam.gserviceaccount.com"
  }

  assert {
    condition = toset(keys(google_project_iam_member.writer)) == toset([
      "sh-smithdb@sh-project.iam.gserviceaccount.com/roles/cloudsql.client",
      "sh-smithdb@sh-project.iam.gserviceaccount.com/roles/cloudsql.instanceUser",
      "sh-queue@sh-project.iam.gserviceaccount.com/roles/cloudsql.client",
      "sh-queue@sh-project.iam.gserviceaccount.com/roles/cloudsql.instanceUser",
    ])
    error_message = "Each writer gets both Cloud SQL roles."
  }

  assert {
    condition = alltrue([for grant in google_project_iam_member.writer :
      grant.project == "dp-project"
      && grant.condition[0].expression == "resource.name == \"projects/dp-project/instances/langsmith-abc-smithdb-metastore\" && resource.service == \"sqladmin.googleapis.com\""
    ])
    error_message = "The writer grants are on the data plane project, limited to the metastore instance."
  }

  assert {
    condition     = google_storage_bucket_iam_member.data_plane_read[0].bucket == "sh-blob" && google_storage_bucket_iam_member.data_plane_read[0].role == "roles/storage.objectViewer" && google_storage_bucket_iam_member.data_plane_read[0].member == "serviceAccount:langsmith-workload@dp-project.iam.gserviceaccount.com"
    error_message = "The data plane workload reads the self-hosted blob bucket."
  }
}

run "subnet_in_another_region" {
  command = plan

  variables {
    subnetwork = "projects/sh-project/regions/us-east1/subnetworks/langsmith"
  }

  expect_failures = [google_compute_address.metastore]
}

run "metastore_in_another_region" {
  command = plan

  variables {
    metastore_connection_name = "dp-project:us-east1:langsmith-abc-smithdb-metastore"
    writer_service_accounts   = ["sh-smithdb@sh-project.iam.gserviceaccount.com"]
  }

  expect_failures = [google_project_iam_member.writer]
}

run "writers_need_the_metastore" {
  command = plan

  variables {
    writer_service_accounts = ["sh-smithdb@sh-project.iam.gserviceaccount.com"]
  }

  expect_failures = [var.writer_service_accounts]
}

run "blob_bucket_needs_the_workload_service_account" {
  command = plan

  variables {
    source_blob_bucket = "sh-blob"
  }

  expect_failures = [var.source_blob_bucket]
}
