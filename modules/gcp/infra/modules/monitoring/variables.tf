variable "name" {
  type        = string
  description = "Prefix of the alert policy names, normally <name_prefix>-<environment>."
}

variable "project_id" {
  type        = string
  description = "Project of the watched instances, where the alert policies are created."
}

variable "region" {
  type        = string
  description = "Region of the Memorystore instances. It is part of the ID that their metrics carry."
}

variable "notification_channel" {
  type        = string
  description = "Full name of the notification channel for the alerts. Empty creates the policies without a channel."
  default     = ""
}

variable "redis_instances" {
  type        = map(string)
  description = "Memorystore instance names to watch, keyed by the short name that starts their policy names."
  default     = {}
}

variable "postgres_instances" {
  type        = map(string)
  description = "Cloud SQL instance names to watch, keyed by the short name that starts their policy names."
  default     = {}
}

variable "labels" {
  type        = map(string)
  description = "Labels to apply to the alert policies"
  default     = {}
}
