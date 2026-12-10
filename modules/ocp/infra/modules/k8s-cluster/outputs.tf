output "kubeconfig_path" {
  value       = local.kubeconfig_output_path
  description = "Local path to the SNO cluster's kubeconfig, written after null_resource.fetch_kubeconfig completes. Feed this into the root module's kubeconfig_path variable on the next apply."
  depends_on  = [null_resource.fetch_kubeconfig]
}

output "kubeadmin_password" {
  value       = trimspace(data.local_file.kubeadmin_password.content)
  sensitive   = true
  description = "Web console login password for the kubeadmin user. Run: terraform output -raw kubeadmin_password"
}

output "api_url" {
  value       = "https://api.${var.cluster_name}.${var.base_domain}:6443"
  description = "OCP API server URL."
}

output "console_url" {
  value       = "https://console-openshift-console.apps.${var.cluster_name}.${var.base_domain}"
  description = "OCP web console URL."
}
