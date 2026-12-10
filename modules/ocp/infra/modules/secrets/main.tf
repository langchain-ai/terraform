# OCP Secrets module
#
# Deliberately empty as of the chart-0.14 bundled-services install (2026-09-24):
# this module used to create a placeholder "langsmith-secrets" Secret that nothing
# actually consumed. The LangSmith Helm chart itself creates and fully owns a
# Secret with that exact name (populated from config.apiKeySalt/basicAuth/etc.),
# so the placeholder was a straight naming collision — Helm refuses to adopt a
# pre-existing resource it didn't create ("invalid ownership metadata"). Removed
# rather than renamed, since nothing referenced its output.
#
# If a genuinely Terraform-managed secret is needed here again in the future
# (e.g. wiring the standalone postgres/redis/minio/clickhouse credentials through
# once we move off all-bundled-services), give it a name that can't collide with
# anything the chart itself creates.
