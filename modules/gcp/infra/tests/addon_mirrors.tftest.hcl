# Optional mirrors for the add-ons that Terraform installs.
# The child-module runs reach the helm_release resources, and the root runs cover the image registries and the input validation.

mock_provider "google" {}
mock_provider "google-beta" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "time" {}
mock_provider "null" {}
mock_provider "local" {}

variables {
  project_id              = "langsmith-plan-tests"
  region                  = "us-central1"
  environment             = "test"
  cluster_name            = "langsmith-plan-tests-gke"
  postgres_password       = "fixture-not-a-real-secret-Aa1"
  postgres_connection_url = "postgresql://fixture:fixture@db.example.internal:5432/langsmith"
  redis_connection_url    = "redis://cache.example.internal:6379"
  letsencrypt_email       = "ops@example.com"
  langsmith_domain        = "langsmith.example.com"
}

override_module {
  target = module.gke_cluster
  outputs = {
    cluster_name   = "langsmith-plan-tests-gke"
    cluster_id     = "projects/langsmith-plan-tests/locations/us-central1/clusters/langsmith-plan-tests-gke"
    endpoint       = "10.0.0.1"
    ca_certificate = "ZmFrZS1jYS1mb3ItcGxhbi10ZXN0cw=="
    location       = "us-central1"
  }
}

# ── No mirror ────────────────────────────────────────────────────────────────

run "bootstrap_without_a_mirror_is_unchanged" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    install_keda         = true
    install_cert_manager = true
  }

  assert {
    condition = (
      helm_release.keda[0].repository == "https://kedacore.github.io/charts"
      && helm_release.cert_manager[0].repository == "https://charts.jetstack.io"
      && helm_release.keda[0].repository_username == null
      && helm_release.cert_manager[0].repository_username == null
    )
    error_message = "without a mirror, a chart does not come from its project's own repository"
  }
  assert {
    condition = !anytrue([for s in concat(tolist(helm_release.keda[0].set), tolist(helm_release.cert_manager[0].set)) :
      can(regex("(?i)registry|image", s.name))
    ])
    error_message = "without a mirror, a release still sets an image value"
  }
}

run "ingress_without_a_mirror_is_unchanged" {
  command = plan

  module {
    source = "./modules/ingress"
  }

  assert {
    condition = (
      helm_release.envoy_gateway[0].repository == "oci://docker.io/envoyproxy"
      && helm_release.envoy_gateway[0].repository_username == null
      && !anytrue([for s in helm_release.envoy_gateway[0].set : can(regex("(?i)registry|image", s.name))])
      && !strcontains(local_file.gateway_class[0].content, "EnvoyProxy")
    )
    error_message = "without a mirror, the Envoy Gateway release or its GatewayClass changed"
  }
  assert {
    condition = (
      keys(null_resource.install_gateway_api_crds[0].triggers) == tolist(["crds_url"])
      && keys(null_resource.install_envoy_gateway_crds[0].triggers) == tolist(["crds_url"])
      && startswith(null_resource.install_gateway_api_crds[0].triggers.crds_url, "https://github.com/")
      && startswith(null_resource.install_envoy_gateway_crds[0].triggers.crds_url, "https://github.com/")
    )
    error_message = "without a CRD mirror, the CRD steps changed"
  }
}

# ── Mirrored ─────────────────────────────────────────────────────────────────

run "bootstrap_mirrored" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    install_keda         = true
    install_cert_manager = true
    keda_mirror = {
      image_registry            = "mirror.example.com/ghcr.io"
      image_pull_secret_name    = "regcred"
      chart_repository          = "oci://mirror.example.com/charts"
      chart_repository_username = "puller"
    }
    keda_chart_repository_password = "fixture-not-a-real-secret"
    cert_manager_mirror = {
      image_registry            = "mirror.example.com/quay.io"
      image_pull_secret_name    = "regcred"
      chart_repository          = "https://mirror.example.com/helm"
      chart_repository_username = "cm-puller"
    }
    cert_manager_chart_repository_password = "fixture-cm-not-a-real-secret"
  }

  assert {
    condition = { for s in helm_release.keda[0].set : s.name => s.value if can(regex("(?i)image", s.name)) } == {
      "image.keda.registry"               = "mirror.example.com/ghcr.io"
      "image.keda.repository"             = "kedacore/keda"
      "image.metricsApiServer.registry"   = "mirror.example.com/ghcr.io"
      "image.metricsApiServer.repository" = "kedacore/keda-metrics-apiserver"
      "image.webhooks.registry"           = "mirror.example.com/ghcr.io"
      "image.webhooks.repository"         = "kedacore/keda-admission-webhooks"
      "imagePullSecrets[0].name"          = "regcred"
    }
    error_message = "KEDA does not pull every image from the mirror"
  }
  assert {
    condition = { for s in helm_release.cert_manager[0].set : s.name => s.value if can(regex("(?i)image", s.name)) } == {
      "image.repository"                 = "mirror.example.com/quay.io/jetstack/cert-manager-controller"
      "webhook.image.repository"         = "mirror.example.com/quay.io/jetstack/cert-manager-webhook"
      "cainjector.image.repository"      = "mirror.example.com/quay.io/jetstack/cert-manager-cainjector"
      "startupapicheck.image.repository" = "mirror.example.com/quay.io/jetstack/cert-manager-startupapicheck"
      "acmesolver.image.repository"      = "mirror.example.com/quay.io/jetstack/cert-manager-acmesolver"
      "global.imagePullSecrets[0].name"  = "regcred"
    }
    error_message = "cert-manager does not pull every image from the mirror"
  }
  assert {
    condition = (
      helm_release.keda[0].repository == "oci://mirror.example.com/charts"
      && helm_release.keda[0].repository_username == "puller"
      && helm_release.keda[0].repository_password == "fixture-not-a-real-secret"
      && helm_release.cert_manager[0].repository == "https://mirror.example.com/helm"
      && helm_release.cert_manager[0].repository_username == "cm-puller"
      && helm_release.cert_manager[0].repository_password == "fixture-cm-not-a-real-secret"
    )
    error_message = "a chart does not come from the mirror with its login"
  }
}

run "ingress_mirrored" {
  command = plan

  module {
    source = "./modules/ingress"
  }

  variables {
    envoy_gateway_mirror = {
      image_registry            = "mirror.example.com/docker.io"
      image_pull_secret_name    = "regcred"
      chart_repository          = "oci://mirror.example.com/charts"
      chart_repository_username = "puller"
    }
    envoy_gateway_chart_repository_password = "fixture-not-a-real-secret"
    gateway_api_crds_url                    = "https://mirror.example.com/gateway-api.yaml"
    envoy_gateway_crds_url                  = "https://mirror.example.com/envoy-gateway.yaml"
  }

  assert {
    condition = (
      helm_release.envoy_gateway[0].repository == "oci://mirror.example.com/charts"
      && helm_release.envoy_gateway[0].repository_username == "puller"
      && helm_release.envoy_gateway[0].repository_password == "fixture-not-a-real-secret"
      && { for s in helm_release.envoy_gateway[0].set : s.name => s.value if startswith(s.name, "global.") } == {
        "global.imageRegistry"            = "mirror.example.com/docker.io"
        "global.imagePullSecrets[0].name" = "regcred"
      }
    )
    error_message = "the Envoy Gateway controller does not come from the mirror"
  }
  assert {
    condition = (
      yamldecode(split("---\n", local_file.gateway_class[0].content)[0]).spec.provider.kubernetes == {
        envoyDeployment = {
          container = { image = output.envoy_gateway_images[1] }
          pod       = { imagePullSecrets = [{ name = "regcred" }] }
        }
      }
      && startswith(output.envoy_gateway_images[1], "mirror.example.com/docker.io/envoyproxy/envoy:")
      && yamldecode(split("---\n", local_file.gateway_class[0].content)[1]).spec.parametersRef.name == "langsmith-proxy"
    )
    error_message = "the Envoy proxy pods do not pull from the mirror, or the load balancer changed"
  }
  # The same URL can serve a new file after a version bump, so the digest has to rerun the step.
  assert {
    condition = (
      null_resource.install_gateway_api_crds[0].triggers.crds_url == "https://mirror.example.com/gateway-api.yaml"
      && null_resource.install_envoy_gateway_crds[0].triggers.crds_url == "https://mirror.example.com/envoy-gateway.yaml"
      && can(null_resource.install_gateway_api_crds[0].triggers.crds_sha256)
      && can(null_resource.install_envoy_gateway_crds[0].triggers.crds_sha256)
    )
    error_message = "the CRDs do not come from the mirror"
  }
}

run "ingress_mirrored_internal_load_balancer" {
  command = plan

  module {
    source = "./modules/ingress"
  }

  variables {
    load_balancer_type   = "internal"
    envoy_gateway_mirror = { image_registry = "mirror.example.com" }
  }

  assert {
    condition = yamldecode(split("---\n", local_file.gateway_class[0].content)[0]).spec.provider.kubernetes == {
      envoyService    = { annotations = { "networking.gke.io/load-balancer-type" = "Internal" } }
      envoyDeployment = { container = { image = output.envoy_gateway_images[1] } }
    }
    error_message = "a mirrored internal install lost the mirror image or the internal load balancer"
  }
}

# ── Root wiring ──────────────────────────────────────────────────────────────

run "root_mirrors_reach_the_modules" {
  command = plan

  variables {
    enable_langsmith_deployment                    = true
    install_cert_manager                           = true
    install_ingress                                = true
    keda_image_registry                            = "mirror.example.com:8443/team"
    keda_image_registry_keeps_source_host          = false
    cert_manager_image_registry                    = "mirror.example.com"
    envoy_gateway_image_registry                   = "us-central1-docker.pkg.dev/my-project/docker-hub"
    envoy_gateway_image_registry_keeps_source_host = false
  }

  assert {
    condition = (
      contains(output.addon_images.keda, "mirror.example.com:8443/team/kedacore/keda:2.14.0")
      && contains(output.addon_images.cert_manager, "mirror.example.com/quay.io/jetstack/cert-manager-controller:v1.14.4")
      && output.addon_images.envoy_gateway[0] == "us-central1-docker.pkg.dev/my-project/docker-hub/envoyproxy/gateway:v1.9.4"
    )
    error_message = "a registry input does not reach its add-on, or the source host is wrong"
  }
}

run "root_lists_no_images_for_add_ons_that_are_off" {
  command = plan

  variables {
    enable_langsmith_deployment = false
    install_cert_manager        = false
    install_ingress             = false
  }

  assert {
    condition     = length(flatten(values(output.addon_images))) == 0
    error_message = "addon_images lists an add-on that is not installed"
  }
}

run "root_rejects_invalid_mirrors" {
  command = plan

  variables {
    keda_image_registry                    = "https://mirror.example.com"
    keda_chart_repository                  = "mirror.example.com/charts"
    cert_manager_image_registry            = "mirror.example.com/"
    cert_manager_chart_repository_password = "fixture-not-a-real-secret"
    envoy_gateway_image_pull_secret_name   = "regcred"
    gateway_api_crds_url                   = "http://mirror.example.com/crds.yaml"
    envoy_gateway_crds_url                 = "mirror.example.com/crds.yaml"
  }

  expect_failures = [
    var.keda_image_registry,
    var.keda_chart_repository,
    var.cert_manager_image_registry,
    var.cert_manager_chart_repository_password,
    var.envoy_gateway_image_pull_secret_name,
    var.gateway_api_crds_url,
    var.envoy_gateway_crds_url,
  ]
}
