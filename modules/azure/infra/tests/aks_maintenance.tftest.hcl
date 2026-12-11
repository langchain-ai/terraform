# AKS upgrade channels and planned maintenance windows. Unset, the cluster sets
# no automatic_upgrade_channel (AKS's "none"), leaves node_os_upgrade_channel
# null so the provider's default, NodeImage, applies as it does today, and sets
# neither maintenance window block: a cluster created before these variables
# plans no change. Each acceptance run sets one shape and reads it back through
# module.aks.upgrade_settings (a test cannot address a child module's resource).
# Each refusal run breaks one input. Fields that do not belong to the chosen
# frequency are refused, because azurerm reads them back empty and the next plan
# would show a change.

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

run "unset_keeps_todays_cluster" {
  command = plan

  assert {
    condition     = module.aks.upgrade_settings.automatic_upgrade_channel == null
    error_message = "With aks_automatic_upgrade_channel unset the cluster should set no auto-upgrade channel (AKS's none)"
  }
  assert {
    condition     = module.aks.upgrade_settings.node_os_upgrade_channel == null
    error_message = "With aks_node_os_upgrade_channel unset the module should pass null, so the provider's default NodeImage applies as it does today"
  }
  assert {
    condition     = length(module.aks.upgrade_settings.maintenance_window_node_os) == 0
    error_message = "With aks_maintenance_window_node_os unset the cluster should have no node OS window block"
  }
  assert {
    condition     = length(module.aks.upgrade_settings.maintenance_window_auto_upgrade) == 0
    error_message = "With aks_maintenance_window_auto_upgrade unset the cluster should have no auto-upgrade window block"
  }
}

run "channels_are_passed_through" {
  command = plan

  variables {
    aks_automatic_upgrade_channel = "patch"
    aks_node_os_upgrade_channel   = "SecurityPatch"
  }

  assert {
    condition     = module.aks.upgrade_settings.automatic_upgrade_channel == "patch"
    error_message = "aks_automatic_upgrade_channel should reach the cluster"
  }
  assert {
    condition     = module.aks.upgrade_settings.node_os_upgrade_channel == "SecurityPatch"
    error_message = "aks_node_os_upgrade_channel should reach the cluster"
  }
}

run "node_image_auto_channel_with_the_node_os_channel_unset" {
  command = plan

  variables {
    aks_automatic_upgrade_channel = "node-image"
  }

  assert {
    condition     = module.aks.upgrade_settings.automatic_upgrade_channel == "node-image" && module.aks.upgrade_settings.node_os_upgrade_channel == null
    error_message = "node-image with the node OS channel unset should plan, leaving the provider's NodeImage default"
  }
}

run "weekly_node_os_window" {
  command = plan

  variables {
    aks_node_os_upgrade_channel = "NodeImage"
    aks_maintenance_window_node_os = {
      frequency   = "Weekly"
      interval    = 1
      duration    = 4
      day_of_week = "Sunday"
      start_time  = "02:00"
      utc_offset  = "-05:00"
    }
  }

  assert {
    condition     = length(module.aks.upgrade_settings.maintenance_window_node_os) == 1
    error_message = "A node OS window should set exactly one block"
  }
  assert {
    condition = (
      module.aks.upgrade_settings.maintenance_window_node_os[0].frequency == "Weekly" &&
      module.aks.upgrade_settings.maintenance_window_node_os[0].interval == 1 &&
      module.aks.upgrade_settings.maintenance_window_node_os[0].duration == 4 &&
      module.aks.upgrade_settings.maintenance_window_node_os[0].day_of_week == "Sunday" &&
      module.aks.upgrade_settings.maintenance_window_node_os[0].start_time == "02:00" &&
      module.aks.upgrade_settings.maintenance_window_node_os[0].utc_offset == "-05:00"
    )
    error_message = "The node OS window block should carry the fields as given"
  }
  assert {
    condition     = length(module.aks.upgrade_settings.maintenance_window_auto_upgrade) == 0
    error_message = "A node OS window alone should set no auto-upgrade window"
  }
}

run "utc_offset_defaults_to_utc" {
  command = plan

  variables {
    aks_maintenance_window_node_os = {
      frequency    = "AbsoluteMonthly"
      interval     = 1
      duration     = 6
      day_of_month = 15
      start_time   = "23:30"
    }
  }

  assert {
    condition     = module.aks.upgrade_settings.maintenance_window_node_os[0].utc_offset == "+00:00" && module.aks.upgrade_settings.maintenance_window_node_os[0].day_of_month == 15
    error_message = "An AbsoluteMonthly window with no utc_offset should carry day_of_month and +00:00, the value AKS reads back"
  }
}

run "daily_node_os_window_with_the_security_patch_channel" {
  command = plan

  variables {
    aks_node_os_upgrade_channel = "SecurityPatch"
    aks_maintenance_window_node_os = {
      frequency  = "Daily"
      interval   = 1
      duration   = 4
      start_time = "03:00"
    }
  }

  assert {
    condition     = module.aks.upgrade_settings.maintenance_window_node_os[0].frequency == "Daily" && module.aks.upgrade_settings.maintenance_window_node_os[0].day_of_week == null
    error_message = "A Daily window should carry no day_of_week"
  }
}

run "relative_monthly_auto_upgrade_window_with_dates" {
  command = plan

  variables {
    aks_automatic_upgrade_channel = "stable"
    aks_maintenance_window_auto_upgrade = {
      frequency   = "RelativeMonthly"
      interval    = 1
      duration    = 8
      day_of_week = "Saturday"
      week_index  = "First"
      start_time  = "01:00"
      start_date  = "2027-01-02T00:00:00Z"
      not_allowed = [{ start = "2027-12-20T00:00:00Z", end = "2028-01-03T00:00:00Z" }]
    }
  }

  assert {
    condition = (
      length(module.aks.upgrade_settings.maintenance_window_auto_upgrade) == 1 &&
      module.aks.upgrade_settings.maintenance_window_auto_upgrade[0].week_index == "First" &&
      module.aks.upgrade_settings.maintenance_window_auto_upgrade[0].start_date == "2027-01-02T00:00:00Z" &&
      length(module.aks.upgrade_settings.maintenance_window_auto_upgrade[0].not_allowed) == 1
    )
    error_message = "The auto-upgrade window should carry week_index, start_date and the not_allowed span"
  }
  assert {
    condition     = length(module.aks.upgrade_settings.maintenance_window_node_os) == 0
    error_message = "An auto-upgrade window alone should set no node OS window"
  }
}

run "refuses_an_unknown_auto_upgrade_channel" {
  command = plan

  variables {
    aks_automatic_upgrade_channel = "none"
  }

  expect_failures = [var.aks_automatic_upgrade_channel]
}

run "refuses_an_unknown_node_os_channel" {
  command = plan

  variables {
    aks_node_os_upgrade_channel = "nodeimage"
  }

  expect_failures = [var.aks_node_os_upgrade_channel]
}

run "refuses_a_node_os_channel_other_than_node_image_with_node_image_auto" {
  command = plan

  variables {
    aks_automatic_upgrade_channel = "node-image"
    aks_node_os_upgrade_channel   = "SecurityPatch"
  }

  expect_failures = [var.aks_node_os_upgrade_channel]
}

run "refuses_an_unknown_frequency" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Monthly", interval = 1, duration = 4, start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_an_interval_of_zero" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 0, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_window_under_four_hours" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 3, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_start_time_not_hh_mm" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "2:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_utc_offset_without_minutes" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00", utc_offset = "+5" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_weekly_without_a_day_of_week" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_misspelled_day_of_week" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_day_of_week_on_a_daily_window" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Daily", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_absolute_monthly_without_a_day_of_month" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "AbsoluteMonthly", interval = 1, duration = 4, start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_day_of_month_on_a_weekly_window" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", day_of_month = 1, start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_relative_monthly_without_a_week_index" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "RelativeMonthly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_start_date_without_the_time" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00", start_date = "2027-01-03" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_not_allowed_span_without_the_time_part" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00", not_allowed = [{ start = "2027-12-20", end = "2028-01-03" }] }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_node_os_window_with_the_none_channel" {
  command = plan

  variables {
    aks_node_os_upgrade_channel    = "None"
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_a_node_os_window_with_the_unmanaged_channel" {
  command = plan

  variables {
    aks_node_os_upgrade_channel    = "Unmanaged"
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_an_auto_upgrade_window_under_four_hours" {
  command = plan

  variables {
    aks_maintenance_window_auto_upgrade = { frequency = "Weekly", interval = 1, duration = 2, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_auto_upgrade]
}

run "refuses_an_auto_upgrade_window_without_a_week_index" {
  command = plan

  variables {
    aks_maintenance_window_auto_upgrade = { frequency = "RelativeMonthly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00" }
  }

  expect_failures = [var.aks_maintenance_window_auto_upgrade]
}

run "refuses_a_not_allowed_span_with_a_time_of_day" {
  command = plan

  variables {
    aks_maintenance_window_node_os = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00", not_allowed = [{ start = "2026-12-24T18:00:00Z", end = "2026-12-27T00:00:00Z" }] }
  }

  expect_failures = [var.aks_maintenance_window_node_os]
}

run "refuses_an_auto_upgrade_not_allowed_span_with_an_offset" {
  command = plan

  variables {
    aks_maintenance_window_auto_upgrade = { frequency = "Weekly", interval = 1, duration = 4, day_of_week = "Sunday", start_time = "02:00", not_allowed = [{ start = "2026-12-24T00:00:00Z", end = "2026-12-27T00:00:00+01:00" }] }
  }

  expect_failures = [var.aks_maintenance_window_auto_upgrade]
}
