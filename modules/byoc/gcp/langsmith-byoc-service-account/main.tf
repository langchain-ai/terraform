locals {
  # Found by provisioning and tearing down data planes with nothing more.
  base_provisioner_permissions = [
    # In-cluster deployment builds push to one repository per data plane. Its
    # IAM policy grants the data plane's build service account write access.
    "artifactregistry.repositories.create",
    "artifactregistry.repositories.get",
    "artifactregistry.repositories.getIamPolicy",
    "artifactregistry.repositories.setIamPolicy",
    "artifactregistry.repositories.update",
    "cloudsql.instances.create",
    # The provisioner tags each data plane instance with the managed_by tag below.
    "cloudsql.instances.createTagBinding",
    "cloudsql.instances.delete",
    "cloudsql.instances.deleteTagBinding",
    "cloudsql.instances.get",
    "cloudsql.instances.listTagBindings",
    "cloudsql.instances.update",
    "compute.addresses.create",
    "compute.addresses.createInternal",
    "compute.addresses.delete",
    "compute.addresses.deleteInternal",
    "compute.addresses.get",
    "compute.addresses.setLabels",
    "compute.addresses.use",
    "compute.addresses.useInternal",
    # The optional deny-by-default egress firewall: a global network firewall
    # policy, its rules (policy updates) and its association with the VPC.
    "compute.firewallPolicies.create",
    "compute.firewallPolicies.delete",
    "compute.firewallPolicies.get",
    "compute.firewallPolicies.update",
    "compute.firewallPolicies.use",
    "compute.forwardingRules.create",
    "compute.forwardingRules.delete",
    "compute.forwardingRules.get",
    "compute.forwardingRules.pscCreate",
    "compute.forwardingRules.pscDelete",
    "compute.forwardingRules.pscSetLabels",
    "compute.forwardingRules.pscUpdate",
    "compute.forwardingRules.setLabels",
    "compute.globalAddresses.create",
    "compute.globalAddresses.createInternal",
    "compute.globalAddresses.delete",
    "compute.globalAddresses.deleteInternal",
    "compute.globalAddresses.get",
    "compute.globalAddresses.list",
    "compute.globalAddresses.setLabels",
    "compute.globalAddresses.use",
    "compute.globalOperations.get",
    "compute.instanceGroupManagers.get",
    "compute.instanceGroupManagers.list",
    "compute.networks.addPeering",
    "compute.networks.create",
    "compute.networks.delete",
    "compute.networks.get",
    "compute.networks.removePeering",
    "compute.networks.setFirewallPolicy",
    "compute.networks.update",
    "compute.networks.updatePeering",
    "compute.networks.updatePolicy",
    "compute.networks.use",
    "compute.regionOperations.get",
    # Routes that keep Google API traffic on private.googleapis.com when the
    # data plane VPC imports a default route, for example from a peered hub.
    "compute.routes.create",
    "compute.routes.delete",
    "compute.routes.get",
    "compute.routers.create",
    "compute.routers.delete",
    "compute.routers.get",
    "compute.routers.update",
    "compute.routers.use",
    "compute.subnetworks.create",
    "compute.subnetworks.delete",
    "compute.subnetworks.get",
    "compute.subnetworks.setPrivateIpGoogleAccess",
    "compute.subnetworks.update",
    "compute.subnetworks.use",
    "container.clusters.create",
    # The provisioner tags each data plane cluster with the cluster tag below.
    "container.clusters.createTagBinding",
    "container.clusters.delete",
    "container.clusters.deleteTagBinding",
    "container.clusters.get",
    "container.clusters.listTagBindings",
    "container.clusters.update",
    "container.operations.get",
    "dns.changes.create",
    "dns.changes.get",
    "dns.managedZones.create",
    "dns.managedZones.delete",
    "dns.managedZones.get",
    # cert-manager gets roles/dns.admin on the data plane's zones only.
    "dns.managedZones.getIamPolicy",
    "dns.managedZones.list",
    "dns.managedZones.setIamPolicy",
    "dns.managedZones.update",
    "dns.networks.bindPrivateDNSZone",
    "dns.resourceRecordSets.create",
    "dns.resourceRecordSets.delete",
    "dns.resourceRecordSets.get",
    "dns.resourceRecordSets.list",
    "dns.resourceRecordSets.update",
    "iam.serviceAccounts.create",
    "iam.serviceAccounts.delete",
    "iam.serviceAccounts.get",
    "iam.serviceAccounts.getIamPolicy",
    "iam.serviceAccounts.list",
    "iam.serviceAccounts.setIamPolicy",
    "iam.serviceAccounts.update",
    "networkconnectivity.operations.get",
    "networkconnectivity.serviceConnectionPolicies.create",
    "networkconnectivity.serviceConnectionPolicies.delete",
    "networkconnectivity.serviceConnectionPolicies.get",
    "networkconnectivity.serviceConnectionPolicies.update",
    "redis.clusters.create",
    "redis.clusters.delete",
    "redis.clusters.get",
    "redis.clusters.update",
    "redis.operations.get",
    "resourcemanager.projects.get",
    "resourcemanager.projects.getIamPolicy",
    "secretmanager.secrets.create",
    "secretmanager.secrets.delete",
    "secretmanager.secrets.get",
    "secretmanager.versions.add",
    "servicedirectory.namespaces.create",
    "servicedirectory.services.create",
    "servicedirectory.services.delete",
    "servicenetworking.operations.get",
    "servicenetworking.services.addPeering",
    "servicenetworking.services.deleteConnection",
    "servicenetworking.services.get",
    "storage.anywhereCaches.list",
    "storage.buckets.create",
    "storage.buckets.delete",
    "storage.buckets.get",
    "storage.buckets.getIamPolicy",
    "storage.buckets.setIamPolicy",
    "storage.buckets.update",
    # The sandbox hosts' grant is on the bucket's smithbox/ managed folder.
    "storage.managedFolders.create",
    "storage.managedFolders.delete",
    "storage.managedFolders.get",
    "storage.managedFolders.getIamPolicy",
    "storage.managedFolders.list",
    "storage.managedFolders.setIamPolicy",
    "storage.objects.delete",
    "storage.objects.list",
  ]

  # With deployment_observability, each data plane keeps its LangSmith
  # namespace's container logs in its own log bucket, which a sink routes them
  # to.
  observability_provisioner_permissions = [
    "logging.buckets.create",
    "logging.buckets.get",
    "logging.buckets.update",
    "logging.sinks.create",
    "logging.sinks.delete",
    "logging.sinks.get",
    "logging.sinks.update",
  ]

  # With regional_container_logs, each data plane also excludes its cluster's
  # container logs from the _Default sink, so the global _Default bucket does
  # not store them.
  regional_container_logs_provisioner_permissions = [
    "logging.exclusions.create",
    "logging.exclusions.delete",
    "logging.exclusions.get",
    "logging.exclusions.update",
  ]

  all_provisioner_permissions = concat(
    local.base_provisioner_permissions,
    var.deployment_observability ? local.observability_provisioner_permissions : [],
    var.regional_container_logs ? local.regional_container_logs_provisioner_permissions : [],
  )

  # With byo_iam, this module creates the data plane service accounts, so the
  # provisioner does not create, update, delete or set the IAM policy of
  # service accounts at the project level. It keeps get, list and
  # getIamPolicy, and gets setIamPolicy on the byo_iam accounts only.
  byo_iam_removed_permissions = [
    "iam.serviceAccounts.create",
    "iam.serviceAccounts.delete",
    "iam.serviceAccounts.update",
    "iam.serviceAccounts.setIamPolicy",
  ]

  # These permissions are not in the provisioner role but in roles of their
  # own, each bound with an IAM condition on the
  # resource name. Data plane resources are named langsmith-<hash>-<key> and
  # data plane secrets ls-<data plane>-<key>, so the provisioner can create,
  # change or delete only those, not other resources of these kinds in the
  # project.
  #
  # Each permission here was checked in a test project on 2026-11-09: a
  # langsmith- name was allowed and any other name denied. A condition that
  # uses an attribute the resource does not provide never grants access, so
  # kinds whose IAM checks carry no resource name (Artifact Registry
  # repositories, Cloud DNS, Service Directory, servicenetworking) stay in the
  # provisioner role. Cloud SQL databases have the same problem, so the
  # provisioner has no database permissions: the Postgres setup Job creates
  # the databases over SQL.
  #
  # Routes were checked the same way on 2026-11-13.
  #
  # Creating a subnet, route or Cloud Router checks compute.networks.updatePolicy on
  # its network, and creating a global address checks compute.networks.use, so
  # the network fence also keeps the provisioner from adding them to a network
  # that is not LangSmith's. The use permissions are checked against the
  # subnet, address or network that a new resource refers to.
  name_fenced_roles = {
    CloudSql = {
      title = "Cloud SQL"
      # Tag bindings are checked against their instance too, so the provisioner
      # can tag only langsmith- instances with the tag that the postgres-setup
      # Job's Cloud SQL user permissions depend on.
      expression = "resource.name.extract(\"/instances/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "cloudsql.instances.create",
        "cloudsql.instances.createTagBinding",
        "cloudsql.instances.delete",
        "cloudsql.instances.deleteTagBinding",
        "cloudsql.instances.update",
      ]
    }
    Gke = {
      title = "GKE"
      # Node pool changes are checked against their cluster. Tag bindings are
      # too, so the provisioner can tag only langsmith- clusters with the
      # cluster tag that the control plane's GKE access depends on.
      expression = "resource.name.extract(\"/clusters/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "container.clusters.create",
        "container.clusters.createTagBinding",
        "container.clusters.delete",
        "container.clusters.deleteTagBinding",
        "container.clusters.update",
      ]
    }
    ForwardingRules = {
      title      = "forwarding rules"
      expression = "resource.name.extract(\"/forwardingRules/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "compute.forwardingRules.create",
        "compute.forwardingRules.delete",
        "compute.forwardingRules.pscCreate",
        "compute.forwardingRules.pscDelete",
        "compute.forwardingRules.pscSetLabels",
        "compute.forwardingRules.pscUpdate",
        "compute.forwardingRules.setLabels",
      ]
    }
    Networks = {
      title      = "VPC networks"
      expression = "resource.name.extract(\"/networks/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "compute.networks.addPeering",
        "compute.networks.create",
        "compute.networks.delete",
        "compute.networks.removePeering",
        "compute.networks.setFirewallPolicy",
        "compute.networks.update",
        "compute.networks.updatePeering",
        "compute.networks.updatePolicy",
        "compute.networks.use",
      ]
    }
    Subnetworks = {
      title      = "subnets"
      expression = "resource.name.extract(\"/subnetworks/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "compute.subnetworks.create",
        "compute.subnetworks.delete",
        "compute.subnetworks.setPrivateIpGoogleAccess",
        "compute.subnetworks.update",
        "compute.subnetworks.use",
      ]
    }
    # Creating a route also checks compute.networks.updatePolicy on its
    # network, so the network fence keeps routes out of other networks too.
    Routes = {
      title       = "routes"
      expression  = "resource.name.extract(\"/routes/{name}\").startsWith(\"langsmith-\")"
      permissions = ["compute.routes.create", "compute.routes.delete"]
    }
    # Global network firewall policies (the egress firewall). Their rules are
    # policy updates, and associating one with a network checks use on the
    # policy and compute.networks.setFirewallPolicy on the network, which the
    # network fence covers.
    FirewallPolicies = {
      title       = "firewall policies"
      expression  = "resource.name.extract(\"/firewallPolicies/{name}\").startsWith(\"langsmith-\")"
      permissions = ["compute.firewallPolicies.create", "compute.firewallPolicies.delete", "compute.firewallPolicies.update", "compute.firewallPolicies.use"]
    }
    # Cloud Routers, and the Cloud NAT configured on them.
    Routers = {
      title       = "Cloud Routers"
      expression  = "resource.name.extract(\"/routers/{name}\").startsWith(\"langsmith-\")"
      permissions = ["compute.routers.create", "compute.routers.delete", "compute.routers.update"]
    }
    # Regional addresses, and the global address of the private services
    # access range: both names end in /addresses/<name>.
    Addresses = {
      title      = "addresses"
      expression = "resource.name.extract(\"/addresses/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "compute.addresses.create",
        "compute.addresses.createInternal",
        "compute.addresses.delete",
        "compute.addresses.deleteInternal",
        "compute.addresses.setLabels",
        "compute.addresses.use",
        "compute.addresses.useInternal",
        "compute.globalAddresses.create",
        "compute.globalAddresses.createInternal",
        "compute.globalAddresses.delete",
        "compute.globalAddresses.deleteInternal",
        "compute.globalAddresses.setLabels",
      ]
    }
    RedisClusters = {
      title       = "Memorystore for Redis Cluster"
      expression  = "resource.name.extract(\"/clusters/{name}\").startsWith(\"langsmith-\")"
      permissions = ["redis.clusters.create", "redis.clusters.delete", "redis.clusters.update"]
    }
    # Creating a policy checks no permission on its network, so the provisioner
    # can still create a langsmith- policy in any network in the project.
    ConnectionPolicies = {
      title      = "service connection policies"
      expression = "resource.name.extract(\"/serviceConnectionPolicies/{name}\").startsWith(\"langsmith-\")"
      permissions = [
        "networkconnectivity.serviceConnectionPolicies.create",
        "networkconnectivity.serviceConnectionPolicies.delete",
        "networkconnectivity.serviceConnectionPolicies.update",
      ]
    }
    # Buckets, their objects and managed folders. Cloud Storage resource names
    # have _ in place of the project.
    Storage = {
      title      = "Cloud Storage"
      expression = "resource.name.startsWith(\"projects/_/buckets/langsmith-\")"
      permissions = [
        "storage.buckets.create",
        "storage.buckets.delete",
        "storage.buckets.setIamPolicy",
        "storage.buckets.update",
        "storage.managedFolders.create",
        "storage.managedFolders.delete",
        "storage.managedFolders.setIamPolicy",
        "storage.objects.delete",
      ]
    }
    # Secret Manager names hold the project number, and versions are
    # <secret>/versions/<n>, so the condition matches the secret ID.
    SecretManager = {
      title       = "Secret Manager"
      expression  = "resource.name.extract(\"/secrets/{name}\").startsWith(\"ls-\")"
      permissions = ["secretmanager.secrets.create", "secretmanager.secrets.delete", "secretmanager.versions.add"]
    }
  }

  name_fenced_permissions = flatten([for role in values(local.name_fenced_roles) : role.permissions])

  provisioner_removed_permissions = concat(
    var.byo_iam ? local.byo_iam_removed_permissions : [],
    local.name_fenced_permissions,
  )

  provisioner_permissions = sort(setsubtract(local.all_provisioner_permissions, local.provisioner_removed_permissions))

  # The project roles the data plane compositions grant: to the GKE node and
  # sandbox host service accounts and the in-cluster workloads. The provisioner
  # may grant only these. The control plane's Crossplane service account gets
  # roles/container.admin from this module instead (crossplane_container_admin).
  base_granted_roles = [
    "roles/artifactregistry.reader",
    "roles/cloudsql.admin",
    "roles/cloudsql.client",
    # The app logs in to Cloud SQL as its IAM database user.
    "roles/cloudsql.instanceUser",
    "roles/container.defaultNodeServiceAccount",
    # The app reads its Cloud SQL and Memorystore metrics from Cloud Monitoring
    # for LangSmith's health alerts, and, with deployment observability,
    # deployment metrics through Managed Prometheus.
    "roles/monitoring.viewer",
    "roles/redis.dbConnectionUser",
    "roles/secretmanager.secretAccessor",
  ]

  # The app reads its data plane's log bucket through one log view (an IAM
  # condition on the grant).
  observability_granted_roles = [
    "roles/logging.viewAccessor",
  ]

  granted_roles = concat(
    local.base_granted_roles,
    var.deployment_observability ? local.observability_granted_roles : [],
  )

  apis = toset(concat([
    "artifactregistry.googleapis.com",
    "binaryauthorization.googleapis.com",
    # LangSmith checks the provisioner's access to the project
    # (resourcemanager.projects.get) before it creates a data plane, and the
    # module's managed_by tag is a Resource Manager resource.
    "cloudresourcemanager.googleapis.com",
    "compute.googleapis.com",
    "container.googleapis.com",
    "dns.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "monitoring.googleapis.com",
    "networkconnectivity.googleapis.com",
    "redis.googleapis.com",
    "secretmanager.googleapis.com",
    "servicedirectory.googleapis.com",
    "servicenetworking.googleapis.com",
    "sqladmin.googleapis.com",
  ], var.deployment_observability ? ["logging.googleapis.com"] : []))
}

resource "google_project_service" "apis" {
  for_each = var.enable_apis ? local.apis : toset([])

  project            = var.project_id
  service            = each.key
  disable_on_destroy = false
}

resource "google_service_account" "provisioner" {
  project      = var.project_id
  account_id   = var.service_account_id
  display_name = "LangSmith BYOC provisioner"
  # LangSmith reads this description to verify that the LangSmith organization
  # with this external ID owns the provisioner.
  description = var.external_id

  # The IAM API must be enabled first in a new project.
  depends_on = [google_project_service.apis]
}

resource "google_project_iam_custom_role" "provisioner" {
  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}Provisioner"
  title       = "LangSmith BYOC provisioner"
  description = "Creates, updates and deletes the resources of LangSmith BYOC data planes"
  stage       = "BETA"
  permissions = local.provisioner_permissions

  depends_on = [google_project_service.apis]
}

# Without byo_iam, the data plane compositions grant the data plane service
# accounts their project roles. With byo_iam, this module makes those grants,
# so the role and its binding are not created.
resource "google_project_iam_custom_role" "project_iam_granter" {
  count = var.byo_iam ? 0 : 1

  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}ProjectIamGranter"
  title       = "LangSmith BYOC project IAM granter"
  description = "Grants data plane service accounts their project roles. The binding limits which roles."
  stage       = "BETA"
  permissions = [
    "resourcemanager.projects.getIamPolicy",
    "resourcemanager.projects.setIamPolicy",
  ]

  depends_on = [google_project_service.apis]
}

# Data planes run GKE nodes and workloads as service accounts the provisioner
# creates. IAM checks on a service account carry only its numeric unique ID,
# not its email, and the provisioner creates these accounts, so no condition
# can single them out and this role is unconditional. The provisioner can only
# create and grant within the limits above. With byo_iam, the provisioner gets
# actAs on the node service accounts only, so the role and its binding are not
# created.
resource "google_project_iam_custom_role" "service_account_user" {
  count = var.byo_iam ? 0 : 1

  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}ServiceAccountUser"
  title       = "LangSmith BYOC service account user"
  description = "Runs GKE nodes and workloads as the data plane service accounts"
  stage       = "BETA"
  permissions = ["iam.serviceAccounts.actAs"]

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "provisioner" {
  project = var.project_id
  role    = google_project_iam_custom_role.provisioner.name
  member  = "serviceAccount:${google_service_account.provisioner.email}"
}

resource "google_project_iam_custom_role" "name_fenced" {
  for_each = local.name_fenced_roles

  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}Named${each.key}"
  title       = "LangSmith BYOC provisioner: ${each.value.title}"
  description = "Creates, changes and deletes ${each.value.title} resources of LangSmith BYOC data planes. The binding limits it to data plane names."
  stage       = "BETA"
  permissions = each.value.permissions

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "name_fenced" {
  for_each = local.name_fenced_roles

  project = var.project_id
  role    = google_project_iam_custom_role.name_fenced[each.key].name
  member  = "serviceAccount:${google_service_account.provisioner.email}"

  condition {
    title       = "langsmith-data-plane-names"
    description = "LangSmith data plane ${each.value.title} resources only"
    expression  = each.value.expression
  }
}

resource "google_project_iam_member" "service_account_user" {
  count = var.byo_iam ? 0 : 1

  project = var.project_id
  role    = google_project_iam_custom_role.service_account_user[0].name
  member  = "serviceAccount:${google_service_account.provisioner.email}"
}

resource "google_project_iam_member" "project_iam_granter" {
  count = var.byo_iam ? 0 : 1

  project = var.project_id
  role    = google_project_iam_custom_role.project_iam_granter[0].name
  member  = "serviceAccount:${google_service_account.provisioner.email}"

  condition {
    title       = "data-plane-roles-only"
    description = "Grant only the roles LangSmith data planes use"
    expression  = "api.getAttribute('iam.googleapis.com/modifiedGrantsByRole', []).hasOnly(${jsonencode(local.granted_roles)})"
  }
}

# These resources had no count before byo_iam. The moved blocks keep the
# addresses of existing deployments, so byo_iam = false plans no change.
moved {
  from = google_project_iam_custom_role.project_iam_granter
  to   = google_project_iam_custom_role.project_iam_granter[0]
}

moved {
  from = google_project_iam_custom_role.service_account_user
  to   = google_project_iam_custom_role.service_account_user[0]
}

moved {
  from = google_project_iam_member.service_account_user
  to   = google_project_iam_member.service_account_user[0]
}

moved {
  from = google_project_iam_member.project_iam_granter
  to   = google_project_iam_member.project_iam_granter[0]
}

resource "google_service_account_iam_member" "crossplane" {
  service_account_id = google_service_account.provisioner.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${var.crossplane_service_account}"
}

# ---------------------------------------------------------------------------
# Control plane access to the data plane GKE clusters
#
# The control plane's Crossplane service account installs LangSmith into each
# data plane cluster through the cluster's DNS-based endpoint. GKE authorizes
# Kubernetes API requests by IAM with an empty resource name, so a condition on
# the cluster name can't limit them, but a condition on a tag of the cluster
# does. The provisioner tags each data plane cluster with this module's cluster
# tag, and roles/container.admin applies only to clusters with that tag.
#
# The DNS-based endpoint checks container.clusters.connect without the
# cluster's tags, so connect is a separate grant limited by name.
#
# The provisioner can bind the tag only to langsmith- clusters (the Gke role
# above), and holds no permission to tag the project, whose tags every cluster
# would inherit.
# ---------------------------------------------------------------------------

# The tag is managed_by: langsmith. LangSmith binds it to the data plane
# clusters by its namespaced name, <project ID>/managed_by/langsmith, so the
# key and value are fixed, and a project holds one copy of this module.
resource "google_tags_tag_key" "cluster" {
  parent      = "projects/${var.project_id}"
  short_name  = "managed_by"
  description = "What manages the resource. LangSmith control planes administer the GKE clusters and Cloud SQL instances tagged with their value."

  depends_on = [google_project_service.apis]
}

resource "google_tags_tag_value" "cluster" {
  parent      = google_tags_tag_key.cluster.id
  short_name  = "langsmith"
  description = "GKE clusters and Cloud SQL instances of LangSmith BYOC data planes"
}

# The provisioner binds the tag value to the clusters it creates.
resource "google_tags_tag_value_iam_member" "provisioner" {
  tag_value = google_tags_tag_value.cluster.id
  role      = "roles/resourcemanager.tagUser"
  member    = "serviceAccount:${google_service_account.provisioner.email}"
}

resource "google_project_iam_member" "crossplane_container_admin" {
  project = var.project_id
  role    = "roles/container.admin"
  member  = "serviceAccount:${var.crossplane_service_account}"

  condition {
    title       = "langsmith-data-plane-clusters"
    description = "GKE clusters tagged as LangSmith data plane clusters"
    expression  = "resource.matchTagId(\"${google_tags_tag_value.cluster.parent}\", \"${google_tags_tag_value.cluster.id}\")"
  }
}

moved {
  from = google_project_iam_member.byo_iam_crossplane_container_admin[0]
  to   = google_project_iam_member.crossplane_container_admin
}

resource "google_project_iam_custom_role" "cluster_connect" {
  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}ClusterConnect"
  title       = "LangSmith BYOC cluster connect"
  description = "Connects the LangSmith control plane to the DNS-based endpoints of data plane GKE clusters. The binding limits it to data plane names."
  stage       = "BETA"
  permissions = ["container.clusters.connect"]

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "crossplane_cluster_connect" {
  project = var.project_id
  role    = google_project_iam_custom_role.cluster_connect.name
  member  = "serviceAccount:${var.crossplane_service_account}"

  condition {
    title       = "langsmith-data-plane-names"
    description = "LangSmith data plane GKE clusters only"
    expression  = local.name_fenced_roles.Gke.expression
  }
}

# ---------------------------------------------------------------------------
# Bring your own IAM (byo_iam = true)
#
# This module creates the data plane service accounts and their project role
# grants. The data plane compositions find the accounts by account ID, so the
# IDs below are a contract with LangSmith. All data planes in the project share
# the accounts.
#
# The control plane still creates the Workload Identity bindings and the
# workload's Token Creator grant on itself: the project's workload identity
# pool exists only after the first GKE cluster. So the provisioner gets
# getIamPolicy and setIamPolicy on these accounts, and actAs on the two that
# GKE node pools run as.
# ---------------------------------------------------------------------------

locals {
  byo_iam_base_service_accounts = var.byo_iam ? {
    "langsmith-workload" = {
      display_name = "LangSmith workload"
      description  = "LangSmith application workloads in the data plane GKE clusters"
      roles        = ["roles/cloudsql.client", "roles/cloudsql.instanceUser", "roles/monitoring.viewer", "roles/redis.dbConnectionUser"]
      act_as       = false
    }
    # Secret Manager access is the conditional grant below.
    "langsmith-external-secrets" = {
      display_name = "LangSmith External Secrets"
      description  = "External Secrets Operator in the data plane GKE clusters"
      roles        = []
      act_as       = false
    }
    # The data plane compositions grant roles/dns.admin on each data plane's
    # DNS zones, not on the project.
    "langsmith-cert-manager" = {
      display_name = "LangSmith cert-manager"
      description  = "cert-manager DNS-01 challenges in the data plane GKE clusters"
      roles        = []
      act_as       = false
    }
    # Plus <prefix>PostgresSetup below. Together they replace
    # roles/cloudsql.admin, which the compositions grant without byo_iam.
    "langsmith-postgres-setup" = {
      display_name = "LangSmith Postgres setup"
      description  = "Sets up the data plane Cloud SQL databases"
      roles        = ["roles/cloudsql.viewer"]
      act_as       = false
    }
    "langsmith-node" = {
      display_name = "LangSmith GKE nodes"
      description  = "Nodes of the data plane GKE clusters"
      roles        = ["roles/artifactregistry.reader", "roles/container.defaultNodeServiceAccount"]
      act_as       = true
    }
    "langsmith-sandbox-host" = {
      display_name = "LangSmith sandbox GKE nodes"
      description  = "Sandbox nodes of the data plane GKE clusters"
      roles        = ["roles/artifactregistry.reader", "roles/container.defaultNodeServiceAccount", "roles/redis.dbConnectionUser"]
      act_as       = true
    }
  } : {}

  # LangSmith creates each data plane's Artifact Registry repository and
  # grants this account roles/artifactregistry.writer on that repository only.
  byo_iam_deployment_builds_service_account = var.byo_iam && var.deployment_builds ? {
    "langsmith-deployment-builds" = {
      display_name = "LangSmith deployment builds"
      description  = "In-cluster deployment build Jobs in the data plane GKE clusters"
      roles        = []
      act_as       = false
    }
  } : {}

  byo_iam_image_mirror_service_account = var.byo_iam && var.gar_image_mirror_repository != null ? {
    "langsmith-image-mirror" = {
      display_name = "LangSmith image mirror"
      description  = "Copies LangSmith images into the customer's Artifact Registry repository"
      roles        = []
      act_as       = false
    }
  } : {}

  byo_iam_scale_to_zero_service_account = var.byo_iam && var.scale_to_zero ? {
    "langsmith-cell-operator" = {
      display_name = "LangSmith cell operator"
      description  = "The scale-to-zero cell's operator in the data plane GKE clusters"
      roles        = ["roles/cloudsql.client", "roles/cloudsql.instanceUser"]
      act_as       = false
    }
  } : {}

  byo_iam_service_accounts = merge(
    local.byo_iam_base_service_accounts,
    local.byo_iam_deployment_builds_service_account,
    local.byo_iam_scale_to_zero_service_account,
    local.byo_iam_image_mirror_service_account,
  )

  # Keyed "<account ID>/<role>".
  byo_iam_project_roles = merge([
    for name, sa in local.byo_iam_service_accounts : {
      for role in sa.roles : "${name}/${role}" => { account = name, role = role }
    }
  ]...)

  # These grants are limited to the data plane resources by name. Each was checked in a test project on 2026-11-09:
  # cloudsql.instances.get, connect (the Cloud SQL connectors) and login (IAM
  # database authentication), and redis.clusters.connect, were allowed on a
  # langsmith- instance or cluster and denied on any other.
  byo_iam_role_conditions = {
    "roles/cloudsql.client"        = local.name_fenced_roles.CloudSql.expression
    "roles/cloudsql.instanceUser"  = local.name_fenced_roles.CloudSql.expression
    "roles/cloudsql.viewer"        = local.name_fenced_roles.CloudSql.expression
    "roles/redis.dbConnectionUser" = local.name_fenced_roles.RedisClusters.expression
  }

  # The postgres-setup Job lists and creates database users and sets the
  # postgres password (gcloud sql users list, create, set-password). IAM
  # checks of Cloud SQL users carry no instance name, but they do match the
  # instance's tags, so the binding below limits them to instances with the
  # managed_by: langsmith tag (checked in a test project on 2026-11-11: list,
  # create of a built-in and an IAM user, and set-password were allowed on a
  # tagged instance and denied on an untagged one). They replace
  # roles/cloudsql.admin, which could also change, export or delete any
  # instance. The Job reads its instance through roles/cloudsql.viewer,
  # limited by name above.
  postgres_setup_permissions = [
    "cloudsql.users.create",
    "cloudsql.users.list",
    "cloudsql.users.update",
  ]

}

resource "google_service_account" "byo_iam" {
  for_each = local.byo_iam_service_accounts

  project      = var.project_id
  account_id   = each.key
  display_name = each.value.display_name
  description  = each.value.description

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "byo_iam" {
  for_each = local.byo_iam_project_roles

  project = var.project_id
  role    = each.value.role
  member  = "serviceAccount:${google_service_account.byo_iam[each.value.account].email}"

  dynamic "condition" {
    for_each = contains(keys(local.byo_iam_role_conditions), each.value.role) ? [local.byo_iam_role_conditions[each.value.role]] : []

    content {
      title       = "langsmith-data-plane-names"
      description = "LangSmith data plane resources only"
      expression  = condition.value
    }
  }
}

resource "google_project_iam_custom_role" "postgres_setup" {
  count = var.byo_iam ? 1 : 0

  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}PostgresSetup"
  title       = "LangSmith BYOC Postgres setup"
  description = "Creates the database users of LangSmith BYOC data planes and sets the postgres password"
  stage       = "BETA"
  permissions = local.postgres_setup_permissions

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "postgres_setup" {
  count = var.byo_iam ? 1 : 0

  project = var.project_id
  role    = google_project_iam_custom_role.postgres_setup[0].name
  member  = "serviceAccount:${google_service_account.byo_iam["langsmith-postgres-setup"].email}"

  condition {
    title       = "langsmith-data-plane-instances"
    description = "Cloud SQL instances tagged as LangSmith data plane instances"
    expression  = "resource.matchTagId(\"${google_tags_tag_value.cluster.parent}\", \"${google_tags_tag_value.cluster.id}\")"
  }
}

# External Secrets reads only the data plane secrets, whose IDs start with
# "ls-". The role grants only secretmanager.versions.access, which IAM
# evaluates on the secret version.
resource "google_project_iam_member" "byo_iam_external_secrets" {
  count = var.byo_iam ? 1 : 0

  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.byo_iam["langsmith-external-secrets"].email}"

  condition {
    title       = "langsmith-data-plane-secrets"
    description = "LangSmith data plane secrets"
    expression  = "resource.name.extract(\"/secrets/{name}/\").startsWith(\"ls-\")"
  }
}

resource "google_project_iam_member" "byo_iam_dedicated_deployments" {
  count = var.byo_iam && var.dedicated_deployments ? 1 : 0

  project = var.project_id
  role    = "roles/cloudsql.admin"
  member  = "serviceAccount:${google_service_account.byo_iam["langsmith-workload"].email}"

  condition {
    title       = "langsmith-dedicated-deployment-instances"
    description = "Cloud SQL instances of LangSmith dedicated deployments"
    expression  = "resource.name.extract(\"/instances/{name}\").startsWith(\"lg-\")"
  }
}

resource "google_project_iam_custom_role" "service_account_iam_manager" {
  count = var.byo_iam ? 1 : 0

  project     = var.project_id
  role_id     = "${var.custom_role_id_prefix}ServiceAccountIamManager"
  title       = "LangSmith BYOC service account IAM manager"
  description = "Manages Workload Identity and Token Creator grants on the data plane service accounts"
  stage       = "BETA"
  permissions = [
    "iam.serviceAccounts.getIamPolicy",
    "iam.serviceAccounts.setIamPolicy",
  ]

  depends_on = [google_project_service.apis]
}

resource "google_service_account_iam_member" "byo_iam_iam_manager" {
  for_each = local.byo_iam_service_accounts

  service_account_id = google_service_account.byo_iam[each.key].name
  role               = google_project_iam_custom_role.service_account_iam_manager[0].name
  member             = "serviceAccount:${google_service_account.provisioner.email}"
}

# GKE node pools run as these accounts, which needs actAs on them.
resource "google_service_account_iam_member" "byo_iam_service_account_user" {
  for_each = { for name, sa in local.byo_iam_service_accounts : name => sa if sa.act_as }

  service_account_id = google_service_account.byo_iam[each.key].name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.provisioner.email}"
}

locals {
  gar_image_mirror_project = var.gar_image_mirror_repository == null ? null : coalesce(var.gar_image_mirror_repository.project_id, var.project_id)

  # Node accounts read every repository in project_id through their project
  # role, so they need a grant only on a repository in another project.
  gar_image_mirror_readers = var.byo_iam && local.gar_image_mirror_project != null && local.gar_image_mirror_project != var.project_id ? toset(["langsmith-node", "langsmith-sandbox-host"]) : toset([])
}

resource "google_artifact_registry_repository_iam_member" "byo_iam_image_mirror" {
  count = var.byo_iam && var.gar_image_mirror_repository != null ? 1 : 0

  project    = local.gar_image_mirror_project
  location   = var.gar_image_mirror_repository.location
  repository = var.gar_image_mirror_repository.repository_id
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.byo_iam["langsmith-image-mirror"].email}"
}

resource "google_artifact_registry_repository_iam_member" "byo_iam_image_mirror_reader" {
  for_each = local.gar_image_mirror_readers

  project    = local.gar_image_mirror_project
  location   = var.gar_image_mirror_repository.location
  repository = var.gar_image_mirror_repository.repository_id
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.byo_iam[each.key].email}"
}
