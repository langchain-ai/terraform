# A cluster: tenants installed as Lites with Helm, each in its own namespaces behind its own network policy,
# on nodes of its own or shared, each behind an ingress of its own. No cluster and no cloud: every provider is mocked.

mock_provider "kubernetes" {
  mock_data "kubernetes_resources" {
    defaults = { objects = [] }
  }
}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  cloud                 = "existing"
  kubeconfig            = "/dev/null"
  kube_context          = "test"
  storage_class         = "local-path-retain"
  scratch_storage_class = "local-path"
  acme_email            = "ops@example.com"
  langsmith_license_key = "test"
  resolved = {
    charts       = { langsmith = "0.18.6", "mission-control" = "1.2.10", prometheus = "30.0.0", grafana = "14.5.0", "redis-exporter" = "6.38.0", "postgres-exporter" = "8.3.0", datastores = "0.6.0-test", traefik = "43.0.0" }
    app_versions = { "mission-control" = "1.2.10" }
  }
  tenants = {
    acme   = { size = "xs", nodes = "dedicated", node = "worker-1", domain = "acme.langsmith.example.com", short_ttl_days = 7 }
    globex = { size = "s", domain = "globex.langsmith.example.com" }
  }
}

# A cluster of your own: the dedicated tenant's node is labelled and tainted for it, its pods are pinned
# there, the shared tenant's are not, and each gets its own namespaces and storage on the cluster's class.
run "a_cluster_of_your_own_with_a_dedicated_and_a_shared_tenant" {
  command = plan
  assert {
    condition     = kubernetes_labels.tenant_node["acme"].labels["langsmith-lite/tenant"] == "acme" && kubernetes_node_taint.tenant_node["acme"].metadata[0].name == "worker-1" && length(kubernetes_labels.tenant_node) == 1
    error_message = "the dedicated tenant's node should be labelled and tainted for it, and no other."
  }
  assert {
    condition = (
      output.values.acme.langsmith.values.backend.deployment.nodeSelector["langsmith-lite/tenant"] == "acme" &&
      output.values.acme.datastores.values.tolerations[0].value == "acme" &&
      !can(output.values.globex.langsmith.values.backend.deployment.nodeSelector)
    )
    error_message = "the dedicated tenant's pods should be pinned to its node; the shared tenant's should not."
  }
  assert {
    condition = (
      output.tenants.acme.namespaces.langsmith == "acme" && output.tenants.globex.namespaces.data == "globex-data" &&
      output.values.globex.datastores.values.storageClass == "local-path-retain" &&
      output.tenants.acme.url == "https://acme.langsmith.example.com" &&
      output.cluster_request == null
    )
    error_message = "each tenant should have its own namespaces, the cluster's storage class, its own domain, and nothing asked of a provider."
  }
  assert {
    condition = (
      output.ingress.acme.namespace == "acme-ingress" && output.ingress.globex.namespace == "globex-ingress" &&
      output.values.acme.langsmith.values.ingress.ingressClassName == "" &&
      output.values.acme.langsmith.values.ingress.annotations["kubernetes.io/ingress.class"] == "lite-acme" &&
      output.values.globex.langsmith.values.ingress.annotations["kubernetes.io/ingress.class"] == "lite-globex"
    )
    error_message = "each tenant should have an ingress of its own in <namespace>-ingress, its Ingress taken by its own class annotation, never another tenant's."
  }
  assert {
    condition     = output.tenants.acme.retention.short_days == 7 && output.tenants.globex.retention.long_days == 30
    error_message = "The plan summary must include each tenant's effective retention."
  }
}

run "a_mistyped_tenant_setting_is_rejected" {
  command = plan
  variables {
    tenants = {
      acme = { domain = "acme.langsmith.example.com", short_ttl_day = 90 }
    }
  }
  expect_failures = [terraform_data.tenants]
}

# A tenant's policies admit its own namespaces by name: a second tenant holding one of those names is refused.
run "tenants_whose_namespaces_collide_are_refused" {
  command = plan
  variables {
    tenants = {
      acme  = { domain = "acme.langsmith.example.com" }
      other = { domain = "other.langsmith.example.com", namespace = "acme-observe" }
    }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_resources_override_naming_no_pod_is_refused" {
  command = plan
  variables {
    tenants = {
      acme = { domain = "acme.langsmith.example.com", resources = { backned = { cpu_m = 500, mem_mi = 512, lim_cpu_m = 0, lim_mem_mi = 1024 } } }
    }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_legacy_objects_namespace_blocks_the_plan" {
  command = plan
  override_data {
    target = data.kubernetes_resources.legacy_tenant_namespace
    values = { objects = [{ metadata = { name = "lite-tenants" } }] }
  }
  expect_failures = [terraform_data.tenants]
}

# On a provider the cluster is asked for: a pool of the size's machine for each dedicated tenant, the same
# machine a box of that size gets, and a shared pool that grows with the shared tenants.
run "aws_is_asked_for_a_pool_for_each_dedicated_tenant" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition = (
      output.cluster_request.tenant_pools.acme.instance_type == "r7i.large" &&
      output.cluster_request.tenant_pools.acme.taint.value == "acme" &&
      !contains(keys(output.cluster_request.tenant_pools), "globex") &&
      output.cluster_request.shared_pool.min == 1 && output.cluster_request.shared_pool.nodes == 1 && output.cluster_request.kubernetes_version == "1.36"
    )
    error_message = "size xs's dedicated pool should be r7i.large, tainted for its tenant; the shared tenant should go on the shared pool."
  }
  assert {
    condition     = kubernetes_storage_class_v1.retain["xs"].reclaim_policy == "Retain" && kubernetes_storage_class_v1.retain["xs"].storage_provisioner == "ebs.csi.aws.com" && output.values.acme.datastores.values.storageClass == "lite-retain-xs" && output.values.globex.datastores.values.storageClass == "lite-retain-s"
    error_message = "on a provider Lite should make a Retain class a size from its CSI driver and put each tenant's stores on its size's."
  }
  assert {
    condition = (
      kubernetes_storage_class_v1.retain["xs"].parameters.type == "io2" && kubernetes_storage_class_v1.retain["xs"].parameters.iops == "3000" &&
      kubernetes_storage_class_v1.retain["xs"].parameters["csi.storage.k8s.io/fstype"] == "xfs" && kubernetes_storage_class_v1.scratch["s"].parameters.type == "io2" &&
      !contains(keys(kubernetes_storage_class_v1.retain), "m")
    )
    error_message = "on EKS a tenant's volumes should be the box's data disk, io2 at its size's IOPS, XFS, and only for the sizes in use."
  }
}

# SmithDB's flush follows the tenants' disk (sizes.yaml, data_disk): 3 s on a cloud's CSI disk, 1 s on classes of
# your own, whose disk Lite does not know.
run "a_tenant_on_a_cloud_disk_flushes_every_3_s" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = output.plans.acme.smithdb_merge.l0_flush_ms == 3000 && output.plans.globex.smithdb_merge.l0_flush_ms == 3000
    error_message = "a tenant on EKS's io2 should flush every 3 s."
  }
}

run "a_tenant_on_classes_of_your_own_flushes_every_second" {
  command = plan
  assert {
    condition     = output.plans.acme.smithdb_merge.l0_flush_ms == 1000
    error_message = "a tenant on a cluster of your own with its own classes should keep the 1 s flush."
  }
}

# dns_zone hands the cluster's Terraform the zone and every tenant's domain, which writes each record once the
# tenant's load balancer has an address.
run "a_dns_zone_hands_the_cluster_every_tenant_s_domain" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    dns_zone         = "Z0123456789ABCDEFGHIJ"
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = output.cluster_request.dns.zone == "Z0123456789ABCDEFGHIJ" && output.cluster_request.dns.domains.acme == "acme.langsmith.example.com" && output.cluster_request.dns.domains.globex == "globex.langsmith.example.com"
    error_message = "the request should carry dns_zone and each tenant's domain."
  }
}

run "a_dns_zone_on_a_cluster_of_your_own_is_refused" {
  command = plan
  variables {
    dns_zone = "Z0123456789ABCDEFGHIJ"
  }
  expect_failures = [var.dns_zone]
}

# A cluster of your own on a cloud Lite knows: the box's disk, made on that cloud's CSI driver, as on a cluster
# Lite makes, in place of the classes you would name.
run "a_cluster_of_your_own_on_a_known_cloud_gets_the_box_s_disk" {
  command = plan
  variables {
    existing_cloud = "azure"
  }
  assert {
    condition = (
      kubernetes_storage_class_v1.retain["xs"].storage_provisioner == "disk.csi.azure.com" &&
      kubernetes_storage_class_v1.retain["xs"].parameters.skuName == "PremiumV2_LRS" &&
      output.values.acme.datastores.values.storageClass == "lite-retain-xs" &&
      output.values.globex.datastores.values.storageClass == "lite-retain-s"
    )
    error_message = "with existing_cloud, Lite should make each size's classes on that cloud's CSI driver, the box's disk, and put the tenants on them."
  }
}

run "existing_cloud_is_only_for_a_cluster_of_your_own" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    existing_cloud   = "aws"
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  expect_failures = [terraform_data.tenants]
}

# A cluster of your own whose ingress controller serves the tenants: no Traefik of Lite's, each tenant's
# Ingress on that controller's class, and its namespace admitted by each tenant's network policy.
run "a_cluster_of_your_own_can_route_the_tenants_through_its_own_controller" {
  command = plan
  variables {
    ingress_class       = "nginx"
    ingress_namespace   = "ingress-nginx"
    ingress_annotations = { "cert-manager.io/cluster-issuer" = "letsencrypt" }
  }
  assert {
    condition = (
      output.ingress.acme == null &&
      output.values.acme.langsmith.values.ingress.ingressClassName == "nginx" &&
      output.values.acme.langsmith.values.ingress.annotations["cert-manager.io/cluster-issuer"] == "letsencrypt"
    )
    error_message = "with ingress_class the tenants should use the cluster's controller, with its annotations, and get no Traefik of their own."
  }
}

run "ingress_class_is_only_for_a_cluster_of_your_own" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    ingress_class    = "nginx"
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  expect_failures = [terraform_data.tenants]
}

# An account that requires tags gets them on the cluster and on every tenant volume, as on a box.
run "the_account_s_tags_reach_the_cluster_and_every_volume" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    tags             = { owner = "ps", environment = "test" }
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition = (
      output.cluster_request.tags.owner == "ps" && output.cluster_request.tags.environment == "test" &&
      contains(values(kubernetes_storage_class_v1.retain["xs"].parameters), "langsmith-lite=langsmith-lite") &&
      contains(values(kubernetes_storage_class_v1.retain["xs"].parameters), "owner=ps")
    )
    error_message = "the cluster's request should carry the account's tags, and each tenant volume's class should tag its volumes with them and with langsmith-lite."
  }
}

# Every volume an io2 class makes must hold its IOPS: at most 500 a GiB, at least 4 GiB. An xs tenant's Redis
# was 2 GiB at 3,000 IOPS, refused by EBS, and Redis never started.
run "every_tenant_volume_on_eks_is_one_io2_can_make" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = alltrue([for t in ["acme", "globex"] : alltrue([for gi in values(output.plans[t].volumes_gi) : gi == 0 || gi >= 6])])
    error_message = "at 3,000 IOPS each io2 volume must be at least 6 GiB (500 IOPS a GiB): no tenant volume may be smaller."
  }
  assert {
    condition     = output.values.acme.datastores.values.redis.instances.langsmith.volumeSize == "6Gi"
    error_message = "an xs tenant's Redis volume should be raised to the 6 GiB its class's 3,000 IOPS need."
  }
}

# Hyperdisk Balanced takes at most 500 IOPS a GiB from its first, so 3,000 IOPS need 6 GiB, as on io2.
run "every_tenant_volume_on_gke_is_one_hyperdisk_balanced_can_make" {
  command = plan
  variables {
    cloud            = "gcp"
    project          = "lite-test-project"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = alltrue([for t in ["acme", "globex"] : alltrue([for gi in values(output.plans[t].volumes_gi) : gi == 0 || gi >= 6])])
    error_message = "at 3,000 IOPS each Hyperdisk Balanced volume must be at least 6 GiB (500 IOPS a GiB): no tenant volume may be smaller."
  }
  assert {
    condition     = alltrue([for t in ["acme", "globex"] : tonumber(trimsuffix(output.ingress[t].volume, "Gi")) >= yamldecode(file("../install/sizes.yaml")).data_disk.gcp.min_gi])
    error_message = "each tenant's Traefik volume should be at least Hyperdisk Balanced's smallest (data_disk.gcp.min_gi): GKE's driver rounds a smaller claim only to 1 GiB, which Hyperdisk refuses."
  }
}

# Both shapes run one Kubernetes: a cluster's minor is the one k3s runs on a box.
run "a_cluster_runs_the_kubernetes_minor_a_box_runs" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = output.cluster_request.kubernetes_version == regex("^v([0-9]+\\.[0-9]+)", yamldecode(file("../install/pins.yaml")).k3s)[0]
    error_message = "pins.yaml's cluster_kubernetes should be the minor of its k3s: a box and a cluster run one Kubernetes."
  }
}

# l's rating asks past io2's floor and Premium SSD v2's free baseline, as a box of l's does.
run "a_tenant_s_disk_carries_its_size_s_iops_as_a_box_s" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = {} }
    tenants          = { big = { size = "l", domain = "big.langsmith.example.com" } }
  }
  assert {
    condition     = kubernetes_storage_class_v1.retain["l"].parameters.iops == "5000"
    error_message = "size l's class should provision 5,000 IOPS, 20 a rated run/s, as box l's data disk does."
  }
}

# Premium SSD v2 takes 3,000 IOPS at any size and 500 a GiB above it, so l's 5,000 need 10 GiB and xl's
# 10,000 need 20: counting the free 3,000 off first gave 4 GiB, which Azure refuses at 5,000.
run "every_tenant_volume_on_aks_is_one_premium_ssd_v2_can_make" {
  command = plan
  variables {
    cloud            = "azure"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = {} }
    tenants = {
      small = { size = "s", domain = "small.langsmith.example.com" }
      big   = { size = "l", domain = "big.langsmith.example.com" }
      huge  = { size = "xl", domain = "huge.langsmith.example.com" }
    }
  }
  assert {
    condition     = local.min_volume_gi == { s = 1, l = 10, xl = 20 }
    error_message = "a volume should be at least the size Premium SSD v2 needs for its class's IOPS: 1 GiB at 3,000, 10 at 5,000, 20 at 10,000."
  }
}

run "azure_pools_are_the_sizes_vms" {
  command = plan
  variables {
    cloud            = "azure"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = { acme = "t1234567890a" } }
  }
  assert {
    condition     = output.cluster_request.tenant_pools.acme.instance_type == "Standard_E2s_v5" && output.cluster_request.region == "eastus" && output.tenants.acme.pool == "t1234567890a"
    error_message = "size xs's dedicated pool on Azure should be Standard_E2s_v5, in eastus by default."
  }
  assert {
    condition = (
      kubernetes_storage_class_v1.retain["s"].parameters.skuName == "PremiumV2_LRS" && kubernetes_storage_class_v1.retain["s"].parameters.cachingMode == "None" &&
      kubernetes_storage_class_v1.retain["s"].parameters.DiskIOPSReadWrite == "3000" && kubernetes_storage_class_v1.retain["s"].parameters.DiskMBpsReadWrite == "125" &&
      output.cluster_request.zone == "1"
    )
    error_message = "on AKS a tenant's volumes should be Premium SSD v2 at its size's IOPS and MB/s with no caching, its pools in zone 1, as an Azure box."
  }
}

run "gcp_pools_are_the_sizes_machines_in_the_project_asked_for" {
  command = plan
  variables {
    cloud            = "gcp"
    project          = "lite-test-project"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = { acme = "t1234567890a" } }
  }
  assert {
    condition     = output.cluster_request.tenant_pools.acme.instance_type == "n4-highmem-2" && output.cluster_request.region == "us-central1" && output.cluster_request.project == "lite-test-project" && output.cluster_request.system_pool.instance_type == "n4-standard-4" && output.tenants.acme.pool == "t1234567890a"
    error_message = "size xs's dedicated pool on Google Cloud should be n4-highmem-2, in us-central1 by default, in the project asked for."
  }
  assert {
    condition     = kubernetes_storage_class_v1.retain["xs"].storage_provisioner == "pd.csi.storage.gke.io" && kubernetes_storage_class_v1.retain["xs"].parameters.type == "hyperdisk-balanced" && kubernetes_storage_class_v1.retain["xs"].parameters["provisioned-iops-on-create"] == "3000" && kubernetes_storage_class_v1.retain["xs"].parameters["provisioned-throughput-on-create"] == "140Mi" && kubernetes_storage_class_v1.retain["xs"].parameters["csi.storage.k8s.io/fstype"] == "xfs" && kubernetes_storage_class_v1.retain["xs"].reclaim_policy == "Retain"
    error_message = "on GKE the Retain class should be Hyperdisk Balanced from GKE's CSI driver, at the size's IOPS and MiB/s, formatted XFS."
  }
}

run "gcp_without_a_project_is_refused" {
  command = plan
  variables {
    cloud            = "gcp"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "pd.csi.storage.gke.io", tenant_pools = { acme = "t1234567890a" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "an_aws_request_carries_no_project" {
  command = plan
  variables {
    cloud            = "aws"
    project          = "lite-test-project"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = !contains(keys(output.cluster_request), "project")
    error_message = "project is Google Cloud's alone: cluster/aws's request has no such field."
  }
}

run "a_tenant_without_a_domain_is_refused" {
  command = plan
  variables {
    tenants = { acme = { size = "xs" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_dedicated_tenant_on_a_cluster_of_your_own_names_its_node" {
  command = plan
  variables {
    tenants = { acme = { size = "xs", nodes = "dedicated", domain = "acme.langsmith.example.com" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_tenant_cannot_run_its_own_observability" {
  command = plan
  variables {
    tenants = { acme = { size = "s", observability = true, domain = "acme.langsmith.example.com" } }
  }
  expect_failures = [terraform_data.tenants]
}

run "a_cluster_of_your_own_needs_its_storage_classes" {
  command = plan
  variables {
    storage_class = ""
  }
  expect_failures = [terraform_data.tenants]
}

# The sender: a pool of one of the sender machine, labelled and tainted for it alone, and a ServiceAccount whose
# Roles reach each tenant's two namespaces and nothing else.
run "a_sender_is_a_pool_of_its_own_and_reaches_each_tenant_alone" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    sender           = true
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme", sender = "sender" } }
  }
  assert {
    condition     = output.cluster_request.tenant_pools.sender.instance_type == yamldecode(file("../install/sizes.yaml")).sender.aws && output.cluster_request.tenant_pools.sender.taint.key == "langsmith-lite/sender" && output.cluster_request.tenant_pools.sender.labels["langsmith-lite/sender"] == "true"
    error_message = "the sender should be a pool of one of install/sizes.yaml's sender machine, labelled and tainted for it alone."
  }
  assert {
    condition     = toset(keys(kubernetes_role_binding_v1.sender)) == toset(["acme", "acme-data", "globex", "globex-data"]) && alltrue([for ns, b in kubernetes_role_binding_v1.sender : b.subject[0].name == "lite-sender-${trimsuffix(ns, "-data")}" && b.subject[0].namespace == "lite-sender"])
    error_message = "each tenant's sender ServiceAccount should be bound in that tenant's two namespaces and nowhere else."
  }
  assert {
    condition     = alltrue([for r in values(kubernetes_role_v1.sender) : alltrue([for rule in r.rule : !contains(rule.verbs, "delete") && (contains(rule.resources, "pods/exec") || contains(rule.resources, "deployments/scale") || !contains(rule.verbs, "create"))])])
    error_message = "the sender's Roles should read, exec and scale ingest-queue, and never delete or create anything else."
  }
  assert {
    condition     = toset(kubernetes_network_policy_v1.sender[0].spec[0].egress[1].to[0].ip_block[0].except) == toset(["169.254.169.254/32", "168.63.129.16/32"])
    error_message = "the sender pod should reach neither the cloud's metadata service nor Azure's host address."
  }
  assert {
    condition     = output.sender.namespace == "lite-sender" && output.sender.pinned && output.sender.service_accounts == { acme = "lite-sender-acme", globex = "lite-sender-globex" }
    error_message = "the sender should run in its own namespace, pinned to its own node on a cluster Lite made, as a ServiceAccount a tenant."
  }
}

run "no_sender_unless_asked_for" {
  command = plan
  assert {
    condition     = output.sender == null && length(kubernetes_role_binding_v1.sender) == 0
    error_message = "a cluster without sender = true should make no sender."
  }
}

run "a_tenant_named_sender_is_refused" {
  command = plan
  variables {
    tenants = {
      sender = { domain = "sender.langsmith.example.com" }
    }
  }
  expect_failures = [terraform_data.tenants]
}

# On a cluster Lite made, shared tenants are pinned to the shared pool, so none lands on the system pool or a
# tenant's node.
run "shared_tenants_are_pinned_to_the_shared_pool_on_a_cluster_lite_made" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["203.0.113.7/32"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = { acme = "acme" } }
  }
  assert {
    condition     = output.values.globex.langsmith.values.backend.deployment.nodeSelector["langsmith-lite/pool"] == "shared"
    error_message = "a shared tenant should be pinned to the shared pool on a cluster Lite made."
  }
}

run "an_admin_cidr_wider_than_a_slash_eight_is_refused" {
  command = plan
  variables {
    cloud            = "aws"
    admin_cidrs      = ["0.0.0.0/1", "128.0.0.0/1"]
    provider_cluster = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "ebs.csi.aws.com", tenant_pools = {} }
  }
  expect_failures = [var.admin_cidrs]
}

run "a_given_azure_resource_group_with_backups_needs_a_snapshot_group" {
  command = plan
  variables {
    cloud                = "azure"
    admin_cidrs          = ["203.0.113.7/32"]
    azure_resource_group = "team-lite"
    backup_snapshot_days = 7
    provider_cluster     = { name = "langsmith-lite", endpoint = "https://example", csi_provisioner = "disk.csi.azure.com", tenant_pools = {} }
  }
  expect_failures = [var.azure_snapshot_resource_group]
}

run "an_existing_cluster_needs_its_context_named" {
  command = plan
  variables {
    kube_context = null
  }
  expect_failures = [var.kube_context]
}

# Every default Lite changes in the chart (README.md, What Lite changes in the chart), the same on a box and on
# a cluster's tenant: both render their values from install/, and this pins the table in each shape.
run "a_tenant_changes_the_charts_defaults_as_a_box_does" {
  command = plan
  assert {
    condition = (
      output.values.globex.langsmith.values.config.ttl.ttl_period_seconds == { longlived = "2592000", shortlived = "604800" } &&
      output.values.globex.langsmith.values.config.settings.redisRunsExpirySeconds == "7200" &&
      output.values.globex.langsmith.values.smithdb.enabled && output.values.globex.langsmith.values.smithdb.topology == "unified" && !output.values.globex.langsmith.values.clickhouse.enabled &&
      length([for e in output.values.globex.langsmith.values.smithdb.unified.deployment.extraEnv : e if e.name == "SMITHDB_INGESTION__RUN_SEGMENT_MANAGER__PARTITION_FLUSH_TIMEOUT" && e.value == "1m"]) == 1 &&
      !output.values.globex.langsmith.values.insights.enabled && !output.values.globex.langsmith.values.polly.enabled && !output.values.globex.langsmith.values.operator.enabled && !output.values.globex.langsmith.values.fleetToolServer.enabled && !output.values.globex.langsmith.values.fleetTriggerServer.enabled &&
      output.values.globex.langsmith.values.playground.deployment.replicas == 0 && output.values.globex.langsmith.values.aceBackend.deployment.replicas == 0 &&
      output.values.globex.langsmith.values.platformBackend.deployment.replicas == 1 && output.values.globex.langsmith.values.ingestQueue.deployment.replicas == 1 && output.values.globex.langsmith.values.backend.deployment.replicas == 1 &&
      length([for e in output.values.globex.langsmith.values.ingestQueue.deployment.extraEnv : e if e.name == "GO_INGESTION_CONCURRENCY_PER_CPU" && e.value == "32"]) == 1 &&
      output.values.globex.datastores.values.redis.instances.langsmith.maxmemoryPolicy == "noeviction" && output.values.globex.datastores.values.redis.instances.langsmith.persistence == "rdb" &&
      output.values.globex.datastores.values.rustfs.image == "docker.io/rustfs/rustfs:1.0.6" && output.values.globex.datastores.values.postgres.instances.langsmith.replicas == 1 &&
      output.values.globex.langsmith.values.config.basicAuth.enabled && output.values.globex.langsmith.values.frontend.service.type == "ClusterIP"
    )
    error_message = "the chart's defaults Lite changes should be README.md's table: 7 and 30 days, 2 hours in Redis, unified SmithDB merging every minute, 32 ingest workers a CPU, tracing only, one replica each, the datastores chart with RustFS 1.0.6, basic auth, a ClusterIP frontend."
  }
}

# A tenant with stores of its own gets the credentials under its name; a key naming no tenant is a typo and
# is refused, not dropped. Placeholder credentials only.
run "a_tenants_stores_of_its_own_take_its_credentials" {
  command = plan
  variables {
    tenants = {
      acme   = { size = "xs", domain = "acme.langsmith.example.com", stores = { postgres = { host = "db.example.com", user = "langsmith" } } }
      globex = { size = "s", domain = "globex.langsmith.example.com" }
    }
    store_credentials = { acme = { postgres_password = "placeholder" } }
  }
  assert {
    condition     = length(module.tenant["acme"].missing_credentials) == 0 && jsonencode(module.tenant["acme"].plan.stores.own) == jsonencode(["postgres"]) && length(module.tenant["globex"].plan.stores.own) == 0
    error_message = "acme's Postgres is its own with its credentials; globex keeps every store in the cluster."
  }
}

run "credentials_for_a_tenant_that_does_not_exist_are_refused" {
  command = plan
  variables {
    store_credentials = { acmee = { postgres_password = "placeholder" } }
  }
  expect_failures = [terraform_data.tenants]
}
