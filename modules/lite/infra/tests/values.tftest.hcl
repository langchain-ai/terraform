# What reaches the charts: tracing only on one SmithDB pod; one TTL pair everywhere; the stores reserved,
# at their priority, on the storage classes given, labelled with the instance; each access mode's ingress;
# the versions the plan resolved; and a cluster of one's own (cloud = cluster), which make export serves.

variables {
  cloud                 = "baremetal"
  ssh_host              = "box.example.com"
  box                   = "m"
  langsmith_license_key = "test"
  resolved = {
    charts       = { langsmith = "0.18.2", "mission-control" = "1.2.10", prometheus = "30.0.0", grafana = "14.5.0", "redis-exporter" = "6.38.0", "postgres-exporter" = "8.3.0", datastores = "0.6.0-test" }
    app_versions = { "mission-control" = "1.2.10" }
  }
}

run "tracing_only_on_unified_smithdb" {
  command = plan
  assert {
    condition = (
      output.values.langsmith.values.smithdb.topology == "unified" &&
      !output.values.langsmith.values.clickhouse.enabled &&
      !output.values.langsmith.values.insights.enabled &&
      !output.values.langsmith.values.polly.enabled &&
      !output.values.langsmith.values.operator.enabled
    )
    error_message = "Lite runs tracing on one unified SmithDB pod with every other product off."
  }
}

run "one_ttl_pair_drives_langsmith_smithdb_and_the_bucket" {
  command = plan
  variables {
    short_ttl_days = 7
    long_ttl_days  = 90
  }
  assert {
    condition     = output.values.langsmith.values.config.ttl.ttl_period_seconds.shortlived == "604800" && output.values.langsmith.values.config.ttl.ttl_period_seconds.longlived == "7776000"
    error_message = "LangSmith's TTLs are not 7 and 90 days."
  }
  assert {
    condition     = output.values.datastores.values.rustfs.ttlDays.short == 7 && output.values.datastores.values.rustfs.ttlDays.long == 90
    error_message = "the blob bucket's expiry rules are not 7 and 90 days."
  }
}

run "a_long_ttl_under_the_charts_minimum_is_refused" {
  command = plan
  variables { long_ttl_days = 7 }
  expect_failures = [var.long_ttl_days]
}

run "the_stores_run_at_their_priority_and_carry_the_instance" {
  command = plan
  assert {
    condition = (
      output.values.datastores.values.priorityClassName == "langsmith-lite-stores-langsmith-lite" &&
      output.values.langsmith.values.smithdb.unified.deployment.priorityClassName == "langsmith-lite-stores-langsmith-lite" &&
      output.values.datastores.values.datastoreLabel["langsmith-lite/instance"] == "langsmith-lite"
    )
    error_message = "the stores and SmithDB should run at the stores' priority, labelled with the instance."
  }
  assert {
    condition     = output.values.datastores.values.postgres.instances.langsmith.databases == ["smithdb_metastore"] && output.values.datastores.values.postgres.instances.langsmith.maxConnections == 200
    error_message = "one Postgres should hold the metastore, with the derived max_connections."
  }
}

# The plan sizes one pod a service; the chart's defaults run 3, 3 and 2 of them.
run "every_langsmith_service_runs_the_one_replica_the_plan_sized" {
  command = plan
  assert {
    condition     = alltrue([for c in ["platformBackend", "ingestQueue", "queue", "backend", "frontend"] : output.values.langsmith.values[c].deployment.replicas == 1])
    error_message = "every LangSmith service should run exactly one replica, as the plan sized it."
  }
}

run "every_langsmith_and_smithdb_pod_waits_for_postgres" {
  command = plan
  assert {
    condition = alltrue([for w in [output.values.langsmith.values.commonInitContainers, output.values.langsmith.values.smithdb.commonInitContainers] :
      length(w) == 1
      && w[0].image == output.values.datastores.values.postgres.image
      && strcontains(w[0].command[2], "pg_isready -q -h postgres-langsmith.")
    ]) && !can(output.values.langsmith.values.smithdb.metastoreMigration.job.backoffLimit)
    error_message = "LangSmith's and SmithDB's pods should start only once Postgres accepts them (platform-backend panics on its first refusal), with the image Postgres runs, and the migration keep the chart's one attempt."
  }
}

run "payload_and_redis_knobs_reach_the_chart" {
  command = plan
  variables {
    max_payload_mb          = 50
    redis_runs_expiry_hours = 2
    blob_min_kb             = 64
  }
  assert {
    condition = (
      output.values.langsmith.values.frontend.maxBodySize == "50M" &&
      output.values.langsmith.values.config.settings.redisRunsExpirySeconds == "7200" &&
      output.values.langsmith.values.config.blobStorage.minBlobStorageSizeKb == "64"
    )
    error_message = "the payload and Redis settings should reach the chart."
  }
}

# SmithDB's merge timing reaches the unified pod as the env SmithDB reads (smithdb-ingestion config.rs:
# processor.max_flush_time_ms, run_segment_manager.partition_flush_timeout and max_l1_flush_jitter_ms).
run "smithdb_merge_timing_reaches_the_unified_pod" {
  command = plan
  variables {
    smithdb_merge = { l1_timeout_minutes = 3 }
  }
  assert {
    condition = { for e in output.values.langsmith.values.smithdb.unified.deployment.extraEnv : e.name => e.value } == {
      SMITHDB_INGESTION__PROCESSOR__MAX_FLUSH_TIME_MS                                = "1000"
      SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__PARTITION_FLUSH_TIMEOUT                = "3m"
      SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__PARTITION_FLUSH_TIMEOUT_CHECK_INTERVAL = "30s"
      SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__MAX_L1_FLUSH_JITTER_MS                 = "10000"
    }
    error_message = "smithdb_merge should reach the unified pod's env, its defaults where unset."
  }
}

# The ingest workers are set, so smith-go never falls back to its CPU-count cap, and only on ingest-queue.
run "ingest_workers_reach_ingest_queue_and_nothing_else" {
  command = plan
  assert {
    condition = (
      output.values.langsmith.values.ingestQueue.deployment.extraEnv == [{ name = "GO_INGESTION_CONCURRENCY_PER_CPU", value = "32" }]
      && output.values.langsmith.values.platformBackend.deployment.extraEnv == []
      && output.plan.ingest_workers_per_cpu == 32
    )
    error_message = "ingest-queue alone should run 32 ingest workers a CPU, and the plan should say so."
  }
}

# RustFS is Lite's pin, not the datastores chart's 1.0.1, which kept its memory until killed.
run "rustfs_runs_the_pinned_image" {
  command = plan
  assert {
    condition     = output.values.datastores.values.rustfs.image == "docker.io/rustfs/rustfs:1.0.6"
    error_message = "RustFS should run the image pins.yaml names."
  }
}

run "a_merge_timeout_past_an_hour_is_refused" {
  command = plan
  variables {
    smithdb_merge = { l1_timeout_minutes = 90 }
  }
  expect_failures = [var.smithdb_merge]
}

run "observability_and_mission_control_follow_their_switches" {
  command = plan
  variables {
    observability   = false
    mission_control = false
  }
  assert {
    condition     = output.plan.releases == ["datastores", "langsmith"] && !contains(keys(output.plan.pods), "grafana")
    error_message = "with both off, only the stores and LangSmith should install."
  }
}

run "localhost_exposes_nothing_but_ssh" {
  command = plan
  variables { access = "localhost" }
  assert {
    condition     = output.url == "http://localhost:8080" && output.values.langsmith.values.ingress.annotations["traefik.ingress.kubernetes.io/router.entrypoints"] == "web"
    error_message = "localhost should be served on Traefik's plain HTTP entrypoint, which ssh carries."
  }
}

run "dns_serves_https_with_lets_encrypt" {
  command = plan
  variables {
    access     = "dns"
    domain     = "langsmith.example.com"
    acme_email = "ops@example.com"
  }
  assert {
    condition     = output.url == "https://langsmith.example.com" && output.values.langsmith.values.ingress.annotations["traefik.ingress.kubernetes.io/router.tls.certresolver"] == "le"
    error_message = "dns should serve LangSmith on its domain over HTTPS from the le resolver."
  }
}

run "dns_needs_a_domain" {
  command = plan
  variables { access = "dns" }
  expect_failures = [terraform_data.fit]
}

run "tunnel_needs_its_token" {
  command = plan
  variables {
    access = "tunnel"
    domain = "langsmith.example.com"
  }
  expect_failures = [terraform_data.fit]
}

run "a_plan_without_resolved_versions_is_refused" {
  command = plan
  variables { resolved = null }
  expect_failures = [terraform_data.fit]
}

run "the_plan_installs_the_versions_resolve_wrote" {
  command = plan
  variables {
    resolved = {
      charts       = { langsmith = "0.18.7", "mission-control" = "1.2.12", datastores = "0.6.0-abc" }
      app_versions = { "mission-control" = "1.2.12" }
    }
  }
  assert {
    condition     = output.values.langsmith.chart.version == "0.18.7" && output.plan.versions.mission_control_images == "1.2.12" && strcontains(output.values.grafana.values.dashboards.lite.langsmith.url, "/langsmith-0.18.7/")
    error_message = "the plan should install the resolved versions and read the dashboard at that release."
  }
}

run "mission_control_is_strictly_read_only" {
  command = plan
  assert {
    condition     = output.values["mission-control"].values.config.strictReadOnly && !output.values["mission-control"].values.config.features.chat
    error_message = "Mission Control should run strictly read-only (no write verb, no Secret create), with chat off."
  }
}

# The durability experiment's stall scales ingest-queue as the operator; without this Role the scale was
# refused unseen and the stall never stopped ingest (results 20261130T095922Z).
run "the_operator_may_scale_ingest_queue_in_langsmiths_namespace" {
  command = plan
  assert {
    condition     = contains(output.box.objects, "Role/langsmith-lite/langsmith-lite-operator-stall") && contains(output.box.objects, "RoleBinding/langsmith-lite/langsmith-lite-operator-stall")
    error_message = "the operator should have its stall Role, bound in LangSmith's namespace only."
  }
}

# Security review, 2026-11-24: one install's namespaces refuse traffic but from that install and its
# ingress; installs on one cluster never share a namespace or a priority class.
run "each_namespace_refuses_traffic_from_other_installs" {
  command = plan
  assert {
    condition     = alltrue([for ns in ["langsmith-lite", "langsmith-lite-observe"] : contains(output.box.objects, "NetworkPolicy/${ns}/langsmith-lite-ingress")])
    error_message = "LangSmith's and observability's namespaces should each have a default-deny ingress policy."
  }
  assert {
    condition     = output.namespaces.langsmith == "langsmith-lite"
    error_message = "the namespace should default to the install's name."
  }
}

run "prometheus_cannot_be_shut_down_by_a_pod" {
  command = plan
  assert {
    condition     = length(output.values.prometheus.values.server.extraFlags) == 0
    error_message = "Prometheus should run without web.enable-lifecycle."
  }
}

run "node_exporter_stays_off_the_hosts_network" {
  command = plan
  assert {
    condition     = !output.values.prometheus.values["prometheus-node-exporter"].hostNetwork
    error_message = "node-exporter would serve unauthenticated metrics on every address of the box."
  }
}

# health.yaml is the one list: SmithDB's recommended alerts (Steffen Hausmann's page) and the plan's bounds.
run "every_signal_with_a_level_has_an_alert_and_a_tile" {
  command = plan
  assert {
    condition = alltrue([for uid in ["lite-runs-lost", "lite-backlog-age", "lite-write-failures", "lite-query-failures", "lite-compaction-stopped", "lite-no-pods", "lite-system-disk"] :
    contains([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : r.uid], uid)])
    error_message = "the SmithDB alerts and the system disk should each have a rule."
  }
  assert {
    condition     = !contains([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : r.uid], "lite-cpu-throttled")
    error_message = "throttling has no level: shown on the dashboard, never alerted."
  }
  assert {
    condition     = jsondecode(output.values.grafana.values.dashboards.lite.health.json).spec.layout.kind == "TabsLayout"
    error_message = "the health dashboard should be organized in tabs."
  }
}

run "the_write_failure_alert_waits_for_fifty_failures" {
  command = plan
  assert {
    condition     = strcontains(one([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : r.data[0].model.expr if r.uid == "lite-write-failures"]), ">= 50")
    error_message = "write failures should page only past 50 failed requests, as the alerts page asks."
  }
}

run "a_data_disk_gets_its_own_alert" {
  command = plan
  variables {
    data_path = "/srv/data"
    machine   = { cpu = 8, memory_gi = 64, disk_gi = 40, data_disk_gi = 600 }
  }
  assert {
    condition     = contains([for r in output.values.grafana.values.alerting["rules.yaml"].groups[0].rules : r.uid], "lite-data-disk")
    error_message = "a data disk of its own should add its alert."
  }
}

# A tenant of a Lite cluster: one install a namespace, the cluster's storage classes and ingress, no box.
run "a_tenant_needs_the_clusters_storage_classes" {
  command = plan
  variables {
    target = "tenant"
  }
  expect_failures = [terraform_data.fit]
}

run "a_tenant" {
  command = plan
  variables {
    target                = "tenant"
    namespace             = "acme-langsmith"
    storage_class         = "gp3"
    scratch_storage_class = "gp3"
    box                   = "s"
  }
  assert {
    condition = (
      output.values.datastores.namespace == "acme-langsmith-data" &&
      output.values.datastores.values.storageClass == "gp3" &&
      !output.values.langsmith.values.ingress.enabled &&
      output.plan.releases == ["datastores", "langsmith"] &&
      output.plan.cost_usd_a_month == null &&
      output.host_request == null
    )
    error_message = "a tenant: its own namespaces, the cluster's storage class, the cluster's ingress, no observability or Mission Control, no machine and no machine cost."
  }
}
