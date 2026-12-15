output "metastore_host" {
  description = "Hostname of the SmithDB metastore Postgres instance."
  value       = local.metastore_host
}

output "metastore_port" {
  description = "Port of the SmithDB metastore Postgres instance."
  value       = local.metastore_port
}

output "metastore_identifier" {
  description = "RDS instance identifier of the SmithDB metastore, the DBInstanceIdentifier dimension of its CloudWatch metrics."
  value       = aws_db_instance.metastore.identifier
}

output "metastore_database" {
  description = "Database name on the SmithDB metastore."
  value       = local.metastore_database
}

output "metastore_username" {
  description = "Master username for the SmithDB metastore."
  value       = local.metastore_username
}

output "metastore_password" {
  description = "Master password for the SmithDB metastore."
  value       = local.metastore_password
  sensitive   = true
}

output "object_store_bucket_name" {
  description = "Name of the SmithDB object-store S3 bucket."
  value       = aws_s3_bucket.object_store.id
}

output "object_store_bucket_arn" {
  description = "ARN of the SmithDB object-store S3 bucket."
  value       = aws_s3_bucket.object_store.arn
}

output "irsa_role_arn" {
  description = "IAM role ARN for the SmithDB service account (IRSA)."
  value       = local.irsa_role_arn
}

output "metastore_security_group_id" {
  description = "Security group ID attached to the metastore RDS instance (created by this module, or the supplied existing_security_group_id)."
  value       = local.metastore_security_group_id
}
