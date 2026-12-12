# Apply tests with mocked providers: no credentials and no state. Run with
# terraform init -backend=false && terraform test in the module directory.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000000"
    }
  }
  mock_data "azurerm_resources" {
    defaults = {
      resources = [{ name = "dp-smith-aks" }]
    }
  }
  mock_data "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "55555555-5555-5555-5555-555555555555"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod"
    }
  }
  mock_resource "azurerm_key_vault" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod/providers/Microsoft.KeyVault/vaults/ls-prod-abcdef"
    }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "66666666-6666-6666-6666-666666666666"
    }
  }
  mock_resource "azurerm_role_definition" {
    defaults = {
      role_definition_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/77777777-7777-7777-7777-777777777777"
    }
  }
}

mock_provider "azuread" {
  mock_resource "azuread_service_principal" {
    defaults = {
      object_id = "88888888-8888-8888-8888-888888888888"
    }
  }
}

mock_provider "random" {}

variables {
  langsmith_app_client_id = "5b0a74cb-9f37-4797-b557-c15d7be80d3b"
  external_id             = "external-id"
}

# The IAM mode matrix. Features add grants; byo_iam only decides who creates
# them. See grants.tf.

run "no_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus" } }
  }

  assert {
    condition     = length(azurerm_role_assignment.identity) + length(azurerm_role_assignment.langsmith_delegated) == 0
    error_message = "Without byo_iam and without features outside the resource group, LangSmith creates every grant."
  }
}

run "byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true } }
  }

  assert {
    condition     = length(azurerm_role_assignment.identity) == 10 && length(azurerm_role_assignment.langsmith_delegated) == 0
    error_message = "byo_iam: the module creates the 10 base grants and no delegation."
  }

  assert {
    condition     = azurerm_role_assignment.identity["prod/aks-network"].principal_id == azurerm_user_assigned_identity.data_plane["prod/aks"].principal_id
    error_message = "byo_iam grants go to the identities that the module creates."
  }
}

run "byo_vnet_with_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, byo_vnet = { vnet_id = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet", subnets = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" } } } }
  }

  assert {
    condition     = azurerm_role_assignment.identity["prod/aks-subnet"].scope == "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks" && length(azurerm_role_assignment.langsmith_delegated) == 0
    error_message = "byo_vnet with byo_iam: the module grants the AKS identity on the subnet. LangSmith gets no delegation."
  }
}

run "byo_vnet_without_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", byo_vnet = { vnet_id = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet", subnets = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" } } } }
  }

  assert {
    condition     = length(azurerm_role_assignment.identity) == 0 && keys(azurerm_role_assignment.langsmith_delegated) == ["prod/aks-subnet"]
    error_message = "byo_vnet without byo_iam: one delegation on the AKS subnet, and no module grants."
  }

  assert {
    condition = (
      azurerm_role_assignment.langsmith_delegated["prod/aks-subnet"].role_definition_name == "Role Based Access Control Administrator" &&
      azurerm_role_assignment.langsmith_delegated["prod/aks-subnet"].scope == "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks" &&
      azurerm_role_assignment.langsmith_delegated["prod/aks-subnet"].principal_id == "88888888-8888-8888-8888-888888888888"
    )
    error_message = "The delegation goes to the LangSmith service principal, on the AKS subnet only."
  }

  assert {
    condition = alltrue([for part in [
      "GuidEquals {4d97b98b-1d4f-4787-a291-c67834d212e7}",
      "StringEqualsIgnoreCase {'ServicePrincipal'}",
      "GuidNotEquals {88888888-8888-8888-8888-888888888888}",
      "roleAssignments/delete",
    ] : strcontains(azurerm_role_assignment.langsmith_delegated["prod/aks-subnet"].condition, part)])
    error_message = "The delegation allows only Network Contributor, only for service principals, never for LangSmith itself."
  }

  assert {
    condition     = output.grants["prod/aks-subnet"].created_by == "langsmith"
    error_message = "The grants output shows that LangSmith creates the AKS subnet grant."
  }
}

run "byo_vnet_udr_without_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", byo_vnet = {
      vnet_id       = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet"
      subnets       = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" }
      outbound_type = "USER_DEFINED_ROUTING"
    } } }
  }

  assert {
    condition     = toset(keys(azurerm_role_assignment.langsmith_delegated)) == toset(["prod/aks-subnet"])
    error_message = "USER_DEFINED_ROUTING adds no delegation on the route table. Azure CNI writes no routes."
  }
}

run "byo_vnet_without_byo_iam_reduced_access" {
  variables {
    data_planes = { prod = { location = "eastus", reduced_access = true, byo_vnet = { vnet_id = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet", subnets = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" } } } }
  }

  assert {
    condition     = length(azurerm_role_assignment.langsmith_delegated) == 0
    error_message = "reduced_access removes the delegations, like User Access Administrator."
  }
}

run "engine_without_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", engine_foundry_resource_id = "/subscriptions/s/resourceGroups/ai/providers/Microsoft.CognitiveServices/accounts/foundry" } }
  }

  assert {
    condition = (
      keys(azurerm_role_assignment.identity) == ["prod/engine-foundry"] &&
      azurerm_role_assignment.identity["prod/engine-foundry"].principal_id == "55555555-5555-5555-5555-555555555555" &&
      data.azurerm_user_assigned_identity.engine_workload["prod"].name == "langsmith-workload-identity" &&
      length(azurerm_role_assignment.langsmith_delegated) == 0
    )
    error_message = "after_active grants without byo_iam go to the identity that LangSmith created, with no delegation."
  }
}

run "byo_vnet_with_flow_logs" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", byo_vnet = { vnet_id = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet", subnets = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" } }, flow_logs = { storage_account_id = "sa" } } }
  }

  expect_failures = [var.data_planes]
}

run "egress_firewall" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", egress_firewall = true, reduced_access = true } }
  }

  assert {
    condition     = contains(azurerm_role_definition.langsmith_byoc["prod"].permissions[0].actions, "Microsoft.Network/azureFirewalls/delete")
    error_message = "egress_firewall adds the firewall actions, also with reduced_access."
  }
}

run "byo_vnet_with_egress_firewall" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", byo_vnet = { vnet_id = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet", subnets = { aks = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/aks", private_endpoints = "/subscriptions/s/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/pe" } }, egress_firewall = true } }
  }

  expect_failures = [var.data_planes]
}
