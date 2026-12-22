# k8s-bootstrap: Provisions supporting Kubernetes resources for LangSmith.
# Creates the namespace, database/cache secrets, KEDA, and cert-manager.
# The LangSmith Helm chart itself is deployed separately via aws/helm/scripts/deploy.sh.
#
# Providers (kubernetes, helm, aws) are inherited from the root module — do not
# define provider blocks here. See:
# https://developer.hashicorp.com/terraform/language/modules/develop/providers

# ── Namespace ────────────────────────────────────────────────────────────────

resource "kubernetes_namespace" "langsmith" {
  metadata {
    name = var.namespace
    labels = {
      app        = "langsmith"
      managed-by = "terraform"
    }
  }
}

# ── Kubernetes Secrets ───────────────────────────────────────────────────────

resource "kubernetes_secret" "postgres" {
  metadata {
    name      = "langsmith-postgres"
    namespace = kubernetes_namespace.langsmith.metadata[0].name
  }
  # The chart reads connection_url directly. Updating data does not restart
  # LangSmith pods. Restart the Helm release's deployments after apply so their
  # pods load the new URL.
  data = {
    connection_url = var.postgres_connection_url
  }
  type = "Opaque"
}

resource "kubernetes_secret" "redis" {
  metadata {
    name      = "langsmith-redis"
    namespace = kubernetes_namespace.langsmith.metadata[0].name
  }
  data = {
    connection_url = var.redis_connection_url
  }
  type = "Opaque"
}

# ── Add-on mirrors ───────────────────────────────────────────────────────────
# Optional: images and charts from a registry you control (the root module's add-on
# mirror variables). With everything empty, every release below is unchanged.
#
# Each chart composes its image references its own way, so each gets its own values:
# - KEDA sets a registry per image; its default is ghcr.io, so a mirror that keeps the
#   source host is <registry>/ghcr.io.
# - cert-manager takes one imageRegistry (and keeps the jetstack namespace).
# - External Secrets takes a full repository per image, host included.
# - Envoy Gateway takes global.imageRegistry for the controller, certgen and rate limit
#   images, and a full reference for the Envoy proxy, whose default the controller
#   picks itself. The proxy default of each pinned version is in
#   local.envoy_proxy_default_images, and the release refuses a mirror without it.
locals {
  mirror = var.addon_mirrors

  # The chart versions below. Each chart's image tag is its appVersion, which the three
  # projects keep equal to the chart version (External Secrets prefixes a "v").
  keda_version             = "2.19.0"
  cert_manager_version     = "v1.20.0"
  external_secrets_version = "2.1.0"

  # cert-manager creates the HTTP-01 solver pod in the namespace of the Challenge and takes
  # its pull Secrets from the solver's pod template, not from the chart, so the issuer
  # carries the Secret. It has to exist under this name in each namespace that asks for a
  # certificate this way.
  http01_pod_template = local.mirror.cert_manager.image_pull_secret_name == "" ? "" : "          ${indent(10, chomp(yamlencode({
    podTemplate = { spec = { imagePullSecrets = [{ name = local.mirror.cert_manager.image_pull_secret_name }] } }
  })))}"

  keda_mirror = local.mirror.keda.image_registry != ""
  keda_registry = local.keda_mirror ? (
    local.mirror.keda.image_registry_keeps_source_host ? "${local.mirror.keda.image_registry}/ghcr.io" : local.mirror.keda.image_registry
  ) : ""
  keda_mirror_sets = merge(
    local.keda_mirror ? {
      "image.keda.registry"             = local.keda_registry
      "image.metricsApiServer.registry" = local.keda_registry
      "image.webhooks.registry"         = local.keda_registry
    } : {},
    local.mirror.keda.image_pull_secret_name != "" ? { "imagePullSecrets[0].name" = local.mirror.keda.image_pull_secret_name } : {},
  )

  cert_manager_mirror = local.mirror.cert_manager.image_registry != ""
  cert_manager_registry = local.cert_manager_mirror ? (
    local.mirror.cert_manager.image_registry_keeps_source_host ? "${local.mirror.cert_manager.image_registry}/quay.io" : local.mirror.cert_manager.image_registry
  ) : ""
  cert_manager_mirror_sets = merge(
    local.cert_manager_mirror ? { "imageRegistry" = local.cert_manager_registry } : {},
    local.mirror.cert_manager.image_pull_secret_name != "" ? { "global.imagePullSecrets[0].name" = local.mirror.cert_manager.image_pull_secret_name } : {},
  )

  external_secrets_mirror = local.mirror.external_secrets.image_registry != ""
  external_secrets_repository = local.external_secrets_mirror ? (
    local.mirror.external_secrets.image_registry_keeps_source_host ? "${local.mirror.external_secrets.image_registry}/ghcr.io/external-secrets/external-secrets" : "${local.mirror.external_secrets.image_registry}/external-secrets/external-secrets"
  ) : ""
  external_secrets_mirror_sets = merge(
    local.external_secrets_mirror ? {
      "image.repository"                = local.external_secrets_repository
      "webhook.image.repository"        = local.external_secrets_repository
      "certController.image.repository" = local.external_secrets_repository
    } : {},
    local.mirror.external_secrets.image_pull_secret_name != "" ? { "global.imagePullSecrets[0].name" = local.mirror.external_secrets.image_pull_secret_name } : {},
  )

  # The default Envoy proxy image of each Envoy Gateway version this module pins (the
  # image the controller picks when the chart sets none), without the registry and with
  # the digest the controller pins it by, so a mirror serves the same manifest instead of
  # a mutable tag. Bump it with the version.
  envoy_proxy_default_images = {
    "v1.9.4" = "envoyproxy/envoy:distroless-v1.39.6@sha256:1cac8b3a2f72d5a0918f54d7b49e68aae0b0ba325c2d50c8a9a3fff7a4d1f994"
  }

  envoy_gateway_mirror = local.mirror.envoy_gateway.image_registry != ""
  envoy_gateway_registry = local.envoy_gateway_mirror ? (
    local.mirror.envoy_gateway.image_registry_keeps_source_host ? "${local.mirror.envoy_gateway.image_registry}/docker.io" : local.mirror.envoy_gateway.image_registry
  ) : ""
  envoy_gateway_mirror_sets = merge(
    local.envoy_gateway_mirror ? { "global.imageRegistry" = local.envoy_gateway_registry } : {},
    local.mirror.envoy_gateway.image_pull_secret_name != "" ? { "global.imagePullSecrets[0].name" = local.mirror.envoy_gateway.image_pull_secret_name } : {},
  )

  # The Envoy proxy is set on the EnvoyProxy this module applies, not through the chart.
  # The chart's global.images.envoyProxy.* only change Envoy Gateway's default EnvoyProxy
  # spec, and the EnvoyProxy that the GatewayClass points at replaces that default
  # (mergeType unset means Replace), so a mirror set there never reaches the proxy pods.
  # The shutdown manager, which runs in the proxy pod, is not part of that default and
  # follows global.imageRegistry.
  envoy_proxy_image = local.envoy_gateway_mirror ? "${local.envoy_gateway_registry}/${lookup(local.envoy_proxy_default_images, local.envoy_gateway_version, "")}" : ""
  envoy_proxy_deployment = merge(
    local.envoy_proxy_image != "" ? { container = { image = local.envoy_proxy_image } } : {},
    local.mirror.envoy_gateway.image_pull_secret_name != "" ? { pod = { imagePullSecrets = [{ name = local.mirror.envoy_gateway.image_pull_secret_name }] } } : {},
  )
  envoy_proxy_manifest = yamlencode({
    apiVersion = "gateway.envoyproxy.io/v1alpha1"
    kind       = "EnvoyProxy"
    metadata   = { name = "langsmith-proxy", namespace = "envoy-gateway-system" }
    spec = {
      provider = {
        type = "Kubernetes"
        kubernetes = merge(
          { envoyService = { type = "ClusterIP" } },
          length(local.envoy_proxy_deployment) > 0 ? { envoyDeployment = local.envoy_proxy_deployment } : {},
        )
      }
    }
  })
}

# ── KEDA (Kubernetes Event-driven Autoscaling) ───────────────────────────────
# Core: installed on every install, whatever the feature flags. The LangSmith
# chart renders KEDA ScaledObjects for its queue services, and the Deployments
# operator scales agents with KEDA; without the CRDs the Helm deploy fails.

resource "helm_release" "keda" {
  name       = "keda"
  repository = local.mirror.keda.chart_repository
  # A mirror behind a login takes the two; null keeps the fetch anonymous.
  repository_username = local.mirror.keda.chart_repository_username != "" ? local.mirror.keda.chart_repository_username : null
  repository_password = var.keda_chart_repository_password != "" ? var.keda_chart_repository_password : null
  chart               = "keda"
  namespace           = "keda"
  create_namespace    = true
  version             = local.keda_version

  set {
    name  = "resources.operator.requests.cpu"
    value = "100m"
  }
  set {
    name  = "resources.operator.requests.memory"
    value = "100Mi"
  }

  # The mirror, the layout of its paths and the pull Secret, only when set.
  dynamic "set" {
    for_each = local.keda_mirror_sets
    content {
      name  = set.key
      value = set.value
      # A Secret named 1234 would otherwise be read as a number.
      type = "string"
    }
  }
}

# ── cert-manager ──────────────────────────────────────────────────────────────
# Installed when:
#   a) tls_certificate_source = "letsencrypt" (HTTP-01 path via ALB), or
#   b) cert_manager_irsa_role_arn is set     (DNS-01 path via Route 53 / Istio)
#
# The two paths are mutually exclusive by design and enforced via a precondition
# in the root module. Both share the same Helm release; ClusterIssuer differs.

locals {
  # Use var.create_cert_manager_irsa (a static bool, always known at plan time)
  # instead of var.cert_manager_irsa_role_arn (a computed string from a counted
  # module output) to avoid the "count depends on resource attributes that cannot
  # be determined until apply" plan-time error.
  install_cert_manager = (
    var.tls_certificate_source == "letsencrypt" ||
    var.create_cert_manager_irsa
  )
}

resource "helm_release" "cert_manager" {
  count = local.install_cert_manager ? 1 : 0

  name       = "cert-manager"
  repository = local.mirror.cert_manager.chart_repository
  # A mirror behind a login takes the two; null keeps the fetch anonymous.
  repository_username = local.mirror.cert_manager.chart_repository_username != "" ? local.mirror.cert_manager.chart_repository_username : null
  repository_password = var.cert_manager_chart_repository_password != "" ? var.cert_manager_chart_repository_password : null
  chart               = "cert-manager"
  namespace           = "cert-manager"
  create_namespace    = true
  version             = local.cert_manager_version

  set {
    name  = "crds.enabled"
    value = "true"
  }

  # Annotate the cert-manager SA with the IRSA role ARN at Helm install time.
  # This is the correct pattern (same as ESO below): the EKS Pod Identity Webhook
  # injects IRSA env vars only when the SA annotation exists at pod creation.
  # Setting it here ensures it is present on every Helm upgrade — no separate
  # kubectl step or rollout restart needed.
  dynamic "set" {
    for_each = var.cert_manager_irsa_role_arn != "" ? [var.cert_manager_irsa_role_arn] : []
    content {
      name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
      value = set.value
    }
  }

  # The mirror, the layout of its paths and the pull Secret, only when set.
  dynamic "set" {
    for_each = local.cert_manager_mirror_sets
    content {
      name  = set.key
      value = set.value
      # A Secret named 1234 would otherwise be read as a number.
      type = "string"
    }
  }
}

# ── External Secrets Operator ─────────────────────────────────────────────────

resource "helm_release" "external_secrets" {
  name       = "external-secrets"
  repository = local.mirror.external_secrets.chart_repository
  # A mirror behind a login takes the two; null keeps the fetch anonymous.
  repository_username = local.mirror.external_secrets.chart_repository_username != "" ? local.mirror.external_secrets.chart_repository_username : null
  repository_password = var.external_secrets_chart_repository_password != "" ? var.external_secrets_chart_repository_password : null
  chart               = "external-secrets"
  namespace           = "external-secrets"
  create_namespace    = true
  version             = local.external_secrets_version

  set {
    name  = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
    value = var.eso_irsa_role_arn
  }

  # The API server sends every SecretStore, ClusterSecretStore, and ExternalSecret
  # write to the webhook, and the chart's failure policy is Fail. With the chart's
  # default of one replica, a node drain or a pod restart blocks those writes until
  # a new pod is ready. The budget keeps one replica up through a drain.
  set {
    name  = "webhook.replicaCount"
    value = "2"
  }
  set {
    name  = "webhook.podDisruptionBudget.enabled"
    value = "true"
  }

  # The mirror, the layout of its paths and the pull Secret, only when set.
  dynamic "set" {
    for_each = local.external_secrets_mirror_sets
    content {
      name  = set.key
      value = set.value
      # A Secret named 1234 would otherwise be read as a number.
      type = "string"
    }
  }
}


# ── ClusterIssuer: HTTP-01 (ALB path) ────────────────────────────────────────
# Used when tls_certificate_source = "letsencrypt" with ALB ingress.
# Mutually exclusive with DNS-01: precondition in root module prevents both.
# Applied via kubectl local-exec to avoid kubernetes_manifest CRD plan-time
# validation failure on fresh clusters (CRDs don't exist until apply).
resource "terraform_data" "letsencrypt_cluster_issuer" {
  count = var.tls_certificate_source == "letsencrypt" && !var.create_cert_manager_irsa ? 1 : 0

  # The pull Secret joins the triggers only when set, so an install without one plans no change.
  triggers_replace = concat([var.letsencrypt_email], local.http01_pod_template == "" ? [] : [local.http01_pod_template])

  # The cluster this issuer belongs to. Destroy-time provisioners cannot read
  # var.*, and both provisioners use it to pick the cluster rather than the
  # caller's current kubectl context (see scripts/letsencrypt-issuer.sh).
  input = {
    cluster_name = var.cluster_name
    region       = var.region
  }

  lifecycle {
    precondition {
      condition     = var.cluster_name != ""
      error_message = "cluster_name must be set so the HTTP-01 issuer is applied to the cluster Terraform manages, not the current kubectl context."
    }
  }

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      cat <<'MANIFEST' | bash "${path.module}/scripts/letsencrypt-issuer.sh" apply '${var.cluster_name}' '${var.region}'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${var.letsencrypt_email}
    privateKeySecretRef:
      name: letsencrypt-prod
    solvers:
    - http01:
        ingress:
          ingressClassName: alb${local.http01_pod_template == "" ? "" : "\n${local.http01_pod_template}"}
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    # try(): state written before this resource recorded its cluster has a null input.
    command = "bash \"${path.module}/scripts/letsencrypt-issuer.sh\" delete '${try(self.input.cluster_name, "")}' '${try(self.input.region, "")}'"
  }

  depends_on = [helm_release.cert_manager]
}

# ── cert-manager DNS-01 resources (Route 53 / Istio Gateway path) ────────────
# Required on EKS with Istio Gateway — HTTP-01 fails because NLBs cannot be
# reached from within the cluster (hairpin NAT prevents cert-manager self-check).
#
# SA annotation is handled at Helm install time via the dynamic "set" block in
# helm_release.cert_manager above — no separate kubectl step needed.
#
# Resources created in order:
#   1. ClusterIssuer — Route 53 DNS-01 solver
#   2. Certificate   — triggers issuance; TLS secret lands in istio-system
#   3. Istio Gateway — patched for HTTPS + HTTP redirect after secret is ready
#
# Context guard: when cluster_name is set, each provisioner points kubectl at a
# dedicated per-cluster kubeconfig file and unconditionally refreshes it before
# applying manifests. This never touches the user's shared ~/.kube/config, and
# never relies on matching the current context's *name* — a stale context can
# share a name with a deleted-and-recreated cluster while pointing at a dead
# endpoint, so name-matching alone doesn't guarantee the context is valid.
# Mirrors the isolated-file pattern in aws/infra/scripts/set-kubeconfig.sh.

locals {
  # Bash snippet injected at the top of each provisioner when cluster_name is set.
  # Written with join() rather than a heredoc because HCL does not support
  # heredoc strings inside ternary conditional expressions.
  _ctx_check = var.cluster_name != "" ? join("\n", [
    "export KUBECONFIG=\"$HOME/.kube/langsmith-${var.cluster_name}\"",
    "aws eks update-kubeconfig --name ${var.cluster_name} --region ${var.region} --alias ${var.cluster_name} --kubeconfig \"$KUBECONFIG\" > /dev/null",
  ]) : ""
}

locals {
  # Guards the DNS-01 path. Requires hosted_zone_id to be non-empty to prevent
  # a silent "arn:aws:route53:::hostedzone/" IAM ARN with an empty zone.
  # Use var.create_cert_manager_irsa (static bool, always known at plan time)
  # instead of var.cert_manager_irsa_role_arn != "" (computed, unknown at plan).
  dns01_enabled = (
    var.create_cert_manager_irsa &&
    var.langsmith_domain != "" &&
    var.cert_manager_hosted_zone_id != ""
  )
}

# Step 1: ClusterIssuer — Route 53 DNS-01 solver.
resource "terraform_data" "letsencrypt_cluster_issuer_dns01" {
  count = local.dns01_enabled ? 1 : 0

  # Store cluster_name and region for the destroy provisioner.
  # Destroy-time local-exec cannot reference var.* to avoid dependency
  # cycles, so we store the values we need in self.input (same pattern
  # as terraform_data.istio_gateway_tls below).
  input = {
    cluster_name = var.cluster_name
    region       = var.region
  }

  triggers_replace = [
    var.letsencrypt_email,
    var.cert_manager_hosted_zone_id,
    var.region,
  ]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      cat <<'MANIFEST' | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${var.letsencrypt_email}
    privateKeySecretRef:
      name: letsencrypt-prod
    solvers:
    - dns01:
        route53:
          region: ${var.region}
          hostedZoneID: ${var.cert_manager_hosted_zone_id}
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    # Update kubeconfig before deleting — destroy provisioners cannot use
    # var.* so cluster_name and region are read from self.input.
    command = <<-EOT
      export KUBECONFIG="$HOME/.kube/langsmith-${self.input.cluster_name}"
      aws eks update-kubeconfig --name ${self.input.cluster_name} --region ${self.input.region} --alias ${self.input.cluster_name} --kubeconfig "$KUBECONFIG" 2>/dev/null || true
      kubectl delete clusterissuer letsencrypt-prod --ignore-not-found=true 2>/dev/null || true
    EOT
  }

  depends_on = [helm_release.cert_manager]
}

# Step 2: Certificate — triggers Let's Encrypt issuance via DNS-01.
# TLS secret must live in istio-system — istiod reads credentialName from there,
# not from the namespace where the workload runs.
#
# Pre-flight: verifies istio-system namespace exists. If Istio is not yet
# installed, the apply will fail with a clear error rather than a generic one.
#
# On domain change: deletes the old TLS secret first so the wait in step 3
# cannot pick up a stale certificate from the previous domain.
resource "terraform_data" "langsmith_certificate" {
  count = local.dns01_enabled ? 1 : 0

  triggers_replace = [var.langsmith_domain]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      kubectl get namespace istio-system > /dev/null 2>&1 || {
        echo "ERROR: istio-system namespace not found."
        echo "       Install Istio (istiod + istio-ingressgateway) before running terraform apply."
        echo "       See: terraform/aws/helm/values/examples/langsmith-values-ingress-istio.yaml"
        exit 1
      }
      kubectl delete secret langsmith-tls -n istio-system --ignore-not-found
      cat <<'MANIFEST' | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: langsmith-tls
  namespace: istio-system
spec:
  secretName: langsmith-tls
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
  - "${var.langsmith_domain}"
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      kubectl delete certificate langsmith-tls -n istio-system --ignore-not-found
      kubectl delete secret langsmith-tls -n istio-system --ignore-not-found
    EOT
  }

  depends_on = [
    terraform_data.letsencrypt_cluster_issuer_dns01,
    helm_release.istio_base,
  ]
}

# Step 3: Patch Istio Gateway for HTTPS + HTTP redirect.
# Waits for the TLS secret to appear in istio-system before patching —
# Istio will accept a Gateway with a missing credentialName but the TLS
# listener will not function until the secret exists.
# Fails with a clear error if the secret has not appeared after 5 minutes,
# rather than silently patching the Gateway with a broken TLS config.
resource "terraform_data" "istio_gateway_tls" {
  count = local.dns01_enabled ? 1 : 0

  # Store values for the destroy provisioner — destroy-time local-exec can only
  # reference self.*, not var.*, to avoid dependency cycles during destroy.
  input = {
    namespace = var.namespace
    domain    = var.langsmith_domain
  }

  triggers_replace = [var.langsmith_domain]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      echo "Waiting for langsmith-tls secret in istio-system (DNS propagation ~60-120s)..."
      for i in $(seq 1 30); do
        kubectl get secret langsmith-tls -n istio-system &>/dev/null && break
        echo "  [$i/30] Secret not yet present..."
        sleep 10
      done
      kubectl get secret langsmith-tls -n istio-system &>/dev/null || {
        echo "ERROR: langsmith-tls secret not found in istio-system after 300s."
        echo "       Certificate issuance may have failed. Check:"
        echo "         kubectl describe certificate langsmith-tls -n istio-system"
        echo "         kubectl describe challenge -n istio-system"
        echo "       Common causes: DNS not yet delegated to Route 53, or IRSA role missing permissions."
        exit 1
      }
      cat <<'MANIFEST' | kubectl apply -f -
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: langsmith-gateway
  namespace: ${var.namespace}
spec:
  selector:
    istio: ingressgateway
  servers:
  - port:
      number: 80
      name: http
      protocol: HTTP
    hosts:
    - "${var.langsmith_domain}"
    tls:
      httpsRedirect: true
  - port:
      number: 443
      name: https
      protocol: HTTPS
    tls:
      mode: SIMPLE
      credentialName: langsmith-tls
    hosts:
    - "${var.langsmith_domain}"
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    # Restore Gateway to HTTP-only on destroy (don't delete — may be referenced
    # by other resources). self.input holds namespace and domain since
    # destroy provisioners cannot reference var.*.
    command = <<-EOT
      kubectl patch gateway langsmith-gateway -n ${self.input.namespace} \
        --type=json \
        -p='[{"op":"replace","path":"/spec/servers","value":[{"port":{"number":80,"name":"http","protocol":"HTTP"},"hosts":["${self.input.domain}"]}]}]' \
        2>/dev/null || true
    EOT
  }

  depends_on = [
    terraform_data.langsmith_certificate,
    terraform_data.istio_gateway_resource,
  ]
}

# ── Envoy Gateway (Kubernetes Gateway API controller) ──────────────────────
# Installs the Envoy Gateway controller and Gateway API CRDs. When enabled,
# the LangSmith Helm chart creates HTTPRoute resources instead of Ingress.
# The Gateway resource is created in the langsmith namespace so HTTPRoutes
# can reference it without cross-namespace ReferenceGrants.

locals {
  # Envoy Gateway v1.9 supports Kubernetes 1.33 to 1.36 and needs Gateway API
  # v1.6. The upstream upgrade order is Gateway API first, then Envoy Gateway.
  envoy_gateway_version = "v1.9.4"

  # Gateway API standard channel, and its sha256.
  gateway_api_crds_url    = var.gateway_api_crds_url != "" ? var.gateway_api_crds_url : "https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.1/standard-install.yaml"
  gateway_api_crds_sha256 = "24d931f22abd8e40c973264319ead7cfa09d0fb7716b7ab1ee2ff174cb063a73"

  # The Envoy Gateway CRDs of that release, without the Gateway API CRDs, and
  # their sha256. Change the digest together with the version.
  envoy_gateway_crds_url    = var.envoy_gateway_crds_url != "" ? var.envoy_gateway_crds_url : "https://github.com/envoyproxy/gateway/releases/download/${local.envoy_gateway_version}/envoy-gateway-crds.yaml"
  envoy_gateway_crds_sha256 = "b339119f8f3a4046688fc96837b4129553f42c9998976913ef9dff25694d85cc"

  # Shared by both CRD steps: download to a temp file, refuse a file whose sha256
  # differs from the pinned one, then apply that exact file.
  _crds_apply_script = <<-EOT
    set -euo pipefail
    _f=$(mktemp)
    trap 'rm -f "$_f"' EXIT
    curl -fsSL --retry 3 -o "$_f" "$CRDS_URL"
    _sum=$( (shasum -a 256 "$_f" 2>/dev/null || sha256sum "$_f") | awk '{print $1}')
    if [ "$_sum" != "$CRDS_SHA256" ]; then
      echo "ERROR: $CRDS_URL has sha256 $_sum, expected $CRDS_SHA256" >&2
      exit 1
    fi
    kubectl apply --server-side --force-conflicts -f "$_f"
  EOT
}

# Helm installs CRDs only on the first install and never upgrades them, so a chart
# version bump alone leaves the old CRDs on an existing cluster. The next two steps
# download the CRDs of the pinned releases, check them against a pinned sha256, apply
# them, and run again when a URL or digest changes. Server-side apply with
# --force-conflicts takes over fields that an earlier client-side apply or Helm
# wrote, and two of the Envoy Gateway CRDs are too large for a client-side apply.
resource "terraform_data" "gateway_api_crds" {
  count = var.enable_envoy_gateway ? 1 : 0

  triggers_replace = [local.gateway_api_crds_url, local.gateway_api_crds_sha256]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = "${local._ctx_check}\n${local._crds_apply_script}"
    environment = {
      CRDS_URL    = local.gateway_api_crds_url
      CRDS_SHA256 = local.gateway_api_crds_sha256
    }
  }
}

resource "terraform_data" "envoy_gateway_crds" {
  count = var.enable_envoy_gateway ? 1 : 0

  triggers_replace = [local.envoy_gateway_crds_url, local.envoy_gateway_crds_sha256]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = "${local._ctx_check}\n${local._crds_apply_script}"
    environment = {
      CRDS_URL    = local.envoy_gateway_crds_url
      CRDS_SHA256 = local.envoy_gateway_crds_sha256
    }
  }

  depends_on = [terraform_data.gateway_api_crds]
}

resource "helm_release" "envoy_gateway" {
  count = var.enable_envoy_gateway ? 1 : 0

  name       = "envoy-gateway"
  repository = local.mirror.envoy_gateway.chart_repository
  # A mirror behind a login takes the two; null keeps the fetch anonymous.
  repository_username = local.mirror.envoy_gateway.chart_repository_username != "" ? local.mirror.envoy_gateway.chart_repository_username : null
  repository_password = var.envoy_gateway_chart_repository_password != "" ? var.envoy_gateway_chart_repository_password : null
  chart               = "gateway-helm"
  namespace           = "envoy-gateway-system"
  create_namespace    = true
  version             = local.envoy_gateway_version

  set {
    name  = "deployment.envoyGateway.resources.requests.cpu"
    value = "100m"
  }
  set {
    name  = "deployment.envoyGateway.resources.requests.memory"
    value = "256Mi"
  }

  # The two CRD steps above own the CRDs. With the chart copy on, the chart also adds
  # a Gateway API admission policy.
  set {
    name  = "crds.enabled"
    value = "false"
  }

  # The module does not use zone-aware routing, and the EKS control plane may not
  # reach the injector webhook port (9443).
  set {
    name  = "topologyInjector.enabled"
    value = "false"
  }


  # The mirror, the layout of its paths and the pull Secret, only when set.
  dynamic "set" {
    for_each = local.envoy_gateway_mirror_sets
    content {
      name  = set.key
      value = set.value
      # A Secret named 1234 would otherwise be read as a number.
      type = "string"
    }
  }

  lifecycle {
    precondition {
      condition     = !local.envoy_gateway_mirror || contains(keys(local.envoy_proxy_default_images), local.envoy_gateway_version)
      error_message = "envoy_gateway_image_registry needs the default Envoy proxy image of ${local.envoy_gateway_version}, and local.envoy_proxy_default_images in k8s-bootstrap/main.tf has none for it. Add it there."
    }
  }

  depends_on = [terraform_data.gateway_api_crds, terraform_data.envoy_gateway_crds]
}

# GatewayClass + Gateway resource — applied via kubectl to avoid CRD plan-time
# validation issues (same pattern as the letsencrypt ClusterIssuer above). The
# Gateway API CRDs are installed by the Envoy Gateway Helm chart.
#
# The GatewayClass is created explicitly because the Envoy Gateway certgen job
# (which normally creates it) runs with a short TTL and may not re-run on
# subsequent applies. Without a GatewayClass, the Gateway stays in "Waiting
# for controller" state indefinitely.
#
# Istio keeps its proxy Service internal with a one-line Helm value.
# Envoy cannot: its Service is created per Gateway at runtime, so the override
# must be an EnvoyProxy on the GatewayClass. Without it the Service defaults to
# LoadBalancer and AWS provisions an NLB that never receives traffic.
resource "terraform_data" "envoy_gateway_resource" {
  count = var.enable_envoy_gateway ? 1 : 0

  input = {
    namespace    = var.namespace
    cluster_name = var.cluster_name
    region       = var.region
  }

  # With a proxy mirror or pull Secret, the EnvoyProxy is part of the triggers, so a change
  # applies it again. That replaces this resource, and its destroy step deletes the
  # Gateway first: set the mirror at install time, and plan a short outage to change it
  # later. Without a mirror the triggers are what they always were, so an existing
  # install plans no change.
  triggers_replace = concat(
    [var.namespace],
    length(local.envoy_proxy_deployment) > 0 ? [local.envoy_proxy_manifest] : [],
  )

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      kubectl create namespace ${var.namespace} --dry-run=client -o yaml | kubectl apply -f -
      cat <<'MANIFEST' | kubectl apply -f -
${local.envoy_proxy_manifest}
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: eg
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef:
    group: gateway.envoyproxy.io
    kind: EnvoyProxy
    name: langsmith-proxy
    namespace: envoy-gateway-system
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: langsmith-gateway
  namespace: ${var.namespace}
spec:
  gatewayClassName: eg
  listeners:
  - name: http
    protocol: HTTP
    port: 80
    allowedRoutes:
      namespaces:
        from: All
  - name: https
    protocol: HTTP
    port: 443
    allowedRoutes:
      namespaces:
        from: All
MANIFEST
    EOT
  }

  # Delete the Gateway + GatewayClass while the Envoy Gateway controller is still
  # installed so it can reclaim the controller-spawned Envoy proxy and its NLB.
  # Runs before helm_release.envoy_gateway is uninstalled (reverse dependency
  # order). --wait blocks until the controller finishes teardown, avoiding an
  # orphaned NLB. Mirrors the destroy provisioners on envoy_target_group_binding
  # and istio_gateway_resource.
  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      export KUBECONFIG="$HOME/.kube/langsmith-${self.input.cluster_name}"
      aws eks update-kubeconfig --name ${self.input.cluster_name} --region ${self.input.region} --alias ${self.input.cluster_name} --kubeconfig "$KUBECONFIG" 2>/dev/null || true
      kubectl delete gateway langsmith-gateway -n ${self.input.namespace} --ignore-not-found=true --wait=true --timeout=180s 2>/dev/null || true
      kubectl delete gatewayclass eg --ignore-not-found=true 2>/dev/null || true
      kubectl delete envoyproxy langsmith-proxy -n envoy-gateway-system --ignore-not-found=true 2>/dev/null || true
    EOT
  }

  depends_on = [helm_release.envoy_gateway, kubernetes_namespace.langsmith]
}

# ── Envoy Gateway TargetGroupBinding ─────────────────────────────────────────
# Binds the Terraform-managed ALB target group to the Envoy proxy service so the
# AWS Load Balancer Controller automatically registers Envoy proxy pod IPs as ALB
# targets (target-type: ip via VPC-CNI).
#
# The Envoy Gateway controller creates a service named
# "envoy-<gateway-namespace>-<gateway-name>" in envoy-gateway-system.
# For a Gateway named "langsmith-gateway" in the "langsmith" namespace:
#   service: envoy-langsmith-langsmith-gateway (namespace: envoy-gateway-system)
#   service port: 80 (matches the Gateway resource's listener port)
#
# The TargetGroupBinding is in envoy-gateway-system (same namespace as the service).
# Cross-namespace TargetGroupBindings are not supported by the AWS LB controller.

resource "terraform_data" "envoy_target_group_binding" {
  # Use the static bool (known at plan time) rather than the computed ARN string.
  # The ARN is "known after apply" from the ALB module output — using it in count
  # causes a plan-time "count depends on resource attributes" error.
  # Same pattern as create_cert_manager_irsa vs cert_manager_irsa_role_arn.
  count = var.enable_envoy_gateway ? 1 : 0

  input = {
    cluster_name = var.cluster_name
    region       = var.region
  }

  triggers_replace = [
    var.namespace,
    var.gateway_target_group_arn,
  ]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      # Envoy Gateway v1.3+ appends a hash suffix to the managed service name:
      # envoy-<gateway-ns>-<gateway-name>-<hash>
      # Discover the actual name via the owning-gateway labels rather than hardcoding.
      # Retry up to 30 times (5 min) — the controller reconciles the Gateway asynchronously
      # and the service may not exist immediately after the Gateway manifest is applied.
      echo "Waiting for Envoy proxy service for Gateway 'langsmith-gateway' in envoy-gateway-system..."
      _svc_name=""
      for i in $(seq 1 30); do
        _svc_name=$(kubectl get svc -n envoy-gateway-system \
          -l "gateway.envoyproxy.io/owning-gateway-name=langsmith-gateway,gateway.envoyproxy.io/owning-gateway-namespace=${var.namespace}" \
          -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
        if [[ -n "$_svc_name" ]]; then
          echo "Found Envoy proxy service: $_svc_name"
          break
        fi
        echo "  [$i/30] Service not yet created, retrying in 10s..."
        sleep 10
      done
      if [[ -z "$_svc_name" ]]; then
        echo "ERROR: Could not find Envoy proxy service for Gateway 'langsmith-gateway' in ns '${var.namespace}'."
        echo "       Is the Envoy Gateway controller running and the Gateway resource reconciled?"
        echo "       Check: kubectl get svc -n envoy-gateway-system"
        exit 1
      fi
      echo "Envoy proxy service: $_svc_name"
      cat <<MANIFEST | kubectl apply -f -
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: langsmith-envoy-tgb
  namespace: envoy-gateway-system
spec:
  serviceRef:
    name: $_svc_name
    port: 80
  targetGroupARN: ${var.gateway_target_group_arn}
  targetType: ip
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      export KUBECONFIG="$HOME/.kube/langsmith-${self.input.cluster_name}"
      aws eks update-kubeconfig --name ${self.input.cluster_name} --region ${self.input.region} --alias ${self.input.cluster_name} --kubeconfig "$KUBECONFIG" 2>/dev/null || true
      kubectl delete targetgroupbinding langsmith-envoy-tgb -n envoy-gateway-system --ignore-not-found=true 2>/dev/null || true
    EOT
  }

  depends_on = [terraform_data.envoy_gateway_resource]
}

# ── Istio (service mesh + ingress gateway) ────────────────────────────────────
# Installs istio-base (CRDs), istiod (control plane), and istio-ingressgateway.
# When enabled, the LangSmith Helm chart creates VirtualService resources instead
# of Ingress or HTTPRoute. The ingressgateway service exposes port 80 (container 8080).
#
# ALB-always pattern: ALB forwards to istio-ingressgateway pods (target-type: ip)
# via a TargetGroupBinding. The Istio NLB (auto-created by the controller) is
# internal-only and not used for external traffic.

resource "helm_release" "istio_base" {
  count = var.enable_istio_gateway ? 1 : 0

  name             = "istio-base"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "base"
  namespace        = "istio-system"
  create_namespace = true
  version          = "1.23.0"
}

# Istio GatewayClasses are not removed by Helm. Use terraform_data so the
# destroy provisioner can reference self.input (helm_release cannot use
# var.* in destroy-time provisioners).
resource "terraform_data" "istio_gatewayclass_cleanup" {
  count = var.enable_istio_gateway ? 1 : 0

  input = {
    cluster_name = var.cluster_name
    region       = var.region
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      export KUBECONFIG="$HOME/.kube/langsmith-${self.input.cluster_name}"
      aws eks update-kubeconfig --name ${self.input.cluster_name} --region ${self.input.region} --alias ${self.input.cluster_name} --kubeconfig "$KUBECONFIG" 2>/dev/null || true
      kubectl delete gatewayclass istio istio-remote --ignore-not-found=true 2>/dev/null || true
    EOT
  }

  depends_on = [helm_release.istio_base]
}

resource "helm_release" "istiod" {
  count = var.enable_istio_gateway ? 1 : 0

  name       = "istiod"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "istiod"
  namespace  = "istio-system"
  version    = "1.23.0"

  set {
    name  = "pilot.resources.requests.cpu"
    value = "100m"
  }
  set {
    name  = "pilot.resources.requests.memory"
    value = "256Mi"
  }

  depends_on = [helm_release.istio_base]
}

resource "helm_release" "istio_ingress" {
  count = var.enable_istio_gateway ? 1 : 0

  name       = "istio-ingressgateway"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "gateway"
  namespace  = "istio-system"
  version    = "1.23.0"

  # In chart 1.23+, values are nested under defaults.*
  set {
    name  = "defaults.service.type"
    value = "ClusterIP"
  }
  set {
    name  = "defaults.resources.requests.cpu"
    value = "100m"
  }
  set {
    name  = "defaults.resources.requests.memory"
    value = "128Mi"
  }

  depends_on = [helm_release.istiod]
}

# Istio Gateway resource — defines the ingress point for LangSmith traffic.
# Created via kubectl (not Helm) to avoid CRD plan-time validation issues.
resource "terraform_data" "istio_gateway_resource" {
  count = var.enable_istio_gateway ? 1 : 0

  triggers_replace = [var.namespace]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      kubectl create namespace ${var.namespace} --dry-run=client -o yaml | kubectl apply -f -
      cat <<'MANIFEST' | kubectl apply -f -
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: langsmith-gateway
  namespace: ${var.namespace}
spec:
  selector:
    istio: ingressgateway
  servers:
  - port:
      number: 80
      name: http
      protocol: HTTP
    hosts:
    - "*"
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = "kubectl delete gateway langsmith-gateway -n ${self.triggers_replace[0]} --ignore-not-found=true 2>/dev/null || true"
  }

  depends_on = [helm_release.istio_ingress, kubernetes_namespace.langsmith]
}

# ── Istio TargetGroupBinding ──────────────────────────────────────────────────
# Binds the Terraform-managed ALB target group to the istio-ingressgateway service
# so the AWS Load Balancer Controller registers ingressgateway pod IPs as targets.
# The ingressgateway container listens on port 8080 (HTTP, non-root).

resource "terraform_data" "istio_target_group_binding" {
  count = var.enable_istio_gateway ? 1 : 0

  input = {
    cluster_name = var.cluster_name
    region       = var.region
  }

  triggers_replace = [
    var.namespace,
    var.gateway_target_group_arn,
  ]

  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      ${local._ctx_check}
      cat <<MANIFEST | kubectl apply -f -
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: langsmith-istio-tgb
  namespace: istio-system
spec:
  serviceRef:
    name: istio-ingressgateway
    port: 80
  targetGroupARN: ${var.gateway_target_group_arn}
  targetType: ip
MANIFEST
    EOT
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      export KUBECONFIG="$HOME/.kube/langsmith-${self.input.cluster_name}"
      aws eks update-kubeconfig --name ${self.input.cluster_name} --region ${self.input.region} --alias ${self.input.cluster_name} --kubeconfig "$KUBECONFIG" 2>/dev/null || true
      kubectl delete targetgroupbinding langsmith-istio-tgb -n istio-system --ignore-not-found=true 2>/dev/null || true
    EOT
  }

  depends_on = [terraform_data.istio_gateway_resource]
}
