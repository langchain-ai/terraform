# Plan tests with a mocked provider: no credentials and no state. Run with
# terraform init -backend=false && terraform test in the module directory.

mock_provider "google" {
  mock_resource "google_tags_tag_key" {
    override_during = plan
    defaults = {
      id = "tagKeys/111"
    }
  }

  mock_resource "google_tags_tag_value" {
    override_during = plan
    defaults = {
      id = "tagValues/222"
    }
  }

}

variables {
  project_id                 = "p"
  crossplane_service_account = "cp@x.iam.gserviceaccount.com"
  external_id                = "ext"
}

run "default" {
  command = plan

  assert {
    condition     = contains(keys(google_project_service.apis), "cloudresourcemanager.googleapis.com")
    error_message = "The module enables the Cloud Resource Manager API, which LangSmith's access check uses."
  }

  assert {
    condition     = contains(keys(google_project_service.apis), "monitoring.googleapis.com") && contains(local.granted_roles, "roles/monitoring.viewer")
    error_message = "The LangSmith app reads its Cloud SQL and Memorystore metrics from Cloud Monitoring without deployment observability."
  }

  assert {
    condition     = toset(keys(google_project_iam_custom_role.name_fenced)) == toset(["CloudSql", "Gke", "ForwardingRules", "Networks", "Subnetworks", "Routes", "FirewallPolicies", "Routers", "Addresses", "RedisClusters", "ConnectionPolicies", "Storage", "SecretManager"])
    error_message = "One fenced role per kind."
  }

  assert {
    condition     = length(setintersection(google_project_iam_custom_role.provisioner.permissions, local.name_fenced_permissions)) == 0
    error_message = "Fenced permissions left the provisioner role."
  }

  assert {
    condition     = length(setunion(google_project_iam_custom_role.provisioner.permissions, local.name_fenced_permissions)) == length(local.base_provisioner_permissions)
    error_message = "No permission is lost overall."
  }

  assert {
    condition = alltrue([for p in [
      "compute.networks.create", "compute.networks.use", "compute.subnetworks.create", "compute.subnetworks.use",
      "compute.routes.create", "compute.routes.delete", "compute.routers.create", "compute.addresses.create", "compute.addresses.createInternal", "compute.addresses.use",
      "compute.addresses.useInternal", "compute.globalAddresses.create", "compute.globalAddresses.createInternal",
      "compute.globalAddresses.delete", "compute.globalAddresses.deleteInternal", "compute.globalAddresses.setLabels",
      "compute.forwardingRules.pscCreate", "networkconnectivity.serviceConnectionPolicies.create",
      "compute.firewallPolicies.create", "compute.firewallPolicies.update", "compute.firewallPolicies.use", "compute.networks.setFirewallPolicy",
    ] : !contains(google_project_iam_custom_role.provisioner.permissions, p)])
    error_message = "Network creates and use permissions are fenced."
  }

  assert {
    condition = alltrue([for p in [
      "compute.networks.get", "compute.routes.get", "compute.firewallPolicies.get", "compute.routers.use", "compute.globalAddresses.use", "compute.globalAddresses.get",
      "compute.globalAddresses.list", "servicenetworking.services.addPeering", "artifactregistry.repositories.update",
    ] : contains(google_project_iam_custom_role.provisioner.permissions, p)])
    error_message = "Unfenceable and read permissions stay in the provisioner role."
  }

  assert {
    condition     = google_project_iam_member.name_fenced["Storage"].condition[0].expression == "resource.name.startsWith(\"projects/_/buckets/langsmith-\")" && google_project_iam_custom_role.name_fenced["SecretManager"].role_id == "langsmithByocNamedSecretManager"
    error_message = "Storage condition and role ID."
  }

  assert {
    condition     = length(google_project_iam_custom_role.postgres_setup) == 0 && length(google_project_iam_member.byo_iam) == 0
    error_message = "No byo_iam resources without byo_iam."
  }

  assert {
    condition     = google_project_iam_member.crossplane_container_admin.condition[0].expression == "resource.matchTagId(\"tagKeys/111\", \"tagValues/222\")" && !strcontains(google_project_iam_member.project_iam_granter[0].condition[0].expression, "roles/container.admin")
    error_message = "The module grants Crossplane container.admin on clusters with the cluster tag, and the provisioner can't grant container.admin."
  }

  assert {
    condition     = google_project_iam_custom_role.cluster_connect.permissions == toset(["container.clusters.connect"]) && google_project_iam_member.crossplane_cluster_connect.condition[0].expression == "resource.name.extract(\"/clusters/{name}\").startsWith(\"langsmith-\")"
    error_message = "Crossplane gets connect on langsmith- clusters only."
  }

  assert {
    condition     = google_tags_tag_key.cluster.short_name == "managed_by" && google_tags_tag_key.cluster.parent == "projects/p" && google_tags_tag_value.cluster.short_name == "langsmith" && google_tags_tag_value_iam_member.provisioner.role == "roles/resourcemanager.tagUser"
    error_message = "The cluster tag is managed_by: langsmith, and the provisioner can use it."
  }

  assert {
    condition     = alltrue([for p in ["container.clusters.createTagBinding", "container.clusters.deleteTagBinding"] : contains(google_project_iam_custom_role.name_fenced["Gke"].permissions, p) && !contains(google_project_iam_custom_role.provisioner.permissions, p)]) && length([for p in google_project_iam_custom_role.provisioner.permissions : p if strcontains(p, "createTagBinding")]) == 0
    error_message = "The provisioner can tag only langsmith- clusters."
  }

  assert {
    condition     = alltrue([for p in ["cloudsql.instances.createTagBinding", "cloudsql.instances.deleteTagBinding"] : contains(google_project_iam_custom_role.name_fenced["CloudSql"].permissions, p) && !contains(google_project_iam_custom_role.provisioner.permissions, p)]) && contains(google_project_iam_custom_role.provisioner.permissions, "cloudsql.instances.listTagBindings")
    error_message = "The provisioner can tag only langsmith- Cloud SQL instances."
  }

  assert {
    condition     = length(google_project_iam_custom_role.project_iam_granter) == 1 && length(google_project_iam_custom_role.service_account_user) == 1 && contains(google_project_iam_custom_role.provisioner.permissions, "iam.serviceAccounts.create")
    error_message = "Without byo_iam, the provisioner keeps its IAM roles."
  }
}

run "byo_iam" {
  command = plan

  variables {
    byo_iam = true
  }

  assert {
    condition     = !contains(google_project_iam_custom_role.provisioner.permissions, "iam.serviceAccounts.create") && !contains(google_project_iam_custom_role.provisioner.permissions, "storage.buckets.delete") && length(google_project_iam_member.name_fenced) == 13
    error_message = "byo_iam and the fence both apply."
  }

  assert {
    condition     = google_project_iam_member.crossplane_container_admin.condition[0].expression == "resource.matchTagId(\"tagKeys/111\", \"tagValues/222\")"
    error_message = "The Crossplane grant is limited to clusters with the cluster tag."
  }

  assert {
    condition = alltrue([for k in [
      "langsmith-workload/roles/cloudsql.client",
      "langsmith-workload/roles/cloudsql.instanceUser",
      "langsmith-postgres-setup/roles/cloudsql.viewer",
    ] : google_project_iam_member.byo_iam[k].condition[0].expression == "resource.name.extract(\"/instances/{name}\").startsWith(\"langsmith-\")"])
    error_message = "Cloud SQL grants are limited to langsmith- instances."
  }

  assert {
    condition = alltrue([for k in [
      "langsmith-workload/roles/redis.dbConnectionUser",
      "langsmith-sandbox-host/roles/redis.dbConnectionUser",
    ] : google_project_iam_member.byo_iam[k].condition[0].expression == "resource.name.extract(\"/clusters/{name}\").startsWith(\"langsmith-\")"])
    error_message = "Redis grants are limited to langsmith- clusters."
  }

  assert {
    condition = alltrue([for k in [
      "langsmith-node/roles/artifactregistry.reader",
      "langsmith-node/roles/container.defaultNodeServiceAccount",
      "langsmith-sandbox-host/roles/artifactregistry.reader",
      "langsmith-workload/roles/monitoring.viewer",
    ] : length(google_project_iam_member.byo_iam[k].condition) == 0])
    error_message = "Grants that carry no resource name stay unconditioned."
  }

  assert {
    condition     = !contains(keys(google_project_iam_member.byo_iam), "langsmith-postgres-setup/roles/cloudsql.admin")
    error_message = "postgres-setup loses roles/cloudsql.admin."
  }

  assert {
    condition     = toset(google_project_iam_custom_role.postgres_setup[0].permissions) == toset(["cloudsql.users.create", "cloudsql.users.list", "cloudsql.users.update"]) && google_project_iam_member.postgres_setup[0].condition[0].expression == "resource.matchTagId(\"tagKeys/111\", \"tagValues/222\")"
    error_message = "postgres-setup gets the users-only role, on instances with the managed_by tag only."
  }

  assert {
    condition     = google_project_iam_member.byo_iam_external_secrets[0].condition[0].expression == "resource.name.extract(\"/secrets/{name}/\").startsWith(\"ls-\")"
    error_message = "External Secrets stays limited to ls- secrets."
  }

  assert {
    condition     = !contains(keys(google_service_account.byo_iam), "langsmith-deployment-builds")
    error_message = "No build service account without deployment_builds."
  }

  assert {
    condition     = !contains(keys(google_service_account.byo_iam), "langsmith-cell-operator")
    error_message = "No cell operator service account without scale_to_zero."
  }

  assert {
    condition     = !contains(keys(google_service_account.byo_iam), "langsmith-image-mirror") && length(google_artifact_registry_repository_iam_member.byo_iam_image_mirror) == 0
    error_message = "No mirror service account without gar_image_mirror_repository."
  }
}

run "role_ids_fit_with_longest_prefix" {
  command = plan

  variables {
    byo_iam               = true
    custom_role_id_prefix = "abcdefghijabcdefghijabcdefghijabcdefghij"
  }

  assert {
    condition     = alltrue(concat([for r in google_project_iam_custom_role.name_fenced : length(r.role_id) <= 64], [for r in google_project_iam_custom_role.postgres_setup : length(r.role_id) <= 64], [length(google_project_iam_custom_role.cluster_connect.role_id) <= 64]))
    error_message = "A custom role ID is longer than 64 characters."
  }
}

run "deployment_observability" {
  command = plan

  variables {
    deployment_observability = true
  }

  assert {
    condition     = alltrue([for p in local.observability_provisioner_permissions : contains(google_project_iam_custom_role.provisioner.permissions, p)])
    error_message = "Deployment observability adds its log bucket and sink permissions to the provisioner role."
  }

  assert {
    condition     = length(setintersection(google_project_iam_custom_role.provisioner.permissions, local.name_fenced_permissions)) == 0
    error_message = "Fenced permissions stay out of the provisioner role with deployment observability."
  }

  assert {
    condition     = contains(local.granted_roles, "roles/logging.viewAccessor") && !contains(local.granted_roles, "roles/container.admin")
    error_message = "The provisioner may grant the observability roles but not roles/container.admin."
  }
}

run "regional_container_logs" {
  command = plan

  variables {
    deployment_observability = true
    regional_container_logs  = true
  }

  assert {
    condition     = alltrue([for p in local.regional_container_logs_provisioner_permissions : contains(google_project_iam_custom_role.provisioner.permissions, p)])
    error_message = "Regional container logs add the exclusion permissions to the provisioner role."
  }

  assert {
    condition     = length(setintersection(google_project_iam_custom_role.provisioner.permissions, local.name_fenced_permissions)) == 0
    error_message = "Fenced permissions stay out of the provisioner role with regional container logs."
  }
}

run "regional_container_logs_off" {
  command = plan

  variables {
    deployment_observability = true
  }

  assert {
    condition     = length(setintersection(google_project_iam_custom_role.provisioner.permissions, local.regional_container_logs_provisioner_permissions)) == 0
    error_message = "The exclusion permissions stay out of the provisioner role without regional container logs."
  }
}

run "regional_container_logs_requires_observability" {
  command = plan

  variables {
    regional_container_logs = true
  }

  expect_failures = [var.regional_container_logs]
}

run "dedicated_deployments" {
  command = plan

  variables {
    dedicated_deployments = true
  }

  assert {
    condition     = length(google_project_iam_member.byo_iam_dedicated_deployments) == 0 && contains(local.granted_roles, "roles/cloudsql.admin")
    error_message = "Without byo_iam, the module makes no grant and the provisioner may grant roles/cloudsql.admin."
  }
}

run "dedicated_deployments_byo_iam" {
  command = plan

  variables {
    byo_iam               = true
    dedicated_deployments = true
  }

  assert {
    condition     = google_project_iam_member.byo_iam_dedicated_deployments[0].role == "roles/cloudsql.admin" && google_project_iam_member.byo_iam_dedicated_deployments[0].condition[0].expression == "resource.name.extract(\"/instances/{name}\").startsWith(\"lg-\")"
    error_message = "With byo_iam, the workload gets roles/cloudsql.admin on lg- instances only."
  }
}

run "deployment_builds" {
  command = plan

  variables {
    deployment_builds = true
  }

  assert {
    condition     = length(google_service_account.byo_iam) == 0
    error_message = "Without byo_iam, LangSmith creates the build service account."
  }
}

run "deployment_builds_byo_iam" {
  command = plan

  variables {
    byo_iam           = true
    deployment_builds = true
  }

  assert {
    condition     = google_service_account.byo_iam["langsmith-deployment-builds"].account_id == "langsmith-deployment-builds" && length(google_service_account.byo_iam) == 7
    error_message = "With byo_iam, the module creates langsmith-deployment-builds next to the other six accounts."
  }

  assert {
    condition     = length([for k in keys(google_project_iam_member.byo_iam) : k if startswith(k, "langsmith-deployment-builds/")]) == 0
    error_message = "The build service account gets no project roles."
  }

  assert {
    condition     = contains(keys(google_service_account_iam_member.byo_iam_iam_manager), "langsmith-deployment-builds") && !contains(keys(google_service_account_iam_member.byo_iam_service_account_user), "langsmith-deployment-builds")
    error_message = "The provisioner may set the build service account's IAM policy for its repository writer and Workload Identity grants, but not act as it."
  }

  assert {
    condition     = alltrue([for p in ["artifactregistry.repositories.create", "artifactregistry.repositories.setIamPolicy"] : contains(google_project_iam_custom_role.provisioner.permissions, p)]) && contains(keys(google_project_service.apis), "artifactregistry.googleapis.com")
    error_message = "The provisioner can create the build repositories and grant on them."
  }
}

run "scale_to_zero" {
  command = plan

  variables {
    scale_to_zero = true
  }

  assert {
    condition     = length(google_service_account.byo_iam) == 0
    error_message = "Without byo_iam, LangSmith creates the cell operator service account."
  }
}

run "scale_to_zero_byo_iam" {
  command = plan

  variables {
    byo_iam       = true
    scale_to_zero = true
  }

  assert {
    condition     = google_service_account.byo_iam["langsmith-cell-operator"].account_id == "langsmith-cell-operator" && length(google_service_account.byo_iam) == 7
    error_message = "With byo_iam, the module creates langsmith-cell-operator next to the other six accounts."
  }

  assert {
    condition = toset([for k in keys(google_project_iam_member.byo_iam) : k if startswith(k, "langsmith-cell-operator/")]) == toset([
      "langsmith-cell-operator/roles/cloudsql.client",
      "langsmith-cell-operator/roles/cloudsql.instanceUser",
    ])
    error_message = "The cell operator gets the Cloud SQL client and instance user roles only."
  }

  assert {
    condition = alltrue([for k in [
      "langsmith-cell-operator/roles/cloudsql.client",
      "langsmith-cell-operator/roles/cloudsql.instanceUser",
    ] : google_project_iam_member.byo_iam[k].condition[0].expression == "resource.name.extract(\"/instances/{name}\").startsWith(\"langsmith-\")"])
    error_message = "The cell operator's Cloud SQL grants are limited to langsmith- instances."
  }

  assert {
    condition     = contains(keys(google_service_account_iam_member.byo_iam_iam_manager), "langsmith-cell-operator") && !contains(keys(google_service_account_iam_member.byo_iam_service_account_user), "langsmith-cell-operator")
    error_message = "The provisioner may set the cell operator's IAM policy for its Workload Identity binding, but not act as it."
  }
}

run "gar_image_mirror_repository" {
  command = plan

  variables {
    gar_image_mirror_repository = { location = "us-central1", repository_id = "langsmith-mirror" }
  }

  assert {
    condition     = length(google_service_account.byo_iam) == 0 && length(google_artifact_registry_repository_iam_member.byo_iam_image_mirror) == 0
    error_message = "Without byo_iam, LangSmith creates the mirror service account and grants it writer on the repository."
  }

  assert {
    condition     = contains(google_project_iam_custom_role.provisioner.permissions, "artifactregistry.repositories.setIamPolicy")
    error_message = "Without byo_iam, the provisioner can grant the mirror service account writer on the repository."
  }
}

run "gar_image_mirror_repository_byo_iam" {
  command = plan

  variables {
    byo_iam                     = true
    gar_image_mirror_repository = { location = "us-central1", repository_id = "langsmith-mirror" }
  }

  assert {
    condition     = google_service_account.byo_iam["langsmith-image-mirror"].account_id == "langsmith-image-mirror" && length(google_service_account.byo_iam) == 7
    error_message = "With byo_iam, the module creates langsmith-image-mirror next to the other six accounts."
  }

  assert {
    condition     = length([for k in keys(google_project_iam_member.byo_iam) : k if startswith(k, "langsmith-image-mirror/")]) == 0
    error_message = "The mirror service account gets no project roles."
  }

  assert {
    condition = (
      google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].role == "roles/artifactregistry.writer" &&
      google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].project == "p" &&
      google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].location == "us-central1" &&
      google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].repository == "langsmith-mirror"
    )
    error_message = "The mirror service account is a writer on the customer's repository only."
  }

  assert {
    condition     = contains(keys(google_service_account_iam_member.byo_iam_iam_manager), "langsmith-image-mirror") && !contains(keys(google_service_account_iam_member.byo_iam_service_account_user), "langsmith-image-mirror")
    error_message = "The provisioner may set the mirror service account's Workload Identity grant, but not act as it."
  }
}

run "gar_image_mirror_repository_same_project" {
  command = plan

  variables {
    byo_iam                     = true
    gar_image_mirror_repository = { project_id = "p", location = "us-central1", repository_id = "langsmith-mirror" }
  }

  assert {
    condition     = length(google_artifact_registry_repository_iam_member.byo_iam_image_mirror_reader) == 0
    error_message = "Node accounts already read every repository in project_id through their project role."
  }
}

run "gar_image_mirror_repository_other_project" {
  command = plan

  variables {
    byo_iam                     = true
    gar_image_mirror_repository = { project_id = "registry", location = "us", repository_id = "langsmith-mirror" }
  }

  assert {
    condition     = google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].project == "registry" && google_artifact_registry_repository_iam_member.byo_iam_image_mirror[0].role == "roles/artifactregistry.writer"
    error_message = "The mirror service account is a writer on the repository in its own project."
  }

  assert {
    condition = (
      toset(keys(google_artifact_registry_repository_iam_member.byo_iam_image_mirror_reader)) == toset(["langsmith-node", "langsmith-sandbox-host"]) &&
      alltrue([for m in google_artifact_registry_repository_iam_member.byo_iam_image_mirror_reader : m.project == "registry" && m.location == "us" && m.repository == "langsmith-mirror" && m.role == "roles/artifactregistry.reader"])
    )
    error_message = "Node and sandbox host accounts read the repository in the other project."
  }
}

run "gar_image_mirror_repository_other_project_requires_byo_iam" {
  command = plan

  variables {
    gar_image_mirror_repository = { project_id = "registry", location = "us-central1", repository_id = "langsmith-mirror" }
  }

  expect_failures = [var.gar_image_mirror_repository]
}

run "gar_image_mirror_repository_rejects_bad_id" {
  command = plan

  variables {
    gar_image_mirror_repository = { location = "us-central1", repository_id = "Bad_Repo" }
  }

  expect_failures = [var.gar_image_mirror_repository]
}
