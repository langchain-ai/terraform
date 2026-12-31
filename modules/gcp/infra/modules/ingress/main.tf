# Ingress Module - Envoy Gateway (Gateway API)

#------------------------------------------------------------------------------
# Gateway API CRDs
#------------------------------------------------------------------------------
locals {
  # Gateway API standard channel. Envoy Gateway v1.9 needs Gateway API v1.6, and
  # the upstream upgrade order is Gateway API first, then Envoy Gateway.
  gateway_api_crds_url    = coalesce(var.gateway_api_crds_url, "https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml")
  gateway_api_crds_sha256 = "24d931f22abd8e40c973264319ead7cfa09d0fb7716b7ab1ee2ff174cb063a73"

  envoy_gateway_version = "v1.9.4"
  # The Envoy Gateway CRDs of that release, without the Gateway API CRDs.
  # Change the digest together with the version.
  envoy_gateway_crds_url    = coalesce(var.envoy_gateway_crds_url, "https://github.com/envoyproxy/gateway/releases/download/${local.envoy_gateway_version}/envoy-gateway-crds.yaml")
  envoy_gateway_crds_sha256 = "b339119f8f3a4046688fc96837b4129553f42c9998976913ef9dff25694d85cc"

  # The proxy image that each Envoy Gateway version uses by default.
  # Keyed by version, so a version bump without its image fails the plan.
  envoy_proxy_image = {
    "v1.9.4" = "envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"
  }[local.envoy_gateway_version]

  envoy_gateway_mirror_values = var.envoy_gateway_mirror.image_registry == "" ? {} : merge(
    { "global.imageRegistry" = var.envoy_gateway_mirror.image_registry },
    var.envoy_gateway_mirror.image_pull_secret_name == "" ? {} : { "global.imagePullSecrets[0].name" = var.envoy_gateway_mirror.image_pull_secret_name },
  )

  # Every kubectl provisioner in this module starts with this. Without it kubectl
  # uses whatever context the operator's kubeconfig happens to have selected,
  # which may be an unrelated cluster in another cloud, or nothing at all on a
  # first run - and it applies these resources there instead of failing. The
  # credentials go to a temp file that dies with the provisioner's shell, so the
  # operator's ~/.kube/config and current context are left untouched.
  # Deliberately no `set -e`: the scripts below tolerate some non-zero exits, so
  # only the credential fetch itself is fail-fast.
  kubectl_creds = <<-EOT
    KUBECONFIG="$(mktemp -t ls-kubeconfig.XXXXXX)"
    export KUBECONFIG
    trap 'rm -f "$KUBECONFIG"' EXIT
    gcloud container clusters get-credentials ${var.cluster_name} \
      --region ${var.region} --project ${var.project_id} --quiet || exit 1
  EOT

  # Defines apply_crds <url> <sha256>, which refuses a file that does not match its pinned digest.
  apply_crds = <<-EOT
    apply_crds() {
      crds="$(mktemp -t ls-crds.XXXXXX)"
      trap 'rm -f "$KUBECONFIG" "$crds"' EXIT
      curl -fsSL --retry 3 -o "$crds" "$1" || return 1
      sum="$( (shasum -a 256 "$crds" 2>/dev/null || sha256sum "$crds") | cut -d' ' -f1)"
      if [ "$sum" != "$2" ]; then
        echo "ERROR: $1 has sha256 $sum, expected $2" >&2
        return 1
      fi
      kubectl apply --server-side --force-conflicts -f "$crds"
    }
  EOT
}

resource "null_resource" "install_gateway_api_crds" {
  count = var.ingress_type == "envoy" ? 1 : 0

  # A new URL runs the step again, so an existing cluster gets the new CRDs.
  # A mirror can serve a new file at the same URL, so its digest is a trigger too.
  triggers = merge(
    { crds_url = local.gateway_api_crds_url },
    var.gateway_api_crds_url == "" ? {} : { crds_sha256 = local.gateway_api_crds_sha256 },
  )

  provisioner "local-exec" {
    # An environment variable, so the shell does not split a URL that contains "&".
    environment = { CRDS_URL = local.gateway_api_crds_url }
    command     = <<-EOT
      ${local.kubectl_creds}
      # Wait for API server to be accessible
      for i in {1..30}; do
        if kubectl cluster-info >/dev/null 2>&1; then
          break
        fi
        echo "Waiting for API server... ($i/30)"
        sleep 2
      done
      
      ${local.apply_crds}
      # Install Gateway API CRDs. Server-side apply with --force-conflicts takes
      # over the fields that an earlier client-side apply or Helm wrote.
      apply_crds "$CRDS_URL" ${local.gateway_api_crds_sha256}
    EOT
  }

}

# Helm installs CRDs only on the first install and never upgrades them, so a
# chart version bump alone leaves the old Envoy Gateway CRDs in place. This step
# applies the CRDs of the pinned release, and runs again when the version
# changes. Two of the CRDs are too large for a client-side apply.
resource "null_resource" "install_envoy_gateway_crds" {
  count = var.ingress_type == "envoy" ? 1 : 0

  triggers = merge(
    { crds_url = local.envoy_gateway_crds_url },
    var.envoy_gateway_crds_url == "" ? {} : { crds_sha256 = local.envoy_gateway_crds_sha256 },
  )

  provisioner "local-exec" {
    environment = { CRDS_URL = local.envoy_gateway_crds_url }
    command     = <<-EOT
      ${local.kubectl_creds}
      ${local.apply_crds}
      apply_crds "$CRDS_URL" ${local.envoy_gateway_crds_sha256}
    EOT
  }

  depends_on = [null_resource.install_gateway_api_crds]
}

#------------------------------------------------------------------------------
# Envoy Gateway
#------------------------------------------------------------------------------
# v1.9 supports Kubernetes 1.33 to 1.36. Upgrade from v1.2 in one step: stops on
# v1.8.0 to v1.8.3 or v1.9.0 break the controller or TLS listeners.
resource "helm_release" "envoy_gateway" {
  count = var.ingress_type == "envoy" ? 1 : 0

  name       = "envoy-gateway"
  repository = var.envoy_gateway_mirror.chart_repository
  # null keeps the fetch anonymous.
  repository_username = var.envoy_gateway_mirror.chart_repository_username != "" ? var.envoy_gateway_mirror.chart_repository_username : null
  repository_password = var.envoy_gateway_chart_repository_password != "" ? var.envoy_gateway_chart_repository_password : null
  chart               = "gateway-helm"
  version             = local.envoy_gateway_version
  namespace           = "envoy-gateway-system"
  create_namespace    = true

  dynamic "set" {
    for_each = local.envoy_gateway_mirror_values
    content {
      name  = set.key
      value = set.value
      type  = "string"
    }
  }

  # Control plane service (internal management only)
  set {
    name  = "service.type"
    value = "ClusterIP"
  }

  # The two CRD steps above own the CRDs. With the chart copy on, the chart also
  # adds a Gateway API admission policy.
  set {
    name  = "crds.enabled"
    value = "false"
  }

  # The module does not use zone-aware routing, and the control plane of a
  # private cluster may not reach the injector webhook port (9443).
  set {
    name  = "topologyInjector.enabled"
    value = "false"
  }

  wait    = true
  timeout = 600

  depends_on = [null_resource.install_gateway_api_crds, null_resource.install_envoy_gateway_crds]
}

#------------------------------------------------------------------------------
# Envoy Gateway Class
#------------------------------------------------------------------------------
locals {
  # An internal load balancer gets a private VPC address instead of a public one.
  # Envoy Gateway takes Service annotations from an EnvoyProxy that the
  # GatewayClass names in parametersRef; it comes first in the same file so it
  # exists when the GatewayClass is applied.
  envoy_proxy_internal = var.ingress_type == "envoy" && var.load_balancer_type == "internal"

  # The proxy pods take their image and pull Secret from the EnvoyProxy, not from the chart values.
  envoy_proxy_mirrored = var.ingress_type == "envoy" && var.envoy_gateway_mirror.image_registry != ""
  envoy_proxy_enabled  = local.envoy_proxy_internal || local.envoy_proxy_mirrored
  envoy_proxy_name     = local.envoy_proxy_internal ? "internal-load-balancer" : "langsmith-proxy"

  envoy_proxy_yaml = local.envoy_proxy_enabled ? yamlencode({
    apiVersion = "gateway.envoyproxy.io/v1alpha1"
    kind       = "EnvoyProxy"
    metadata = {
      name      = local.envoy_proxy_name
      namespace = "envoy-gateway-system"
    }
    spec = {
      provider = {
        type = "Kubernetes"
        kubernetes = merge(
          local.envoy_proxy_internal ? {
            envoyService = {
              annotations = {
                "networking.gke.io/load-balancer-type" = "Internal"
              }
            }
          } : {},
          local.envoy_proxy_mirrored ? {
            envoyDeployment = merge(
              { container = { image = "${var.envoy_gateway_mirror.image_registry}/${local.envoy_proxy_image}" } },
              var.envoy_gateway_mirror.image_pull_secret_name == "" ? {} : {
                pod = { imagePullSecrets = [{ name = var.envoy_gateway_mirror.image_pull_secret_name }] }
              },
            )
          } : {},
        )
      }
    }
  }) : ""

  gateway_class_yaml = var.ingress_type == "envoy" ? join("---\n", compact([local.envoy_proxy_yaml, yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "GatewayClass"
    metadata = {
      name = "envoy-gateway-class"
    }
    spec = merge(
      { controllerName = "gateway.envoyproxy.io/gatewayclass-controller" },
      local.envoy_proxy_enabled ? {
        parametersRef = {
          group     = "gateway.envoyproxy.io"
          kind      = "EnvoyProxy"
          name      = local.envoy_proxy_name
          namespace = "envoy-gateway-system"
        }
      } : {},
    )
  })])) : ""
}

resource "local_file" "gateway_class" {
  count    = var.ingress_type == "envoy" ? 1 : 0
  filename = "${path.module}/gateway-class.yaml"
  content  = local.gateway_class_yaml
}

resource "null_resource" "apply_gateway_class" {
  count = var.ingress_type == "envoy" ? 1 : 0

  triggers = {
    gateway_class_content = local_file.gateway_class[0].content
    envoy_gateway_ready   = helm_release.envoy_gateway[0].status
  }

  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl_creds}
      # Wait for Gateway API CRDs to be available
      for i in {1..30}; do
        if kubectl get crd gatewayclasses.gateway.networking.k8s.io >/dev/null 2>&1; then
          break
        fi
        echo "Waiting for Gateway API CRDs... ($i/30)"
        sleep 2
      done
      
      # Apply the GatewayClass
      kubectl apply -f ${local_file.gateway_class[0].filename}
    EOT
  }

  depends_on = [null_resource.install_gateway_api_crds, helm_release.envoy_gateway, local_file.gateway_class]
}

#------------------------------------------------------------------------------
# Envoy Gateway Resource
#------------------------------------------------------------------------------
locals {
  # Gateway API rejects hostname: "" but treats an absent hostname as "match any
  # host", which is what a deployment reached by IP needs. Merge the key in only
  # when there is a domain to put in it.
  gateway_listener_hostname = var.langsmith_domain != "" ? { hostname = var.langsmith_domain } : {}

  # Port 80 carries the ACME challenge for Let's Encrypt, and is the only
  # entrypoint when no certificate source is configured.
  gateway_http_listener_enabled = var.tls_certificate_source != "existing"

  # The HTTPS listener references var.tls_secret_name, which nothing creates when
  # tls_certificate_source = "none". Declaring it anyway leaves a listener that
  # can never be programmed, so omit it instead.
  gateway_https_listener_enabled = var.tls_certificate_source != "none"

  gateway_yaml = var.ingress_type == "envoy" ? yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "Gateway"
    metadata = {
      name      = var.gateway_name
      namespace = "envoy-gateway-system"
      annotations = var.tls_certificate_source == "letsencrypt" ? {
        "cert-manager.io/cluster-issuer" = "letsencrypt-prod"
      } : {}
    }
    spec = {
      gatewayClassName = "envoy-gateway-class"
      listeners = concat(
        local.gateway_http_listener_enabled ? [merge({
          name     = "http"
          protocol = "HTTP"
          port     = 80
          allowedRoutes = {
            namespaces = {
              from = "All"
            }
          }
        }, local.gateway_listener_hostname)] : [],
        local.gateway_https_listener_enabled ? [merge({
          name     = "https"
          protocol = "HTTPS"
          port     = 443
          tls = {
            mode = "Terminate"
            certificateRefs = [{
              name      = var.tls_secret_name
              kind      = "Secret"
              namespace = var.langsmith_namespace
            }]
          }
          allowedRoutes = {
            namespaces = {
              from = "All"
            }
          }
        }, local.gateway_listener_hostname)] : []
      )
    }
  }) : ""
}

resource "local_file" "gateway" {
  count    = var.ingress_type == "envoy" ? 1 : 0
  filename = "${path.module}/gateway.yaml"
  content  = local.gateway_yaml
}

resource "null_resource" "apply_gateway" {
  count = var.ingress_type == "envoy" ? 1 : 0

  triggers = {
    gateway_content     = local_file.gateway[0].content
    gateway_class_ready = null_resource.apply_gateway_class[0].id
  }

  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl_creds}
      # Wait for Gateway CRD to be available
      for i in {1..30}; do
        if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
          break
        fi
        echo "Waiting for Gateway CRD... ($i/30)"
        sleep 2
      done
      
      # Apply the Gateway
      kubectl apply -f ${local_file.gateway[0].filename}
    EOT
  }

  depends_on = [null_resource.apply_gateway_class, local_file.gateway]
}

#------------------------------------------------------------------------------
# Gateway delete on destroy
#------------------------------------------------------------------------------
# Envoy Gateway gives the Gateway a LoadBalancer Service. Without this step,
# terraform destroy removes the Envoy Gateway release and the GKE cluster while
# that Service still holds a Google Cloud load balancer, and GKE can leave load
# balancer resources and k8s-* firewall rules on the VPC. GKE recommends that
# you delete LoadBalancer Services before the cluster. This step deletes the
# Gateway and waits for the Service to go, before the release and the cluster
# are destroyed. GKE can still leave the shared k8s-<cluster-id>-node-http-hc
# rule, so TEARDOWN.md tells the operator to check for it.
#
# The step is not on apply_gateway, because a Gateway change replaces that
# resource. A destroy step there would delete the Gateway and release its IP on
# each change. These triggers change only with the project, the region, the
# cluster name, or the Gateway name.
#
# A destroy provisioner can read only self, so the triggers hold the cluster
# coordinates. The step exits 0 when the cluster is already gone, and
# on_failure = continue stops a kubectl error from blocking the destroy.
resource "null_resource" "delete_gateway_on_destroy" {
  count = var.ingress_type == "envoy" ? 1 : 0

  triggers = {
    project_id   = var.project_id
    region       = var.region
    cluster_name = var.cluster_name
    gateway_name = var.gateway_name
  }

  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = <<-EOT
      KUBECONFIG="$(mktemp -t ls-kubeconfig.XXXXXX)"
      export KUBECONFIG
      trap 'rm -f "$KUBECONFIG"' EXIT
      if ! gcloud container clusters get-credentials ${self.triggers.cluster_name} \
        --region ${self.triggers.region} --project ${self.triggers.project_id} --quiet; then
        echo "Cluster ${self.triggers.cluster_name} is not reachable. Skipping the Gateway delete."
        exit 0
      fi
      kubectl delete gateway ${self.triggers.gateway_name} -n envoy-gateway-system \
        --ignore-not-found --timeout=120s || true
      # Envoy Gateway deletes the proxy Service. GKE removes the Service only
      # after it deletes the load balancer.
      i=0
      while [ "$i" -lt 60 ]; do
        if ! SVC=$(kubectl get svc -n envoy-gateway-system \
          -l gateway.envoyproxy.io/owning-gateway-name=${self.triggers.gateway_name} \
          -o name 2>/dev/null); then
          echo "WARNING: cannot list the Gateway Services. See TEARDOWN.md."
          exit 0
        fi
        if [ -z "$SVC" ]; then
          exit 0
        fi
        i=$((i + 1))
        echo "Waiting for the Gateway LoadBalancer Service to go... ($i/60)"
        sleep 5
      done
      echo "WARNING: the Gateway LoadBalancer Service is still present. See TEARDOWN.md."
    EOT
  }

  depends_on = [helm_release.envoy_gateway, null_resource.apply_gateway]
}

#------------------------------------------------------------------------------
# ReferenceGrant for cross-namespace secret access
#------------------------------------------------------------------------------
locals {
  reference_grant_yaml = var.ingress_type == "envoy" && var.tls_certificate_source == "letsencrypt" ? yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1beta1"
    kind       = "ReferenceGrant"
    metadata = {
      name      = "allow-tls-secret-from-envoy-gateway"
      namespace = var.langsmith_namespace
    }
    spec = {
      from = [{
        group     = "gateway.networking.k8s.io"
        kind      = "Gateway"
        namespace = "envoy-gateway-system"
      }]
      to = [{
        group = ""
        kind  = "Secret"
        name  = var.tls_secret_name
      }]
    }
  }) : ""
}

resource "local_file" "reference_grant" {
  count    = var.ingress_type == "envoy" && var.tls_certificate_source == "letsencrypt" ? 1 : 0
  filename = "${path.module}/reference-grant.yaml"
  content  = local.reference_grant_yaml
}

resource "null_resource" "apply_reference_grant" {
  count = var.ingress_type == "envoy" && var.tls_certificate_source == "letsencrypt" ? 1 : 0

  triggers = {
    reference_grant_content = local_file.reference_grant[0].content
  }

  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl_creds}
      # Wait for ReferenceGrant CRD to be available
      for i in {1..30}; do
        if kubectl get crd referencegrants.gateway.networking.k8s.io >/dev/null 2>&1; then
          break
        fi
        echo "Waiting for ReferenceGrant CRD... ($i/30)"
        sleep 2
      done
      
      # Apply the ReferenceGrant
      kubectl apply -f ${local_file.reference_grant[0].filename}
    EOT
  }

  depends_on = [null_resource.install_gateway_api_crds, local_file.reference_grant, null_resource.apply_gateway]
}

#------------------------------------------------------------------------------
# Get external IP from data plane service
#------------------------------------------------------------------------------
resource "null_resource" "get_external_ip" {
  count = var.ingress_type == "envoy" ? 1 : 0

  triggers = {
    gateway_ready = null_resource.apply_gateway[0].id
  }

  provisioner "local-exec" {
    command = <<-EOT
      ${local.kubectl_creds}
      # Wait for Envoy proxy service to have external IP
      # The Envoy proxy service is created by Envoy Gateway for each Gateway resource
      for i in {1..60}; do
        # Find the Envoy proxy service using label selector
        IP=$(kubectl get svc -n envoy-gateway-system \
          -l gateway.envoyproxy.io/owning-gateway-name=${var.gateway_name},app.kubernetes.io/component=proxy \
          -o jsonpath='{.items[0].status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
        if [ -n "$IP" ] && [ "$IP" != "null" ]; then
          echo "$IP" > ${path.module}/external-ip.txt
          exit 0
        fi
        echo "Waiting for external IP... ($i/60)"
        sleep 5
      done
      echo "WARNING: External IP not available yet" > ${path.module}/external-ip.txt
    EOT
  }

  depends_on = [null_resource.apply_gateway]
}

data "local_file" "external_ip" {
  count      = var.ingress_type == "envoy" ? 1 : 0
  filename   = "${path.module}/external-ip.txt"
  depends_on = [null_resource.get_external_ip]
}

#------------------------------------------------------------------------------
# HTTPRoute - Managed by Helm
#------------------------------------------------------------------------------
# HTTPRoute is created by the LangSmith Helm chart when gateway.enabled=true
# Terraform only manages the Gateway resource (infrastructure-level)
