# A cluster: tenants installed as Lites with Helm, each in its own namespaces behind its own network policy,
# on nodes of its own or shared, behind one ingress. No cluster and no cloud: every provider is mocked.

mock_provider "kubernetes" {
  mock_data "kubernetes_resources" {
    defaults = { objects = [] }
  }
}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  cloud                 = "existing"
  kubeconfig            = "/dev/null"
  kube_context          = "test"
  storage_class         = "local-path-retain"
  scratch_storage_class = "local-path"
  acme_email            = "ops@example.com"
  langsmith_license_key = "test"
  resolved = {
    charts       = { langsmith = "0.18.6", "mission-control" = "1.2.10", prometheus = "30.0.0", grafana = "14.5.0", "redis-exporter" = "6.38.0", "postgres-exporter" = "8.3.0", datastores = "0.6.0-test", traefik = "43.0.0" }
    app_versions = { "mission-control" = "1.2.10" }
  }
  tenants = {
    acme   = { size = "xs", nodes = "dedicated", node = "worker-1", domain = "acme.langsmith.example.com", short_ttl_days = 7 }
    globex = { size = "s", domain = "globex.langsmith.example.com" }
  }
}

# A cluster of your own: the dedicated tenant's node is labelled and tainted for it, its pods are pinned
# there, the shared tenant's are not, and each gets its own namespaces and storage on the cluster's class.
run "a_cluster_of_your_own_with_a_dedicated_and_a_shared_tenant" {
  command = plan
  assert {
    condition     = kubernetes_labels.tenant_node["acme"].labels["langsmith-lite/tenant"] == "acme" && kubernetes_node_taint.tenant_node["acme"].metadata[0].name == "worker-1" && length(kubernetes_labels.tenant_node) == 1
    error_message = "the dedicated tenant's node should be labelled and tainted for it, and no other."
  }
  assert {
    condition = (
      output.values.acme.langsmith.values.backend.deployment.nodeSelector["langsmith-lite/tenant"] == "acme" &&
      output.values.acme.datastores.values.tolerations[0].value == "acme" &&
      !can(output.values.globex.langsmith.values.backend.deployment.nodeSelector)
    )
    error_message = "the dedicated tenant's pods should be pinned to its node; the shared tenant's should not."
  }
  assert {
    condition = (
      output.tenants.acme.namespaces.langsmith == "acme" && output.tenants.globex.namespaces.data == "globex-data" &&
      output.values.globex.datastores.values.storageClass == "local-path-retain" &&
      output.tenants.acme.url == "https://acme.langsmith.example.com" &&
      output.values.acme.langsmith.values.ingress.ingressClassName == "lite" &&
      output.cluster_request == null
    )
    error_message = "each tenant should have its own namespaces, the cluster's storage class, its own domain on the cluster's ingress class, and nothing asked of a provider."
  }
  assert {
    condition     = output.tenants.acme.retention.short_days == 7 && output.tenants.globex.retention.long_days == 30
    error_message = "The plan summary must include each tenant's effective retention."
  }
}

run "a_mistyped_tenant_setting_is_rejected" {
  command = plan
  variables {
    tenants = {
      acme = { domain = "acme.langsmith.example.com", short_ttl_day = 90 }
    }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_legacy_objects_namespace_blocks_the_plan" {
  command = plan
  override_data {
    target = data.kubernetes_resources.legacy_tenant_namespace
    values = { objects = [{ metadata = { name = "lite-tenants" } }] }
  }
  expect_failures = [terraform_data.tenants]
}

# On a provider the cluster is asked for: a pool of the size's machine for each dedicated tenant, the same
# machine a box of that size gets, and a shared pool that grows with the shared tenants.
run "aws_is_asked_for_a_pool_for_each_dedicated_tenant" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition = (
      output.cluster_request.tenant_pools.acme.instance_type == "r7i.large" &&
      output.cluster_request.tenant_pools.acme.taint.value == "acme" &&
      !contains(keys(output.cluster_request.tenant_pools), "globex") &&
      output.cluster_request.shared_pool.min == 1 && output.cluster_request.shared_pool.nodes == 1 && output.cluster_request.kubernetes_version == "1.35"
    )
    error_message = "size xs's dedicated pool should be r7i.large, tainted for its tenant; the shared tenant should go on the shared pool."
  }
  assert {
    condition     = kubernetes_storage_class_v1.retain[0].reclaim_policy == "Retain" && kubernetes_storage_class_v1.retain[0].storage_provisioner == "ebs.csi.aws.com" && output.values.acme.datastores.values.storageClass == "lite-retain"
    error_message = "on a provider Lite should make a Retain class from its CSI driver and put the stores on it."
  }
}

run "azure_pools_are_the_sizes_vms" {
  command = plan
  variables {
    cloud            = "azure"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = { acme = "t1234567890a" } }
  }
  assert {
    condition     = output.cluster_request.tenant_pools.acme.instance_type == "Standard_E2s_v5" && output.cluster_request.region == "eastus" && output.tenants.acme.pool == "t1234567890a"
    error_message = "size xs's dedicated pool on Azure should be Standard_E2s_v5, in eastus by default."
  }
}

run "gcp_pools_are_the_sizes_machines_in_the_project_asked_for" {
  command = plan
  variables {
    cloud            = "gcp"
    project          = "lite-test-project"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = { acme = "t1234567890a" } }
  }
  assert {
    condition     = output.cluster_request.tenant_pools.acme.instance_type == "n2-highmem-2" && output.cluster_request.region == "us-central1" && output.cluster_request.project == "lite-test-project" && output.cluster_request.system_pool.instance_type == "n2-standard-4" && output.tenants.acme.pool == "t1234567890a"
    error_message = "size xs's dedicated pool on Google Cloud should be n2-highmem-2, in us-central1 by default, in the project asked for."
  }
  assert {
    condition     = kubernetes_storage_class_v1.retain[0].storage_provisioner == "pd.csi.storage.gke.io" && kubernetes_storage_class_v1.retain[0].parameters.type == "pd-balanced" && kubernetes_storage_class_v1.retain[0].parameters["csi.storage.k8s.io/fstype"] == "xfs" && kubernetes_storage_class_v1.retain[0].reclaim_policy == "Retain"
    error_message = "on GKE the Retain class should be a balanced persistent disk from GKE's CSI driver, formatted XFS."
  }
}

run "gcp_without_a_project_is_refused" {
  command = plan
  variables {
    cloud            = "gcp"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = { acme = "t1234567890a" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "an_aws_request_carries_no_project" {
  command = plan
  variables {
    cloud            = "aws"
    project          = "lite-test-project"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = !contains(keys(output.cluster_request), "project")
    error_message = "project is Google Cloud's alone: cluster/aws's request has no such field."
  }
}

run "a_tenant_without_a_domain_is_refused" {
  command = plan
  variables {
    tenants = { acme = { size = "xs" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_dedicated_tenant_on_a_cluster_of_your_own_names_its_node" {
  command = plan
  variables {
    tenants = { acme = { size = "xs", nodes = "dedicated", domain = "acme.langsmith.example.com" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_tenant_cannot_run_its_own_observability" {
  command = plan
  variables {
    tenants = { acme = { size = "s", observability = true, domain = "acme.langsmith.example.com" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_cluster_of_your_own_needs_its_storage_classes" {
  command = plan
  variables {
    storage_class = ""
  }
  expect_failures = [terraform_data.tenants]
}
