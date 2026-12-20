#------------------------------------------------------------------------------
# Sandboxes and Engine, named as modules/aws names them (enable_sandboxes,
# enable_engine), on any cluster.
#
# Sandboxes run Firecracker microVMs in a privileged sandbox-host pod on each
# node in sandbox_hosts: amd64 with /dev/kvm, /dev/net/tun and /dev/fuse, cgroup
# v2, and local disk for the JuiceFS cache (docs enable-self-hosted-sandboxes,
# "Node requirements for bare-metal and on-premises clusters"). Their shared
# filesystem is JuiceFS: metadata in a Redis of its own (AOF, noeviction:
# durable, unlike the queue Redis) and data in a bucket on the same RustFS.
# The module labels and taints the sandbox nodes itself (sandbox_host_taint = false: labels only), so the
# same inputs work on any cluster, whether or not the module installed its add-ons. The runtime is part of
# the langsmith release (sandbox_runtime_source = in-cluster) or its own langsmith-sandbox release in
# a namespace of this cluster (external), as modules/aws and modules/azure run theirs in a second cluster.
#
# Engine runs its analysis in those sandboxes, on the deployment it shares with
# Insights, and needs a TLS hostname the sandboxes can reach (the chart rejects
# localhost and in-cluster addresses) and the Engine entitlement in the licence
# (docs engine-self-hosted).
#------------------------------------------------------------------------------

variable "enable_sandboxes" {
  type        = bool
  default     = false
  description = "Sandboxes on the nodes in sandbox_hosts. Needs the Sandboxes entitlement and app version 0.17.35 or later for S3-compatible storage with static keys."
}

variable "sandbox_hosts" {
  type        = list(string)
  default     = []
  description = "cluster_nodes that run sandboxes: amd64 with KVM, TUN and FUSE. Each is labelled and tainted sandbox.langsmith.com/host=true and runs one sandbox-host pod."
}

variable "sandbox_runtime_source" {
  type        = string
  default     = "in-cluster"
  description = "Where the sandbox runtime runs, named as modules/aws and modules/azure name it. in-cluster: sandbox-host is part of the langsmith release, in its namespace. external: the separate langsmith-sandbox chart, a release of its own in sandbox_namespace of this same cluster, with its own Secrets and Pod Security level; needs langsmith_helm_chart_version, an exact version."

  validation {
    condition     = contains(["in-cluster", "external"], var.sandbox_runtime_source)
    error_message = "sandbox_runtime_source must be in-cluster or external."
  }
}

variable "sandbox_namespace" {
  type        = string
  default     = "langsmith-sandbox"
  description = "The namespace of the langsmith-sandbox release when sandbox_runtime_source is external. It must differ from LangSmith's."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,62}$", var.sandbox_namespace))
    error_message = "sandbox_namespace must be a valid Kubernetes namespace name."
  }
}

variable "sandbox_runtime_secret_name" {
  type        = string
  default     = "langsmith-sandbox-runtime"
  description = "The Secret deploy.sh makes in sandbox_namespace for the external runtime: sandbox_service_auth_secret and sandbox_callback_signing_jwk, copied from langsmith-config. Never a copy of it: the runtime must not hold the API key salt."
}

variable "sandbox_host_taint" {
  type        = bool
  default     = true
  description = "Taint each sandbox host sandbox.langsmith.com/host=true:NoSchedule so only the runtime lands there. false labels the node and leaves it untainted, so a node that also runs LangSmith's stateful pods can host sandboxes: a taint would strand those pods on their next restart. The sandbox-host pod then shares the node and the budget counts it with the workers. Changing it later makes the next apply set or clear the taint."
}

variable "sandbox_host_memory_gi" {
  type        = number
  default     = null
  description = "Memory request and limit of each sandbox-host pod in GiB, so Kubernetes accounts for the microVMs that run inside it (docs: the host pod's request does not otherwise reserve their memory). null: the chart's 2Gi request, no limit. The budget counts this number."

  validation {
    condition     = var.sandbox_host_memory_gi == null || try(var.sandbox_host_memory_gi >= 1, false)
    error_message = "sandbox_host_memory_gi must be at least 1 (GiB), or null for the chart's default."
  }
}

variable "sandbox_source_cidrs" {
  type        = list(string)
  default     = []
  description = "Where sandbox-host's traffic to the JuiceFS Redis and RustFS comes from. It runs on the host network, so the datastores' namespace policies do not match it: the nodes' addresses, and on flannel (k3s) the pod CIDR too, since a host-network pod reaches a remote pod from the node's flannel address."
}

variable "sandbox_juicefs_cache_gi" {
  type        = number
  default     = 50
  description = "JuiceFS cache per sandbox node, on node-local disk (the chart's default, --cache-size=51200)."
}

variable "enable_engine" {
  type        = bool
  default     = false
  description = "LangSmith Engine on the shared Insights deployment. Needs enable_sandboxes, the Engine entitlement, and https with langsmith_domain."
}

variable "engine_sandbox_tenant_id" {
  type        = string
  default     = ""
  description = "Workspace for Engine's sandboxes. Required when the install has more than one shared organization; a workspace reserved for Engine is recommended."
}

variable "engine_intelligence_base_url" {
  type        = string
  default     = "https://beacon.langchain.com/intelligence"
  description = "Where Engine reports usage and, for LangSmith Intelligence, runs its models. The default, https://beacon.langchain.com/intelligence, is for your own providers or gateway and receives usage metadata only (no trace content); https://beacon.aws.langchain.com/intelligence for LangSmith Intelligence, which receives trace content; \"\" when air-gapped (docs self-host-egress)."
}

# Engine through an LLM gateway of your own (docs engine-self-hosted-model-providers, "Use a model
# gateway"; chart 0.17.31 or later). Set the URL of each API the gateway serves; make setup-env asks its key.
variable "engine_gateway_anthropic_base_url" {
  type        = string
  default     = ""
  description = "The base URL an Anthropic SDK would use for your gateway; Engine calls <url>/v1/messages. HTTPS, with no redirect. Empty: Engine does not use the gateway's Anthropic API."
}

variable "engine_gateway_openai_base_url" {
  type        = string
  default     = ""
  description = "The base URL an OpenAI SDK would use for your gateway, usually ending in /v1; Engine calls <url>/responses. HTTPS, with no redirect. Empty: Engine does not use the gateway's OpenAI API."
}

variable "engine_gateway_auth_header" {
  type        = string
  default     = ""
  description = "The header your gateway reads its key from, such as x-api-key. Empty: Engine sends Authorization: Bearer <key>."
}

resource "terraform_data" "sandboxes" {
  input = { sandboxes = var.enable_sandboxes, hosts = var.sandbox_hosts, engine = var.enable_engine, runtime = var.sandbox_runtime_source }

  lifecycle {
    precondition {
      condition     = length(module.values.problems.sandboxes) == 0
      error_message = "Sandboxes: ${join("; ", module.values.problems.sandboxes)}."
    }
  }
}

# The separate runtime's namespace, privileged for sandbox-host as the langsmith namespace is with the
# runtime in-cluster. deploy.sh installs the langsmith-sandbox release here and makes its runtime Secret.
resource "kubernetes_namespace_v1" "sandbox" {
  count = module.values.sandbox_runtime != null ? 1 : 0
  metadata {
    name   = var.sandbox_namespace
    labels = { "pod-security.kubernetes.io/enforce" = "privileged" }
  }

  depends_on = [terraform_data.sandboxes, kubernetes_node_taint.sandbox_host]
}

# The JuiceFS configuration the chart's format Job and sandbox-host read
# (docs: "Use S3-compatible object storage"; static keys, app 0.17.35+). In the runtime's namespace when it
# is separate: a Secret is read from the pod's own.
resource "kubernetes_secret_v1" "sandbox_juicefs" {
  count = var.enable_sandboxes ? 1 : 0
  metadata {
    name      = module.values.secret_names.juicefs
    namespace = module.values.sandbox_runtime != null ? kubernetes_namespace_v1.sandbox[0].metadata[0].name : kubernetes_namespace_v1.langsmith.metadata[0].name
  }
  data = {
    name         = module.values.juicefs_bucket
    metaurl      = "redis://:${local.redis.juicefs.password}@${local.redis.juicefs.host}:${local.redis.juicefs.port}/0"
    storage      = "s3"
    bucket       = "${module.values.rustfs.endpoint}/${module.values.juicefs_bucket}"
    "access-key" = local.rustfs_keys.access_key
    "secret-key" = local.rustfs_keys.secret_key
  }
  type = "Opaque"
}

resource "kubernetes_labels" "sandbox_host" {
  for_each    = var.enable_sandboxes ? toset(var.sandbox_hosts) : toset([])
  api_version = "v1"
  kind        = "Node"
  metadata {
    name = each.key
  }
  labels = { "sandbox.langsmith.com/host" = "true" }
  # Its own field manager. Under the provider's default, Terraform, the label and the taint below were one
  # owner of the Node under server-side apply, and each apply dropped the other's field: every plan
  # re-added the label and every apply changed both (reed-lab, 2026-10-29).
  field_manager = "langsmith-sandbox-label"
}

data "kubernetes_nodes" "sandbox_host" {
  count = var.enable_sandboxes && var.sandbox_host_taint ? 1 : 0
}

locals {
  # Every taint on a sandbox host but ours, as key:effect. The force below writes the Node's whole taint
  # list, and its destroy clears it, so any other taint would be dropped without an error (Robin's review
  # of #488).
  sandbox_host_other_taints = {
    for n in try(data.kubernetes_nodes.sandbox_host[0].nodes, []) : n.metadata[0].name => [
      for t in n.spec[0].taints : "${t.key}:${t.effect}" if t.key != "sandbox.langsmith.com/host"
    ] if contains(var.sandbox_hosts, n.metadata[0].name)
  }
}

resource "kubernetes_node_taint" "sandbox_host" {
  for_each = var.enable_sandboxes && var.sandbox_host_taint ? toset(var.sandbox_hosts) : toset([])
  # A Node's taints are one atomic list, owned by whoever wrote it last: the kubelet registering the
  # node (field manager k3s on k3s). Without force the apply stops on that conflict (reed-lab, 2026-10-29).
  force         = true
  field_manager = "langsmith-sandbox-taint"
  metadata {
    name = each.key
  }
  taint {
    key    = "sandbox.langsmith.com/host"
    value  = "true"
    effect = "NoSchedule"
  }

  lifecycle {
    precondition {
      condition     = length(lookup(local.sandbox_host_other_taints, each.key, [])) == 0
      error_message = "Sandbox host ${each.key} carries other taints (${join(", ", lookup(local.sandbox_host_other_taints, each.key, []))}). The sandbox taint replaces the node's whole taint list, and removing it clears the list, so a sandbox host carries no other taint: remove them, or choose another node. A node.kubernetes.io taint means the node is cordoned or not ready: uncordon it or wait, then plan again."
    }
  }
}
