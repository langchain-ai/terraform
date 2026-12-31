# Variables for Ingress Module

# The kubectl steps below fetch their own credentials rather than trusting the
# ambient kubeconfig, so they need to know which cluster they are managing.
variable "project_id" {
  description = "GCP project ID hosting the cluster. Used to fetch cluster credentials for the kubectl provisioners."
  type        = string
}

variable "region" {
  description = "Region of the GKE cluster. Used to fetch cluster credentials for the kubectl provisioners."
  type        = string
}

variable "cluster_name" {
  description = "Name of the GKE cluster the ingress resources are applied to. Used to fetch cluster credentials for the kubectl provisioners."
  type        = string
}

variable "ingress_type" {
  description = "Type of ingress to install: 'envoy' (implemented), 'istio' or 'other' (reserved for future implementation)"
  type        = string
  default     = "envoy"

  validation {
    condition     = contains(["envoy", "istio", "other"], var.ingress_type)
    error_message = "Ingress type must be 'envoy' (currently implemented), 'istio', or 'other' (reserved for future)."
  }
}

variable "langsmith_domain" {
  description = "Domain name for LangSmith"
  type        = string
}

variable "langsmith_namespace" {
  description = "Kubernetes namespace for LangSmith"
  type        = string
  default     = "langsmith"
}

variable "gateway_name" {
  description = "Name for the Gateway resource (Envoy Gateway)"
  type        = string
  default     = "langsmith-gateway"
}

variable "tls_certificate_source" {
  description = "TLS certificate source: 'none', 'letsencrypt', or 'existing'"
  type        = string
  default     = "none"
}

variable "tls_secret_name" {
  description = "Name of the TLS secret for Gateway HTTPS listener"
  type        = string
  default     = "langsmith-tls"
}

variable "load_balancer_type" {
  description = "Envoy Gateway load balancer: 'external' (public IP) or 'internal' (private IP in the VPC)"
  type        = string
  default     = "external"

  validation {
    condition     = contains(["external", "internal"], var.load_balancer_type)
    error_message = "load_balancer_type must be 'external' or 'internal'."
  }
}

variable "envoy_gateway_mirror" {
  description = "Registry and chart repository that Envoy Gateway is pulled from. An empty image_registry pulls from the project's own."
  type = object({
    image_registry            = optional(string, "")
    image_pull_secret_name    = optional(string, "")
    chart_repository          = optional(string, "oci://docker.io/envoyproxy")
    chart_repository_username = optional(string, "")
  })
  default = {}
}

variable "envoy_gateway_chart_repository_password" {
  description = "Password for envoy_gateway_mirror.chart_repository_username"
  type        = string
  default     = ""
  sensitive   = true
}

variable "gateway_api_crds_url" {
  description = "Mirror of the Gateway API standard-install.yaml. Empty uses the release on github.com."
  type        = string
  default     = ""
}

variable "envoy_gateway_crds_url" {
  description = "Mirror of the Envoy Gateway envoy-gateway-crds.yaml. Empty uses the release on github.com."
  type        = string
  default     = ""
}
