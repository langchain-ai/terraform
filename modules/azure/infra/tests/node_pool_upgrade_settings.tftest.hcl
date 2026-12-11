# Per-pool upgrade settings on additional_node_pools: node_soak_duration_in_minutes
# and max_surge. Unset, no upgrade_settings block is written, so an existing pool
# plans no change. Read back through module.aks.node_pool_upgrade_settings.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      client_id       = "00000000-0000-0000-0000-000000000000"
      object_id       = "00000000-0000-0000-0000-000000000000"
      subscription_id = "00000000-0000-0000-0000-000000000000"
    }
  }
}
# The cluster module lists the subscription's AKS clusters to read the one it
# manages; the generated mock has no such shape, so give it an empty list.
mock_provider "azapi" {
  mock_data "azapi_resource_list" {
    defaults = {
      output = { clusters = [] }
    }
  }
}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "null" {}
mock_provider "time" {}

variables {
  subscription_id         = "00000000-0000-0000-0000-000000000000"
  postgres_admin_password = "fixture-not-a-real-secret-Aa1"
}

run "unset_writes_no_upgrade_settings" {
  command = plan

  assert {
    condition     = length(module.aks.node_pool_upgrade_settings["large"]) == 0
    error_message = "A pool that sets neither node_soak_duration_in_minutes nor max_surge should get no upgrade_settings block"
  }
}

run "soak_only" {
  command = plan

  variables {
    additional_node_pools = {
      data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, node_soak_duration_in_minutes = 10 }
    }
  }

  assert {
    condition     = module.aks.node_pool_upgrade_settings["data"][0].node_soak_duration_in_minutes == 10 && module.aks.node_pool_upgrade_settings["data"][0].max_surge == null
    error_message = "A pool with only a soak should get the soak and leave max_surge to AKS"
  }
}

run "soak_and_surge" {
  command = plan

  variables {
    additional_node_pools = {
      data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, node_soak_duration_in_minutes = 30, max_surge = "1" }
    }
  }

  assert {
    condition     = module.aks.node_pool_upgrade_settings["data"][0].node_soak_duration_in_minutes == 30 && module.aks.node_pool_upgrade_settings["data"][0].max_surge == "1"
    error_message = "Both settings should reach the pool"
  }
}

run "surge_percentage_only" {
  command = plan

  variables {
    additional_node_pools = {
      data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, max_surge = "33%" }
    }
  }

  assert {
    condition     = module.aks.node_pool_upgrade_settings["data"][0].max_surge == "33%" && module.aks.node_pool_upgrade_settings["data"][0].node_soak_duration_in_minutes == null
    error_message = "A percentage surge alone should be written"
  }
}

run "refuses_a_soak_over_30" {
  command = plan
  variables {
    additional_node_pools = { data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, node_soak_duration_in_minutes = 31 } }
  }
  expect_failures = [var.additional_node_pools]
}

run "refuses_a_negative_soak" {
  command = plan
  variables {
    additional_node_pools = { data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, node_soak_duration_in_minutes = -1 } }
  }
  expect_failures = [var.additional_node_pools]
}

run "refuses_a_fractional_soak" {
  command = plan
  variables {
    additional_node_pools = { data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, node_soak_duration_in_minutes = 2.5 } }
  }
  expect_failures = [var.additional_node_pools]
}

run "refuses_a_surge_that_is_not_a_count_or_percentage" {
  command = plan
  variables {
    additional_node_pools = { data = { vm_size = "Standard_E8s_v5", min_count = 3, max_count = 3, max_surge = "one" } }
  }
  expect_failures = [var.additional_node_pools]
}
