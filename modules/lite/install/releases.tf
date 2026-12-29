#------------------------------------------------------------------------------
# What each release is: its chart, namespace, values and install order. The box bundle (bundle.tf) and
# a cluster's tenants both read it, so a box and a tenant run the same releases.
#------------------------------------------------------------------------------

locals {
  chart_source = {
    for name, c in local.pins.charts : name => { repo = c.repo, chart = c.chart, version = local.chart_version[name] }
  }

  # In install order: the stores before LangSmith, whose migrations need them.
  release_order = concat(
    ["datastores", "langsmith"],
    local.features.observability ? ["prometheus", "grafana"] : [],
    local.exporters.redis ? ["redis-exporter"] : [],
    local.exporters.postgres ? ["postgres-exporter"] : [],
    local.features.mission_control ? ["mission-control"] : [],
  )

  release_defs = {
    datastores = {
      namespace = local.ns.data
      # The bare-metal module's chart, packaged by make plan: on a box k3s serves it from its static
      # charts folder; a cluster's tenant installs the chart's folder itself (cluster/tenant).
      source = { chart = "https://%%{KUBERNETES_API}%/static/charts/${local.datastores_tgz}" }
      values = local.datastores_values
      layer  = ""
    }
    # The chart's own Prometheus scrape annotations ride as a second values layer (pins.yaml).
    langsmith           = { namespace = local.ns.langsmith, source = local.chart_source.langsmith, values = local.langsmith_values, layer = local.scrape_values }
    prometheus          = { namespace = local.ns.observe, source = local.chart_source.prometheus, values = local.prometheus_values, layer = "" }
    grafana             = { namespace = local.ns.observe, source = local.chart_source.grafana, values = local.grafana_values, layer = "" }
    "redis-exporter"    = { namespace = local.ns.observe, source = local.chart_source["redis-exporter"], values = local.redis_exporter_values, layer = "" }
    "postgres-exporter" = { namespace = local.ns.observe, source = local.chart_source["postgres-exporter"], values = local.postgres_exporter_values, layer = "" }
    "mission-control"   = { namespace = local.ns.langsmith, source = local.chart_source["mission-control"], values = local.mission_control_values, layer = "" }
  }
  releases = { for name in local.release_order : name => local.release_defs[name] }

  namespaces = concat(
    [
      { name = local.ns.langsmith, labels = local.instance_label },
      # The stores need baseline: Postgres and Redis run as their images' own users.
      { name = local.ns.data, labels = merge(local.instance_label, { "pod-security.kubernetes.io/enforce" = "baseline" }) },
    ],
    local.features.observability ? [{ name = local.ns.observe, labels = local.instance_label }] : [],
    local.features.tunnel ? [{ name = local.ns.tunnel, labels = merge(local.instance_label, { "pod-security.kubernetes.io/enforce" = "restricted" }) }] : [],
    # Its own ingress controller, which takes requests from the internet, in a namespace of its own: the
    # stores' namespace never admits it, and LangSmith's admits it alone.
    var.platform.ingress.own ? [{ name = local.ns.ingress, labels = merge(local.instance_label, { "pod-security.kubernetes.io/enforce" = "baseline" }) }] : [],
  )

  # Every namespace refuses traffic in but from where it is needed: LangSmith from itself, its
  # observability, the tunnel and the ingress controller; observability from itself; the tunnel from
  # nowhere (cloudflared only dials out). The stores' namespace has the datastores chart's own policies.
  # Without these, any pod on a shared cluster can reach Prometheus, Grafana, Mission Control and
  # LangSmith's services. Egress stays open for the registries and license server.
  # Only the namespaces this Lite has, each matched by its name and this Lite's instance label: by name alone,
  # LangSmith admitted <namespace>-observe and -tunnel even where this Lite had neither, a name another
  # tenant could take (Robin, @robin-agent, terraform#591). The cluster's own ingress namespace is not this Lite's, so it is
  # matched by name.
  own_namespaces = [for n in local.namespaces : n.name]
  allowed_in = {
    (local.ns.langsmith) = [for n in [local.ns.langsmith, local.ns.observe, local.ns.tunnel, local.ns.ingress] : n if contains(local.own_namespaces, n)]
    (local.ns.observe)   = [local.ns.observe]
    (local.ns.tunnel)    = []
  }
  network_policies = [for ns, from in local.allowed_in : {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "langsmith-lite-ingress", namespace = ns, labels = local.instance_label }
    spec = {
      podSelector = {}
      policyTypes = ["Ingress"]
      # No rule at all, not a rule with no sources: an empty "from" admits everyone.
      ingress = length(from) + (ns == local.ns.langsmith ? length(var.platform.ingress.namespaces) : 0) == 0 ? [] : [{ from = concat(
        [for n in from : { namespaceSelector = { matchLabels = merge(local.instance_label, { "kubernetes.io/metadata.name" = n }) } }],
        ns == local.ns.langsmith ? [for n in var.platform.ingress.namespaces : { namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = n } } }] : [],
      ) }]
    } } if contains(local.own_namespaces, ns)
  ]

  # Every pod's egress but the node's metadata address: its own cluster's pods, and anywhere outside but
  # 169.254.169.254 and Azure's host address, 168.63.129.16, so a tenant's pods cannot ask the node for its identity.
  metadata_policies = !var.platform.deny_metadata ? [] : [for ns in [for n in local.namespaces : n.name] : {
    apiVersion = "networking.k8s.io/v1"
    kind       = "NetworkPolicy"
    metadata   = { name = "langsmith-lite-no-metadata", namespace = ns, labels = local.instance_label }
    spec = {
      podSelector = {}
      policyTypes = ["Egress"]
      egress = [
        { to = [{ namespaceSelector = {} }] },
        { to = [{ ipBlock = { cidr = "0.0.0.0/0", except = ["169.254.169.254/32", "168.63.129.16/32"] } }] },
      ]
    }
  }]

  cluster_objects = concat(
    [for n in local.namespaces : { apiVersion = "v1", kind = "Namespace", metadata = { name = n.name, labels = n.labels } }],
    [{
      # Above the app's pods, so under memory pressure the kubelet evicts an app pod before a store.
      apiVersion    = "scheduling.k8s.io/v1"
      kind          = "PriorityClass"
      metadata      = { name = local.stores_priority_class }
      value         = 100000
      globalDefault = false
      description   = "LangSmith Lite's stores: Postgres, Redis, RustFS and SmithDB."
    }],
    local.network_policies,
    local.metadata_policies,
  )
}
