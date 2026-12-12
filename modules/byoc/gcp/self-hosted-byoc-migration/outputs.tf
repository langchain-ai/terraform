output "endpoint_ip" {
  description = "Internal IP of the Private Service Connect endpoint. The metastore DNS name resolves to it inside the self-hosted VPC."
  value       = google_compute_address.metastore.address
}

output "psc_connection_status" {
  description = "Status of the Private Service Connect connection as last read by Terraform. ACCEPTED once LangChain allows the self-hosted project; PENDING until then."
  value       = google_compute_forwarding_rule.metastore.psc_connection_status
}

output "self_hosted_project_id" {
  description = "Project of the endpoint. Give it to LangChain so the data plane accepts the connection."
  value       = var.project_id
}
