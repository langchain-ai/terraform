# GKE mode, release channel and bucket expiry rules.
# A root plan cannot read the attributes of a resource inside a child module, so each run plans one child module on its own.
# mock_provider means no cloud credentials, no state, and no API calls.

mock_provider "google" {}
mock_provider "random" {}

variables {
  project_id  = "langsmith-plan-tests"
  region      = "us-central1"
  environment = "prod"
  network_id  = "projects/langsmith-plan-tests/global/networks/ls-prod-vpc"
  bucket_name = "langsmith-plan-tests-bucket"

  zone                = "us-central1-a"
  cluster_name        = "ls-prod-gke"
  subnet_id           = "projects/langsmith-plan-tests/regions/us-central1/subnetworks/ls-prod-subnet"
  pods_range_name     = "pods"
  services_range_name = "services"
  release_channel     = "STABLE"

  master_authorized_cidrs = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
}

run "standard_cluster_is_the_default" {
  command = plan

  module {
    source = "./modules/k8s-cluster"
  }

  assert {
    condition = (
      length(google_container_cluster.primary) == 1
      && length(google_container_node_pool.primary_nodes) == 1
      && length(google_container_cluster.autopilot) == 0
    )
    error_message = "the default did not plan a Standard cluster with its node pool"
  }
  assert {
    condition     = one(google_container_cluster.primary[0].release_channel).channel == "STABLE"
    error_message = "release_channel did not reach the Standard cluster"
  }
  assert {
    condition     = one(one(google_container_cluster.primary[0].master_authorized_networks_config).cidr_blocks).cidr_block == "203.0.113.0/24"
    error_message = "master_authorized_cidrs did not reach the Standard cluster"
  }
}

run "autopilot_replaces_the_standard_cluster" {
  command = plan

  module {
    source = "./modules/k8s-cluster"
  }

  variables {
    use_autopilot = true
  }

  assert {
    condition = (
      length(google_container_cluster.autopilot) == 1
      && length(google_container_cluster.primary) == 0
      && length(google_container_node_pool.primary_nodes) == 0
    )
    error_message = "use_autopilot = true did not plan only the Autopilot cluster"
  }
  assert {
    condition     = google_container_cluster.autopilot[0].enable_autopilot && one(google_container_cluster.autopilot[0].release_channel).channel == "STABLE"
    error_message = "enable_autopilot or release_channel did not reach the Autopilot cluster"
  }
  assert {
    condition     = one(one(google_container_cluster.autopilot[0].master_authorized_networks_config).cidr_blocks).cidr_block == "203.0.113.0/24"
    error_message = "master_authorized_cidrs did not reach the Autopilot cluster"
  }
}

run "trace_bucket_expires_only_the_ttl_prefixes" {
  command = plan

  module {
    source = "./modules/storage"
  }

  variables {
    ttl_short_days = 15
    ttl_long_days  = 401
  }

  assert {
    condition = toset([
      for r in google_storage_bucket.langsmith_traces.lifecycle_rule :
      jsonencode([one(r.condition).matches_prefix, one(r.condition).age, one(r.condition).days_since_noncurrent_time])
      if one(r.action).type == "Delete"
      ]) == toset([
      jsonencode([["ttl_s/"], 15, null]),
      jsonencode([["ttl_l/"], 401, null]),
      jsonencode([["ttl_1d/"], 1, null]),
      jsonencode([["ttl_1d/"], null, 1]),
    ])
    error_message = "the trace bucket's expiry rules no longer match the TTL prefixes and inputs"
  }
}

# SmithDB deletes its own objects, so an expiry rule here would lose live data.
run "smithdb_bucket_never_expires_objects" {
  command = plan

  module {
    source = "./modules/smithdb"
  }

  variables {
    name      = "ls-prod-smithdb"
    namespace = "langsmith"

    bucket_versioning_enabled = true
  }

  assert {
    condition     = alltrue([for r in google_storage_bucket.object_store.lifecycle_rule : one(r.action).type != "Delete"])
    error_message = "the SmithDB bucket has a lifecycle rule that deletes objects"
  }
}
