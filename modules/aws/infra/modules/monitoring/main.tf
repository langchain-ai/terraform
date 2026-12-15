# CloudWatch alarms on the data stores that this root creates, at the thresholds of
# LangSmith's recommended alerts for self-hosted installs. Redis memory is alert 4,
# Redis evictions alert 1, and the CPU and storage of a PostgreSQL instance alert 7.
# A warning level is an alarm of its own, so the topic hears it before the critical one.

locals {
  docs = "https://docs.langchain.com/langsmith/self-host-smithdb-alerts"

  # Alert 7 fires at 85% of the storage used. RDS reports free bytes, so the
  # threshold is 15% of the storage allocated at create time. It does not follow
  # storage autoscaling, which can grow the volume later.
  free_storage_share = 0.15

  actions = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]

  redis_alarms = merge([for key, cluster_id in var.redis_clusters : {
    "${key}-memory-warning" = {
      namespace   = "AWS/ElastiCache"
      metric      = "DatabaseMemoryUsagePercentage"
      dimensions  = tomap({ CacheClusterId = cluster_id })
      statistic   = "Maximum"
      period      = 600
      operator    = "GreaterThanThreshold"
      threshold   = 80
      description = "Warning: Redis node ${cluster_id} uses more than 80% of maxmemory. Redis holds the ingestion queues and recent run data, so a backlog fills it. Give Redis more memory. Alert 4: ${local.docs}"
    }
    "${key}-memory-critical" = {
      namespace   = "AWS/ElastiCache"
      metric      = "DatabaseMemoryUsagePercentage"
      dimensions  = tomap({ CacheClusterId = cluster_id })
      statistic   = "Maximum"
      period      = 600
      operator    = "GreaterThanThreshold"
      threshold   = 90
      description = "Critical: Redis node ${cluster_id} uses more than 90% of maxmemory. At the limit it evicts run data or refuses writes, and runs can be lost. Give Redis more memory now. Alert 4: ${local.docs}"
    }
    "${key}-evictions" = {
      namespace   = "AWS/ElastiCache"
      metric      = "Evictions"
      dimensions  = tomap({ CacheClusterId = cluster_id })
      statistic   = "Sum"
      period      = 300
      operator    = "GreaterThanThreshold"
      threshold   = 0
      description = "Critical: Redis node ${cluster_id} evicted keys in the last 5 minutes, so runs may be lost. Give Redis more memory. Alert 1: ${local.docs}"
    }
  }]...)

  postgres_alarms = merge([for key, instance in var.postgres_instances : {
    "${key}-cpu-warning" = {
      namespace   = "AWS/RDS"
      metric      = "CPUUtilization"
      dimensions  = tomap({ DBInstanceIdentifier = instance.identifier })
      statistic   = "Average"
      period      = 900
      operator    = "GreaterThanThreshold"
      threshold   = 60
      description = "Warning: the 15-minute average CPU of RDS instance ${instance.identifier} is above 60%. Plan a larger instance class. Alert 7: ${local.docs}"
    }
    "${key}-cpu-critical" = {
      namespace   = "AWS/RDS"
      metric      = "CPUUtilization"
      dimensions  = tomap({ DBInstanceIdentifier = instance.identifier })
      statistic   = "Average"
      period      = 900
      operator    = "GreaterThanThreshold"
      threshold   = 80
      description = "Critical: the 15-minute average CPU of RDS instance ${instance.identifier} is above 80%. A saturated instance slows every request that uses it. Move to a larger instance class. Alert 7: ${local.docs}"
    }
    "${key}-free-storage" = {
      namespace   = "AWS/RDS"
      metric      = "FreeStorageSpace"
      dimensions  = tomap({ DBInstanceIdentifier = instance.identifier })
      statistic   = "Minimum"
      period      = 1800
      operator    = "LessThanThreshold"
      threshold   = floor(instance.allocated_storage_gb * local.free_storage_share * 1073741824)
      description = "Critical: RDS instance ${instance.identifier} has less than 15% of its ${instance.allocated_storage_gb} GiB allocated storage free. Writes fail when it is full. Add storage. Alert 7: ${local.docs}"
    }
  }]...)
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each = merge(local.redis_alarms, local.postgres_alarms)

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  period              = each.value.period
  evaluation_periods  = 1
  comparison_operator = each.value.operator
  threshold           = each.value.threshold
  alarm_actions       = local.actions
  ok_actions          = local.actions
  tags                = var.tags
}
