# Outputs for AWS Redis Module

output "connection_url" {
  description = "Redis connection URL with TLS"
  value = (
    var.auth_token == null || var.auth_token == ""
    ? "rediss://${aws_elasticache_replication_group.redis.primary_endpoint_address}:6379"
    : "rediss://:${var.auth_token}@${aws_elasticache_replication_group.redis.primary_endpoint_address}:6379"
  )
  sensitive = true
}

output "host" {
  description = "Redis primary endpoint host"
  value       = aws_elasticache_replication_group.redis.primary_endpoint_address
}

output "port" {
  description = "Redis port"
  value       = 6379
}

output "member_cluster_ids" {
  description = "IDs of the cache clusters (nodes) in the replication group. ElastiCache publishes node metrics, such as memory use and evictions, per cache cluster."
  value       = aws_elasticache_replication_group.redis.member_clusters
}

output "security_group_id" {
  description = "Security group ID attached to Redis (created by this module, or the supplied existing_security_group_id)"
  value       = local.security_group_id
}
