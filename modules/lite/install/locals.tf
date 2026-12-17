#------------------------------------------------------------------------------
# Versions, namespaces, addresses and the URL LangSmith answers on.
#------------------------------------------------------------------------------

locals {
  s = var.settings
  # SmithDB's merge timing as it runs: the flush as set, else the platform disk's, else 1 s (sizes.yaml, data_disk).
  smithdb_merge = merge(local.s.smithdb_merge, { l0_flush_ms = coalesce(local.s.smithdb_merge.l0_flush_ms, var.platform.flush_ms, 1000) })
  pins          = yamldecode(file("${path.module}/pins.yaml"))

  # The exact version each chart line resolved to (lib/versions.sh, at every make plan). The offline tests
  # use the line, which would let the box resolve later than the plan.
  chart_version = {
    for name, c in local.pins.charts : name => try(var.resolved.charts[name], c.version)
  }
  # The official dashboard at the release tag of the chart that runs; the line's base in the tests.
  langsmith_release = trimprefix(local.chart_version.langsmith, "~")
  dashboard_url     = replace(local.pins.observability.dashboard, "{release}", local.langsmith_release)
  # The chart's own scrape annotations at the installed release, applied as a second values layer: the
  # chart's maintainers keep its metrics ports, not Lite. Empty in the offline tests.
  scrape_values       = try(var.resolved.scrape_values, "")
  mission_control_tag = try(var.resolved.app_versions["mission-control"], trimprefix(local.chart_version["mission-control"], "~"))

  # The datastores chart is the bare-metal module's, packaged at every make plan under a name that carries a
  # digest of its files, so any change to it is a new chart URL and helm-controller upgrades it.
  datastores_tgz = try("datastores-${var.resolved.charts.datastores}.tgz", "datastores.tgz")

  # One Lite's namespaces, from its name unless given, so tenants on one cluster never share one.
  # cloudflared, the one pod on a box that takes requests from the internet, runs apart from the stores.
  namespace = coalesce(local.s.namespace, local.s.name)
  ns = {
    langsmith = local.namespace
    data      = "${local.namespace}-data"
    observe   = "${local.namespace}-observe"
    tunnel    = "${local.namespace}-tunnel"
    ingress   = "${local.namespace}-ingress"
  }

  # On every object Lite makes, so a cluster can find, watch and account each tenant by its name.
  instance_label = { "langsmith-lite/instance" = local.s.name }
  # Cluster-scoped, so named for the Lite: one tenant's removal must not remove another's.
  stores_priority_class = "langsmith-lite-stores-${local.s.name}"

  # Where a box's data disk is mounted, for the disk alert; / on a cluster, which has none of its own.
  data_mount = var.platform.data_mount

  # Which stores are the operator's own (settings.stores); the rest run in the cluster.
  own = { for k in ["postgres", "redis", "object_store"] : k => try(local.s.stores[k], null) != null }

  # Each store at the address the datastores chart gives it (its README, "Two runtimes, one interface"), or the
  # operator's. SmithDB's metastore is a second database on the same Postgres.
  postgres = local.own.postgres ? {
    host      = local.s.stores.postgres.host
    port      = local.s.stores.postgres.port
    user      = local.s.stores.postgres.user
    database  = local.s.stores.postgres.database
    metastore = local.s.stores.postgres.metastore_database
    tls       = local.s.stores.postgres.tls
    } : {
    host      = "postgres-langsmith.${local.ns.data}.svc.cluster.local"
    port      = 5432
    user      = "langsmith"
    database  = "langsmith"
    metastore = "smithdb_metastore"
    tls       = false
  }
  redis = local.own.redis ? local.s.stores.redis : { host = "redis-langsmith.${local.ns.data}.svc.cluster.local", port = 6379, database = 0, tls = false, mode = "standalone" }
  # type s3 for RustFS, the in-cluster store, which serves plain HTTP inside the cluster.
  object_store = local.own.object_store ? {
    type     = local.s.stores.object_store.type
    endpoint = local.s.stores.object_store.endpoint
    region   = local.s.stores.object_store.region
    account  = local.s.stores.object_store.account
    smithdb  = local.s.stores.object_store.smithdb_bucket
    blobs    = local.s.stores.object_store.blobs_bucket
    } : {
    type     = "s3"
    endpoint = "http://rustfs.${local.ns.data}.svc.cluster.local:9000"
    region   = "us-east-1"
    account  = ""
    smithdb  = "smithdb"
    blobs    = "langsmith-blobs"
  }

  # The URL LangSmith redirects to and the ingress host. localhost and ip have no name: the chart then
  # renders a rule for every host, and an Ingress host cannot be an address anyway.
  named_access = contains(["dns", "tunnel"], local.s.access)
  public_url   = local.named_access ? "https://${local.s.domain}" : ""
  url = {
    localhost = "http://localhost:8080"
    ip        = "https://${var.platform.address}"
    dns       = "https://${local.s.domain}"
    tunnel    = "https://${local.s.domain}"
  }[local.s.access]
}
