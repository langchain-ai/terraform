# Plans Sandboxes and Engine against mocked providers: no cluster, no credentials.
# Run: bash scripts/plan-tests.sh modules/baremetal
#
# Off by default. On, the module adds the
# JuiceFS Redis and bucket, the JuiceFS Secret, the sandbox nodes' label and
# taint, the chart values and the budget's pods, and refuses the combinations
# the chart or the product would reject later. sandbox_runtime_source = external
# moves the runtime into a release and namespace of its own; sandbox_host_taint
# and sandbox_host_memory_gi fit it to nodes that are shared.

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  kube_context        = "test"
  metallb_addresses   = ["10.20.0.51-10.20.0.59"]
  envoy_gateway_lb_ip = "10.20.0.50"
  sizing_profile      = "lab"
  cluster_nodes = {
    control-plane = { cpu = 6, memory_gi = 23.2, disk_gi = 208, role = "control-plane" }
    worker-1      = { cpu = 16, memory_gi = 64, disk_gi = 500 }
    worker-2      = { cpu = 16, memory_gi = 64, disk_gi = 500 }
    worker-3      = { cpu = 16, memory_gi = 64, disk_gi = 500 }
  }
}

run "off_by_default" {
  command = plan

  assert {
    condition     = module.values.datastore_values.redis.instances.juicefs.enabled == false && length(kubernetes_secret_v1.sandbox_juicefs) == 0 && length(kubernetes_node_taint.sandbox_host) == 0
    error_message = "With Sandboxes off nothing of theirs is created."
  }

  assert {
    condition     = !can(output.langsmith_helm_values.sandboxes) && !can(output.langsmith_helm_values.engine)
    error_message = "With Sandboxes and Engine off the chart gets none of their values."
  }
}

run "a_sandbox_host_with_another_taint_is_refused" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  override_data {
    target = data.kubernetes_nodes.sandbox_host[0]
    values = {
      nodes = [
        { metadata = [{ name = "worker-2" }], spec = [{ taints = [{ key = "sandbox.langsmith.com/host", value = "true", effect = "NoSchedule" }, { key = "CriticalAddonsOnly", value = "true", effect = "NoExecute" }] }] },
        { metadata = [{ name = "worker-1" }], spec = [{ taints = [{ key = "dedicated", value = "gpu", effect = "NoSchedule" }] }] },
      ]
    }
  }

  expect_failures = [kubernetes_node_taint.sandbox_host]
}

run "only_our_taint_on_a_sandbox_host_passes" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  override_data {
    target = data.kubernetes_nodes.sandbox_host[0]
    values = {
      nodes = [
        { metadata = [{ name = "worker-2" }], spec = [{ taints = [{ key = "sandbox.langsmith.com/host", value = "true", effect = "NoSchedule" }] }] },
        { metadata = [{ name = "worker-1" }], spec = [{ taints = [{ key = "dedicated", value = "gpu", effect = "NoSchedule" }] }] },
      ]
    }
  }

  assert {
    condition     = length(kubernetes_node_taint.sandbox_host) == 1
    error_message = "A sandbox host whose only taint is ours plans, whatever other nodes carry."
  }
}

run "sandboxes_on" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2", "worker-3"]
    sandbox_source_cidrs = ["192.0.2.0/24", "10.42.0.0/16"]
  }

  assert {
    condition     = module.values.datastore_values.redis.instances.juicefs.enabled && length(kubernetes_secret_v1.sandbox_juicefs) == 1
    error_message = "Sandboxes get their own JuiceFS Redis and Secret."
  }

  assert {
    condition     = toset(keys(kubernetes_node_taint.sandbox_host)) == toset(["worker-2", "worker-3"]) && toset(keys(kubernetes_labels.sandbox_host)) == toset(["worker-2", "worker-3"]) && alltrue([for t in values(kubernetes_node_taint.sandbox_host) : t.force])
    error_message = "Each sandbox host is labelled and tainted, and no other node."
  }

  assert {
    condition     = alltrue([for k, l in kubernetes_labels.sandbox_host : l.field_manager != kubernetes_node_taint.sandbox_host[k].field_manager])
    error_message = "The label and the taint have their own field managers: one owner drops the other's field on every apply."
  }

  assert {
    condition     = output.langsmith_helm_values.sandboxes.enabled && output.langsmith_helm_values.sandboxes.sandboxHost.deployment.replicas == 2 && output.langsmith_helm_values.sandboxes.sandboxHost.deployment.nodeSelector["sandbox.langsmith.com/host"] == "true"
    error_message = "One sandbox-host per sandbox node, pinned by the label the chart requires."
  }

  assert {
    condition     = output.langsmith_helm_values.sandboxes.juicefs.existingSecretName == "langsmith-sandbox-juicefs"
    error_message = "The chart reads JuiceFS from the module's Secret, not from values."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "sandboxes/sandbox-host" && p.replicas == 2 && p.disk_gi == 50]) == 1 && length([for p in output.pods : p if p.name == "datastore/redis-juicefs"]) == 1
    error_message = "The budget counts each sandbox-host with its JuiceFS cache, and the JuiceFS Redis."
  }

  # Tainted for sandbox-host alone, a sandbox node gives the app pods nothing.
  assert {
    condition     = output.budget.pools.sandbox.nodes == 2 && output.budget.pools.workers.nodes == 1 && length([for p in output.pods : p if p.name == "sandboxes/sandbox-host" && p.pool == "sandbox"]) == 1
    error_message = "Sandbox nodes are their own pool: sandbox-host counts there, and the workers lose their capacity."
  }

  assert {
    condition     = kubernetes_namespace_v1.langsmith.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "privileged"
    error_message = "The langsmith namespace admits the privileged sandbox-host."
  }

  assert {
    condition     = output.features.sandboxes && !output.features.engine
    error_message = "deploy.sh reads the features output to add the callback signing key."
  }
}

run "sandboxes_need_hosts" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  expect_failures = [terraform_data.sandboxes]
}

run "sandbox_hosts_must_be_cluster_nodes" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-9"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  expect_failures = [terraform_data.sandboxes]
}

run "sandboxes_need_source_cidrs" {
  command = plan

  variables {
    enable_sandboxes = true
    sandbox_hosts    = ["worker-2"]
  }

  expect_failures = [terraform_data.sandboxes]
}

run "engine_needs_sandboxes" {
  command = plan

  variables {
    enable_engine        = true
    langsmith_url_scheme = "https"
    langsmith_domain     = "langsmith.example.com"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "engine_needs_https" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
    enable_engine        = true
  }

  expect_failures = [terraform_data.sandboxes]
}

run "engine_gateway_needs_https" {
  command = plan

  variables {
    enable_sandboxes               = true
    sandbox_hosts                  = ["worker-2"]
    sandbox_source_cidrs           = ["192.0.2.0/24"]
    enable_engine                  = true
    langsmith_url_scheme           = "https"
    langsmith_domain               = "langsmith.example.com"
    engine_gateway_openai_base_url = "http://gateway.example.com/openai/v1"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "engine_through_a_gateway" {
  command = plan

  variables {
    enable_sandboxes               = true
    sandbox_hosts                  = ["worker-2"]
    sandbox_source_cidrs           = ["192.0.2.0/24"]
    enable_engine                  = true
    langsmith_url_scheme           = "https"
    langsmith_domain               = "langsmith.example.com"
    enable_usage_telemetry         = true
    engine_gateway_openai_base_url = "https://gateway.example.com/openai/v1"
  }

  assert {
    condition     = output.features.engine_gateway && contains(output.langsmith_helm_values.commonEnv, { name = "ENGINE_GATEWAY_APIS", value = "[\"openai\"]" })
    error_message = "LangSmith is told which APIs the gateway serves, on every component."
  }

  assert {
    condition     = length(output.langsmith_helm_values.commonEnv) == 2
    error_message = "The gateway's env and the telemetry flag share one commonEnv list; Helm would keep only one of two."
  }

  assert {
    condition = alltrue([for w in ["apiServer", "queue"] : (
      contains([for e in output.langsmith_helm_values.engineInsightsAgent[w].deployment.extraEnv : e.name], "ENGINE_GATEWAY_OPENAI_BASE_URL")
      && output.langsmith_helm_values.engineInsightsAgent[w].deployment.volumes[0].secret.secretName == "engine-model-gateway"
      && can(output.langsmith_helm_values.engineInsightsAgent[w].deployment.resources)
    )])
    error_message = "Both Engine workloads get the gateway URL and its key, keeping their resources."
  }
}

run "engine_on" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
    enable_engine        = true
    langsmith_url_scheme = "https"
    langsmith_domain     = "langsmith.example.com"
  }

  assert {
    condition     = output.langsmith_helm_values.engine.enabled && output.langsmith_helm_values.engine.intelligenceBaseUrl == "https://beacon.langchain.com/intelligence"
    error_message = "Engine is on, with the default intelligence endpoint."
  }

  assert {
    condition     = output.features.engine && contains(keys(output.features.standalone), "insights")
    error_message = "Engine brings the Insights deployment it runs on."
  }

  assert {
    condition     = !output.features.engine_gateway && !can(output.langsmith_helm_values.commonEnv) && !can(output.langsmith_helm_values.engineInsightsAgent.apiServer.deployment.extraEnv)
    error_message = "Without a gateway URL, Engine gets no gateway settings."
  }

  assert {
    condition     = contains(output.budget.features, "insights")
    error_message = "The budget counts and sizes the Insights pods Engine brings."
  }
}

# The SmithDB nodes' taint takes the sandbox hosts' approach (Dzmitry Dubarau's review of #488): its own
# field manager and force, since the kubelet owns the taint list, and no other taint on the node.
run "a_smithdb_node_with_another_taint_is_refused" {
  command = plan

  variables {
    sizing_profile = "dev"
    cluster_nodes = {
      worker-1        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-2        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-3        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      smithdb-cache-1 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-cache-2 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-comp-1  = { cpu = 8, memory_gi = 32, disk_gi = 200, role = "smithdb-compute" }
    }
  }

  override_data {
    target = data.kubernetes_nodes.smithdb_node[0]
    values = {
      nodes = [
        { metadata = [{ name = "smithdb-cache-1" }], spec = [{ taints = [{ key = "dedicated", value = "gpu", effect = "NoSchedule" }] }] },
      ]
    }
  }

  expect_failures = [kubernetes_node_taint.smithdb_node]
}

run "a_smithdb_node_taint_has_its_own_manager_and_forces" {
  command = plan

  variables {
    sizing_profile = "dev"
    cluster_nodes = {
      worker-1        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-2        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-3        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      smithdb-cache-1 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-cache-2 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-comp-1  = { cpu = 8, memory_gi = 32, disk_gi = 200, role = "smithdb-compute" }
    }
  }

  override_data {
    target = data.kubernetes_nodes.smithdb_node[0]
    values = {
      nodes = [
        { metadata = [{ name = "smithdb-cache-1" }], spec = [{ taints = [{ key = "smithdb-local/instance-store", value = "true", effect = "NoSchedule" }] }] },
      ]
    }
  }

  assert {
    condition     = kubernetes_node_taint.smithdb_node["smithdb-cache-1"].force && kubernetes_node_taint.smithdb_node["smithdb-cache-1"].field_manager == "langsmith-smithdb-taint" && kubernetes_labels.smithdb_node["smithdb-cache-1"].field_manager == "langsmith-smithdb-label"
    error_message = "The SmithDB label and taint each need their own field manager, and the taint needs force, or no plan converges."
  }
}

run "a_sandbox_host_cannot_be_a_smithdb_node" {
  command = plan

  variables {
    sizing_profile = "dev"
    cluster_nodes = {
      worker-1        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-2        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      worker-3        = { cpu = 16, memory_gi = 64, disk_gi = 500 }
      smithdb-cache-1 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-cache-2 = { cpu = 16, memory_gi = 64, disk_gi = 1000, role = "smithdb-cache" }
      smithdb-comp-1  = { cpu = 8, memory_gi = 32, disk_gi = 200, role = "smithdb-compute" }
    }
    enable_sandboxes     = true
    sandbox_hosts        = ["smithdb-cache-1"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  expect_failures = [terraform_data.sandboxes]
}

run "the_runtime_is_in_cluster_by_default" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
  }

  assert {
    condition     = length(kubernetes_namespace_v1.sandbox) == 0 && output.sandbox_runtime == null && output.sandbox_runtime_helm_values == null && kubernetes_secret_v1.sandbox_juicefs[0].metadata[0].namespace == "langsmith"
    error_message = "By default the runtime is part of the langsmith release: no namespace of its own, no runtime values, the JuiceFS Secret in langsmith."
  }

  assert {
    condition     = !can(output.langsmith_helm_values.sandboxes.external) && !can(output.langsmith_helm_values.sandboxes.sandboxHost.deployment.resources)
    error_message = "The default sandbox values name no external runtime and set no host memory: the chart's 2Gi request stands."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "sandboxes/sandbox-host" && p.mem_gi == 2 && p.pool == "sandbox"]) == 1 && length([for k in output.config_secret.from_secrets_file : k if k.key == "sandbox_service_auth_secret"]) == 0
    error_message = "The default budget counts the chart's 2Gi in the sandbox pool, and langsmith-config gets no runtime key."
  }
}

run "an_external_runtime_has_its_own_namespace_and_secrets" {
  command = plan

  variables {
    enable_sandboxes             = true
    sandbox_hosts                = ["worker-2", "worker-3"]
    sandbox_source_cidrs         = ["192.0.2.0/24", "10.42.0.0/16"]
    sandbox_runtime_source       = "external"
    langsmith_helm_chart_version = "0.18.5"
    langsmith_domain             = "langsmith.example.com"
    langsmith_url_scheme         = "https"
  }

  assert {
    condition     = kubernetes_namespace_v1.sandbox[0].metadata[0].name == "langsmith-sandbox" && kubernetes_namespace_v1.sandbox[0].metadata[0].labels["pod-security.kubernetes.io/enforce"] == "privileged"
    error_message = "The runtime's namespace defaults to langsmith-sandbox and admits the privileged sandbox-host."
  }

  assert {
    condition     = !can(kubernetes_namespace_v1.langsmith.metadata[0].labels["pod-security.kubernetes.io/enforce"])
    error_message = "With the runtime elsewhere, the langsmith namespace needs no privileged level."
  }

  assert {
    condition     = kubernetes_secret_v1.sandbox_juicefs[0].metadata[0].namespace == "langsmith-sandbox" && output.sandbox_runtime.juicefs_secret == "langsmith-sandbox-juicefs"
    error_message = "The JuiceFS config Secret is written where the runtime reads it."
  }

  assert {
    condition     = output.langsmith_helm_values.sandboxes.external.enabled && output.langsmith_helm_values.sandboxes.serviceAuth.secretKey == "sandbox_service_auth_secret" && !can(output.langsmith_helm_values.sandboxes.sandboxHost) && !can(output.langsmith_helm_values.sandboxes.juicefs)
    error_message = "The langsmith release runs no sandbox-host and trusts the runtime through its own service-auth key."
  }

  assert {
    condition     = output.sandbox_runtime.namespace == "langsmith-sandbox" && output.sandbox_runtime.secret.name == "langsmith-sandbox-runtime" && output.sandbox_runtime.secret.keys == ["sandbox_service_auth_secret", "sandbox_callback_signing_jwk"]
    error_message = "deploy.sh reads the runtime's namespace, Secret and keys from the sandbox_runtime output."
  }

  assert {
    condition     = alltrue([for k in output.sandbox_runtime.secret.keys : contains([for c in output.config_secret.from_secrets_file : c.key], k)]) && length([for c in output.config_secret.from_secrets_file : c if c.key == "api_key_salt"]) == 1 && !contains(output.sandbox_runtime.secret.keys, "api_key_salt")
    error_message = "Each key of the runtime's Secret is one config_secret names, and the salt is not among them."
  }

  assert {
    condition     = output.sandbox_runtime_helm_values.config.endpoint == "https://langsmith.example.com/api" && output.sandbox_runtime_helm_values.config.existingSecretName == "langsmith-sandbox-runtime" && output.sandbox_runtime_helm_values.juicefs.existingSecretName == "langsmith-sandbox-juicefs" && output.sandbox_runtime_helm_values.sandboxHost.enabled && output.sandbox_runtime_helm_values.sandboxHost.deployment.replicas == 2
    error_message = "The runtime chart reads LangSmith's /api, its own Secret and the JuiceFS Secret, and runs one host per sandbox node."
  }

  assert {
    condition     = output.sandbox_runtime_helm_values.sandboxHost.deployment.nodeSelector["sandbox.langsmith.com/host"] == "true" && toset(keys(kubernetes_labels.sandbox_host)) == toset(["worker-2", "worker-3"])
    error_message = "The runtime's hosts are pinned by the label the module puts on the sandbox nodes."
  }
}

run "an_external_runtime_namespace_must_differ_from_langsmiths" {
  command = plan

  variables {
    enable_sandboxes             = true
    sandbox_hosts                = ["worker-2"]
    sandbox_source_cidrs         = ["192.0.2.0/24"]
    sandbox_runtime_source       = "external"
    sandbox_namespace            = "langsmith"
    langsmith_helm_chart_version = "0.18.5"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "an_external_runtime_needs_an_exact_chart_version" {
  command = plan

  variables {
    enable_sandboxes       = true
    sandbox_hosts          = ["worker-2"]
    sandbox_source_cidrs   = ["192.0.2.0/24"]
    sandbox_runtime_source = "external"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "an_external_runtime_refuses_a_chart_range" {
  command = plan

  variables {
    enable_sandboxes             = true
    sandbox_hosts                = ["worker-2"]
    sandbox_source_cidrs         = ["192.0.2.0/24"]
    sandbox_runtime_source       = "external"
    langsmith_helm_chart_version = "~0.18.0"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "an_external_runtime_refuses_a_chart_before_0_18" {
  command = plan

  variables {
    enable_sandboxes             = true
    sandbox_hosts                = ["worker-2"]
    sandbox_source_cidrs         = ["192.0.2.0/24"]
    sandbox_runtime_source       = "external"
    langsmith_helm_chart_version = "0.17.35"
  }

  expect_failures = [terraform_data.sandboxes]
}

run "the_runtime_source_is_in_cluster_or_external" {
  command = plan

  variables {
    enable_sandboxes       = true
    sandbox_hosts          = ["worker-2"]
    sandbox_source_cidrs   = ["192.0.2.0/24"]
    sandbox_runtime_source = "embedded"
  }

  expect_failures = [var.sandbox_runtime_source]
}

run "the_sandbox_namespace_is_a_namespace_name" {
  command = plan

  variables {
    sandbox_namespace = "Langsmith Sandbox"
  }

  expect_failures = [var.sandbox_namespace]
}

run "an_untainted_sandbox_host_is_labelled_and_not_tainted" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["worker-2", "worker-3"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
    sandbox_host_taint   = false
  }

  assert {
    condition     = toset(keys(kubernetes_labels.sandbox_host)) == toset(["worker-2", "worker-3"]) && length(kubernetes_node_taint.sandbox_host) == 0
    error_message = "With sandbox_host_taint = false the sandbox nodes are labelled and no node is tainted."
  }

  assert {
    condition     = length(data.kubernetes_nodes.sandbox_host) == 0
    error_message = "With no taint to write, the module reads no node's taints."
  }

  assert {
    condition     = output.langsmith_helm_values.sandboxes.sandboxHost.deployment.nodeSelector["sandbox.langsmith.com/host"] == "true" && output.langsmith_helm_values.sandboxes.sandboxHost.deployment.replicas == 2
    error_message = "The runtime is still pinned by the label."
  }

  # Untainted, the node also runs LangSmith's pods: the budget counts sandbox-host and them on the same nodes.
  assert {
    condition     = !contains(keys(output.budget.pools), "sandbox") && output.budget.pools.workers.nodes == 3 && length([for p in output.pods : p if p.name == "sandboxes/sandbox-host" && p.pool == "workers"]) == 1
    error_message = "An untainted sandbox node stays in the workers, and sandbox-host counts there."
  }
}

run "an_untainted_sandbox_host_must_be_a_worker" {
  command = plan

  variables {
    enable_sandboxes     = true
    sandbox_hosts        = ["control-plane"]
    sandbox_source_cidrs = ["192.0.2.0/24"]
    sandbox_host_taint   = false
  }

  expect_failures = [terraform_data.sandboxes]
}

run "the_sandbox_host_memory_is_the_pods_request_and_limit_and_the_budgets" {
  command = plan

  variables {
    enable_sandboxes       = true
    sandbox_hosts          = ["worker-2", "worker-3"]
    sandbox_source_cidrs   = ["192.0.2.0/24"]
    sandbox_host_memory_gi = 6
  }

  assert {
    condition     = output.langsmith_helm_values.sandboxes.sandboxHost.deployment.resources.requests.memory == "6144Mi" && output.langsmith_helm_values.sandboxes.sandboxHost.deployment.resources.limits.memory == "6144Mi"
    error_message = "The host pod's memory request and limit are sandbox_host_memory_gi."
  }

  assert {
    condition     = length([for p in output.pods : p if p.name == "sandboxes/sandbox-host" && p.mem_gi == 6 && p.replicas == 2]) == 1 && output.budget.pools.sandbox.requested.memory_gi == 12
    error_message = "The budget counts each sandbox-host at the memory the pod is given."
  }
}

run "the_sandbox_host_memory_reaches_an_external_runtime" {
  command = plan

  variables {
    enable_sandboxes             = true
    sandbox_hosts                = ["worker-2"]
    sandbox_source_cidrs         = ["192.0.2.0/24"]
    sandbox_runtime_source       = "external"
    langsmith_helm_chart_version = "0.18.5"
    sandbox_host_memory_gi       = 2.5
  }

  assert {
    condition     = output.sandbox_runtime_helm_values.sandboxHost.deployment.resources.requests.memory == "2560Mi" && output.sandbox_runtime_helm_values.sandboxHost.deployment.resources.limits.memory == "2560Mi"
    error_message = "The runtime chart's host pod gets the same request and limit, in whole MiB."
  }
}

run "a_sandbox_host_pod_larger_than_its_node_is_refused" {
  command = plan

  variables {
    enable_sandboxes       = true
    sandbox_hosts          = ["worker-2"]
    sandbox_source_cidrs   = ["192.0.2.0/24"]
    sandbox_host_memory_gi = 100
  }

  expect_failures = [terraform_data.budget]
}

run "the_sandbox_host_memory_is_at_least_a_gib" {
  command = plan

  variables {
    enable_sandboxes       = true
    sandbox_hosts          = ["worker-2"]
    sandbox_source_cidrs   = ["192.0.2.0/24"]
    sandbox_host_memory_gi = 0.5
  }

  expect_failures = [var.sandbox_host_memory_gi]
}
