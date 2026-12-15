variable "name" {
  type        = string
  description = "Prefix of the alarm names, normally <name_prefix>-<environment>."
}

variable "alarm_topic_arn" {
  type        = string
  description = "SNS topic that receives the alarm and OK notifications. Empty creates the alarms without actions."
  default     = ""
}

variable "redis_clusters" {
  type        = map(string)
  description = "ElastiCache cache cluster (node) IDs to watch, keyed by the short name that starts their alarm names."
  default     = {}
}

variable "postgres_instances" {
  type = map(object({
    identifier           = string
    allocated_storage_gb = number
  }))
  description = "RDS PostgreSQL instances to watch, keyed by the short name that starts their alarm names. allocated_storage_gb sets the free storage threshold."
  default     = {}
}

variable "tags" {
  type        = map(string)
  description = "Tags to apply to all resources"
  default     = {}
}
