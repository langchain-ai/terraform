locals {
  scripts_path                   = var.scripts_path != "" ? var.scripts_path : "${path.module}/../../scripts"
  kubeconfig_output_path         = var.kubeconfig_output_path != "" ? var.kubeconfig_output_path : "${path.module}/../../../generated/kubeconfig"
  kubeadmin_password_output_path = var.kubeadmin_password_output_path != "" ? var.kubeadmin_password_output_path : "${path.module}/../../../generated/kubeadmin-password"
}
