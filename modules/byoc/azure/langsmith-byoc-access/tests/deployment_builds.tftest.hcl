# Apply tests with mocked providers: no credentials and no state. Run with
# terraform init -backend=false && terraform test in the module directory.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "00000000-0000-0000-0000-000000000000"
    }
  }
  mock_data "azurerm_container_registry" {
    defaults = {
      id            = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod/providers/Microsoft.ContainerRegistry/registries/prodmirror"
      admin_enabled = false
      sku           = "Premium"
      location      = "eastus"
      login_server  = "ProdMirror-abc123.azurecr.io"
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

run "byo_iam_without_builds" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true } }
  }

  assert {
    condition     = output.data_planes.prod.image_mirror_registry == null && length(data.azurerm_container_registry.image_mirror) == 0 && !contains(keys(azurerm_user_assigned_identity.data_plane), "prod/image-mirror")
    error_message = "No registry lookup or mirror identity by default."
  }

  assert {
    condition     = length([for key in keys(azurerm_user_assigned_identity.data_plane) : key if contains(["prod/deployment-builds", "prod/host-backend"], key)]) == 0
    error_message = "Without deployment_builds or dedicated_deployments, the module creates no build or host-backend identity."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployment_builds_push) + length(azurerm_role_assignment.deployment_builds_kubelet_pull) + length(data.azurerm_resources.kubelet_cluster) + length(azurerm_role_definition.cli_builds_registry) + length(azurerm_role_definition.cli_builds_sources) + length(azurerm_role_assignment.cli_builds_image_delete) + length(azurerm_role_assignment.host_backend_observability) == 0
    error_message = "Without deployment_builds, the module reads no cluster and creates no build roles or grants."
  }
}

run "byo_iam_with_builds" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, deployment_builds = true } }
  }

  assert {
    condition     = [azurerm_user_assigned_identity.data_plane["prod/deployment-builds"].name, azurerm_user_assigned_identity.data_plane["prod/host-backend"].name] == ["langsmith-deployment-builds-identity", "langsmith-host-backend-identity"]
    error_message = "Deployment builds create the build and host-backend identities with the names that LangSmith observes."
  }

  assert {
    condition = [for grant in [azurerm_role_assignment.deployment_builds_push["prod"], azurerm_role_assignment.deployment_builds_kubelet_pull["prod"]] : [grant.role_definition_name, grant.principal_id, grant.scope]] == [
      ["AcrPush", "66666666-6666-6666-6666-666666666666", "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod"],
      ["AcrPull", "55555555-5555-5555-5555-555555555555", "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod"],
    ]
    error_message = "The build identity may push and the kubelet may pull, on the data plane resource group only."
  }

  assert {
    condition = [data.azurerm_resources.kubelet_cluster["prod"].resource_group_name, data.azurerm_user_assigned_identity.kubelet["prod"].name, data.azurerm_user_assigned_identity.kubelet["prod"].resource_group_name] == [
      "langsmith-byoc-prod", "dp-smith-aks-agentpool", "dp-smith-aks-nodes",
    ]
    error_message = "The module finds the cluster in the data plane resource group and reads its kubelet identity from the node resource group."
  }

  assert {
    condition = [for grant in [azurerm_role_assignment.cli_builds_registry["prod"], azurerm_role_assignment.cli_builds_image_delete["prod"], azurerm_role_assignment.cli_builds_sources["prod"]] : [grant.principal_id, grant.scope]] == [
      for _ in range(3) : ["66666666-6666-6666-6666-666666666666", "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/langsmith-byoc-prod"]
    ]
    error_message = "The host-backend identity gets the CLI build grants on the data plane resource group only."
  }

  assert {
    condition     = azurerm_role_assignment.cli_builds_image_delete["prod"].role_definition_name == "AcrDelete"
    error_message = "The host-backend identity may delete images."
  }

  assert {
    condition     = strcontains(azurerm_role_assignment.cli_builds_sources["prod"].condition, "containers:name] StringEquals 'source'")
    error_message = "The source role reaches only the source container."
  }

  assert {
    condition = alltrue([for action in one(azurerm_role_definition.cli_builds_registry["prod"].permissions).actions : startswith(action, "Microsoft.ContainerRegistry/registries/")]) && one(azurerm_role_definition.cli_builds_sources["prod"].permissions).actions == tolist([
      "Microsoft.Storage/storageAccounts/blobServices/generateUserDelegationKey/action",
    ])
    error_message = "The CLI build roles hold registry token actions and the user delegation key action only."
  }

  assert {
    condition     = length(azurerm_role_assignment.host_backend_observability) == 2 && length(azurerm_role_assignment.host_backend_dedicated_deployments) == 0
    error_message = "The host-backend identity reads deployment observability, without the dedicated deployments role."
  }
}

run "byo_iam_with_dedicated_deployments_only" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, dedicated_deployments = true } }
  }

  assert {
    condition     = contains(keys(azurerm_user_assigned_identity.data_plane), "prod/host-backend") && !contains(keys(azurerm_user_assigned_identity.data_plane), "prod/deployment-builds")
    error_message = "Dedicated deployments create the host-backend identity without the build identity."
  }

  assert {
    condition     = length(azurerm_role_assignment.host_backend_dedicated_deployments) == 1 && length(azurerm_role_assignment.host_backend_observability) == 2
    error_message = "Dedicated deployments grant the host-backend identity its dedicated role and observability readers."
  }

  assert {
    condition     = length(azurerm_role_definition.cli_builds_registry) + length(azurerm_role_definition.cli_builds_sources) + length(azurerm_role_assignment.cli_builds_image_delete) + length(azurerm_role_assignment.deployment_builds_push) == 0
    error_message = "Without deployment_builds, the host-backend identity gets no build roles."
  }
}

run "byo_iam_with_dedicated_deployments_and_builds" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, dedicated_deployments = true, deployment_builds = true } }
  }

  assert {
    condition     = alltrue([for grant in [azurerm_role_assignment.host_backend_dedicated_deployments["prod"], azurerm_role_assignment.cli_builds_registry["prod"]] : grant.principal_id == azurerm_user_assigned_identity.data_plane["prod/host-backend"].principal_id])
    error_message = "Dedicated deployments and builds share one host-backend identity."
  }

  assert {
    condition     = length(azurerm_role_assignment.host_backend_dedicated_deployments) + length(azurerm_role_assignment.cli_builds_registry) + length(azurerm_role_assignment.cli_builds_image_delete) + length(azurerm_role_assignment.cli_builds_sources) == 4 && length(azurerm_role_assignment.host_backend_observability) == 2
    error_message = "The shared host-backend identity gets the dedicated and build roles, and one set of observability readers."
  }
}

run "builds_without_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", deployment_builds = true } }
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.data_plane) + length(azurerm_role_assignment.deployment_builds_push) + length(azurerm_role_assignment.deployment_builds_kubelet_pull) == 0
    error_message = "Without byo_iam, LangSmith creates the build identity and grants, so the module creates none."
  }
}

run "builds_before_the_cluster" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, deployment_builds = true } }
  }

  override_data {
    target = data.azurerm_resources.kubelet_cluster["prod"]
    values = {
      resources = []
    }
  }

  expect_failures = [data.azurerm_resources.kubelet_cluster["prod"]]
}

run "mirror_with_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, image_mirror_registry_name = "prodmirror" } }
  }

  assert {
    condition = azurerm_user_assigned_identity.data_plane["prod/image-mirror"].name == "langsmith-image-mirror-identity" && alltrue([
      for grant in [azurerm_role_assignment.image_mirror_push["prod"], azurerm_role_assignment.image_mirror_pull["prod"]] : grant.scope == data.azurerm_container_registry.image_mirror["prod"].id
      ]) && [for grant in [azurerm_role_assignment.image_mirror_push["prod"], azurerm_role_assignment.image_mirror_pull["prod"]] : [grant.role_definition_name, grant.principal_id]] == [
      ["AcrPush", "66666666-6666-6666-6666-666666666666"],
      ["AcrPull", "55555555-5555-5555-5555-555555555555"],
    ]
    error_message = "Only the mirror identity pushes and the AKS kubelet pulls on the dedicated registry."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployment_builds_kubelet_pull) == 0 && length(azurerm_role_assignment.langsmith_user_access_administrator) == 0 && contains(one(azurerm_role_definition.langsmith_byoc["prod"].permissions).actions, "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write")
    error_message = "LangSmith can federate the identity without build grants or User Access Administrator."
  }
}

run "mirror_without_byo_iam" {
  variables {
    data_planes = { prod = { location = "eastus", image_mirror_registry_name = "ProdMirror" } }
  }

  assert {
    condition     = data.azurerm_container_registry.image_mirror["prod"].resource_group_name == "langsmith-byoc-prod" && output.data_planes.prod.image_mirror_registry == { name = "prodmirror", login_server = "prodmirror-abc123.azurecr.io" }
    error_message = "Return the actual login server from the data plane registry."
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.data_plane) + length(azurerm_role_assignment.image_mirror_push) + length(azurerm_role_assignment.image_mirror_pull) + length(data.azurerm_resources.kubelet_cluster) == 0 && length(azurerm_role_assignment.langsmith_user_access_administrator) == 1
    error_message = "LangSmith creates the mirror identity and grants without a Terraform AKS lookup."
  }
}

run "mirror_without_private_link" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", image_mirror_registry_name = "prodmirror" } }
  }

  override_data {
    target = data.azurerm_container_registry.image_mirror["prod"]
    values = { sku = "Standard", location = "eastus", admin_enabled = false }
  }

  expect_failures = [data.azurerm_container_registry.image_mirror["prod"]]
}

run "mirror_admin_enabled" {
  command = plan

  variables {
    data_planes = { prod = { location = "eastus", image_mirror_registry_name = "prodmirror" } }
  }

  override_data {
    target = data.azurerm_container_registry.image_mirror["prod"]
    values = {
      location      = "eastus"
      admin_enabled = true
      sku           = "Premium"
    }
  }

  expect_failures = [data.azurerm_container_registry.image_mirror["prod"]]
}

run "mirror_wrong_region" {
  variables {
    data_planes = { prod = { location = "westus", image_mirror_registry_name = "prodmirror" } }
  }
  expect_failures = [data.azurerm_container_registry.image_mirror["prod"]]
}

run "mirror_invalid_name" {
  command = plan
  variables {
    data_planes = { prod = { location = "eastus", image_mirror_registry_name = "prodmirror.azurecr.io" } }
  }
  expect_failures = [var.data_planes]
}

run "mirror_with_byo_iam_builds" {
  command = plan
  variables {
    data_planes = { prod = { location = "eastus", byo_iam = true, deployment_builds = true, image_mirror_registry_name = "prodmirror" } }
  }
  expect_failures = [var.data_planes]
}
