# Role assignments: manage_role_assignments, and the required_role_assignments
# output that lists every grant and who makes it. Mocked providers, as in
# wiring.tftest.hcl.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      client_id       = "00000000-0000-0000-0000-000000000000"
      object_id       = "11111111-1111-1111-1111-111111111111"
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
  # Throwaway keypair, generated for this fixture and the private half discarded.
  # create_bastion = true with the empty default fails inside azurerm's own
  # schema validator rather than at a precondition on the root variable.
  bastion_admin_ssh_public_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDLvAeJ8tG7HNaDGXt2T05HJmj1X1qaP+jb2MTDRBLNEPOwsvT7UrCsGp/8AB5MZIyMmRLoNOz1GTRWWBQsgQoKJD1jPUJNvSDZ16g4yFV4wX2o6nxooi53U9L6JWH6XrXn2Ozhca7tC0o26Oyd2toFrf8An8H8Gnwsdr3EOIrqvL0ZxXvjgGLZDx9auENfrlrhob8+6QLsZkEzphDWqKhbYpy46WEYtwHvKRpYX1YlDN6jbObN0wifqu98UZNsIr7FoZR3luNj1bA/kjqUC61GW6UziPyCoMhk3Jf9IMQ24OBXn2Xp4JWMZ3jYp+IL1fi9YVgofvsOvlYM2XGtmgzt plan-tests-fixture"

  # Every feature that owns a role assignment, on at once: SmithDB with the
  # migration (two grants plus the root's trace-blob reader), DNS-01 with a zone,
  # AGIC (three), the bastion (one), and the blob and Key Vault grants every
  # deployment has. Ten in all.
  enable_smithdb            = true
  availability_zones        = ["1", "2", "3"]
  smithdb_ingestion_enabled = true
  smithdb_migration_enabled = true
  create_dns_zone           = true
  langsmith_domain          = "langsmith.example.com"
  tls_certificate_source    = "dns01"
  letsencrypt_email         = "fixture@example.com"
  ingress_controller        = "agic"
  create_bastion            = true
}

run "every_grant_is_made_by_terraform_by_default" {
  command = plan

  variables {
    manage_role_assignments = true
  }

  assert {
    condition     = length(output.required_role_assignments) == 10
    error_message = "expected ten grants with every grant-owning feature on, got ${length(output.required_role_assignments)}"
  }
  assert {
    condition     = alltrue([for g in output.required_role_assignments : g.made_by == "terraform"])
    error_message = "manage_role_assignments = true left some grant to the owner: ${join(", ", [for g in output.required_role_assignments : g.name if g.made_by != "terraform"])}"
  }
}

# made_by is derived from whether each azurerm_role_assignment is in the plan,
# so every entry reading "owner" means the plan holds no role assignment at all.
run "no_role_assignment_is_planned_when_switched_off" {
  command = plan

  variables {
    manage_role_assignments = false
  }

  assert {
    condition     = length(output.required_role_assignments) == 10
    error_message = "switching manage_role_assignments off dropped grants from the list, got ${length(output.required_role_assignments)}"
  }
  assert {
    condition     = alltrue([for g in output.required_role_assignments : g.made_by == "owner"])
    error_message = "manage_role_assignments = false still plans: ${join(", ", [for g in output.required_role_assignments : g.name if g.made_by != "owner"])}"
  }
  assert {
    condition     = length(time_sleep.smithdb_trace_blob_reader_propagation) == 0
    error_message = "the trace-blob grant's propagation wait still runs with no grant to wait for"
  }
}

# Scopes and principals are only known after apply, so the commands are too;
# what is known at plan is which built-in role and when it is needed.
run "each_listed_grant_names_a_built_in_role_and_when_it_is_needed" {
  command = plan

  variables {
    manage_role_assignments = false
  }

  assert {
    condition = alltrue([for g in output.required_role_assignments :
      can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", g.role_definition_id)) && g.needed != ""
    ])
    error_message = "a listed grant has no role definition ID or no 'needed' time"
  }
  assert {
    condition     = one([for g in output.required_role_assignments : g.role_definition_id if g.name == "blob_data_contributor"]) == "ba92f5b4-2d11-453d-a403-e96b0029c9fe"
    error_message = "the blob grant is not Storage Blob Data Contributor"
  }
  assert {
    condition     = length([for g in output.required_role_assignments : g if startswith(g.needed, "before the first apply")]) == 1
    error_message = "only the deployer's Key Vault grant should be needed before the first apply, with keyvault_manage_secrets left on"
  }
}

run "naming_a_key_vault_grant_true_with_the_switch_off_is_refused" {
  command = plan

  variables {
    manage_role_assignments                    = false
    keyvault_manage_terraform_admin_assignment = true
  }

  expect_failures = [var.manage_role_assignments]
}

# agic_network_contributor_scope = "none" already left the AGIC network grant
# out of band; it is now listed for the owner, at the AGIC subnet.
run "agic_network_grant_left_out_of_band_is_listed_for_the_owner" {
  command = plan

  variables {
    manage_role_assignments        = true
    agic_network_contributor_scope = "none"
  }

  assert {
    condition     = one([for g in output.required_role_assignments : g.made_by if g.name == "agic_vnet_network_contributor"]) == "owner"
    error_message = "agic_network_contributor_scope = none is not reported as the owner's grant"
  }
  assert {
    condition     = length([for g in output.required_role_assignments : g if g.made_by == "owner"]) == 1
    error_message = "agic_network_contributor_scope = none moved more than the network grant to the owner"
  }
}

# A deployment with none of the optional grant owners still has three: blob,
# and the two Key Vault grants on a vault Terraform creates.
run "a_minimal_deployment_lists_blob_and_key_vault" {
  command = plan

  variables {
    manage_role_assignments   = false
    enable_smithdb            = false
    smithdb_ingestion_enabled = false
    smithdb_migration_enabled = false
    create_dns_zone           = false
    tls_certificate_source    = "letsencrypt"
    ingress_controller        = "envoy-gateway"
    create_bastion            = false
  }

  assert {
    condition     = sort([for g in output.required_role_assignments : g.name]) == sort(["blob_data_contributor", "terraform_kv_admin", "managed_identity_kv_reader"])
    error_message = "a minimal deployment lists ${join(", ", [for g in output.required_role_assignments : g.name])}"
  }
}
