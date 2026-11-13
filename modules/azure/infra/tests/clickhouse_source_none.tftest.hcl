# SmithDB as the only trace store (new installations only): clickhouse_source =
# "none" needs SmithDB ingestion and query on and the migration off, because the
# chart needs one ingestion and one query backend and the migration reads from
# ClickHouse.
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

run "none_is_accepted_with_smithdb_ingestion_and_query" {
  command = plan

  variables {
    clickhouse_source         = "none"
    enable_smithdb            = true
    smithdb_ingestion_enabled = true
    smithdb_query_enabled     = true
    availability_zones        = ["1", "2", "3"]
  }

  assert {
    condition     = length(module.smithdb) == 1
    error_message = "clickhouse_source = \"none\" with SmithDB on should plan the SmithDB infrastructure"
  }
}

run "none_is_refused_without_smithdb" {
  command = plan

  variables {
    clickhouse_source = "none"
  }

  expect_failures = [var.clickhouse_source]
}

run "none_is_refused_without_smithdb_queries" {
  command = plan

  variables {
    clickhouse_source         = "none"
    enable_smithdb            = true
    smithdb_ingestion_enabled = true
    availability_zones        = ["1", "2", "3"]
  }

  expect_failures = [var.clickhouse_source]
}

run "none_is_refused_with_the_migration_on" {
  command = plan

  variables {
    clickhouse_source         = "none"
    enable_smithdb            = true
    smithdb_ingestion_enabled = true
    smithdb_query_enabled     = true
    smithdb_migration_enabled = true
    availability_zones        = ["1", "2", "3"]
  }

  expect_failures = [var.clickhouse_source]
}

run "an_unknown_source_is_refused" {
  command = plan

  variables {
    clickhouse_source = "disabled"
  }

  expect_failures = [var.clickhouse_source]
}
