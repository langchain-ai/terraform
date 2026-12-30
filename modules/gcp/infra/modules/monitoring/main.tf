# Alert policies at the thresholds of LangSmith's recommended alerts for self-hosted installs.
# A warning level is a policy of its own, so the channel hears it before the critical one.
# Cloud SQL disk use has no policy: these instances grow their own disks, and from 50 GB up only past 85% used, the recommended threshold.

locals {
  docs = "https://docs.langchain.com/langsmith/self-host-smithdb-alerts"

  redis_policies = merge([for key, name in var.redis_instances : {
    for policy, settings in {
      "memory-warning" = {
        severity = "WARNING", metric = "stats/memory/usage_ratio", aligner = "ALIGN_MAX", period = 600, threshold = 0.8
        message  = "Redis instance ${name} uses more than 80% of its memory. Redis holds the ingestion queues and recent run data, so a backlog fills it. Give Redis more memory. Alert 4"
      }
      "memory-critical" = {
        severity = "CRITICAL", metric = "stats/memory/usage_ratio", aligner = "ALIGN_MAX", period = 600, threshold = 0.9
        message  = "Redis instance ${name} uses more than 90% of its memory. At the limit it evicts run data or refuses writes, and runs can be lost. Give Redis more memory now. Alert 4"
      }
      "evictions" = {
        severity = "CRITICAL", metric = "stats/evicted_keys", aligner = "ALIGN_DELTA", period = 300, threshold = 0
        message  = "Redis instance ${name} evicted keys in the last 5 minutes, so runs may be lost. Give Redis more memory. Alert 1"
      }
      } : "${key}-${policy}" => merge(settings, {
        filter = "metric.type = \"redis.googleapis.com/${settings.metric}\" AND resource.type = \"redis_instance\" AND resource.label.instance_id = \"projects/${var.project_id}/locations/${var.region}/instances/${name}\""
    })
  }]...)

  postgres_policies = merge([for key, name in var.postgres_instances : {
    for policy, settings in {
      "cpu-warning" = {
        severity = "WARNING", metric = "cpu/utilization", aligner = "ALIGN_MEAN", period = 900, threshold = 0.6
        message  = "The 15-minute average CPU of Cloud SQL instance ${name} is above 60%. Plan a larger tier. Alert 7"
      }
      "cpu-critical" = {
        severity = "CRITICAL", metric = "cpu/utilization", aligner = "ALIGN_MEAN", period = 900, threshold = 0.8
        message  = "The 15-minute average CPU of Cloud SQL instance ${name} is above 80%. A saturated instance slows every request that uses it. Move to a larger tier. Alert 7"
      }
      } : "${key}-${policy}" => merge(settings, {
        filter = "metric.type = \"cloudsql.googleapis.com/database/${settings.metric}\" AND resource.type = \"cloudsql_database\" AND resource.label.database_id = \"${var.project_id}:${name}\""
    })
  }]...)
}

resource "google_monitoring_alert_policy" "this" {
  for_each = merge(local.redis_policies, local.postgres_policies)

  project               = var.project_id
  display_name          = "${var.name}-${each.key}"
  severity              = each.value.severity
  combiner              = "OR"
  notification_channels = var.notification_channel == "" ? [] : [var.notification_channel]
  user_labels           = var.labels

  conditions {
    display_name = "${var.name}-${each.key}"

    condition_threshold {
      filter          = each.value.filter
      comparison      = "COMPARISON_GT"
      threshold_value = each.value.threshold
      duration        = "0s"

      aggregations {
        alignment_period   = "${each.value.period}s"
        per_series_aligner = each.value.aligner
      }
    }
  }

  documentation {
    content = "${each.value.message}: ${local.docs}"
  }
}
