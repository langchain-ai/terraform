# Alert policies on the data stores (create_monitoring).
# The root runs check which policies each data store setting plans.
# The last two runs swap in the child module to reach its resources.
# mock_provider means no cloud credentials, no state, and no API calls.
#
# Each run carries its own variables: the child module declares none of the root's.

mock_provider "google" {}
mock_provider "google-beta" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "time" {}
mock_provider "null" {}
mock_provider "local" {}

# See tests/wiring.tftest.hcl for the reason for this override.
override_module {
  target = module.gke_cluster
  outputs = {
    cluster_name   = "langsmith-plan-tests-gke"
    cluster_id     = "projects/langsmith-plan-tests/locations/us-central1/clusters/langsmith-plan-tests-gke"
    endpoint       = "10.0.0.1"
    ca_certificate = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
    location       = "us-central1"
  }
}

run "no_policies_by_default" {
  command = plan

  variables {
    project_id        = "langsmith-plan-tests"
    postgres_password = "fixture-not-a-real-secret-Aa1"
  }

  assert {
    condition     = length(module.monitoring) == 0 && length(output.monitoring_alert_policy_names) == 0
    error_message = "create_monitoring is off by default, but alert policies were planned"
  }
}

run "policies_cover_redis_and_both_postgres_instances" {
  command = plan

  variables {
    project_id        = "langsmith-plan-tests"
    postgres_password = "fixture-not-a-real-secret-Aa1"
    name_prefix       = "plantest"
    environment       = "dev"
    create_monitoring = true
    enable_smithdb    = true
  }

  assert {
    condition = toset(output.monitoring_alert_policy_names) == toset([
      "plantest-dev-redis-memory-warning", "plantest-dev-redis-memory-critical", "plantest-dev-redis-evictions",
      "plantest-dev-postgres-cpu-warning", "plantest-dev-postgres-cpu-critical",
      "plantest-dev-metastore-cpu-warning", "plantest-dev-metastore-cpu-critical",
    ])
    error_message = "The policies are not the Redis, PostgreSQL, and SmithDB metastore set"
  }
}

run "no_policies_on_stores_terraform_does_not_create" {
  command = plan

  variables {
    project_id                          = "langsmith-plan-tests"
    create_monitoring                   = true
    postgres_source                     = "in-cluster"
    redis_source                        = "in-cluster"
    enable_smithdb                      = true
    smithdb_metastore_source            = "external"
    smithdb_external_metastore_host     = "10.0.0.5"
    smithdb_external_metastore_username = "smithdb"
    smithdb_external_metastore_password = "fixture-not-a-real-secret-Aa1"
  }

  assert {
    condition     = length(output.monitoring_alert_policy_names) == 0
    error_message = "Policies were planned on in-cluster or external data stores"
  }
}

run "policies_follow_the_recommended_thresholds" {
  command = plan

  module {
    source = "./modules/monitoring"
  }

  variables {
    name                 = "plantest-dev"
    project_id           = "langsmith-plan-tests"
    region               = "us-west2"
    notification_channel = "projects/langsmith-plan-tests/notificationChannels/123"
    redis_instances      = { redis = "plantest-dev-redis" }
    postgres_instances   = { metastore = "plantest-dev-smithdb-pg" }
  }

  # Utilization is a share from 0 to 1, not a percentage.
  assert {
    condition = {
      for key, policy in google_monitoring_alert_policy.this : key => join(" ", [
        policy.conditions[0].condition_threshold[0].comparison,
        policy.conditions[0].condition_threshold[0].threshold_value,
        policy.conditions[0].condition_threshold[0].duration,
        policy.conditions[0].condition_threshold[0].aggregations[0].alignment_period,
        policy.conditions[0].condition_threshold[0].aggregations[0].per_series_aligner,
        policy.severity,
      ])
      } == {
      "redis-memory-warning"   = "COMPARISON_GT 0.8 0s 600s ALIGN_MAX WARNING"
      "redis-memory-critical"  = "COMPARISON_GT 0.9 0s 600s ALIGN_MAX CRITICAL"
      "redis-evictions"        = "COMPARISON_GT 0 0s 300s ALIGN_DELTA CRITICAL"
      "metastore-cpu-warning"  = "COMPARISON_GT 0.6 0s 900s ALIGN_MEAN WARNING"
      "metastore-cpu-critical" = "COMPARISON_GT 0.8 0s 900s ALIGN_MEAN CRITICAL"
    }
    error_message = "The policies do not follow the recommended alerts"
  }

  # A filter with a wrong metric or instance ID matches nothing and never fires.
  assert {
    condition = {
      for key, policy in google_monitoring_alert_policy.this : key => policy.conditions[0].condition_threshold[0].filter
      } == {
      "redis-memory-warning"   = "metric.type = \"redis.googleapis.com/stats/memory/usage_ratio\" AND resource.type = \"redis_instance\" AND resource.label.instance_id = \"projects/langsmith-plan-tests/locations/us-west2/instances/plantest-dev-redis\""
      "redis-memory-critical"  = "metric.type = \"redis.googleapis.com/stats/memory/usage_ratio\" AND resource.type = \"redis_instance\" AND resource.label.instance_id = \"projects/langsmith-plan-tests/locations/us-west2/instances/plantest-dev-redis\""
      "redis-evictions"        = "metric.type = \"redis.googleapis.com/stats/evicted_keys\" AND resource.type = \"redis_instance\" AND resource.label.instance_id = \"projects/langsmith-plan-tests/locations/us-west2/instances/plantest-dev-redis\""
      "metastore-cpu-warning"  = "metric.type = \"cloudsql.googleapis.com/database/cpu/utilization\" AND resource.type = \"cloudsql_database\" AND resource.label.database_id = \"langsmith-plan-tests:plantest-dev-smithdb-pg\""
      "metastore-cpu-critical" = "metric.type = \"cloudsql.googleapis.com/database/cpu/utilization\" AND resource.type = \"cloudsql_database\" AND resource.label.database_id = \"langsmith-plan-tests:plantest-dev-smithdb-pg\""
    }
    error_message = "A policy does not watch the metric and instance it was given"
  }

  assert {
    condition = alltrue([
      for policy in google_monitoring_alert_policy.this :
      policy.notification_channels == tolist(["projects/langsmith-plan-tests/notificationChannels/123"])
    ])
    error_message = "A policy does not notify the channel"
  }
}

run "no_channel_plans_no_notification" {
  command = plan

  module {
    source = "./modules/monitoring"
  }

  variables {
    name            = "plantest-dev"
    project_id      = "langsmith-plan-tests"
    region          = "us-west2"
    redis_instances = { redis = "plantest-dev-redis" }
  }

  assert {
    condition     = alltrue([for policy in google_monitoring_alert_policy.this : length(policy.notification_channels) == 0])
    error_message = "A policy names a channel, but none was given"
  }
}
