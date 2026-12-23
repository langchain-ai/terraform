# CloudWatch alarms on the data stores (create_monitoring). The root runs check the
# wiring in both directions and the alarm set with and without SmithDB. The runs
# that swap in the child module reach its resources, so they check the thresholds
# of LangSmith's recommended alerts, the dimensions, and the topic actions. The
# bad topic ARNs, malformed and in another region, are in validation.tftest.hcl.
# mock_provider means no cloud credentials, no state, and no API calls.
#
# Each run carries its own variables: the child module declares none of the root's.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

run "no_alarms_by_default" {
  command = plan

  variables {
    name_prefix         = "plantest"
    postgres_password   = "fixture-not-a-real-secret-Aa1"
    redis_auth_token    = "fixture-not-a-real-token-0123456789"
    acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
  }

  assert {
    condition     = length(module.monitoring) == 0
    error_message = "create_monitoring is off by default, but the alarms were planned"
  }
  assert {
    condition     = length(output.monitoring_alarm_names) == 0
    error_message = "monitoring_alarm_names lists alarms while create_monitoring is off"
  }
  # The EKS module exposes neither setting, so this checks only the root input defaults.
  assert {
    condition = (
      toset(var.eks_cluster_enabled_log_types) == toset(["api", "audit", "authenticator", "controllerManager", "scheduler"]) &&
      var.eks_cluster_log_retention_days == 90
    )
    error_message = "the root inputs must default to all five EKS control plane log types and 90 days of retention"
  }
  assert {
    condition     = module.alb.access_logs_bucket_name == null
    error_message = "the ALB module must not report an access log bucket by default"
  }
}

run "alb_access_logs_do_not_require_cloudwatch_alarms" {
  command = plan

  variables {
    name_prefix             = "plantest"
    postgres_password       = "fixture-not-a-real-secret-Aa1"
    redis_auth_token        = "fixture-not-a-real-token-0123456789"
    acm_certificate_arn     = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    alb_access_logs_enabled = true
    create_monitoring       = false
  }

  # The ALB module reports the bucket ID, which is otherwise unknown at plan time.
  override_resource {
    target          = module.alb.aws_s3_bucket.access_logs[0]
    override_during = plan
    values          = { id = "plantest-dev-alb-access-logs-01234567" }
  }

  assert {
    condition     = module.alb.access_logs_bucket_name == "plantest-dev-alb-access-logs-01234567" && length(module.monitoring) == 0
    error_message = "enabling ALB access logs alone must create the log bucket without data store alarms"
  }
}

run "alarms_cover_redis_and_both_postgres_instances" {
  command = plan

  variables {
    name_prefix         = "plantest"
    postgres_password   = "fixture-not-a-real-secret-Aa1"
    redis_auth_token    = "fixture-not-a-real-token-0123456789"
    acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    create_monitoring   = true

    # Data store alarms must still be planned when no EKS log types are requested.
    eks_cluster_enabled_log_types = []
    # Another account than the mocked caller's, in the alarms' region: a topic
    # policy can allow CloudWatch from this account, so the root must accept it.
    monitoring_alarm_topic_arn = "arn:aws:sns:us-west-2:210987654321:langsmith-alarms"
  }

  assert {
    condition     = length(module.monitoring) == 1
    error_message = "create_monitoring = true did not plan the alarms"
  }
  assert {
    condition     = module.alb.access_logs_bucket_name == null
    error_message = "enabling the data store alarms must not turn on ALB access logging"
  }
  assert {
    condition = toset(output.monitoring_alarm_names) == toset([
      "plantest-dev-redis-memory-warning", "plantest-dev-redis-memory-critical", "plantest-dev-redis-evictions",
      "plantest-dev-postgres-cpu-warning", "plantest-dev-postgres-cpu-critical", "plantest-dev-postgres-free-storage",
      "plantest-dev-metastore-cpu-warning", "plantest-dev-metastore-cpu-critical", "plantest-dev-metastore-free-storage",
    ])
    error_message = "The alarms are not the Redis, PostgreSQL, and SmithDB metastore set"
  }
}

run "no_metastore_alarms_without_smithdb" {
  command = plan

  variables {
    name_prefix         = "plantest"
    postgres_password   = "fixture-not-a-real-secret-Aa1"
    redis_auth_token    = "fixture-not-a-real-token-0123456789"
    acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
    create_monitoring   = true
    enable_smithdb      = false
  }

  assert {
    condition = toset(output.monitoring_alarm_names) == toset([
      "plantest-dev-redis-memory-warning", "plantest-dev-redis-memory-critical", "plantest-dev-redis-evictions",
      "plantest-dev-postgres-cpu-warning", "plantest-dev-postgres-cpu-critical", "plantest-dev-postgres-free-storage",
    ])
    error_message = "enable_smithdb = false still planned alarms on a metastore that does not exist"
  }
}

run "alarms_follow_the_recommended_thresholds" {
  command = plan

  module {
    source = "./modules/monitoring"
  }

  variables {
    name            = "plantest-dev"
    alarm_topic_arn = "arn:aws:sns:us-west-2:123456789012:langsmith-alarms"
    redis_clusters  = { redis = "plantest-dev-redis-001" }
    postgres_instances = {
      postgres  = { identifier = "plantest-dev-pg", allocated_storage_gb = 10 }
      metastore = { identifier = "plantest-dev-smithdb-metastore", allocated_storage_gb = 50 }
    }
  }

  # Alert 4: Redis memory as a share of maxmemory, the maximum over 10 minutes.
  assert {
    condition = alltrue([for key, level in { "redis-memory-warning" = 80, "redis-memory-critical" = 90 } :
      aws_cloudwatch_metric_alarm.this[key].metric_name == "DatabaseMemoryUsagePercentage"
      && aws_cloudwatch_metric_alarm.this[key].statistic == "Maximum"
      && aws_cloudwatch_metric_alarm.this[key].period == 600
      && aws_cloudwatch_metric_alarm.this[key].threshold == level
    ])
    error_message = "The Redis memory alarms are not the maximum over 10 minutes above 80% and 90%"
  }

  # Alert 1: any eviction in 5 minutes.
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.this["redis-evictions"].metric_name == "Evictions"
      && aws_cloudwatch_metric_alarm.this["redis-evictions"].statistic == "Sum"
      && aws_cloudwatch_metric_alarm.this["redis-evictions"].period == 300
      && aws_cloudwatch_metric_alarm.this["redis-evictions"].threshold == 0
      && aws_cloudwatch_metric_alarm.this["redis-evictions"].comparison_operator == "GreaterThanThreshold"
    )
    error_message = "The evictions alarm does not fire on any eviction in 5 minutes"
  }

  assert {
    condition     = aws_cloudwatch_metric_alarm.this["redis-memory-critical"].dimensions["CacheClusterId"] == "plantest-dev-redis-001"
    error_message = "The Redis alarms do not watch the cache cluster they were given"
  }

  # Alert 7: the 15-minute average CPU above 60% and 80%, on each instance.
  assert {
    condition = alltrue(flatten([for instance in ["postgres", "metastore"] : [
      for level, threshold in { warning = 60, critical = 80 } :
      aws_cloudwatch_metric_alarm.this["${instance}-cpu-${level}"].metric_name == "CPUUtilization"
      && aws_cloudwatch_metric_alarm.this["${instance}-cpu-${level}"].statistic == "Average"
      && aws_cloudwatch_metric_alarm.this["${instance}-cpu-${level}"].period == 900
      && aws_cloudwatch_metric_alarm.this["${instance}-cpu-${level}"].threshold == threshold
    ]]))
    error_message = "The CPU alarms are not the 15-minute average above 60% and 80%"
  }

  # Alert 7: used storage above 85%, so free storage below 15% of the allocated size.
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.this["metastore-free-storage"].threshold == 8053063680
      && aws_cloudwatch_metric_alarm.this["postgres-free-storage"].threshold == 1610612736
      && aws_cloudwatch_metric_alarm.this["metastore-free-storage"].statistic == "Minimum"
      && aws_cloudwatch_metric_alarm.this["metastore-free-storage"].comparison_operator == "LessThanThreshold"
    )
    error_message = "The free storage alarms are not below 15% of 50 GiB and of 10 GiB"
  }

  assert {
    condition = (
      aws_cloudwatch_metric_alarm.this["postgres-cpu-critical"].dimensions["DBInstanceIdentifier"] == "plantest-dev-pg"
      && aws_cloudwatch_metric_alarm.this["metastore-free-storage"].dimensions["DBInstanceIdentifier"] == "plantest-dev-smithdb-metastore"
    )
    error_message = "The PostgreSQL alarms do not watch the instances they were given"
  }

  assert {
    condition = alltrue([for alarm in aws_cloudwatch_metric_alarm.this :
      alarm.alarm_actions == toset(["arn:aws:sns:us-west-2:123456789012:langsmith-alarms"])
      && alarm.ok_actions == toset(["arn:aws:sns:us-west-2:123456789012:langsmith-alarms"])
    ])
    error_message = "An alarm does not notify the topic when it fires and when it clears"
  }
}

run "no_topic_creates_alarms_without_actions" {
  command = plan

  module {
    source = "./modules/monitoring"
  }

  variables {
    name           = "plantest-dev"
    redis_clusters = { redis = "plantest-dev-redis-001" }
    postgres_instances = {
      postgres = { identifier = "plantest-dev-pg", allocated_storage_gb = 10 }
    }
  }

  assert {
    condition     = length(aws_cloudwatch_metric_alarm.this) == 6
    error_message = "Without a topic, the alarms were not all planned"
  }
  assert {
    condition     = alltrue([for alarm in aws_cloudwatch_metric_alarm.this : length(alarm.alarm_actions) == 0 && length(alarm.ok_actions) == 0])
    error_message = "An alarm has an action although no topic was given"
  }
}
