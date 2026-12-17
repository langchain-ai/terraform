#------------------------------------------------------------------------------
# The Helm values of every release, as data. No credential is in any of them:
# each release reads a Secret by name (bundle.tf), so the values can be read,
# diffed and tested freely (make values).
#------------------------------------------------------------------------------

# LangSmith, tracing only.
locals {
  # A tenant's pods held to its own nodes (platform.placement): every Deployment and Job below carries
  # it, and the stores' chart takes the same (datastores_values). With local-path a volume binds to the node
  # its pod first lands on, so the pinning holds from the first install. Empty on a box or shared nodes.
  # Through JSON, as the services below: the two branches are objects of different shapes.
  pin = jsondecode(var.platform.placement == null ? "{}" : jsonencode({
    nodeSelector = var.platform.placement.node_selector
    tolerations  = var.platform.placement.tolerations
  }))

  # The chart has no switch for playground (model calls: LLM-as-a-judge and the Playground) or ace-backend
  # (code evaluators), so each runs only with its setting (llm_evaluators, code_evaluators) and otherwise gets
  # replicas = 0. Built through JSON because a conditional's two branches must be objects of the same shape.
  services = ["platformBackend", "ingestQueue", "queue", "playground", "aceBackend"]

  # Every LangSmith and SmithDB pod waits until Postgres accepts connections. A new pod can be refused
  # before k3s's network policy admits its IP, and some callers give up on the first refusal.
  # Postgres is installed by the datastores release, or is the operator's (settings.stores).
  wait_for_postgres = [{
    name  = "wait-for-postgres"
    image = local.pins.images.postgres
    # Bounded and named: with a Postgres of the operator's, a wrong host or a closed firewall held every pod in
    # Init for the install's 30 minutes with nothing saying why. The pod restarts and waits again.
    command = ["sh", "-c", "for i in $(seq 300); do pg_isready -q -h ${local.postgres.host} -p ${local.postgres.port} && exit 0; sleep 1; done; echo \"Postgres at ${local.postgres.host}:${local.postgres.port} did not answer in 300 s\"; exit 1"]
    resources = {
      requests = { cpu = "10m", memory = "16Mi" }
      limits   = { cpu = "100m", memory = "64Mi" }
    }
  }]

  # ingest-queue's workers, a number of the module's, not of the machine's CPUs (variables.tf,
  # ingest_workers_per_cpu): each waits on SmithDB's flush, so their count is ingest's ceiling. Each Go
  # service collects before its limit (sizes.yaml, go_memory_limit_share).
  service_env = {
    for name, p in local.pods : name => concat(
      name == "ingestQueue" ? [{ name = "GO_INGESTION_CONCURRENCY_PER_CPU", value = tostring(local.s.ingest_workers_per_cpu) }] : [],
      contains(local.go_services, name) ? [{ name = "GOMEMLIMIT", value = "${floor(p.lim_mem_mi * local.model.go_memory_limit_share)}MiB" }] : [],
    )
  }

  langsmith_values = merge(
    # One replica each, said here: the chart's defaults rendered three times the pods the plan sized
    # (3 platform-backends, 3 ingest-queues, 2 backends; found rendering 0.18.2, 2026-11-24).
    { for c in local.services : c => { deployment = jsondecode(contains(keys(local.k8s), c) ? jsonencode(merge({ replicas = 1, resources = local.k8s[c], extraEnv = lookup(local.service_env, c, []) }, local.pin)) : jsonencode({ replicas = 0 })) } },
    {
      commonLabels = local.instance_label
      # LANGSMITH_URL, the address a person reaches LangSmith at. hostname is empty for localhost and ip, so the
      # Ingress matches any host, and the chart sets LANGSMITH_URL only from a hostname (not from
      # frontendHostname alone): unset, platform-backend refused to open any run (GET /api/v2/runs/{id}, 400,
      # "cannot render share_url", chart 0.18.10; Dzmitry Dubarau, @ddzmitry). Given here without its scheme, as the chart
      # gives it.
      commonEnv = concat(
        local.public_url == "" ? [{ name = "LANGSMITH_URL", value = replace(local.url, "/^https?:\\/\\//", "") }] : [],
        # Runs before feedback (sizes.yaml, queue_priorities).
        [for k, v in local.sizes.queue_priorities : { name = k, value = tostring(v) }],
      )
      commonInitContainers = local.wait_for_postgres
      # A hash of LangSmith's Secrets on every pod, so a changed Secret rolls them: the pods read the
      # license key and credentials at start. A hash of random secrets, never the secrets.
      commonPodAnnotations = { "langsmith-lite/secrets" = nonsensitive(sha256(jsonencode([for s in local.secret_list : s if s.namespace == local.ns.langsmith]))) }
      config = {
        existingSecretName   = "langsmith-config"
        authType             = "mixed"
        initialOrgAdminEmail = local.s.admin_email
        hostname             = local.public_url
        basicAuth            = { enabled = true }
        # RustFS or an S3 of the operator's, or Azure Blob: the chart reads either's keys from langsmith-config
        # under its own names (secrets.tf). Path style for RustFS and any endpoint given; AWS's own S3 takes
        # virtual hosts. Through JSON, as the services above: the two branches are objects of different shapes.
        blobStorage = merge(
          { external = { enabled = true }, minBlobStorageSizeKb = tostring(local.s.blob_min_kb) },
          jsondecode(local.object_store.type == "azure" ? jsonencode({
            engine                         = "Azure"
            azureStorageAccountName        = local.object_store.account
            azureStorageContainerName      = local.object_store.blobs
            azureStorageServiceUrlOverride = local.object_store.endpoint
            }) : jsonencode({
            engine         = "S3"
            bucketName     = local.object_store.blobs
            apiURL         = local.object_store.endpoint != "" ? local.object_store.endpoint : "https://s3.${local.object_store.region}.amazonaws.com"
            s3UsePathStyle = local.object_store.endpoint != ""
          })),
        )
        # One pair of TTLs drives LangSmith, SmithDB's retention (the chart reads longlived) and the blob
        # bucket's expiry.
        ttl = {
          enabled            = true
          ttl_period_seconds = { longlived = tostring(local.long_ttl * 86400), shortlived = tostring(local.short_ttl * 86400) }
        }
        settings = { redisRunsExpirySeconds = tostring(local.s.redis_runs_expiry_hours * 3600) }
      }
      backend = {
        # The chart's own CI smoke test: a pod nobody reads here.
        e2eTest       = { enabled = false }
        deployment    = merge({ replicas = 1, resources = local.k8s.backend }, local.pin)
        migrations    = local.pin
        backfillCheck = local.pin
        authBootstrap = local.pin
      }
      frontend = {
        # The chart makes it a LoadBalancer: on a box servicelb left it Pending beside Traefik's ports, and on
        # EKS, AKS or GKE each tenant would get a public load balancer serving plain HTTP around the shared
        # Traefik and its certificate. Traefik is the one way in.
        service     = { type = "ClusterIP" }
        maxBodySize = "${local.s.max_payload_mb}M"
        deployment  = merge({ replicas = 1, resources = local.k8s.frontend }, local.pin)
      }
      postgres = { external = { enabled = true, existingSecretName = "langsmith-postgres" } }
      # A Redis Cluster takes the cluster client and the discovery endpoint in the same connection_url; an Azure
      # Enterprise cluster takes the standalone client with cluster-safe commands (the chart's clusterSafeMode).
      redis = { external = {
        enabled            = true
        existingSecretName = "langsmith-redis"
        cluster            = { enabled = local.redis.mode == "cluster" }
        clusterSafeMode    = local.redis.mode == "cluster_safe"
      } }
      # Every product beyond tracing off, and ClickHouse, the store SmithDB replaces.
      clickhouse         = { enabled = false }
      insights           = { enabled = false }
      polly              = { enabled = false }
      operator           = { enabled = false }
      fleetToolServer    = { enabled = false }
      fleetTriggerServer = { enabled = false }
      # The shape's ingress: on a box k3s's Traefik; on a cluster its one controller, a host per tenant.
      ingress = { enabled = var.platform.ingress.enabled, ingressClassName = var.platform.ingress.class, annotations = var.platform.ingress.annotations }
      smithdb = {
        enabled              = true
        topology             = "unified"
        langsmith            = { ingestion = { enabled = true }, query = { enabled = true } }
        commonInitContainers = local.wait_for_postgres
        metastoreMigration   = { job = local.pin }
        migration            = { job = local.pin }
        config = {
          existingSecretName = "smithdb-config"
          metastore = {
            hostSecretKey     = "smithdb_metastore_host"
            databaseSecretKey = "smithdb_metastore_db"
            usernameSecretKey = "smithdb_metastore_user"
            passwordSecretKey = "smithdb_metastore_password"
            port              = tostring(local.postgres.port)
            useSsl            = local.postgres.tls
          }
          objectStore = merge({ type = local.object_store.type, bucket = local.object_store.smithdb }, jsondecode(local.object_store.type == "azure" ? jsonencode({
            azure = { accountName = local.object_store.account, endpoint = local.object_store.endpoint, accessKeySecretKey = "smithdb_azure_access_key" }
            }) : jsonencode({
            s3 = {
              region                   = local.object_store.region
              endpoint                 = local.object_store.endpoint
              allowHttp                = !local.own.object_store
              accessKeyIdSecretKey     = "smithdb_s3_access_key"
              secretAccessKeySecretKey = "smithdb_s3_secret_key"
            }
          })))
        }
        unified = { deployment = merge(local.pin, {
          resources = local.k8s.smithdb
          # SmithDB's merge timing (variables.tf, smithdb_merge; SIZING.md, SmithDB's merges). The check runs
          # every 30 s, not SmithDB's 60, so a partition waits at most half a minute past its timeout.
          extraEnv = [
            { name = "SMITHDB_INGESTION__PROCESSOR__MAX_FLUSH_TIME_MS", value = tostring(local.smithdb_merge.l0_flush_ms) },
            { name = "SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__PARTITION_FLUSH_TIMEOUT", value = "${local.smithdb_merge.l1_timeout_minutes}m" },
            { name = "SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__PARTITION_FLUSH_TIMEOUT_CHECK_INTERVAL", value = "30s" },
            { name = "SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__MAX_L1_FLUSH_JITTER_MS", value = tostring(local.smithdb_merge.l1_jitter_seconds * 1000) },
          ]
          priorityClassName = local.stores_priority_class
          # The query cache is disposable: the scratch class, sized from the hot window (the chart's
          # tier would ask 100 GiB). SmithDB keeps it within SMITHDB__DISK_LIMIT, read from this size.
          volumes = [{ name = "cache", ephemeral = { volumeClaimTemplate = { spec = {
            accessModes      = ["ReadWriteOnce"]
            storageClassName = var.platform.scratch_storage_class
            resources        = { requests = { storage = "${local.volumes.smithdb_cache}Gi" } }
          } } } }]
        }) }
      }
    },
  )
}

# The stores: the bare-metal module's datastores chart, at the stores' priority.
locals {
  datastores_values = {
    runtime           = "statefulset"
    storageClass      = var.platform.storage_class
    namespace         = local.ns.data
    createNamespaces  = false
    existingSecrets   = true
    priorityClassName = local.stores_priority_class
    datastoreLabel    = merge({ "langsmith.lab/datastore" = "true" }, local.instance_label)
    nodeSelector      = try(local.pin.nodeSelector, {})
    tolerations       = try(local.pin.tolerations, [])
    # The exporters read the stores from the observability namespace.
    allowedNamespaces = [local.ns.langsmith, local.ns.observe]
    # A store of the operator's own is not run here (settings.stores); with all three theirs, the release
    # renders nothing but stays, so a store can return to the cluster without a change of releases.
    postgres = { image = local.pins.images.postgres, instances = {
      langsmith = {
        enabled        = !local.own.postgres
        namespace      = local.ns.data
        database       = local.postgres.database
        username       = local.postgres.user
        databases      = [local.postgres.metastore]
        maxConnections = local.postgres_max_connections
        replicas       = 1
        resources      = try(local.k8s.postgres, null)
        volumeSize     = "${local.volumes.postgres}Gi"
      }
      smithdb = { enabled = false }
    } }
    redis = { instances = {
      langsmith = {
        enabled         = !local.own.redis
        namespace       = local.ns.data
        persistence     = "rdb"
        maxmemoryPolicy = "noeviction"
        replicas        = 1
        # The chart sets maxmemory to three quarters of this limit: the plan's redis_maxmemory_mi.
        resources  = try(local.k8s.redis, null)
        volumeSize = "${local.volumes.redis}Gi"
      }
      juicefs = { enabled = false }
    } }
    rustfs = {
      enabled                   = !local.own.object_store
      namespace                 = local.ns.data
      image                     = local.pins.images.rustfs
      buckets                   = [local.object_store.smithdb, local.object_store.blobs]
      ttlBuckets                = [local.object_store.blobs]
      ttlDays                   = { short = local.short_ttl, long = local.long_ttl }
      abortIncompleteUploadDays = 7
      resources                 = try(local.k8s.rustfs, null)
      volumeSize                = "${local.volumes.object_store}Gi"
    }
  }
}

# Prometheus finds LangSmith's metrics from the chart's scrape annotations (a second values layer,
# releases.tf) through its default pod job, which carries the instance's pod label onto the series; its
# default jobs cover cAdvisor and the two exporters.
locals {
  prometheus_values = {
    alertmanager             = { enabled = false }
    "prometheus-pushgateway" = { enabled = false }
    "kube-state-metrics"     = { resources = try(local.k8s["kube-state-metrics"], null) }
    # Off the host's network: the chart's default served node metrics, unauthenticated, on 9100 of every
    # address the box has.
    "prometheus-node-exporter" = { resources = try(local.k8s["node-exporter"], null), hostNetwork = false }
    server = {
      # Without the chart's web.enable-lifecycle: it let any pod that reached Prometheus shut it down.
      extraFlags = []
      retention  = "${local.s.prometheus_retention_days}d"
      # And by size: a volume is not a quota, so metrics could otherwise fill the disk.
      retentionSize    = "${floor(local.volumes.prometheus * 0.8)}GB"
      resources        = try(local.k8s.prometheus, null)
      persistentVolume = { enabled = true, size = "${local.volumes.prometheus}Gi", storageClass = var.platform.scratch_storage_class }
      # A Prometheus label name cannot hold the pod label's slash; this one names the instance on every
      # series a shared Prometheus federates.
      global = { scrape_interval = "15s", evaluation_interval = "15s", external_labels = { langsmith_lite_instance = local.s.name } }
    }
  }
}

locals {
  redis_exporter_values = {
    redisAddress = "redis://${local.redis.host}:${local.redis.port}"
    auth         = { enabled = true, secret = { name = "redis-exporter", key = "password" } }
    resources    = try(local.k8s["redis-exporter"], null)
    service      = { annotations = { "prometheus.io/scrape" = "true", "prometheus.io/port" = "9121" } }
  }

  postgres_exporter_values = {
    config = { datasource = {
      host           = local.postgres.host
      port           = tostring(local.postgres.port)
      user           = local.postgres.user
      database       = local.postgres.database
      sslmode        = "disable"
      passwordSecret = { name = "postgres-exporter", key = "password" }
    } }
    resources = try(local.k8s["postgres-exporter"], null)
    service   = { annotations = { "prometheus.io/scrape" = "true", "prometheus.io/port" = "9187" } }
  }
}

# Grafana: the chart's own dashboard, three community dashboards, and Lite's health dashboard with an
# alert rule on every signal in health.yaml. A rule fires at its critical level and shows in Grafana's
# alert list; where it is sent is the operator's to set.
locals {
  health = yamldecode(file("${path.module}/health.yaml"))
  # A signal marked past_flush is levelled for SmithDB's 500 ms flush: the install's flush past it is added.
  past_flush = { true = local.smithdb_merge.l0_flush_ms / 1000 - 0.5, false = 0 }

  # Each signal twice: for its alert, on this install's namespaces; for the dashboard, on the namespaces
  # its picker selects, so one Grafana can show many installs. The data disk's only with a disk of its own.
  dash_ns = { "{ns}|{data}" = "(${"$"}{namespace:regex})(-data)?", "{data}" = "(${"$"}{namespace:regex})-data", "{ns}" = "${"$"}{namespace:regex}" }
  signals = [for sig in local.health.signals : merge(sig, {
    expr      = replace(replace(replace(sig.expr, "{ns}", local.ns.langsmith), "{data}", local.ns.data), "{mount}", local.data_mount)
    dash_expr = replace(replace(replace(replace(sig.expr, "{ns}|{data}", local.dash_ns["{ns}|{data}"]), "{data}", local.dash_ns["{data}"]), "{ns}", local.dash_ns["{ns}"]), "{mount}", local.data_mount)
    guard     = try(replace(sig.guard, "{ns}", local.ns.langsmith), null)
    warn      = try(sig.warn + local.past_flush[try(sig.past_flush, false)], null)
    crit      = try(sig.crit + local.past_flush[try(sig.past_flush, false)], null)
  }) if(try(sig.when, "") != "data_disk" || local.data_mount != "/") && !try(local.own[sig.when], false)]
  alerting_signals = [for sig in local.signals : sig if sig.crit != null]

  datasource = { name = "prometheus" }
  steps = { for sig in local.signals : sig.id => concat(
    [{ color = "green", value = null }],
    sig.warn == null ? [] : [{ color = "orange", value = sig.warn }],
    sig.crit == null ? [] : [{ color = "red", value = sig.crit }],
  ) }

  query = { for sig in local.signals : sig.id => { kind = "QueryGroup", spec = { transformations = [], queryOptions = {}, queries = [{ kind = "PanelQuery", spec = {
    refId = "A", hidden = false
    query = { kind = "DataQuery", group = "prometheus", version = "v0", datasource = local.datasource, spec = { expr = sig.dash_expr, legendFormat = "__auto" } }
  } }] } } }

  health_elements = merge(
    { intro = { kind = "Panel", spec = {
      id = 1, title = "", description = "", links = [], transparent = true, data = { kind = "QueryGroup", spec = { queries = [], transformations = [], queryOptions = {} } }
      vizConfig = { kind = "VizConfig", group = "text", version = "", spec = { fieldConfig = { defaults = {}, overrides = [] }, options = { mode = "markdown", content = join("", [
        "**${local.s.name}: red flags.** Green is healthy, orange is the early signal, red fires an alert (Alerting, Alert rules). ",
        "The SmithDB signals and their levels are LangSmith's [recommended SmithDB alerts](https://docs.langchain.com/langsmith/self-host-smithdb-alerts), numbered as there; ",
        "the rest are the bounds Lite's plan sized. Each tab graphs its signals over time, one line an install (the picker above); the LangSmith dashboard has every metric in depth.",
      ]) } } }
    } } },
    # A tile only for a signal with a level: an element no tab places is dropped when Grafana converts the
    # dashboard (it logged "data loss detected" for the throttling tile, 2026-11-24, Grafana 13.3.1).
    { for i, sig in local.alerting_signals : "flag-${sig.id}" => { kind = "Panel", spec = {
      id = 100 + i, title = sig.title, description = sig.action, links = [], transparent = false, data = local.query[sig.id]
      vizConfig = { kind = "VizConfig", group = "stat", version = "", spec = {
        options     = { reduceOptions = { calcs = ["lastNotNull"], fields = "", values = false }, colorMode = "background", graphMode = "area", textMode = "value", justifyMode = "center", orientation = "auto" }
        fieldConfig = { defaults = { unit = sig.unit, decimals = 1, noValue = try(sig.zero_when_absent, false) ? "0" : "not read", color = { mode = "thresholds" }, thresholds = { mode = "absolute", steps = local.steps[sig.id] } }, overrides = [] }
      } }
    } } },
    { for i, sig in local.signals : "graph-${sig.id}" => { kind = "Panel", spec = {
      id = 200 + i, title = sig.title, description = sig.action, links = [], transparent = false, data = local.query[sig.id]
      vizConfig = { kind = "VizConfig", group = "timeseries", version = "", spec = {
        options = { legend = { displayMode = "list", placement = "bottom", showLegend = true }, tooltip = { mode = "multi", sort = "desc" } }
        fieldConfig = { defaults = {
          unit   = sig.unit, min = 0, color = { mode = "fixed", fixedColor = "blue" }, thresholds = { mode = "absolute", steps = local.steps[sig.id] }
          custom = { drawStyle = "line", lineWidth = 2, fillOpacity = 10, gradientMode = "opacity", showPoints = "never", thresholdsStyle = { mode = "dashed" } }
        }, overrides = [] }
      } }
    } } },
  )

  tab_items = { for tab in local.health.tabs : tab => [for i, sig in [for s in local.signals : s if s.tab == tab] : { kind = "GridLayoutItem", spec = {
    x = (i % 2) * 12, y = floor(i / 2) * 8, width = 12, height = 8, element = { kind = "ElementReference", name = "graph-${sig.id}" }
  } }] }

  health_dashboard = {
    apiVersion = "dashboard.grafana.app/v2beta1"
    kind       = "Dashboard"
    metadata   = { name = "lite-health" }
    spec = {
      title       = "LangSmith Lite health"
      description = "Red flags first: SmithDB's recommended alerts and the bounds the plan sized, for ${local.s.name}."
      annotations = []
      cursorSync  = "Crosshair"
      editable    = true
      links       = []
      preload     = false
      tags        = ["langsmith-lite"]
      # The installs shown: this one by default; every namespace where SmithDB reports, to pick from.
      variables = [{ kind = "QueryVariable", spec = {
        name    = "namespace", label = "Install (namespace)", hide = "dontHide", skipUrlSync = false, refresh = "onTimeRangeChanged", regex = "", options = []
        multi   = true, includeAll = true, allValue = ".*", allowCustomValue = true, sort = "alphabeticalAsc", definition = "label_values(sys_jemalloc_resident_bytes, namespace)"
        current = { text = [local.ns.langsmith], value = [local.ns.langsmith] }
        query   = { kind = "DataQuery", group = "prometheus", version = "v0", datasource = local.datasource, spec = { query = "label_values(sys_jemalloc_resident_bytes, namespace)", refId = "namespace" } }
      } }]
      timeSettings = { timezone = "utc", from = "now-6h", to = "now", autoRefresh = "1m", autoRefreshIntervals = ["30s", "1m", "5m", "15m", "1h"], hideTimepicker = false, fiscalYearStartMonth = 0 }
      elements     = local.health_elements
      layout = { kind = "TabsLayout", spec = { tabs = concat(
        [{ kind = "TabsLayoutTab", spec = { title = "Red flags", layout = { kind = "GridLayout", spec = { items = concat(
          [{ kind = "GridLayoutItem", spec = { x = 0, y = 0, width = 24, height = 3, element = { kind = "ElementReference", name = "intro" } } }],
          [for i, sig in local.alerting_signals : { kind = "GridLayoutItem", spec = {
            x = (i % 4) * 6, y = 3 + floor(i / 4) * 5, width = 6, height = 5, element = { kind = "ElementReference", name = "flag-${sig.id}" }
          } }],
        ) } } } }],
        [for tab in local.health.tabs : { kind = "TabsLayoutTab", spec = { title = tab, layout = { kind = "GridLayout", spec = { items = local.tab_items[tab] } } } }],
      ) } }
    }
  }

  # A guard (a minimum count) applies to the alert only: the dashboard shows the share at any traffic.
  alert_rules = { apiVersion = 1, groups = [{
    orgId    = 1
    name     = "health"
    folder   = "LangSmith Lite"
    interval = "1m"
    rules = [for sig in local.alerting_signals : {
      uid          = "lite-${sig.id}"
      title        = sig.title
      condition    = "C"
      for          = sig.for
      noDataState  = try(sig.no_data, false) ? "Alerting" : "OK"
      execErrState = "Error"
      labels       = { severity = sig.severity, langsmith_lite_instance = local.s.name }
      annotations  = { summary = sig.title, description = sig.action, runbook_url = "https://docs.langchain.com/langsmith/self-host-smithdb-alerts" }
      data = [
        { refId = "A", relativeTimeRange = { from = 600, to = 0 }, datasourceUid = "prometheus", model = {
          refId = "A", instant = true, expr = sig.guard == null ? sig.expr : "(${sig.expr}) and on () (${sig.guard})"
        } },
        { refId = "C", datasourceUid = "__expr__", model = { refId = "C", type = "threshold", expression = "A", conditions = [{ evaluator = { type = "gt", params = [sig.crit] } }] } },
      ]
    }]
  }] }

  grafana_values = {
    admin       = { existingSecret = "grafana-admin", userKey = "admin-user", passwordKey = "admin-password" }
    resources   = try(local.k8s.grafana, null)
    persistence = { enabled = false }
    "grafana.ini" = {
      analytics = { reporting_enabled = false, check_for_updates = false }
      server    = { root_url = "http://localhost:3000" }
    }
    datasources = { "datasources.yaml" = { apiVersion = 1, datasources = [{
      name      = "Prometheus"
      type      = "prometheus"
      uid       = "prometheus"
      url       = "http://prometheus-server.${local.ns.observe}.svc.cluster.local"
      access    = "proxy"
      isDefault = true
    }] } }
    dashboardProviders = { "dashboardproviders.yaml" = { apiVersion = 1, providers = [{
      name            = "lite"
      orgId           = 1
      folder          = "LangSmith Lite"
      type            = "file"
      disableDeletion = true
      editable        = true
      options         = { path = "/var/lib/grafana/dashboards/lite" }
    }] } }
    dashboards = { lite = merge(
      { langsmith = { url = local.dashboard_url }, health = { json = jsonencode(local.health_dashboard) } },
      { for name, d in local.pins.dashboards : name => { gnetId = d.id, revision = d.revision, datasource = "Prometheus" } },
    ) }
    alerting = { "rules.yaml" = local.alert_rules }
  }
}

# Mission Control, read-only but for its diagnostics: the features that write are off, with their RBAC
# verbs, and its login is made by Lite (bundle.tf), so it never writes its own auth Secret.
locals {
  mission_control_values = {
    commonLabels = local.instance_label
    images = {
      # Public images: the chart's default regcred pull secret is not needed.
      imagePullSecrets = []
      backendImage     = { tag = local.mission_control_tag }
      frontendImage    = { tag = local.mission_control_tag }
    }
    config = {
      strictReadOnly     = true
      auth               = { enabled = true, existingSecret = "mission-control-auth", jwtSecretKey = "jwt-secret" }
      discoverNamespaces = "${local.ns.langsmith},${local.ns.data}"
      # One switch for every write and disclosure endpoint and every write verb in its RBAC: with auth on,
      # the chart granted a Role create on Secrets, enough to mint a token.
      # It also turns off the database tools, discover and chat (which calls out).
      features = { chat = false }
    }
    backend  = { resources = try(local.k8s["mission-control-backend"], null) }
    frontend = { resources = try(local.k8s["mission-control-frontend"], null) }
  }
}
