variable "namespace" {
  type        = string
  description = "Kubernetes namespace for LangSmith"
  default     = "langsmith"
}

variable "postgres_connection_url" {
  type        = string
  description = "PostgreSQL connection URL, from the RDS module"
  sensitive   = true
}

variable "redis_connection_url" {
  type        = string
  description = "Redis connection URL, from the ElastiCache module"
  sensitive   = true
}

variable "tls_certificate_source" {
  type        = string
  description = "TLS source: 'acm', 'letsencrypt', or 'none'"
  default     = "acm"
}

variable "letsencrypt_email" {
  type        = string
  description = "Email for Let's Encrypt certificate registration. Required when tls_certificate_source = 'letsencrypt'."
  default     = ""
}

variable "eso_irsa_role_arn" {
  type        = string
  description = "ARN of the IRSA role for the External Secrets Operator controller"
}

variable "enable_envoy_gateway" {
  type        = bool
  description = "Install Envoy Gateway for Kubernetes Gateway API routing"
  default     = false
}

variable "enable_istio_gateway" {
  type        = bool
  description = "Install Istio (istiod + istio-ingressgateway) for service mesh routing"
  default     = false
}

# ── cert-manager DNS-01 (Route 53 / Istio Gateway) ───────────────────────────
# These are populated from the cert-manager IRSA module when
# create_cert_manager_irsa = true. When empty, no DNS-01 resources are created.

variable "create_cert_manager_irsa" {
  type        = bool
  description = "True when the cert-manager IRSA role is being created. Used as a static bool gate for count= expressions to avoid plan-time dependency on computed module outputs."
  default     = false
}

variable "cert_manager_irsa_role_arn" {
  type        = string
  description = "IRSA role ARN for cert-manager Route 53 DNS-01. When non-empty, k8s-bootstrap installs cert-manager, creates a DNS-01 ClusterIssuer, requests a Certificate, and patches the Istio Gateway for HTTPS."
  default     = ""
}

variable "langsmith_domain" {
  type        = string
  description = "Domain for LangSmith (e.g. langsmith.example.com). Required for DNS-01 Certificate dnsNames and Istio Gateway host field."
  default     = ""
}

variable "region" {
  type        = string
  description = "AWS region — used in the Route 53 DNS-01 ClusterIssuer solver config."
  default     = "us-west-2"
}

variable "cert_manager_hosted_zone_id" {
  type        = string
  description = "Route 53 hosted zone ID for DNS-01 TXT record placement."
  default     = ""
}

variable "cluster_name" {
  type        = string
  description = "EKS cluster name — used to validate that kubectl is pointing at the correct cluster before applying any manifests."
  default     = ""
}

variable "gateway_target_group_arn" {
  type        = string
  description = "ARN of the Terraform-managed ALB target group for the gateway proxy. When non-empty and enable_envoy_gateway is true, a TargetGroupBinding is created in envoy-gateway-system so the ALB controller registers Envoy proxy pod IPs automatically."
  default     = ""
}

variable "addon_mirrors" {
  type = object({
    keda = object({
      image_registry                   = string
      image_registry_keeps_source_host = bool
      image_pull_secret_name           = string
      chart_repository                 = string
      chart_repository_username        = string
    })
    cert_manager = object({
      image_registry                   = string
      image_registry_keeps_source_host = bool
      image_pull_secret_name           = string
      chart_repository                 = string
      chart_repository_username        = string
    })
    external_secrets = object({
      image_registry                   = string
      image_registry_keeps_source_host = bool
      image_pull_secret_name           = string
      chart_repository                 = string
      chart_repository_username        = string
    })
    envoy_gateway = object({
      image_registry                   = string
      image_registry_keeps_source_host = bool
      image_pull_secret_name           = string
      chart_repository                 = string
      chart_repository_username        = string
    })
  })
  description = "Optional registry and chart-repository mirrors for the add-ons this module installs (KEDA, cert-manager, External Secrets Operator, Envoy Gateway), from the root module's add-on mirror variables. The defaults pull from each project's own registry and chart repository. The chart repository passwords are separate sensitive variables, so the images in a plan stay readable."
  default = {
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
      image_registry                   = ""
      image_registry_keeps_source_host = true
      image_pull_secret_name           = ""
      chart_repository                 = "oci://docker.io/envoyproxy"
      chart_repository_username        = ""
    }
  }
}

variable "keda_chart_repository_password" {
  type        = string
  description = "Password or token for the keda chart repository login in addon_mirrors. Empty fetches anonymously."
  default     = ""
  sensitive   = true
}

variable "cert_manager_chart_repository_password" {
  type        = string
  description = "Password or token for the cert-manager chart repository login in addon_mirrors. Empty fetches anonymously."
  default     = ""
  sensitive   = true
}

variable "external_secrets_chart_repository_password" {
  type        = string
  description = "Password or token for the external-secrets chart repository login in addon_mirrors. Empty fetches anonymously."
  default     = ""
  sensitive   = true
}

variable "envoy_gateway_chart_repository_password" {
  type        = string
  description = "Password or token for the envoy-gateway chart repository login in addon_mirrors. Empty fetches anonymously."
  default     = ""
  sensitive   = true
}

variable "gateway_api_crds_url" {
  type        = string
  description = "Where the Gateway API standard-install.yaml is downloaded from. Empty uses the kubernetes-sigs/gateway-api release on github.com. The sha256 check applies either way."
  default     = ""
}

variable "envoy_gateway_crds_url" {
  type        = string
  description = "Where envoy-gateway-crds.yaml of the pinned release is downloaded from. Empty uses the envoyproxy/gateway release on github.com. The sha256 check applies either way."
  default     = ""
}
