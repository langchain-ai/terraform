mock_provider "kubernetes" {
  mock_data "kubernetes_resources" {
    defaults = { objects = [] }
  }
}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  cloud                 = "aws"
  kubeconfig            = "/dev/null"
  kube_context          = "test"
  admin_cidrs           = ["203.0.113.7/32"]
  acme_email            = "ops@example.com"
  langsmith_license_key = "test"
  provider_cluster      = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = {} }
  resolved = {
    charts       = { langsmith = "0.18.6", "mission-control" = "1.2.10", prometheus = "30.0.0", grafana = "14.5.0", "redis-exporter" = "6.38.0", "postgres-exporter" = "8.3.0", datastores = "0.6.0-test", traefik = "43.0.0" }
    app_versions = { "mission-control" = "1.2.10" }
  }
  tenants = { for i in range(4) : "tenant-${i}" => { size = "l", domain = "tenant-${i}.example.com" } }
}

# A size-l node (r7i.4xlarge) allows (16,000m - 1,000m) x 0.85 = 12,750m and (131,072 - 3,072) x 0.85 = 108,800 MiB.
run "four_large_tenants_have_enough_fixed_aws_nodes" {
  command = plan
  assert {
    condition = (
      output.cluster_request.shared_pool.instance_type == "r7i.4xlarge" &&
      output.cluster_request.shared_pool.nodes > 1 &&
      output.cluster_request.shared_pool.min == output.cluster_request.shared_pool.nodes &&
      output.cluster_request.shared_pool.max == output.cluster_request.shared_pool.nodes + 1 &&
      output.cluster_request.shared_pool.nodes == max(
        ceil(sum([for t in output.tenants : t.requested.mem_mi]) / 108800),
        ceil(sum([for t in output.tenants : t.requested.cpu_m]) / 12750),
      )
    )
    error_message = "Four size-l tenants need the nodes their requests fill after reservation and headroom, not one node per four tenants."
  }
}

run "a_null_custom_type_uses_the_default_machine" {
  command = plan
  variables {
    shared_instance_type = null
  }
  assert {
    condition     = output.cluster_request.shared_pool == run.four_large_tenants_have_enough_fixed_aws_nodes.cluster_request.shared_pool
    error_message = "Null and unset custom types must both use the default size-l capacity."
  }
}

run "four_large_tenants_have_enough_azure_minimum_capacity" {
  command = plan
  variables {
    cloud            = "azure"
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = {} }
  }
  assert {
    condition = (
      output.cluster_request.shared_pool.instance_type == "Standard_E16s_v5" &&
      output.cluster_request.shared_pool.nodes == run.four_large_tenants_have_enough_fixed_aws_nodes.cluster_request.shared_pool.nodes &&
      output.cluster_request.shared_pool.min == output.cluster_request.shared_pool.nodes &&
      output.cluster_request.shared_pool.max == output.cluster_request.shared_pool.nodes + 1
    )
    error_message = "AKS's minimum must cover the tenants' requests without waiting for autoscaling; max keeps one extra node."
  }
}

run "four_large_tenants_have_enough_gke_minimum_capacity" {
  command = plan
  variables {
    cloud            = "gcp"
    project          = "lite-test-project"
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = {} }
  }
  assert {
    condition = (
      output.cluster_request.shared_pool.instance_type == "n2-highmem-16" &&
      output.cluster_request.shared_pool.nodes == run.four_large_tenants_have_enough_fixed_aws_nodes.cluster_request.shared_pool.nodes &&
      output.cluster_request.shared_pool.min == output.cluster_request.shared_pool.nodes &&
      output.cluster_request.shared_pool.max == output.cluster_request.shared_pool.nodes + 1
    )
    error_message = "GKE's minimum must cover the tenants' requests without waiting for autoscaling, as on AKS; max keeps one extra node."
  }
}

run "mixed_sizes_use_their_requests_and_exclude_dedicated_tenants" {
  command = plan
  variables {
    tenants = {
      tiny      = { size = "xs", domain = "tiny.example.com" }
      small     = { size = "s", domain = "small.example.com" }
      medium    = { size = "m", domain = "medium.example.com" }
      large     = { size = "l", domain = "large.example.com" }
      dedicated = { size = "l", nodes = "dedicated", domain = "dedicated.example.com" }
    }
  }
  assert {
    condition = (
      output.cluster_request.shared_pool.nodes == max(
        ceil(sum([for n, t in output.tenants : t.requested.mem_mi if n != "dedicated"]) / 108800),
        ceil(sum([for n, t in output.tenants : t.requested.cpu_m if n != "dedicated"]) / 12750),
      ) &&
      length(output.cluster_request.tenant_pools) == 1
    )
    error_message = "Mixed tenants must be summed by their actual requests, without charging dedicated pods to the shared pool."
  }
}

run "cpu_overrides_can_determine_the_node_count" {
  command = plan
  variables {
    tenants = { for i in range(2) : "tenant-${i}" => {
      size   = "xs"
      domain = "tenant-${i}.example.com"
      resources = {
        smithdb = { cpu_m = 12000, mem_mi = 4096, lim_cpu_m = 12000, lim_mem_mi = 4096 }
      }
    } }
  }
  assert {
    condition = (
      output.cluster_request.shared_pool.nodes == ceil(sum([for t in output.tenants : t.requested.cpu_m]) / 12750) &&
      output.cluster_request.shared_pool.nodes > ceil(sum([for t in output.tenants : t.requested.mem_mi]) / 108800)
    )
    error_message = "CPU requests, including resource overrides, must bind even when memory fits on one node."
  }
}

run "known_custom_type_uses_its_own_capacity" {
  command = plan
  variables {
    shared_instance_type = "r7i.2xlarge"
  }
  assert {
    condition = (
      output.cluster_request.shared_pool.instance_type == "r7i.2xlarge" &&
      output.cluster_request.shared_pool.nodes == max(
        ceil(sum([for t in output.tenants : t.requested.mem_mi]) / 53964),
        ceil(sum([for t in output.tenants : t.requested.cpu_m]) / 6162),
      )
    )
    error_message = "A custom size-m node has its own reservation and fewer CPUs than the default, not size-l capacity."
  }
}

run "azure_custom_types_also_use_their_own_capacity" {
  command = plan
  variables {
    cloud                = "azure"
    shared_instance_type = "Standard_E8s_v5"
    provider_cluster     = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = {} }
  }
  assert {
    condition     = output.cluster_request.shared_pool.nodes == run.known_custom_type_uses_its_own_capacity.cluster_request.shared_pool.nodes && output.cluster_request.shared_pool.instance_type == "Standard_E8s_v5"
    error_message = "Equivalent custom machines on AWS and Azure should yield the same capacity."
  }
}

run "gcp_custom_types_also_use_their_own_capacity" {
  command = plan
  variables {
    cloud                = "gcp"
    project              = "lite-test-project"
    shared_instance_type = "n2-highmem-8"
    provider_cluster     = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = {} }
  }
  assert {
    condition     = output.cluster_request.shared_pool.nodes == run.known_custom_type_uses_its_own_capacity.cluster_request.shared_pool.nodes && output.cluster_request.shared_pool.instance_type == "n2-highmem-8"
    error_message = "Equivalent custom machines on AWS and Google Cloud should yield the same capacity."
  }
}

run "an_aws_machine_on_gcp_is_rejected" {
  command = plan
  variables {
    cloud                = "gcp"
    project              = "lite-test-project"
    shared_instance_type = "r7i.4xlarge"
    provider_cluster     = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = {} }
  }
  expect_failures = [var.shared_instance_type]
}

run "an_unknown_custom_type_is_rejected" {
  command = plan
  variables {
    shared_instance_type = "mystery.16xlarge"
  }
  expect_failures = [var.shared_instance_type]
}

run "a_custom_type_from_the_wrong_cloud_is_rejected" {
  command = plan
  variables {
    shared_instance_type = "Standard_D16s_v5"
  }
  expect_failures = [var.shared_instance_type]
}

run "a_pod_that_cannot_fit_one_custom_node_is_rejected" {
  command = plan
  variables {
    shared_instance_type = "r7i.large"
  }
  expect_failures = [terraform_data.tenants]
}

run "an_oversized_cpu_override_is_rejected_even_on_the_default_type" {
  command = plan
  variables {
    tenants = {
      tenant = {
        size = "xs", domain = "tenant.example.com"
        resources = {
          smithdb = { cpu_m = 13000, mem_mi = 4096, lim_cpu_m = 13000, lim_mem_mi = 4096 }
        }
      }
    }
  }
  expect_failures = [terraform_data.tenants]
}

run "memory_overrides_must_fit_after_reservation_and_headroom" {
  command = plan
  variables {
    shared_instance_type = "r7i.large"
    tenants = {
      tenant = {
        size = "xs", domain = "tenant.example.com"
        resources = {
          smithdb = { cpu_m = 500, mem_mi = 14000, lim_cpu_m = 1000, lim_mem_mi = 14000 }
        }
      }
    }
  }
  expect_failures = [terraform_data.tenants]
}

run "an_existing_cluster_does_not_use_the_managed_capacity_catalog" {
  command = plan
  variables {
    cloud                 = "existing"
    shared_instance_type  = "operator-managed"
    storage_class         = "retain"
    scratch_storage_class = "scratch"
  }
  assert {
    condition     = output.cluster_request == null
    error_message = "Existing clusters stay operator-sized, with no provider pool request."
  }
}

run "no_shared_tenants_need_no_shared_nodes" {
  command = plan
  variables {
    tenants = { tenant = { size = "l", nodes = "dedicated", domain = "tenant.example.com" } }
  }
  assert {
    condition     = output.cluster_request.shared_pool.nodes == 0 && output.cluster_request.shared_pool.min == 0 && output.cluster_request.shared_pool.max == 0
    error_message = "An all-dedicated cluster must not provision a shared pool."
  }
}
