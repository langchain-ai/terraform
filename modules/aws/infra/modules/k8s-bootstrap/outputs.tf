output "langsmith_namespace" {
  description = "Kubernetes namespace where LangSmith is deployed"
  value       = kubernetes_namespace.langsmith.metadata[0].name
}

output "keda_release_name" {
  description = "Name of the KEDA Helm release. Plan tests assert on this because test assertions cannot reach resources inside nested modules."
  value       = helm_release.keda.name
}

output "addon_images" {
  description = "The images the add-ons this module installs pull, as the nodes see them: from the mirror when an add-on has one, from the project's own registry otherwise; an add-on that is not installed has an empty list. This is the list to push to a mirror, and what a plan shows the nodes pulling. The Envoy Gateway rate limit image is left out: this module does not turn rate limiting on, so no pod uses it."
  value = {
    keda = [
      for n in ["keda", "keda-metrics-apiserver", "keda-admission-webhooks"] :
      "${local.keda_mirror ? "${local.keda_registry}/kedacore" : "ghcr.io/kedacore"}/${n}:${local.keda_version}"
    ]
    cert_manager = !local.install_cert_manager ? [] : [
      for n in ["controller", "webhook", "cainjector", "startupapicheck", "acmesolver"] :
      "${local.cert_manager_mirror ? local.cert_manager_registry : "quay.io"}/jetstack/cert-manager-${n}:${local.cert_manager_version}"
    ]
    external_secrets = [
      "${local.external_secrets_mirror ? local.external_secrets_repository : "ghcr.io/external-secrets/external-secrets"}:v${local.external_secrets_version}"
    ]
    envoy_gateway = !var.enable_envoy_gateway ? [] : [
      "${local.envoy_gateway_mirror ? local.envoy_gateway_registry : "docker.io"}/envoyproxy/gateway:${local.envoy_gateway_version}",
      "${local.envoy_gateway_mirror ? local.envoy_gateway_registry : "docker.io"}/${lookup(local.envoy_proxy_default_images, local.envoy_gateway_version, "envoyproxy/envoy:unknown")}",
    ]
  }
}
