output "connection_url" {
  # Root validation rejects spaces, so urlencode() cannot emit "+" for a space.
  value     = "postgres://${aws_db_instance.this.username}:${urlencode(coalesce(aws_db_instance.this.password, "IMPORTED"))}@${aws_db_instance.this.endpoint}/${aws_db_instance.this.db_name}"
  sensitive = true
}

output "iam_connection_url" {
  description = "Connection URL for IAM authentication (no password). Use as POSTGRES_IAM_CONNECTION_URI"
  value       = var.iam_database_user != null ? "postgresql://${var.iam_database_user}@${aws_db_instance.this.endpoint}/${aws_db_instance.this.db_name}" : null
}

output "address" {
  description = "RDS instance hostname (no port). Used to build per-feature connection URLs for standalone agent features."
  value       = aws_db_instance.this.address
}

output "identifier" {
  description = "RDS instance identifier, the DBInstanceIdentifier dimension of its CloudWatch metrics."
  value       = aws_db_instance.this.identifier
}

output "port" {
  description = "RDS instance port."
  value       = aws_db_instance.this.port
}

output "db_name" {
  description = "Name of the default (admin) database created on the instance."
  value       = aws_db_instance.this.db_name
}

output "security_group_id" {
  description = "Security group ID attached to the RDS instance (created by this module, or the supplied existing_security_group_id)"
  value       = local.security_group_id
}

output "rds_iam_auth_policy_arn" {
  description = "ARN of the RDS IAM authentication policy (null when IAM auth is disabled or iam_database_user is unset)"
  value       = var.iam_database_authentication_enabled && var.iam_database_user != null ? aws_iam_policy.rds_iam_auth[0].arn : null
}
