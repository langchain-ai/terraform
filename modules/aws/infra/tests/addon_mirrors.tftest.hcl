# Optional mirrors for the add-ons Terraform installs (KEDA, cert-manager, External
# Secrets Operator, Envoy Gateway), asserted in both directions: with the inputs empty
# nothing changes, and with them set each chart gets the values it composes its image
# references from. The child-module runs swap in k8s-bootstrap so the helm_release
# resources are reachable; the root runs prove the inputs reach it and that a bad
# value fails at plan. mock_provider means no cloud credentials, no state, no API calls.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  # Fixtures for the child module (k8s-bootstrap) ...
  postgres_connection_url = "postgresql://fixture:fixture@db.example.internal:5432/langsmith"
  redis_connection_url    = "redis://fixture@cache.example.internal:6379"
  eso_irsa_role_arn       = "arn:aws:iam::123456789012:role/fixture-eso"
  cluster_name            = "fixture-cluster"
  # ... and for the root.
  name_prefix         = "plantest"
  postgres_password   = "fixture-not-a-real-secret-Aa1"
  redis_auth_token    = "fixture-not-a-real-token-0123456789"
  acm_certificate_arn = "arn:aws:acm:us-east-2:123456789012:certificate/00000000-0000-0000-0000-000000000000"
}

# ── Off by default: every add-on pulls from its own registry and chart repository ──

run "no_mirror_changes_nothing" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway   = true
    tls_certificate_source = "letsencrypt"
    letsencrypt_email      = "ops@example.com"
  }

  assert {
    condition = alltrue([
      helm_release.keda.repository == "https://kedacore.github.io/charts",
      helm_release.cert_manager[0].repository == "https://charts.jetstack.io",
      helm_release.external_secrets.repository == "https://charts.external-secrets.io",
      helm_release.envoy_gateway[0].repository == "oci://docker.io/envoyproxy",
    ])
    error_message = "Without a mirror, an add-on chart does not come from its project's own repository"
  }

  assert {
    condition = alltrue([
      helm_release.keda.repository_username == null,
      helm_release.cert_manager[0].repository_username == null,
      helm_release.external_secrets.repository_username == null,
      helm_release.envoy_gateway[0].repository_username == null,
    ])
    error_message = "Without a chart login, a chart is fetched with a username"
  }

  # None of the mirror values is set: no registry, repository or pull Secret.
  assert {
    condition = length(flatten([
      for r in [helm_release.keda, helm_release.cert_manager[0], helm_release.external_secrets, helm_release.envoy_gateway[0]] :
      [for s in r.set : s.name if can(regex("(?i)registry|imagePullSecrets|image\\.repository|pullSecrets|envoyProxy", s.name))]
    ])) == 0
    error_message = "A mirror value is set on an add-on release without a mirror"
  }

  # An existing install plans no change: the Gateway resource keeps its one trigger.
  assert {
    condition     = length(terraform_data.envoy_gateway_resource[0].triggers_replace) == 1
    error_message = "Without a proxy mirror the Envoy Gateway resource has an extra trigger, so an existing install would replace it"
  }

  assert {
    condition     = length(terraform_data.letsencrypt_cluster_issuer[0].triggers_replace) == 1
    error_message = "Without a pull Secret the HTTP-01 issuer has an extra trigger, so an existing install would replace it"
  }

  assert {
    condition = jsonencode(output.addon_images) == jsonencode({
      keda             = ["ghcr.io/kedacore/keda:2.19.0", "ghcr.io/kedacore/keda-metrics-apiserver:2.19.0", "ghcr.io/kedacore/keda-admission-webhooks:2.19.0"]
      cert_manager     = ["quay.io/jetstack/cert-manager-controller:v1.20.0", "quay.io/jetstack/cert-manager-webhook:v1.20.0", "quay.io/jetstack/cert-manager-cainjector:v1.20.0", "quay.io/jetstack/cert-manager-startupapicheck:v1.20.0", "quay.io/jetstack/cert-manager-acmesolver:v1.20.0"]
      external_secrets = ["ghcr.io/external-secrets/external-secrets:v2.1.0"]
      envoy_gateway    = ["docker.io/envoyproxy/gateway:v1.9.4", "docker.io/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"]
    })
    error_message = "The default add-on images are not the ones the charts pull"
  }
}

# ── A mirror that keeps the source host: <registry>/<source host>/<path> ──

run "mirror_keeping_the_source_host" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway   = true
    tls_certificate_source = "letsencrypt"
    letsencrypt_email      = "ops@example.com"
    addon_mirrors = {
      keda = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = "regcred"
        chart_repository                 = "oci://mirror.example.com/charts"
        chart_repository_username        = "puller"
      }
      cert_manager = {
        image_registry                   = "mirror.example.com:8443/team"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = "regcred"
        chart_repository                 = "https://mirror.example.com/helm/jetstack"
        chart_repository_username        = ""
      }
      external_secrets = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = "regcred"
        chart_repository                 = "https://charts.external-secrets.io"
        chart_repository_username        = ""
      }
      envoy_gateway = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = "regcred"
        chart_repository                 = "oci://mirror.example.com/charts"
        chart_repository_username        = ""
      }
    }
    keda_chart_repository_password = "fixture-token"
  }

  # KEDA sets a registry per image, and its default carries ghcr.io.
  assert {
    condition = alltrue([
      for k in ["image.keda.registry", "image.metricsApiServer.registry", "image.webhooks.registry"] :
      anytrue([for s in helm_release.keda.set : s.name == k && s.value == "mirror.example.com/ghcr.io"])
    ])
    error_message = "KEDA's three image registries are not <mirror>/ghcr.io"
  }

  assert {
    condition     = anytrue([for s in helm_release.keda.set : s.name == "imagePullSecrets[0].name" && s.value == "regcred"])
    error_message = "KEDA does not pull with the Secret"
  }

  assert {
    condition     = helm_release.keda.repository == "oci://mirror.example.com/charts" && helm_release.keda.repository_username == "puller" && helm_release.keda.repository_password == "fixture-token"
    error_message = "KEDA's chart does not come from the mirror with its login"
  }

  # cert-manager takes one imageRegistry, with a port and a path.
  assert {
    condition     = anytrue([for s in helm_release.cert_manager[0].set : s.name == "imageRegistry" && s.value == "mirror.example.com:8443/team/quay.io"])
    error_message = "cert-manager's imageRegistry is not <mirror>/quay.io"
  }

  assert {
    condition     = anytrue([for s in helm_release.cert_manager[0].set : s.name == "global.imagePullSecrets[0].name" && s.value == "regcred"])
    error_message = "cert-manager does not pull with the Secret"
  }

  assert {
    condition     = helm_release.cert_manager[0].repository == "https://mirror.example.com/helm/jetstack" && helm_release.cert_manager[0].repository_username == null
    error_message = "cert-manager's chart does not come from the mirror, anonymously"
  }

  # External Secrets takes a full repository per image.
  assert {
    condition = alltrue([
      for k in ["image.repository", "webhook.image.repository", "certController.image.repository"] :
      anytrue([for s in helm_release.external_secrets.set : s.name == k && s.value == "mirror.example.com/ghcr.io/external-secrets/external-secrets"])
    ])
    error_message = "External Secrets' three repositories are not <mirror>/ghcr.io/external-secrets/external-secrets"
  }

  # The pull Secret goes through the chart-wide key: External Secrets has three Deployments
  # and the per-chart key reaches only the first of them.
  assert {
    condition     = anytrue([for s in helm_release.external_secrets.set : s.name == "global.imagePullSecrets[0].name" && s.value == "regcred"]) && !anytrue([for s in helm_release.external_secrets.set : s.name == "imagePullSecrets[0].name"])
    error_message = "External Secrets does not pass the pull Secret through global.imagePullSecrets, so its webhook and cert controller would not get it"
  }

  # A Secret name must stay a string, whatever it looks like.
  assert {
    condition = alltrue([
      for r in [helm_release.keda, helm_release.cert_manager[0], helm_release.external_secrets, helm_release.envoy_gateway[0]] :
      alltrue([for s in r.set : s.type == "string" if can(regex("(?i)registry|imagePullSecrets|image\\.repository", s.name))])
    ])
    error_message = "A mirror value is not typed as a string, so a numeric-looking Secret name would reach the chart as a number"
  }

  # cert-manager creates the HTTP-01 solver pod in the Challenge's namespace from the issuer's
  # pod template, so the Secret has to be on the issuer too, and a change reapplies it.
  assert {
    condition     = length(terraform_data.letsencrypt_cluster_issuer[0].triggers_replace) == 2 && yamldecode(terraform_data.letsencrypt_cluster_issuer[0].triggers_replace[1]).podTemplate.spec.imagePullSecrets[0].name == "regcred"
    error_message = "The HTTP-01 issuer does not give the solver pod the pull Secret"
  }

  # Both the apply and the delete select the cluster Terraform manages (the script checks the
  # selection), so the issuer has to record which cluster that is.
  assert {
    condition     = terraform_data.letsencrypt_cluster_issuer[0].input.cluster_name == "fixture-cluster" && terraform_data.letsencrypt_cluster_issuer[0].input.region == var.region
    error_message = "The HTTP-01 issuer does not record its cluster, so its delete cannot select it"
  }

  # Envoy Gateway: the registry for the controller, a full reference for the proxy.
  assert {
    condition     = anytrue([for s in helm_release.envoy_gateway[0].set : s.name == "global.imageRegistry" && s.value == "mirror.example.com/docker.io"])
    error_message = "Envoy Gateway's global.imageRegistry is not <mirror>/docker.io"
  }

  # The proxy image and its pull Secret are set on the EnvoyProxy this module applies: the
  # EnvoyProxy that the GatewayClass points at replaces the chart's proxy defaults, so a
  # chart value would never reach the proxy pods.
  assert {
    condition     = yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.container.image == "mirror.example.com/docker.io/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"
    error_message = "The EnvoyProxy does not carry the mirror's copy of the proxy image"
  }

  assert {
    condition     = yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.pod.imagePullSecrets[0].name == "regcred"
    error_message = "The EnvoyProxy does not pull with the Secret"
  }

  assert {
    condition     = yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyService.type == "ClusterIP"
    error_message = "The EnvoyProxy lost its ClusterIP service type"
  }

  assert {
    condition     = anytrue([for s in helm_release.envoy_gateway[0].set : s.name == "global.imagePullSecrets[0].name" && s.value == "regcred"])
    error_message = "The Envoy Gateway controller does not pull with the Secret"
  }

  # The chart's proxy values would be ignored, so none is set.
  assert {
    condition     = length([for s in helm_release.envoy_gateway[0].set : s.name if can(regex("envoyProxy", s.name))]) == 0
    error_message = "A chart value sets the Envoy proxy, which the EnvoyProxy replaces"
  }

  assert {
    condition = alltrue([
      output.addon_images.keda[0] == "mirror.example.com/ghcr.io/kedacore/keda:2.19.0",
      output.addon_images.cert_manager[4] == "mirror.example.com:8443/team/quay.io/jetstack/cert-manager-acmesolver:v1.20.0",
      output.addon_images.external_secrets[0] == "mirror.example.com/ghcr.io/external-secrets/external-secrets:v2.1.0",
      output.addon_images.envoy_gateway[0] == "mirror.example.com/docker.io/envoyproxy/gateway:v1.9.4",
      output.addon_images.envoy_gateway[1] == "mirror.example.com/docker.io/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994",
    ])
    error_message = "The addon_images output does not list what the mirrored charts pull"
  }
}

# ── A mirror that drops the source host, as a proxy repository serves it ──

run "mirror_dropping_the_source_host" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway   = true
    tls_certificate_source = "letsencrypt"
    letsencrypt_email      = "ops@example.com"
    addon_mirrors = {
      keda = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = false
        image_pull_secret_name           = ""
        chart_repository                 = "https://kedacore.github.io/charts"
        chart_repository_username        = ""
      }
      cert_manager = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = false
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.jetstack.io"
        chart_repository_username        = ""
      }
      external_secrets = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = false
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.external-secrets.io"
        chart_repository_username        = ""
      }
      envoy_gateway = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = false
        image_pull_secret_name           = ""
        chart_repository                 = "oci://docker.io/envoyproxy"
        chart_repository_username        = ""
      }
    }
  }

  assert {
    condition = alltrue([
      anytrue([for s in helm_release.keda.set : s.name == "image.keda.registry" && s.value == "mirror.example.com"]),
      anytrue([for s in helm_release.cert_manager[0].set : s.name == "imageRegistry" && s.value == "mirror.example.com"]),
      anytrue([for s in helm_release.external_secrets.set : s.name == "image.repository" && s.value == "mirror.example.com/external-secrets/external-secrets"]),
      anytrue([for s in helm_release.envoy_gateway[0].set : s.name == "global.imageRegistry" && s.value == "mirror.example.com"]),
      yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.container.image == "mirror.example.com/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994",
    ])
    error_message = "A mirror that drops the source host does not get the registry without the source host"
  }

  # No pull Secret was named, so none is set.
  assert {
    condition = length(flatten([
      for r in [helm_release.keda, helm_release.cert_manager[0], helm_release.external_secrets, helm_release.envoy_gateway[0]] :
      [for s in r.set : s.name if can(regex("(?i)imagePullSecrets|pullSecrets", s.name))]
    ])) == 0
    error_message = "A pull Secret is set although none was named"
  }

  assert {
    condition = alltrue([
      output.addon_images.keda[2] == "mirror.example.com/kedacore/keda-admission-webhooks:2.19.0",
      output.addon_images.cert_manager[0] == "mirror.example.com/jetstack/cert-manager-controller:v1.20.0",
      output.addon_images.external_secrets[0] == "mirror.example.com/external-secrets/external-secrets:v2.1.0",
      output.addon_images.envoy_gateway[0] == "mirror.example.com/envoyproxy/gateway:v1.9.4",
    ])
    error_message = "The addon_images output does not list the images without the source host"
  }
}

# ── A registry with a path is not doubled, in either layout ──

run "envoy_proxy_image_with_a_registry_path_is_not_doubled" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway = true
    addon_mirrors = {
      keda = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://kedacore.github.io/charts"
        chart_repository_username        = ""
      }
      cert_manager = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.jetstack.io"
        chart_repository_username        = ""
      }
      external_secrets = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.external-secrets.io"
        chart_repository_username        = ""
      }
      envoy_gateway = {
        image_registry                   = "nexus.example.com:8443/mirror"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "oci://docker.io/envoyproxy"
        chart_repository_username        = ""
      }
    }
  }

  assert {
    condition     = yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.container.image == "nexus.example.com:8443/mirror/docker.io/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"
    error_message = "A registry with a path, keeping the source host, does not give <registry>/docker.io/envoyproxy/envoy"
  }

  assert {
    condition     = anytrue([for s in helm_release.envoy_gateway[0].set : s.name == "global.imageRegistry" && s.value == "nexus.example.com:8443/mirror/docker.io"])
    error_message = "The controller registry is not <registry>/docker.io"
  }

  # No pull Secret was named, so the EnvoyProxy sets no pod.
  assert {
    condition     = !can(yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.pod)
    error_message = "The EnvoyProxy sets a pull Secret that was not named"
  }
}

run "envoy_proxy_image_with_a_registry_path_not_keeping_the_host_is_not_doubled" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway = true
    addon_mirrors = {
      keda = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://kedacore.github.io/charts"
        chart_repository_username        = ""
      }
      cert_manager = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.jetstack.io"
        chart_repository_username        = ""
      }
      external_secrets = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.external-secrets.io"
        chart_repository_username        = ""
      }
      envoy_gateway = {
        image_registry                   = "nexus.example.com:8443/mirror"
        image_registry_keeps_source_host = false
        image_pull_secret_name           = ""
        chart_repository                 = "oci://docker.io/envoyproxy"
        chart_repository_username        = ""
      }
    }
  }

  assert {
    condition     = yamldecode(terraform_data.envoy_gateway_resource[0].triggers_replace[1]).spec.provider.kubernetes.envoyDeployment.container.image == "nexus.example.com:8443/mirror/envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"
    error_message = "A registry with a path, dropping the source host, does not give <registry>/envoyproxy/envoy"
  }

  assert {
    condition     = anytrue([for s in helm_release.envoy_gateway[0].set : s.name == "global.imageRegistry" && s.value == "nexus.example.com:8443/mirror"])
    error_message = "The controller registry is not the registry itself"
  }
}

# ── A mirror for one add-on leaves the others alone, and an add-on that is not installed
# ── takes no part: cert-manager is installed only with Let's Encrypt or an IRSA role.

run "one_add_on_mirrored_cert_manager_not_installed" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway = false
    addon_mirrors = {
      keda = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://kedacore.github.io/charts"
        chart_repository_username        = ""
      }
      cert_manager = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.jetstack.io"
        chart_repository_username        = ""
      }
      external_secrets = {
        image_registry                   = ""
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "https://charts.external-secrets.io"
        chart_repository_username        = ""
      }
      envoy_gateway = {
        image_registry                   = "mirror.example.com"
        image_registry_keeps_source_host = true
        image_pull_secret_name           = ""
        chart_repository                 = "oci://docker.io/envoyproxy"
        chart_repository_username        = ""
      }
    }
  }

  assert {
    condition     = length(helm_release.cert_manager) == 0 && length(helm_release.envoy_gateway) == 0
    error_message = "cert-manager and Envoy Gateway are installed although neither was asked for"
  }

  assert {
    condition     = anytrue([for s in helm_release.keda.set : s.name == "image.keda.registry"])
    error_message = "KEDA ignores its mirror"
  }

  # addon_images lists what the nodes will pull, so an add-on that is not installed is empty.
  assert {
    condition     = length(output.addon_images.cert_manager) == 0 && length(output.addon_images.envoy_gateway) == 0 && length(output.addon_images.keda) == 3 && length(output.addon_images.external_secrets) == 1
    error_message = "addon_images lists images for an add-on that is not installed"
  }

  assert {
    condition     = length([for s in helm_release.external_secrets.set : s.name if can(regex("(?i)image\\.repository", s.name))]) == 0
    error_message = "External Secrets takes a mirror that was not set"
  }
}

# ── The CRD files: a mirror URL replaces the download, the sha256 stays ──

run "crd_urls_can_come_from_a_mirror_and_keep_their_digest" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    enable_envoy_gateway   = true
    gateway_api_crds_url   = "https://mirror.example.com/files/gateway-api-standard-install.yaml"
    envoy_gateway_crds_url = "https://mirror.example.com/files/envoy-gateway-crds.yaml"
  }

  assert {
    condition = alltrue([
      terraform_data.gateway_api_crds[0].triggers_replace[0] == "https://mirror.example.com/files/gateway-api-standard-install.yaml",
      terraform_data.envoy_gateway_crds[0].triggers_replace[0] == "https://mirror.example.com/files/envoy-gateway-crds.yaml",
    ])
    error_message = "The CRD steps do not download from the mirror URLs"
  }

  assert {
    condition = alltrue([
      terraform_data.gateway_api_crds[0].triggers_replace[1] == "24d931f22abd8e40c973264319ead7cfa09d0fb7716b7ab1ee2ff174cb063a73",
      terraform_data.envoy_gateway_crds[0].triggers_replace[1] == "b339119f8f3a4046688fc96837b4129553f42c9998976913ef9dff25694d85cc",
    ])
    error_message = "A mirrored CRD file is no longer checked against the pinned sha256"
  }
}

# ── The root: the inputs reach the module, and a bad value fails at plan ──

run "root_inputs_reach_the_add_on_releases" {
  command = plan

  variables {
    tls_certificate_source                         = "letsencrypt"
    letsencrypt_email                              = "ops@example.com"
    keda_image_registry                            = "mirror.example.com"
    cert_manager_image_registry                    = "mirror.example.com"
    external_secrets_image_registry                = "mirror.example.com"
    envoy_gateway_image_registry                   = "mirror.example.com"
    envoy_gateway_image_registry_keeps_source_host = false
  }

  assert {
    condition = alltrue([
      output.addon_images.keda[0] == "mirror.example.com/ghcr.io/kedacore/keda:2.19.0",
      output.addon_images.cert_manager[0] == "mirror.example.com/quay.io/jetstack/cert-manager-controller:v1.20.0",
      output.addon_images.external_secrets[0] == "mirror.example.com/ghcr.io/external-secrets/external-secrets:v2.1.0",
      output.addon_images.envoy_gateway[0] == "mirror.example.com/envoyproxy/gateway:v1.9.4",
    ])
    error_message = "The root's mirror inputs do not reach the add-on releases"
  }
}

run "root_without_mirrors_lists_the_public_images" {
  command = plan

  assert {
    condition     = output.addon_images.keda[0] == "ghcr.io/kedacore/keda:2.19.0" && output.addon_images.envoy_gateway[0] == "docker.io/envoyproxy/gateway:v1.9.4"
    error_message = "Without mirrors the root does not list the public images"
  }
}

run "registry_with_a_scheme_is_rejected" {
  command = plan

  variables {
    keda_image_registry = "https://mirror.example.com"
  }

  expect_failures = [var.keda_image_registry]
}

run "registry_with_a_trailing_slash_is_rejected" {
  command = plan

  variables {
    envoy_gateway_image_registry = "mirror.example.com/"
  }

  expect_failures = [var.envoy_gateway_image_registry]
}

run "bare_registry_name_without_a_dot_or_port_is_rejected" {
  command = plan

  variables {
    cert_manager_image_registry = "nexus"
  }

  expect_failures = [var.cert_manager_image_registry]
}

run "pull_secret_without_a_registry_is_rejected" {
  command = plan

  variables {
    external_secrets_image_pull_secret_name = "regcred"
  }

  expect_failures = [var.external_secrets_image_pull_secret_name]
}

run "chart_login_needs_both_halves" {
  command = plan

  variables {
    keda_chart_repository_username = "puller"
  }

  expect_failures = [var.keda_chart_repository_password]
}

run "chart_repository_with_a_trailing_slash_is_rejected" {
  command = plan

  variables {
    cert_manager_chart_repository = "https://mirror.example.com/helm/"
  }

  expect_failures = [var.cert_manager_chart_repository]
}

run "chart_repository_without_a_scheme_is_rejected" {
  command = plan

  variables {
    envoy_gateway_chart_repository = "mirror.example.com/charts"
  }

  expect_failures = [var.envoy_gateway_chart_repository]
}

run "crd_url_over_plain_http_is_rejected" {
  command = plan

  variables {
    gateway_api_crds_url = "http://mirror.example.com/standard-install.yaml"
  }

  expect_failures = [var.gateway_api_crds_url]
}

# ── The HTTP-01 issuer needs to know its cluster ──

run "http01_issuer_without_a_cluster_is_refused" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  variables {
    cluster_name           = ""
    tls_certificate_source = "letsencrypt"
    letsencrypt_email      = "ops@example.com"
  }

  expect_failures = [terraform_data.letsencrypt_cluster_issuer]
}
