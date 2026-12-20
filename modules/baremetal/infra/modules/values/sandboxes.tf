#------------------------------------------------------------------------------
# Sandboxes and Engine (the root's sandboxes.tf has the inputs, the node labels
# and taints, and the JuiceFS Secret).
#------------------------------------------------------------------------------

locals {
  juicefs_bucket = "sandbox-juicefs"

  external_sandbox_runtime = var.enable_sandboxes && var.sandbox_runtime_source == "external"
  # An exact langsmith chart on 0.18 or later, as modules/aws and modules/azure require: the langsmith-sandbox
  # chart is picked by that chart's appVersion, so a range like ~0.18.0 names no runtime.
  external_runtime_chart_version_pattern = "^(0\\.(1[89]|[2-9][0-9])|[1-9][0-9]*\\.[0-9]+)\\.[0-9]+(-[0-9A-Za-z.-]+)?$"
  # The keys of the runtime's Secret, copied by deploy.sh from langsmith-config (output config_secret names
  # both). The runtime holds these two and never the API key salt.
  sandbox_runtime_secret_keys = ["sandbox_service_auth_secret", "sandbox_callback_signing_jwk"]
  # The JuiceFS Redis runs in charts/datastores with the other stores, sized in datastore-sizes.yaml.

  sandbox_problems = compact([
    var.enable_sandboxes && length(var.sandbox_hosts) == 0 ? "enable_sandboxes needs sandbox_hosts" : "",
    length([for h in var.sandbox_hosts : h if !contains(keys(var.cluster_nodes), h)]) > 0 ? "sandbox_hosts must all be in cluster_nodes" : "",
    length([for h in var.sandbox_hosts : h if contains(keys(local.smithdb_dedicated_nodes), h)]) > 0 ? "a sandbox host cannot also be a dedicated SmithDB node: each taint owns the node's whole taint list, so the two would overwrite each other on every apply" : "",
    var.enable_sandboxes && length(var.sandbox_source_cidrs) == 0 ? "enable_sandboxes needs sandbox_source_cidrs: sandbox-host runs on the host network" : "",
    local.external_sandbox_runtime && var.sandbox_namespace == local.namespace ? "sandbox_namespace must differ from LangSmith's namespace (${local.namespace}): the runtime is its own release, and its Secrets and privileged Pod Security level are its own" : "",
    local.external_sandbox_runtime && !can(regex(local.external_runtime_chart_version_pattern, var.langsmith_helm_chart_version)) ? "sandbox_runtime_source = external needs langsmith_helm_chart_version to be an exact langsmith chart version on 0.18 or later, such as 0.18.5: the langsmith-sandbox chart is paired with that chart by appVersion, so the default ~0.18.0 range names no runtime" : "",
    var.enable_sandboxes && !var.sandbox_host_taint && length([for h in var.sandbox_hosts : h if contains(keys(var.cluster_nodes), h) && var.cluster_nodes[h].role != "worker"]) > 0 ? "a sandbox host with sandbox_host_taint = false must have role worker: the budget counts its sandbox-host with the workers" : "",
    var.enable_engine && !var.enable_sandboxes ? "enable_engine needs enable_sandboxes: every Engine run executes in a sandbox" : "",
    var.enable_engine && var.langsmith_url_scheme != "https" ? "enable_engine needs langsmith_url_scheme = https with langsmith_domain: the sandboxes call LangSmith at a TLS hostname" : "",
    length(local.engine_gateway_apis) > 0 && !var.enable_engine ? "engine_gateway_*_base_url needs enable_engine" : "",
    length([for u in [var.engine_gateway_anthropic_base_url, var.engine_gateway_openai_base_url] : u if u != "" && !startswith(u, "https://")]) > 0 ? "engine_gateway_*_base_url must start with https://: Engine follows no redirect" : "",
  ])

  engine_gateway_apis = compact([
    var.engine_gateway_anthropic_base_url != "" ? "anthropic" : "",
    var.engine_gateway_openai_base_url != "" ? "openai" : "",
  ])
  engine_gateway = var.enable_engine && length(local.engine_gateway_apis) > 0
  # Both Engine workloads get the URLs and the key, mounted from the Secret deploy.sh makes. Engine reads
  # the file at the start of each run, so a rotated key needs no restart. Through JSON: Terraform will
  # not unify this object with {} in a conditional.
  engine_gateway_deployment = jsondecode(local.engine_gateway ? jsonencode({
    extraEnv = concat(
      var.engine_gateway_anthropic_base_url != "" ? [{ name = "ENGINE_GATEWAY_ANTHROPIC_BASE_URL", value = var.engine_gateway_anthropic_base_url }] : [],
      var.engine_gateway_openai_base_url != "" ? [{ name = "ENGINE_GATEWAY_OPENAI_BASE_URL", value = var.engine_gateway_openai_base_url }] : [],
      [{ name = "ENGINE_GATEWAY_API_KEY_FILE", value = "/etc/engine-gateway/api-key" }],
      var.engine_gateway_auth_header != "" ? [{ name = "ENGINE_GATEWAY_AUTH_HEADER", value = var.engine_gateway_auth_header }] : [],
    )
    volumes      = [{ name = "engine-gateway", secret = { secretName = "engine-model-gateway" } }]
    volumeMounts = [{ name = "engine-gateway", mountPath = "/etc/engine-gateway", readOnly = true }]
  }) : "{}")
  # On every component: LangSmith shows Model gateway in Engine's settings only when this is set.
  engine_gateway_env = local.engine_gateway ? [{ name = "ENGINE_GATEWAY_APIS", value = jsonencode(local.engine_gateway_apis) }] : []

  # Pods the budget adds: one sandbox-host per sandbox node at the chart's requests, with its JuiceFS cache on that node's disk.
  sandbox_nodes = var.enable_sandboxes ? var.sandbox_hosts : []
  # A tainted host takes nothing but sandbox-host, so it is a pool of its own. An untainted one also runs
  # LangSmith's pods, so it stays in the workers.
  sandbox_pool = var.sandbox_host_taint ? "sandbox" : "workers"
  # The pod's memory request and limit: the microVMs run inside it, and a request that does not cover them
  # lets the scheduler pack the node past what the VMs use (docs, sandbox sizing). Null keeps the chart's 2Gi.
  # Whole MiB, since the budget and the chart read quantities.
  sandbox_host_memory = var.sandbox_host_memory_gi == null ? "2Gi" : "${floor(var.sandbox_host_memory_gi * 1024)}Mi"
  sandbox_pods = var.enable_sandboxes ? [{
    name     = "sandboxes/sandbox-host"
    pool     = local.sandbox_pool
    replicas = length(var.sandbox_hosts)
    cpu      = "2" # chart 0.17.26 sandboxes.sandboxHost.deployment.resources.requests
    memory   = local.sandbox_host_memory
    disk     = "${var.sandbox_juicefs_cache_gi}Gi"
  }] : []

  # The same host settings on both runtimes: the chart's own under sandboxes.sandboxHost, or the runtime
  # chart's at its root. The resources are set only when asked for, so the default install is unchanged.
  sandbox_host_deployment = merge(
    {
      replicas     = length(var.sandbox_hosts)
      nodeSelector = { "kubernetes.io/arch" = "amd64", "sandbox.langsmith.com/host" = "true" }
    },
    { for k, v in { resources = { requests = { memory = local.sandbox_host_memory }, limits = { memory = local.sandbox_host_memory } } } : k => v if var.sandbox_host_memory_gi != null },
  )
  sandbox_juicefs = {
    existingSecretName = local.secret_names.juicefs
    hostMount          = { mountOptions = ["--cache-size=${var.sandbox_juicefs_cache_gi * 1024}", "--cache-large-write"] }
  }

  sandbox_values_in_cluster = var.enable_sandboxes && !local.external_sandbox_runtime ? {
    sandboxes = {
      enabled     = true
      juicefs     = merge({ name = local.juicefs_bucket }, local.sandbox_juicefs)
      sandboxHost = { deployment = local.sandbox_host_deployment }
    }
  } : {}
  # The control plane runs no sandbox-host: it trusts the runtime's, signed with the key both Secrets hold.
  sandbox_values_external = local.external_sandbox_runtime ? {
    sandboxes = {
      enabled     = true
      external    = { enabled = true }
      serviceAuth = { secretKey = "sandbox_service_auth_secret" }
    }
  } : {}
  sandbox_values = merge(local.sandbox_values_in_cluster, local.sandbox_values_external)

  # The langsmith-sandbox chart's values (init-values.sh writes them), or null. Its Secrets are in
  # sandbox_namespace: the runtime's, and the JuiceFS config the root copies there.
  sandbox_runtime_values = local.external_sandbox_runtime ? {
    config = {
      endpoint                    = "${local.langsmith_url}/api"
      existingSecretName          = var.sandbox_runtime_secret_name
      callbackSigningJwkSecretKey = "sandbox_callback_signing_jwk"
    }
    serviceAuth = { secretKey = "sandbox_service_auth_secret" }
    juicefs     = local.sandbox_juicefs
    sandboxHost = { enabled = true, deployment = local.sandbox_host_deployment }
  } : null

  engine_values = var.enable_engine ? {
    engine = merge(
      { enabled = true, intelligenceBaseUrl = var.engine_intelligence_base_url },
      var.engine_sandbox_tenant_id != "" ? { sandboxTenantId = var.engine_sandbox_tenant_id } : {},
    )
  } : {}
}
