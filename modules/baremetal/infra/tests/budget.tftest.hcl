# Plans the budget gate against mocked providers: no cluster, no credentials.
# Run: bash scripts/plan-tests.sh modules/baremetal

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  kube_context        = "test"
  metallb_addresses   = ["10.20.0.51-10.20.0.59"]
  envoy_gateway_lb_ip = "10.20.0.50"
  # A small reference cluster: three 6-core workers behind a tainted control plane.
  cluster_nodes = {
    control-plane = { cpu = 6, memory_gi = 23.2, disk_gi = 208, role = "control-plane" }
    worker-1      = { cpu = 6, memory_gi = 15.4, disk_gi = 208 }
    worker-2      = { cpu = 6, memory_gi = 15.3, disk_gi = 208 }
    worker-3      = { cpu = 6, memory_gi = 23.2, disk_gi = 208 }
  }
}

run "lab_fits_small_cluster" {
  command = plan

  variables {
    sizing_profile = "lab"
  }

  assert {
    condition     = output.budget.smithdb_tier == "minimal"
    error_message = "lab should use the minimal SmithDB tier."
  }

  assert {
    condition     = output.budget.requested.cpu <= output.budget.ceiling.cpu
    error_message = "lab should fit the small cluster's CPU budget."
  }
}

run "minimum_fits_small_cluster" {
  command = plan

  variables {
    sizing_profile = "minimum"
  }
}

run "dev_does_not_fit_small_cluster" {
  command = plan

  variables {
    sizing_profile = "dev"
  }

  # SmithDB small: an 8-CPU compaction-worker can't land on a 6-CPU node.
  expect_failures = [terraform_data.budget]
}

run "production_does_not_fit_small_cluster" {
  command = plan

  variables {
    sizing_profile = "production"
  }

  expect_failures = [terraform_data.budget]
}

run "production_large_fits_large_cluster" {
  command = plan

  variables {
    sizing_profile = "production-large"
    cluster_nodes = {
      for i in range(8) : "worker-${i}" => { cpu = 32, memory_gi = 128, disk_gi = 1000 }
    }
  }
}

run "feature_pods_count_their_hpa_floor" {
  command = plan

  variables {
    sizing_profile     = "production-large"
    enable_deployments = true
    cluster_nodes = {
      for i in range(8) : "worker-${i}" => { cpu = 32, memory_gi = 128, disk_gi = 1000 }
    }
  }

  assert {
    condition     = length([for p in output.pods : p if contains(["feature/host-backend", "feature/listener"], p.name) && p.replicas == 4]) == 2
    error_message = "host-backend and listener are counted at production-large's HPA floor of 4, not one replica."
  }
}

run "lab_with_deployments_fits" {
  command = plan

  variables {
    sizing_profile             = "lab"
    enable_deployments         = true
    expected_agent_deployments = 1
  }

  assert {
    condition     = contains(output.budget.features, "deployments")
    error_message = "deployments should be listed as enabled."
  }
}

run "lab_with_all_standalone_products_does_not_fit" {
  command = plan

  variables {
    sizing_profile             = "lab"
    enable_deployments         = true
    enable_fleet               = true
    enable_standalone_insights = true
    enable_standalone_polly    = true
    expected_agent_deployments = 2
  }

  expect_failures = [terraform_data.budget]
}

run "shared_postgres_gets_one_database_per_product" {
  command = plan

  variables {
    sizing_profile          = "minimum"
    enable_standalone_polly = true
    enable_fleet            = true
  }

  assert {
    # Map iteration is in sorted key order, so products come out alphabetically.
    condition     = join(",", output.budget.postgres_databases) == "langsmith,langsmith_fleet,langsmith_polly"
    error_message = "Expected databases langsmith, langsmith_fleet, langsmith_polly on postgres-langsmith."
  }
}


run "agent_estimate_requires_deployments" {
  command = plan

  variables {
    sizing_profile             = "lab"
    expected_agent_deployments = 1
  }

  expect_failures = [var.expected_agent_deployments]
}

run "small_cluster_creates_no_smithdb_node_labels_or_taints" {
  command = plan

  variables {
    sizing_profile = "lab"
  }

  assert {
    condition     = length(kubernetes_labels.smithdb_node) == 0 && length(kubernetes_node_taint.smithdb_node) == 0
    error_message = "No smithdb roles in cluster_nodes, so no node should be labeled or tainted."
  }

  assert {
    condition     = output.budget.smithdb_pools.cache == "workers" && output.budget.smithdb_pools.compute == "workers"
    error_message = "Without dedicated nodes, SmithDB should share the workers."
  }
}

run "dev_fits_with_dedicated_smithdb_nodes" {
  command = plan

  variables {
    sizing_profile = "dev"
    cluster_nodes = {
      worker-1        = { cpu = 6, memory_gi = 15.4, disk_gi = 208 }
      worker-2        = { cpu = 6, memory_gi = 15.3, disk_gi = 208 }
      worker-3        = { cpu = 6, memory_gi = 23.2, disk_gi = 208 }
      smithdb-cache-1 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-cache-2 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-comp-1  = { cpu = 8, memory_gi = 32, disk_gi = 200, role = "smithdb-compute" }
    }
  }

  assert {
    condition     = output.budget.smithdb_pools.cache == "smithdb-cache" && output.budget.smithdb_pools.compute == "smithdb-compute"
    error_message = "SmithDB should be budgeted on its dedicated pools."
  }

  assert {
    condition     = length(kubernetes_node_taint.smithdb_node) == 3
    error_message = "All three dedicated nodes should get a taint."
  }
}

run "envoy_ip_inside_pool_fails" {
  command = plan

  variables {
    sizing_profile      = "lab"
    envoy_gateway_lb_ip = "10.20.0.55"
  }

  expect_failures = [terraform_data.envoy_lb_ip_check]
}

run "envoy_ip_outside_cidr_pool_passes" {
  command = plan

  variables {
    sizing_profile      = "lab"
    metallb_addresses   = ["10.20.0.48/29"]
    envoy_gateway_lb_ip = "10.20.0.60"
  }
}

run "metallb_announces_from_every_node_by_default" {
  command = plan

  assert {
    condition     = length(var.metallb_l2_node_selector) == 0
    error_message = "The default L2 node selector must be empty: stock kubeadm, k3s and RKE2 don't label workers, and an unmatched selector leaves the gateway IP unanswered."
  }
}

run "standalone_features_get_gcp_style_secrets_and_db_job" {
  command = plan

  variables {
    sizing_profile          = "minimum"
    enable_standalone_polly = true
    enable_fleet            = true
  }

  assert {
    condition     = length(kubernetes_secret_v1.standalone_postgres) == 2 && length(kubernetes_secret_v1.standalone_redis) == 2
    error_message = "Polly and Fleet should each get a postgres and a redis Secret."
  }

  assert {
    condition     = output.features.standalone.fleet.redis_db == 1 && output.features.standalone.polly.redis_db == 2
    error_message = "Redis DB indexes must match modules/gcp (fleet 1, polly 2, insights 3)."
  }

  assert {
    condition     = length(module.values.datastore_values.postgres.instances.langsmith.databases) == 2
    error_message = "postgres-langsmith should ensure 2 extra databases."
  }
}

run "lab_default_creates_no_feature_resources" {
  command = plan

  variables {
    sizing_profile = "lab"
  }

  assert {
    condition     = length(kubernetes_secret_v1.standalone_postgres) == 0 && length(module.values.datastore_values.postgres.instances.langsmith.databases) == 0
    error_message = "No features enabled, so no feature secrets or extra databases."
  }
}


run "blob_storage_on_by_default" {
  command = plan

  assert {
    condition     = output.langsmith_helm_values.config.blobStorage.enabled && output.langsmith_helm_values.config.blobStorage.bucketName == "langsmith-blobs" && output.langsmith_helm_values.config.blobStorage.minBlobStorageSizeKb == "20"
    error_message = "Blob storage is on by default: config.blobStorage points at the langsmith-blobs bucket with the chart's 20 KB threshold."
  }

  assert {
    condition     = join(",", output.object_store.buckets) == "smithdb,langsmith-blobs"
    error_message = "RustFS should create both the smithdb and langsmith-blobs buckets."
  }

  assert {
    condition     = output.features.blob_storage
    error_message = "features.blob_storage tells deploy.sh to copy the blob keys."
  }
}

run "blob_storage_off" {
  command = plan

  variables {
    enable_blob_storage = false
  }

  assert {
    condition     = !can(output.langsmith_helm_values.config.blobStorage) && !output.features.blob_storage
    error_message = "With blob storage off, the values carry no config.blobStorage."
  }

  assert {
    condition     = toset(output.object_store.buckets) == toset(["smithdb"])
    error_message = "With blob storage off, only the smithdb bucket is created."
  }
}

run "blob_threshold_must_be_whole_kib" {
  command = plan

  variables {
    blob_storage_min_size_kb = 2.5
  }

  expect_failures = [var.blob_storage_min_size_kb]
}

run "deployments_off_installs_no_keda" {
  command = plan

  assert {
    condition     = length(helm_release.keda) == 0 && !can(output.langsmith_helm_values.config.deployment) && !can(output.langsmith_helm_values.operator)
    error_message = "Without enable_deployments: no KEDA, no config.deployment, no Deployments sizing."
  }
}

run "deployments_on_installs_keda_and_wires_the_chart" {
  command = plan

  variables {
    sizing_profile     = "lab"
    enable_deployments = true
  }

  assert {
    condition     = length(helm_release.keda) == 1 && helm_release.keda[0].version == var.keda_chart_version
    error_message = "enable_deployments must install KEDA at the pinned chart version."
  }

  assert {
    condition     = output.langsmith_helm_values.config.deployment.enabled && !output.langsmith_helm_values.config.deployment.tlsEnabled
    error_message = "config.deployment.enabled is set, and tlsEnabled is false for an http URL."
  }

  assert {
    condition     = output.langsmith_helm_values.operator.deployment.resources.requests.cpu == "100m" && output.langsmith_helm_values.listener.deployment.resources.requests.memory == "512Mi"
    error_message = "Deployments sizing must come from the budget's feature_pod_sizes (slim on lab)."
  }
}

run "deployments_tls_follows_url_scheme" {
  command = plan

  variables {
    enable_deployments   = true
    langsmith_domain     = "langsmith.example.com"
    langsmith_url_scheme = "https"
  }

  assert {
    condition     = output.langsmith_helm_values.config.deployment.tlsEnabled
    error_message = "With an https URL, config.deployment.tlsEnabled must be true or agent deployments stay in DEPLOYING."
  }
}

run "products_get_budget_sizing" {
  command = plan

  variables {
    sizing_profile             = "minimum"
    enable_fleet               = true
    enable_standalone_polly    = true
    enable_standalone_insights = true
  }

  assert {
    condition     = output.langsmith_helm_values.polly.apiServer.deployment.resources.requests.cpu == "500m" && output.langsmith_helm_values.engineInsightsAgent.queue.deployment.resources.requests.cpu == "250m" && output.langsmith_helm_values.fleet.apiServer.deployment.resources.requests.memory == "512Mi"
    error_message = "Fleet, Polly and Insights must get the budget's slim sizes on minimum and lab, not the chart or example defaults."
  }

  assert {
    condition     = output.langsmith_helm_values.fleetToolServer.deployment.resources.limits.cpu == "2000m"
    error_message = "fleet-tool-server needs a CPU limit of at least 2 (it crash-loops on startup under 1 CPU)."
  }

  assert {
    condition     = output.langsmith_helm_values.engineInsightsAgent.queue.deployment.resources.limits.memory == "4096Mi" && output.langsmith_helm_values.polly.apiServer.deployment.resources.limits.memory == "8192Mi"
    error_message = "Limits come from the full-tier sizes even on slim profiles (insights-queue OOMed at a 1Gi limit)."
  }
}

run "no_products_no_product_sizing" {
  command = plan

  assert {
    condition     = !can(output.langsmith_helm_values.polly) && !can(output.langsmith_helm_values.fleet) && !can(output.langsmith_helm_values.engineInsightsAgent)
    error_message = "Without the product flags, the values carry no product sizing."
  }
}

run "telemetry_off_by_default" {
  command = plan

  assert {
    condition     = !can(output.langsmith_helm_values.commonEnv)
    error_message = "Usage telemetry is off by default, so the values set no commonEnv."
  }
}

run "telemetry_on_sets_phone_home_env" {
  command = plan

  variables {
    enable_usage_telemetry = true
  }

  assert {
    condition     = output.langsmith_helm_values.commonEnv[0].name == "PHONE_HOME_USAGE_REPORTING_ENABLED" && output.langsmith_helm_values.commonEnv[0].value == "true"
    error_message = "enable_usage_telemetry should set PHONE_HOME_USAGE_REPORTING_ENABLED=true in commonEnv."
  }
}

run "common_env_joins_the_modules_own_list" {
  command = plan

  variables {
    enable_usage_telemetry = true
    common_env             = [{ name = "HTTPS_PROXY", value = "http://proxy.corp:3128" }]
  }

  assert {
    condition     = length(output.langsmith_helm_values.commonEnv) == 2 && output.langsmith_helm_values.commonEnv[0].name == "PHONE_HOME_USAGE_REPORTING_ENABLED" && output.langsmith_helm_values.commonEnv[1].name == "HTTPS_PROXY"
    error_message = "common_env is appended to the module's commonEnv, one list, so a proxy never drops the module's own entries."
  }
}

run "url_defaults_to_http_on_gateway_ip" {
  command = plan

  assert {
    condition     = output.langsmith_url == "http://10.20.0.50"
    error_message = "With no domain, LangSmith should be served on http://<envoy_gateway_lb_ip>."
  }
}

run "url_https_with_domain" {
  command = plan

  variables {
    langsmith_domain     = "langsmith-lab.example.com"
    langsmith_url_scheme = "https"
  }

  assert {
    condition     = output.langsmith_helm_values.config.hostname == "https://langsmith-lab.example.com"
    error_message = "config.hostname should carry the https scheme when TLS terminates in front of the gateway."
  }
}

run "https_without_domain_is_rejected" {
  command = plan

  variables {
    langsmith_url_scheme = "https"
  }

  expect_failures = [var.langsmith_url_scheme]
}

run "tunnel_off_by_default" {
  command = plan

  assert {
    condition     = length(module.cloudflared) == 0 && !output.cloudflare_tunnel.enabled
    error_message = "The Cloudflare Tunnel connector should be off by default."
  }

  # Envoy Gateway's Service name: envoy-<ns>-<gateway>-<sha256("ns/gateway")[:8]>,
  # checked against a live Envoy Gateway Service.
  assert {
    condition     = output.cloudflare_tunnel.origin_service_url == "http://envoy-langsmith-langsmith-gateway-7e32c34c.envoy-gateway-system.svc.cluster.local:80"
    error_message = "origin_service_url should match the Service Envoy Gateway creates for langsmith/langsmith-gateway."
  }
}

run "tunnel_requires_token" {
  command = plan

  variables {
    enable_cloudflare_tunnel = true
  }

  expect_failures = [var.cloudflare_tunnel_token]
}

run "tunnel_on_with_token" {
  command = plan

  variables {
    sizing_profile           = "lab"
    enable_cloudflare_tunnel = true
    cloudflare_tunnel_token  = "test-token"
  }

  assert {
    condition     = length(module.cloudflared) == 1 && output.cloudflare_tunnel.namespace == "cloudflared"
    error_message = "enable_cloudflare_tunnel should create the connector in namespace cloudflared."
  }

  assert {
    condition     = output.budget.requested.cpu <= output.budget.ceiling.cpu
    error_message = "lab plus the tunnel connector should still fit the small cluster's CPU budget."
  }
}

run "lan_route_follows_domain" {
  command = plan

  variables {
    langsmith_domain = "langsmith-lab.example.com"
  }

  assert {
    condition     = output.cloudflare_tunnel.lan_route && output.lan_route
    error_message = "With a domain, the LAN catch-all route should be on so the gateway IP keeps serving LangSmith."
  }
}

run "an_existing_gateway_gets_no_lan_route" {
  command = plan

  variables {
    langsmith_domain      = "langsmith-lab.example.com"
    install_envoy_gateway = false
    existing_gateway      = { name = "corp-gateway", namespace = "gateways" }
  }

  assert {
    condition     = !output.lan_route && length(module.envoy_gateway) == 0
    error_message = "On a gateway the module does not own, no hostless route: on a shared one it would take these paths from every host."
  }
}

run "third_party_charts_lists_what_the_apply_installs" {
  command = plan

  assert {
    condition     = toset(keys(output.third_party_charts)) == toset(["metrics_server", "metallb", "envoy_gateway"]) && output.third_party_charts.envoy_gateway.repository == "oci://docker.io/envoyproxy"
    error_message = "third_party_charts should list each chart this apply installs, and only those, for a mirror to carry."
  }
}

run "load_sets_redis_and_the_object_store" {
  command = plan

  variables {
    sizing_profile  = "lab"
    redis_memory_gi = 6
    object_store_gi = 150
  }

  assert {
    condition     = one([for p in output.pods : p.mem_gi if p.name == "datastore/redis-langsmith"]) >= 6
    error_message = "redis_memory_gi should set redis-langsmith's request, which the budget counts."
  }

  assert {
    condition     = one([for p in output.pods : p.disk_gi if p.name == "datastore/rustfs"]) == 150
    error_message = "object_store_gi should set the object store's volume, which the budget counts."
  }

  assert {
    condition     = output.redis.langsmith.maxmemory_mb >= floor(6 * 1024 * 3 / 4)
    error_message = "redis_memory_gi should raise maxmemory with the limit."
  }
}

run "measured_datastore_requests_replace_the_profiles" {
  command = plan

  variables {
    sizing_profile             = "lab"
    enable_standalone_insights = true
    datastore_requests         = { postgres_langsmith = { cpu_m = 100, mem_mi = 600 } }
  }

  assert {
    condition     = one([for p in output.pods : p.mem_gi if p.name == "datastore/postgres-langsmith"]) == 600 / 1024
    error_message = "datastore_requests should replace postgres-langsmith's request, products' increments included, in what the budget counts."
  }

  assert {
    condition     = one([for p in output.pods : p.mem_gi if p.name == "datastore/postgres-smithdb"]) == module.values.datastore_sizes.profiles.lab.postgres_smithdb.mem_mi / 1024
    error_message = "A store datastore_requests does not name should keep the profile's request."
  }
}

run "their_postgres_is_neither_built_nor_counted" {
  command = plan

  variables {
    sizing_profile             = "lab"
    enable_standalone_insights = true
    postgres_source            = "external"
    postgres_secret            = "acme-postgres"
  }

  assert {
    condition     = module.values.datastore_values.postgres.instances.langsmith.enabled == false && length(kubernetes_secret_v1.langsmith_postgres) == 0 && length(kubernetes_secret_v1.standalone_postgres) == 0
    error_message = "With postgres_source = external the module builds no Postgres, and no Secret for it or its products."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "datastore/postgres-langsmith"]) == 0
    error_message = "The budget should not count a Postgres outside the cluster."
  }

  assert {
    condition     = output.langsmith_helm_values.postgres.external.existingSecretName == "acme-postgres"
    error_message = "The chart should read the store's own Secret."
  }

  assert {
    condition     = output.datastore_secrets == "acme-postgres langsmith-redis smithdb-config langsmith-insights-postgres"
    error_message = "deploy.sh should check the store's own Secret and each product's own."
  }
}

run "their_redis_is_neither_built_nor_counted" {
  command = plan

  variables {
    sizing_profile             = "lab"
    enable_standalone_insights = true
    redis_source               = "external"
    redis_secret               = "acme-redis"
  }

  assert {
    condition     = module.values.datastore_values.redis.instances.langsmith.enabled == false && length(kubernetes_secret_v1.langsmith_redis) == 0 && length(kubernetes_secret_v1.standalone_redis) == 0
    error_message = "With redis_source = external the module builds no Redis, and no Secret for it or its products."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "datastore/redis-langsmith"]) == 0
    error_message = "The budget should not count a Redis outside the cluster."
  }

  assert {
    condition     = output.langsmith_helm_values.redis.external.existingSecretName == "acme-redis"
    error_message = "The chart should read the store's own Secret."
  }

  assert {
    condition     = output.datastore_secrets == "langsmith-postgres acme-redis smithdb-config langsmith-insights-redis"
    error_message = "deploy.sh should check the store's own Secret and each product's own."
  }
}

run "their_metastore_is_neither_built_nor_counted" {
  command = plan

  variables {
    sizing_profile           = "lab"
    smithdb_metastore_source = "external"
    smithdb_metastore_tls    = true
  }

  assert {
    condition     = module.values.datastore_values.postgres.instances.smithdb.enabled == false && length(data.kubernetes_secret_v1.smithdb_metastore) == 1
    error_message = "With smithdb_metastore_source = external the module builds no metastore and reads the Secret created for it."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "datastore/postgres-smithdb"]) == 0
    error_message = "The budget should not count a metastore outside the cluster."
  }

  assert {
    condition     = output.smithdb_helm_values.smithdb.config.metastore.useSsl == true
    error_message = "An external metastore should be reached over TLS when asked."
  }

  assert {
    condition     = strcontains(output.datastore_secrets, "smithdb-metastore")
    error_message = "deploy.sh should check the metastore's own Secret."
  }
}

run "their_object_store_is_neither_built_nor_counted" {
  command = plan

  variables {
    sizing_profile        = "lab"
    object_store_source   = "external"
    object_store_endpoint = "https://objectscale.example:9021"
  }

  assert {
    condition     = module.values.datastore_values.rustfs.enabled == false && length(data.kubernetes_secret_v1.object_store) == 1
    error_message = "With object_store_source = external the module builds no RustFS and reads the keys created for it."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "datastore/rustfs"]) == 0
    error_message = "The budget should not count an object store outside the cluster, nor its volume."
  }

  assert {
    condition     = output.smithdb_helm_values.smithdb.config.objectStore.s3.endpoint == "https://objectscale.example:9021" && output.smithdb_helm_values.smithdb.config.objectStore.s3.allowHttp == false
    error_message = "SmithDB should reach the external store over HTTPS."
  }

  assert {
    condition     = output.langsmith_helm_values.config.blobStorage.apiURL == "https://objectscale.example:9021"
    error_message = "Blob storage should use the external store too."
  }
}

run "their_object_store_from_keys_given_needs_no_secret_made_by_hand" {
  command = plan

  variables {
    sizing_profile                 = "lab"
    object_store_source            = "external"
    object_store_endpoint          = "http://nas.example:30292"
    object_store_secret_managed    = true
    object_store_access_key_id     = "langsmith"
    object_store_secret_access_key = "not-a-real-key"
    object_store_region            = "zg-1"
  }

  assert {
    condition     = strcontains(kubernetes_job_v1.object_store_bucket["smithdb"].spec[0].template[0].spec[0].container[0].args[0], "LocationConstraint=$AWS_DEFAULT_REGION") && one([for e in kubernetes_job_v1.object_store_bucket["smithdb"].spec[0].template[0].spec[0].container[0].env : e.value if e.name == "AWS_DEFAULT_REGION"]) == "zg-1"
    error_message = "Outside us-east-1 the bucket must be created with its region as LocationConstraint, which Ceph RGW checks against its zonegroup."
  }

  assert {
    condition     = length(kubernetes_secret_v1.object_store) == 1 && length(data.kubernetes_secret_v1.object_store) == 0
    error_message = "With the keys given the module should write the store's Secret, not read one from the namespace it is creating."
  }

  assert {
    condition     = toset(keys(kubernetes_job_v1.object_store_bucket)) == toset(["smithdb", "blobs"]) && kubernetes_job_v1.object_store_bucket["blobs"].spec[0].template[0].spec[0].container[0].env[1].value == "langsmith-blobs"
    error_message = "A Job should make each of their buckets that is missing."
  }

  assert {
    condition = {
      for rule in jsondecode(kubernetes_job_v1.object_store_bucket["blobs"].spec[0].template[0].spec[0].container[0].env[2].value).Rules :
      rule.Filter.Prefix => rule.Expiration.Days if rule.Status == "Enabled"
    } == { "ttl_s/" = 14, "ttl_l/" = 400, "ttl_1d/" = 1 }
    error_message = "New external blob buckets should receive the short, long, and one-day prefix expiry rules."
  }

  assert {
    condition     = kubernetes_job_v1.object_store_bucket["smithdb"].spec[0].template[0].spec[0].container[0].env[2].value == ""
    error_message = "SmithDB manages its own expiration."
  }
}

run "a_pinned_priority_class_is_made_only_when_named" {
  command = plan

  variables {
    sizing_profile        = "lab"
    pinned_priority_class = "lsb-pinned-state"
  }

  assert {
    condition     = length(kubernetes_priority_class_v1.pinned) == 1 && kubernetes_priority_class_v1.pinned[0].value > 0 && kubernetes_priority_class_v1.pinned[0].global_default == false
    error_message = "A named pinned class should be created, above the default and never the default itself."
  }
}

run "half_a_key_pair_is_refused" {
  command = plan

  variables {
    sizing_profile              = "lab"
    object_store_source         = "external"
    object_store_endpoint       = "http://nas.example:30292"
    object_store_secret_managed = true
    object_store_access_key_id  = "langsmith"
  }

  expect_failures = [var.object_store_secret_access_key]
}

# The failure in Dzmitry Dubarau's review of #488: a pipeline run without TF_VAR_ deleted the Secret the
# last run wrote. Managed, a run without the keys stops at plan.
run "a_managed_secret_without_its_keys_stops_at_plan" {
  command = plan

  variables {
    sizing_profile              = "lab"
    object_store_source         = "external"
    object_store_endpoint       = "http://nas.example:30292"
    object_store_secret_managed = true
  }

  expect_failures = [var.object_store_access_key_id, var.object_store_secret_access_key]
}

run "keys_given_for_a_secret_created_by_hand_are_refused" {
  command = plan

  variables {
    sizing_profile                 = "lab"
    object_store_source            = "external"
    object_store_endpoint          = "http://nas.example:30292"
    object_store_access_key_id     = "langsmith"
    object_store_secret_access_key = "not-a-real-key"
  }

  expect_failures = [var.object_store_access_key_id, var.object_store_secret_access_key]
}

run "beside_their_object_store_rustfs_holds_the_sandboxes_bucket_alone" {
  command = plan

  variables {
    sizing_profile        = "lab"
    object_store_source   = "external"
    object_store_endpoint = "https://objectscale.example:9021"
    enable_sandboxes      = true
    sandbox_hosts         = ["worker-1"]
    sandbox_source_cidrs  = ["10.42.0.0/16"]
  }

  assert {
    condition     = module.values.datastore_values.rustfs.enabled && join(",", module.values.datastore_values.rustfs.buckets) == "sandbox-juicefs" && length([for p in output.pods : p if p.name == "datastore/rustfs"]) == 1
    error_message = "With Sandboxes, RustFS should still run and be counted, for their JuiceFS bucket."
  }

  assert {
    condition     = output.smithdb_helm_values.smithdb.config.objectStore.s3.endpoint == "https://objectscale.example:9021" && output.langsmith_helm_values.config.blobStorage.apiURL == "https://objectscale.example:9021"
    error_message = "SmithDB's segments and the blobs should go to the external store, not RustFS."
  }
}

run "an_object_store_past_the_disks_does_not_fit" {
  command = plan

  variables {
    sizing_profile  = "lab"
    object_store_gi = 5000
  }

  expect_failures = [terraform_data.budget]
}

run "on_their_storage_class_a_node_disk_holds_no_volume" {
  command = plan

  variables {
    sizing_profile     = "lab"
    object_store_gi    = 5000
    install_local_path = false
    storage_class      = "ocs-storagecluster-ceph-rbd"
  }

  override_data {
    target = data.kubernetes_storage_class_v1.given[0]
    values = { reclaim_policy = "Retain" }
  }
}

run "measured_requests_in_the_overlay_fit_where_the_profile_does_not" {
  command = plan

  # dev alone fails here on CPU (its 8-CPU compaction worker, above); disks roomy enough for the
  # small tier's caches, so only the requests decide.
  variables {
    sizing_profile    = "dev"
    values_local_file = "tests/fixtures/values-local-measured.yaml"
    cluster_nodes = {
      control-plane = { cpu = 6, memory_gi = 23.2, disk_gi = 600, role = "control-plane" }
      worker-1      = { cpu = 6, memory_gi = 15.4, disk_gi = 600 }
      worker-2      = { cpu = 6, memory_gi = 15.3, disk_gi = 600 }
      worker-3      = { cpu = 6, memory_gi = 23.2, disk_gi = 600 }
    }
  }

  assert {
    condition     = output.budget.requested.memory_gi <= output.budget.ceiling.memory_gi
    error_message = "The overlay's measured requests should fit the small cluster that dev's own do not."
  }
}

run "replica_floors_in_the_overlay_are_counted" {
  command = plan

  variables {
    sizing_profile    = "dev"
    smithdb_tier      = "minimal"
    values_local_file = "tests/fixtures/values-local-replicas.yaml"
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "smithdb/ingestion" && p.replicas == 4]) == 1
    error_message = "Four ingestion replicas set in the overlay should be counted as four."
  }
}

run "third_party_charts_lists_the_optional_ones_when_on" {
  command = plan

  variables {
    sizing_profile     = "dev"
    datastore_runtime  = "operator"
    enable_deployments = true
    cluster_nodes = {
      worker-1 = { cpu = 64, memory_gi = 256, disk_gi = 4000 }
      worker-2 = { cpu = 64, memory_gi = 256, disk_gi = 4000 }
      worker-3 = { cpu = 64, memory_gi = 256, disk_gi = 4000 }
    }
  }

  assert {
    condition     = toset(keys(output.third_party_charts)) == toset(["metrics_server", "metallb", "envoy_gateway", "keda", "postgres_operator", "redis_operator"])
    error_message = "With Deployments and the operator runtime on, KEDA and both operators are charts the apply installs, so a mirror needs them."
  }
}

# The root passes redis_sentinel_image to the values module: the child's own test cannot see that line.
run "the_root_passes_the_sentinel_image_through" {
  command = plan

  variables {
    redis_sentinel_image = "mirror.example.com/opstree/redis-sentinel:v7.4.11"
  }

  assert {
    condition     = output.images.redis_sentinel == "mirror.example.com/opstree/redis-sentinel:v7.4.11" && strcontains(output.datastore_values, "mirror.example.com/opstree/redis-sentinel:v7.4.11")
    error_message = "redis_sentinel_image set on the root must reach the images output and the datastores chart's values."
  }
}
