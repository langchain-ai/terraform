output "alert_policy_names" {
  description = "Display names of the alert policies."
  value       = [for policy in google_monitoring_alert_policy.this : policy.display_name]
}
