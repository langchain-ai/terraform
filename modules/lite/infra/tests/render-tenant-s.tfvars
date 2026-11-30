# make render: box s's sizes as a tenant of a Lite cluster (modules/lite-cluster), in its own namespace.
target                = "tenant"
box                   = "s"
namespace             = "acme-langsmith"
storage_class         = "gp3"
scratch_storage_class = "gp3"
langsmith_license_key = "render-only"
