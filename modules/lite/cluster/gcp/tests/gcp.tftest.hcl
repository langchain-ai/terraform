# The GKE cluster from the cluster root's request: the version, project and region asked for with
# Dataplane V2 enforcing NetworkPolicy, private nodes in one zone, a pool a tenant with its label and
# taint, no shared pool at max = 0, and the API server never open to the world. No Google credentials:
# every call is mocked.

mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["us-central1-c", "us-central1-a", "us-central1-b"] }
  }
  mock_resource "google_compute_network" {
    defaults = { id = "projects/lite-test-project/global/networks/lite-test" }
  }
  mock_resource "google_compute_subnetwork" {
    defaults = { id = "projects/lite-test-project/regions/us-central1/subnetworks/lite-test" }
  }
  mock_resource "google_service_account" {
    defaults = { email = "lite-test-nodes@lite-test-project.iam.gserviceaccount.com" }
  }
  mock_resource "google_container_cluster" {
    defaults = {
      id          = "projects/lite-test-project/locations/us-central1/clusters/lite-test"
      endpoint    = "203.0.113.10"
      master_auth = [{ cluster_ca_certificate = "Y2E=", client_certificate = "", client_key = "", client_certificate_config = [] }]
    }
  }
}

variables {
  request = {
    cloud       = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", kubernetes_version = "1.35"
    admin_cidrs = ["203.0.113.7/32"]
    system_pool = { instance_type = "n4-standard-4", min = 2, max = 3 }
    shared_pool = { instance_type = "n4-highmem-16", nodes = 3, min = 3, max = 4 }
    tenant_pools = {
      "acme-prod" = { instance_type = "n4-highmem-4", labels = { "langsmith-lite/tenant" = "acme-prod" }, taint = { key = "langsmith-lite/tenant", value = "acme-prod", effect = "NoSchedule" } }
    }
  }
}

run "the_cluster_is_the_version_and_region_asked_for_and_enforces_network_policy" {
  command = plan
  assert {
    condition     = google_container_cluster.this.min_master_version == "1.35" && google_container_cluster.this.location == "us-central1" && google_container_cluster.this.name == "lite-test"
    error_message = "the cluster should be Kubernetes 1.35, its control plane in us-central1."
  }
  assert {
    condition     = google_container_cluster.this.datapath_provider == "ADVANCED_DATAPATH" && google_container_cluster.this.networking_mode == "VPC_NATIVE"
    error_message = "tenants are isolated by NetworkPolicy, so Dataplane V2 must enforce it."
  }
  assert {
    condition     = google_container_cluster.this.node_locations == toset(["us-central1-a"])
    error_message = "every node should be in the region's first zone, where the tenants' disks are."
  }
  assert {
    condition     = can(regex("^[a-z](?:[-a-z0-9]{4,28}[a-z0-9])$", google_service_account.nodes.account_id))
    error_message = "the nodes' account ID should be one Google accepts."
  }
  assert {
    condition     = google_container_cluster.this.private_cluster_config[0].enable_private_nodes && !google_container_cluster.this.private_cluster_config[0].enable_private_endpoint && length(google_compute_router_nat.this.name) > 0
    error_message = "the nodes should be private, reaching out through Cloud NAT, with the API server's public endpoint kept."
  }
  assert {
    condition     = [for c in google_container_cluster.this.master_authorized_networks_config[0].cidr_blocks : c.cidr_block] == ["203.0.113.7/32"] && google_container_cluster.this.resource_labels["langsmith-lite"] == "lite-test"
    error_message = "the API server should be open to admin_cidrs only, and the cluster labeled for the install."
  }
  assert {
    condition     = !google_container_cluster.this.deletion_protection && google_container_cluster.this.remove_default_node_pool
    error_message = "make down must be able to destroy the cluster, and every pool should be this root's own."
  }
}

run "each_tenant_gets_one_node_with_its_label_and_taint_and_a_short_name" {
  command = apply
  assert {
    condition     = length(google_container_node_pool.tenant) == 1 && google_container_node_pool.tenant["acme-prod"].node_count == 1 && google_container_node_pool.tenant["acme-prod"].node_config[0].labels["langsmith-lite/tenant"] == "acme-prod" && google_container_node_pool.tenant["acme-prod"].node_config[0].machine_type == "n4-highmem-4"
    error_message = "a tenant's pool should be one node of its size's machine, with its label."
  }
  assert {
    condition     = [for t in google_container_node_pool.tenant["acme-prod"].node_config[0].taint : "${t.key}=${t.value}:${t.effect}"] == ["langsmith-lite/tenant=acme-prod:NO_SCHEDULE"]
    error_message = "a tenant's pool should carry its NoSchedule taint, spelled as GKE spells it."
  }
  assert {
    condition     = length(output.cluster.tenant_pools["acme-prod"]) <= 40 && can(regex("^[a-z][a-z0-9-]*$", output.cluster.tenant_pools["acme-prod"]))
    error_message = "a pool name should be lowercase, start with a letter, and be at most 40 characters."
  }
  assert {
    condition     = output.cluster.csi_provisioner == "pd.csi.storage.gke.io" && output.cluster.name == "lite-test" && output.cluster.endpoint == "https://203.0.113.10"
    error_message = "the cluster output should name the cluster, its endpoint and the persistent disk CSI driver."
  }
  assert {
    condition     = yamldecode(output.kubeconfig).users[0].user.exec.command == "gke-gcloud-auth-plugin" && yamldecode(output.kubeconfig).clusters[0].cluster.server == "https://203.0.113.10"
    error_message = "the kubeconfig should reach the endpoint and sign in with gke-gcloud-auth-plugin."
  }
  assert {
    condition     = google_container_node_pool.system.node_config[0].service_account == "lite-test-nodes@lite-test-project.iam.gserviceaccount.com" && google_project_iam_member.nodes.role == "roles/container.defaultNodeServiceAccount"
    error_message = "the nodes should run as their own service account with GKE's least-privileged node role."
  }
  assert {
    condition     = google_container_node_pool.tenant["acme-prod"].node_config[0].workload_metadata_config[0].mode == "GKE_METADATA" && google_container_cluster.this.workload_identity_config[0].workload_pool == "lite-test-project.svc.id.goog" && google_container_node_pool.tenant["acme-prod"].management[0].auto_upgrade
    error_message = "every pool should hide the node's metadata from pods behind Workload Identity, and be repaired and upgraded by GKE."
  }
}

run "the_shared_pool_starts_at_the_nodes_its_tenants_need_and_scales_to_its_max" {
  command = plan
  assert {
    condition     = length(google_container_node_pool.shared) == 1 && google_container_node_pool.shared[0].initial_node_count == 3 && google_container_node_pool.shared[0].autoscaling[0].min_node_count == 3 && google_container_node_pool.shared[0].autoscaling[0].max_node_count == 4
    error_message = "the shared pool should start at min, the nodes the shared tenants' requests fill, and let GKE's autoscaler grow it to max."
  }
}

run "no_shared_pool_when_its_max_is_zero" {
  command = plan
  variables {
    request = {
      cloud        = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "n4-standard-4", min = 2, max = 3 }
      shared_pool  = { instance_type = "n4-highmem-16", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  assert {
    condition     = length(google_container_node_pool.shared) == 0
    error_message = "shared_pool.max = 0 should make no shared pool."
  }
}

run "an_azure_request_is_refused_here" {
  command = plan
  variables {
    request = {
      cloud        = "azure", name = "lite-test", project = "lite-test-project", region = "eastus", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "Standard_D4s_v5", min = 2, max = 3 }
      shared_pool  = { instance_type = "Standard_E8s_v5", nodes = 3, min = 1, max = 4 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

run "a_request_without_a_project_is_refused" {
  command = plan
  variables {
    request = {
      cloud        = "gcp", name = "lite-test", project = "", region = "us-central1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "n4-standard-4", min = 2, max = 3 }
      shared_pool  = { instance_type = "n4-highmem-16", nodes = 3, min = 3, max = 4 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

run "an_open_api_server_is_refused" {
  command = plan
  variables {
    request = {
      cloud        = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", kubernetes_version = "1.35"
      admin_cidrs  = ["0.0.0.0/0"]
      system_pool  = { instance_type = "n4-standard-4", min = 2, max = 3 }
      shared_pool  = { instance_type = "n4-highmem-16", nodes = 3, min = 3, max = 4 }
      tenant_pools = {}
    }
  }
  expect_failures = [var.request]
}

# A 29-character name cut to 30 with "-nodes" ended in a hyphen, which Google refuses;
# the account is named for the name's hash, so any name gives a valid ID.
run "a_long_cluster_name_still_gives_a_valid_account_id" {
  command = plan
  variables {
    request = {
      cloud        = "gcp", name = "a-very-long-cluster-name-1234", project = "lite-test-project", region = "us-central1", kubernetes_version = "1.35"
      admin_cidrs  = ["203.0.113.7/32"]
      system_pool  = { instance_type = "n4-standard-4", min = 2, max = 3 }
      shared_pool  = { instance_type = "n4-highmem-16", nodes = 0, min = 0, max = 0 }
      tenant_pools = {}
    }
  }
  assert {
    condition     = can(regex("^[a-z](?:[-a-z0-9]{4,28}[a-z0-9])$", google_service_account.nodes.account_id))
    error_message = "a 29-character cluster name should still give the nodes an account ID Google accepts."
  }
}

# Each tenant's daily backup: Backup for GKE, a plan a tenant on its own namespaces and their volumes.
run "each_tenant_gets_its_own_backup_plan" {
  command = plan
  variables {
    request = {
      cloud       = "gcp", name = "lite-test", project = "lite-test-project", region = "us-central1", kubernetes_version = "1.35"
      admin_cidrs = ["203.0.113.7/32"]
      system_pool = { instance_type = "n4-standard-4", min = 2, max = 3 }
      shared_pool = { instance_type = "n4-highmem-16", nodes = 3, min = 3, max = 4 }
      tenant_pools = {
        "acme-prod" = { instance_type = "n4-highmem-4", labels = { "langsmith-lite/tenant" = "acme-prod" }, taint = { key = "langsmith-lite/tenant", value = "acme-prod", effect = "NoSchedule" } }
      }
      backup = { days = 7, namespaces = { acme = ["acme", "acme-data"], beta = ["beta", "beta-data"] } }
    }
  }
  assert {
    condition = (
      length(google_gke_backup_backup_plan.tenant) == 2 &&
      one(google_gke_backup_backup_plan.tenant["acme"].backup_config[0].selected_namespaces).namespaces == tolist(["acme", "acme-data"]) &&
      google_gke_backup_backup_plan.tenant["acme"].backup_config[0].include_volume_data &&
      google_gke_backup_backup_plan.tenant["acme"].backup_schedule[0].cron_schedule == "0 3 * * *" &&
      google_gke_backup_backup_plan.tenant["acme"].retention_policy[0].backup_retain_days == 7 &&
      google_container_cluster.this.addons_config[0].gke_backup_agent_config[0].enabled
    )
    error_message = "each tenant should have a daily Backup for GKE plan of its own namespaces and volumes, kept 7 days, through the cluster's backup agent."
  }
}

run "a_tenant_with_an_address_gets_its_record_and_one_without_none_yet" {
  command = plan
  variables {
    request          = merge(var.request, { dns = { zone = "lite-zone", domains = { acme = "acme.lite.example.com", beta = "beta.lite.example.com" } } })
    tenant_addresses = { acme = "198.51.100.10" }
  }
  assert {
    condition     = length(google_dns_record_set.tenant) == 1 && google_dns_record_set.tenant["acme"].name == "acme.lite.example.com." && one(google_dns_record_set.tenant["acme"].rrdatas) == "198.51.100.10"
    error_message = "a tenant whose load balancer has an address should get a record there; one without an address, none yet."
  }
}

run "no_records_without_a_dns_zone" {
  command = plan
  variables {
    tenant_addresses = { acme = "198.51.100.10" }
  }
  assert {
    condition     = length(google_dns_record_set.tenant) == 0
    error_message = "without dns_zone the records are the operator's."
  }
}
