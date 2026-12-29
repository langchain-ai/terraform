# Stores of the operator's own (settings.stores): each replaces the one Lite runs beside LangSmith on its own,
# and one left out runs in the cluster exactly as before. Placeholder credentials, never real ones.

variables {
  settings = { size = "s" }
  platform = {
    storage_class         = "managed-csi-retain"
    scratch_storage_class = "managed-csi"
    ingress               = { enabled = true, class = "traefik", annotations = {}, namespaces = ["lite-ingress"] }
    fit                   = false
    observability_default = false
  }
}

run "every_store_runs_in_the_cluster_by_default" {
  command = plan
  assert {
    condition = (
      jsonencode(output.plan.stores.in_cluster) == jsonencode(["postgres-langsmith", "redis-langsmith", "rustfs"]) &&
      output.releases.each.datastores.values.postgres.instances.langsmith.enabled &&
      output.releases.each.datastores.values.redis.instances.langsmith.enabled &&
      output.releases.each.datastores.values.rustfs.enabled &&
      output.releases.each.langsmith.values.config.blobStorage.apiURL == "http://rustfs.langsmith-lite-data.svc.cluster.local:9000" &&
      output.releases.each.langsmith.values.smithdb.config.metastore.useSsl == false &&
      length(output.missing_credentials) == 0
    )
    error_message = "With no stores set, Postgres, Redis and RustFS run in the cluster as before."
  }
}

# Postgres and the object store on Azure, Redis kept in the cluster: what a tenant on AKS with Azure Database for
# PostgreSQL and a storage account runs.
run "azure_postgres_and_blob_leave_redis_in_the_cluster" {
  command = plan
  variables {
    settings = { stores = {
      postgres     = { host = "lite.postgres.database.azure.com", user = "langsmith" }
      object_store = { type = "azure", account = "litestore" }
    } }
    store_credentials = { postgres_password = "placeholder", object_store_access_key = "placeholder" }
  }
  assert {
    condition = (
      jsonencode(output.plan.stores.in_cluster) == jsonencode(["redis-langsmith"]) &&
      !output.releases.each.datastores.values.postgres.instances.langsmith.enabled &&
      !output.releases.each.datastores.values.rustfs.enabled &&
      output.releases.each.datastores.values.redis.instances.langsmith.enabled
    )
    error_message = "Only Redis runs in the cluster; Postgres and RustFS are off in the datastores release."
  }
  assert {
    condition = (
      output.releases.each.langsmith.values.config.blobStorage.engine == "Azure" &&
      output.releases.each.langsmith.values.config.blobStorage.azureStorageAccountName == "litestore" &&
      output.releases.each.langsmith.values.config.blobStorage.azureStorageContainerName == "langsmith-blobs" &&
      output.releases.each.langsmith.values.smithdb.config.objectStore.type == "azure" &&
      output.releases.each.langsmith.values.smithdb.config.objectStore.azure.accountName == "litestore" &&
      output.releases.each.langsmith.values.smithdb.config.metastore.useSsl == true
    )
    error_message = "LangSmith's blobs and SmithDB's objects go to the storage account; SmithDB reaches the metastore over TLS."
  }
  assert {
    condition = (
      !contains(keys(output.plan.pods), "postgres") && !contains(keys(output.plan.pods), "rustfs") && contains(keys(output.plan.pods), "redis") &&
      output.plan.volumes_gi.postgres == 0 && output.plan.volumes_gi.object_store == 0 && output.plan.volumes_gi.redis > 0
    )
    error_message = "A store of the operator's own leaves the fit and has no volume here."
  }
  assert {
    condition = (
      endswith(one([for s in output.secrets.manifests : s.stringData.connection_url if s.metadata.name == "langsmith-postgres"]), "@lite.postgres.database.azure.com:5432/langsmith?sslmode=require") &&
      one([for s in output.secrets.manifests : s.stringData.azure_storage_account_key if s.metadata.name == "langsmith-config"]) == "placeholder" &&
      length([for s in output.secrets.manifests : s if s.metadata.name == "postgres-langsmith-credentials" || s.metadata.name == "rustfs-credentials"]) == 0
    )
    error_message = "LangSmith's Secrets carry the operator's stores; the datastores chart gets no Secret for a store it does not run."
  }
}

run "an_s3_store_of_your_own_and_redis_over_tls" {
  command = plan
  variables {
    settings = { stores = {
      redis        = { host = "lite.redis.cache.windows.net", port = 6380 }
      object_store = { type = "s3", endpoint = "https://objects.example.com", region = "eu-west-1" }
    } }
    store_credentials = { redis_password = "placeholder", object_store_access_key = "placeholder", object_store_secret_key = "placeholder" }
  }
  assert {
    condition = (
      jsonencode(output.plan.stores.in_cluster) == jsonencode(["postgres-langsmith"]) &&
      output.releases.each.langsmith.values.config.blobStorage.apiURL == "https://objects.example.com" &&
      output.releases.each.langsmith.values.config.blobStorage.s3UsePathStyle == true &&
      output.releases.each.langsmith.values.smithdb.config.objectStore.s3.allowHttp == false &&
      startswith(one([for s in output.secrets.manifests : s.stringData.connection_url if s.metadata.name == "langsmith-redis"]), "rediss://:placeholder@lite.redis.cache.windows.net:6380/0")
    )
    error_message = "An S3 of the operator's is reached over HTTPS by path, and Redis over TLS on its port."
  }
}

run "aws_s3_needs_no_endpoint" {
  command = plan
  variables {
    settings          = { stores = { object_store = { type = "s3", region = "us-west-2" } } }
    store_credentials = { object_store_access_key = "placeholder", object_store_secret_key = "placeholder" }
  }
  assert {
    condition = (
      output.releases.each.langsmith.values.config.blobStorage.apiURL == "https://s3.us-west-2.amazonaws.com" &&
      output.releases.each.langsmith.values.config.blobStorage.s3UsePathStyle == false
    )
    error_message = "AWS's own S3 is reached at its regional endpoint by virtual host."
  }
}

run "a_store_without_its_credentials_is_named" {
  command = plan
  variables {
    settings = { stores = {
      postgres     = { host = "db.example.com", user = "langsmith" }
      object_store = { type = "s3", endpoint = "https://objects.example.com" }
    } }
  }
  assert {
    condition     = jsonencode(output.missing_credentials) == jsonencode(["postgres_password", "object_store_access_key", "object_store_secret_key"])
    error_message = "Each credential a store of the operator's own needs and was not given is named, for the shapes to refuse."
  }
}

run "an_s3_endpoint_over_plain_http_is_refused" {
  command = plan
  variables {
    settings = { stores = { object_store = { type = "s3", endpoint = "http://objects.example.com" } } }
  }
  expect_failures = [var.settings]
}

run "an_azure_store_without_its_account_is_refused" {
  command = plan
  variables {
    settings = { stores = { object_store = { type = "azure" } } }
  }
  expect_failures = [var.settings]
}

# Azure Managed Redis with the OSS cluster policy takes the cluster client; with the Enterprise policy the
# standalone client in cluster-safe mode.
run "a_redis_cluster_takes_the_cluster_client" {
  command = plan
  variables {
    settings          = { stores = { redis = { host = "acme.westus2.redis.azure.net", port = 10000, mode = "cluster" } } }
    store_credentials = { redis_password = "placeholder" }
  }
  assert {
    condition     = output.releases.each.langsmith.values.redis.external.cluster.enabled && !output.releases.each.langsmith.values.redis.external.clusterSafeMode
    error_message = "mode = cluster turns on the chart's Redis Cluster client."
  }
}

run "a_cluster_safe_redis_keeps_the_standalone_client" {
  command = plan
  variables {
    settings          = { stores = { redis = { host = "acme.westus2.redis.azure.net", port = 10000, mode = "cluster_safe" } } }
    store_credentials = { redis_password = "placeholder" }
  }
  assert {
    condition     = !output.releases.each.langsmith.values.redis.external.cluster.enabled && output.releases.each.langsmith.values.redis.external.clusterSafeMode
    error_message = "mode = cluster_safe keeps the standalone client and turns on clusterSafeMode."
  }
}

run "an_unknown_redis_mode_is_refused" {
  command = plan
  variables {
    settings = { stores = { redis = { host = "redis.example.com", port = 6380, mode = "sentinel" } } }
  }
  expect_failures = [var.settings]
}
