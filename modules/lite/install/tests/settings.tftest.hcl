# One Lite, apart from any shape: its settings are checked once here, for a box and a cluster's tenants
# alike, and what a shape gives it (platform) reaches every pod it runs.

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

run "a_long_ttl_under_the_charts_minimum_is_refused" {
  command = plan
  variables {
    settings = { long_ttl_days = 7 }
  }
  expect_failures = [var.settings]
}

# LANGSMITH_URL is set on every access, even where hostname is left empty for the Ingress: without it the
# platform-backend refuses to open a run (Dzmitry Dubarau, @ddzmitry).
run "localhost_access_still_names_the_frontend" {
  command = plan
  variables {
    settings = { access = "localhost" }
  }
  assert {
    condition = (
      output.releases.each.langsmith.values.config.hostname == "" &&
      [for e in output.releases.each.langsmith.values.commonEnv : e.value if e.name == "LANGSMITH_URL"] == ["localhost:8080"]
    )
    error_message = "access = localhost: hostname stays empty for the Ingress, and LANGSMITH_URL is localhost:8080 through commonEnv."
  }
}

# With a domain the chart sets LANGSMITH_URL from hostname itself; a second one in commonEnv would duplicate it.
run "dns_access_leaves_langsmith_url_to_the_chart" {
  command = plan
  variables {
    settings = { access = "dns", domain = "acme.langsmith.example.com" }
  }
  assert {
    condition     = output.releases.each.langsmith.values.config.hostname == "https://acme.langsmith.example.com" && length([for e in output.releases.each.langsmith.values.commonEnv : e if e.name == "LANGSMITH_URL"]) == 0
    error_message = "access = dns: hostname is the domain and commonEnv adds no LANGSMITH_URL."
  }
}

# Traefik is the one way in: the chart's LoadBalancer frontend would give every tenant a public HTTP endpoint.
run "the_frontend_is_reached_only_through_traefik" {
  command = plan
  assert {
    condition     = output.releases.each.langsmith.values.frontend.service.type == "ClusterIP"
    error_message = "the frontend Service should be ClusterIP, never the chart's LoadBalancer."
  }
}

run "a_merge_timeout_past_an_hour_is_refused" {
  command = plan
  variables {
    settings = { smithdb_merge = { l1_timeout_minutes = 90 } }
  }
  expect_failures = [var.settings]
}

run "an_unknown_size_is_refused" {
  command = plan
  variables {
    settings = { size = "xxl" }
  }
  expect_failures = [var.settings]
}

run "a_name_ending_in_a_hyphen_is_refused" {
  command = plan
  variables {
    settings = { name = "acme-" }
  }
  expect_failures = [var.settings]
}

run "a_namespace_ending_in_a_hyphen_is_refused" {
  command = plan
  variables {
    settings = { namespace = "acme-" }
  }
  expect_failures = [var.settings]
}

# A tenant on shared nodes: the cluster's storage classes and ingress, no observability or Mission Control
# of its own, no k3s pods in its requests, nothing pinned.
run "a_tenant_on_shared_nodes" {
  command = plan
  variables {
    settings = { name = "acme", size = "xs", access = "dns", domain = "acme.langsmith.example.com" }
  }
  assert {
    condition = (
      output.releases.each.datastores.namespace == "acme-data" &&
      output.releases.each.datastores.values.storageClass == "managed-csi-retain" &&
      output.releases.each.langsmith.values.ingress.enabled &&
      output.releases.each.langsmith.values.config.hostname == "https://acme.langsmith.example.com" &&
      output.releases.order == ["datastores", "langsmith"] &&
      !contains(keys(output.plan.pods), "k3s-coredns") &&
      !can(output.releases.each.langsmith.values.backend.deployment.nodeSelector)
    )
    error_message = "a tenant on shared nodes: its own namespaces, the cluster's storage class and ingress, no observability, no k3s pods, nothing pinned."
  }
  assert {
    condition     = contains(output.setting_keys, "short_ttl_days") && contains(output.setting_keys, "namespace") && !contains(output.setting_keys, "short_ttl_day")
    error_message = "settings keys should include omitted optional settings but not misspelled keys."
  }
  assert {
    condition     = output.releases.each.datastores.values.rustfs.abortIncompleteUploadDays == 7
    error_message = "Lite should opt in to aborting incomplete multipart uploads after seven days."
  }
  assert {
    condition     = contains([for o in output.objects : o.metadata.name if o.kind == "NetworkPolicy"], "langsmith-lite-ingress") && contains(flatten([for o in output.objects : [for r in try(o.spec.ingress, []) : [for f in r.from : f.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]]] if o.kind == "NetworkPolicy" && o.metadata.namespace == "acme"]), "lite-ingress")
    error_message = "the tenant's namespace should admit the cluster's ingress controller's namespace and refuse the rest."
  }
}

# A tenant with an ingress of its own: <namespace>-ingress is made for it, and LangSmith's namespace admits that
# one, no shared controller's.
run "a_tenant_with_its_own_ingress_admits_it_alone" {
  command = plan
  variables {
    settings = { name = "acme", access = "dns", domain = "acme.langsmith.example.com" }
    platform = {
      storage_class         = "retain"
      scratch_storage_class = "scratch"
      ingress               = { enabled = true, class = "", annotations = { "kubernetes.io/ingress.class" = "lite-acme" }, namespaces = [], own = true }
      deny_metadata         = true
      fit                   = false
      observability_default = false
    }
  }
  assert {
    condition = (
      contains([for o in output.objects : o.metadata.name if o.kind == "Namespace"], "acme-ingress") &&
      contains(flatten([for o in output.objects : [for r in try(o.spec.ingress, []) : [for f in r.from : f.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]]] if o.kind == "NetworkPolicy" && o.metadata.namespace == "acme"]), "acme-ingress") &&
      !contains([for o in output.objects : o.metadata.namespace if o.kind == "NetworkPolicy" && contains(o.spec.policyTypes, "Ingress")], "acme-ingress")
    )
    error_message = "a tenant's own ingress namespace should be made, admitted by its LangSmith namespace, and left open to the internet it serves."
  }
  assert {
    condition = (
      !contains(flatten([for o in output.objects : [for r in try(o.spec.ingress, []) : [for f in r.from : f.namespaceSelector.matchLabels["kubernetes.io/metadata.name"]]] if o.kind == "NetworkPolicy" && o.metadata.namespace == "acme"]), "acme-tunnel") &&
      alltrue(flatten([for o in output.objects : [for r in try(o.spec.ingress, []) : [for f in r.from : f.namespaceSelector.matchLabels["langsmith-lite/instance"] == "acme"]] if o.kind == "NetworkPolicy" && o.metadata.namespace == "acme"]))
    )
    error_message = "LangSmith's namespace should admit only namespaces this tenant has, each by its name and the tenant's instance label: by name alone another tenant could take acme-tunnel."
  }
  assert {
    condition = alltrue([for ns in ["acme", "acme-data", "acme-ingress"] : contains([
      for o in output.objects : o.metadata.namespace if o.kind == "NetworkPolicy" && o.metadata.name == "langsmith-lite-no-metadata" &&
      contains(o.spec.egress[1].to[0].ipBlock.except, "169.254.169.254/32")
    ], ns)])
    error_message = "on a cluster every namespace of the tenant should refuse the node's metadata address and allow the rest."
  }
}

# A tenant on its own nodes: every Deployment and Job of LangSmith and SmithDB, and every store, carries
# the node pool's selector and toleration, so nothing lands on another tenant's node, from the first
# install (local-path binds a volume to the node its pod first lands on).
run "a_tenant_on_its_own_nodes_has_every_pod_pinned" {
  command = plan
  variables {
    settings = { name = "acme", size = "xs", access = "dns", domain = "acme.langsmith.example.com" }
    platform = {
      storage_class         = "managed-csi-retain"
      scratch_storage_class = "managed-csi"
      ingress               = { enabled = true, class = "traefik", annotations = {}, namespaces = ["lite-ingress"] }
      fit                   = true
      observability_default = false
      placement = {
        node_selector = { "langsmith-lite/tenant" = "acme" }
        tolerations   = [{ key = "langsmith-lite/tenant", operator = "Equal", value = "acme", effect = "NoSchedule" }]
      }
    }
  }
  assert {
    condition = alltrue([for v in [
      output.releases.each.langsmith.values.backend.deployment,
      output.releases.each.langsmith.values.backend.migrations,
      output.releases.each.langsmith.values.backend.backfillCheck,
      output.releases.each.langsmith.values.backend.authBootstrap,
      output.releases.each.langsmith.values.frontend.deployment,
      output.releases.each.langsmith.values.platformBackend.deployment,
      output.releases.each.langsmith.values.ingestQueue.deployment,
      output.releases.each.langsmith.values.queue.deployment,
      output.releases.each.langsmith.values.smithdb.unified.deployment,
      output.releases.each.langsmith.values.smithdb.metastoreMigration.job,
      output.releases.each.langsmith.values.smithdb.migration.job,
      output.releases.each.datastores.values,
    ] : v.nodeSelector["langsmith-lite/tenant"] == "acme" && v.tolerations[0].value == "acme"])
    error_message = "every LangSmith and SmithDB Deployment and Job, and the stores, should carry the tenant's node selector and toleration."
  }
  assert {
    condition     = length(output.plan.fit_problems) == 0
    error_message = "size xs should fit its own node."
  }
}

# ingest-queue takes runs before feedback on every Lite (sizes.yaml, queue_priorities): at LangSmith's equal
# weights a backlog of retried feedback held box s's runs behind it.
run "runs_are_taken_before_feedback" {
  command = plan
  assert {
    condition = (
      contains([for e in output.releases.each.langsmith.values.commonEnv : "${e.name}=${e.value}"], "GO_INGESTION_QUEUE_PRIORITY=6") &&
      contains([for e in output.releases.each.langsmith.values.commonEnv : "${e.name}=${e.value}"], "GO_FEEDBACK_QUEUE_PRIORITY=1")
    )
    error_message = "every Lite should weigh ingestion 6 to feedback's 1."
  }
}
