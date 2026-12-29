output "service_account_email" {
  description = "Email of the GCP service account for LangSmith"
  value       = google_service_account.langsmith.email
}

output "workload_identity_annotation" {
  description = "Value for the iam.gke.io/gcp-service-account annotation on the Kubernetes service account"
  value       = google_service_account.langsmith.email
}

output "workload_identity_service_accounts" {
  description = "Kubernetes service accounts that can use the LangSmith service account through Workload Identity."
  value       = keys(google_service_account_iam_member.workload_identity)
}
