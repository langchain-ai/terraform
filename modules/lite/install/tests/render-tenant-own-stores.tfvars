# make render: size s as a cluster's tenant on shared nodes, with Postgres and the object store of its own on
# Azure (settings.stores) and Redis in the cluster: the chart must take the storage account for LangSmith's blobs
# and SmithDB's objects alike, and the datastores chart must run Redis alone; with both evaluator services on.
license_key = "render-only"
settings = {
  name   = "acme"
  size   = "s"
  access = "dns"
  domain = "acme.langsmith.example.com"
  # Both evaluator services on, so the chart renders playground and ace-backend with Lite's sizes.
  code_evaluators = true
  llm_evaluators  = true
  stores = {
    postgres     = { host = "acme.postgres.database.azure.com", user = "langsmith" }
    object_store = { type = "azure", account = "acmelite" }
  }
}
store_credentials = { postgres_password = "render-only", object_store_access_key = "render-only" }
platform = {
  storage_class         = "lite-retain"
  scratch_storage_class = "lite-scratch"
  ingress               = { enabled = true, class = "lite", annotations = {}, namespaces = ["lite-ingress"] }
  fit                   = false
  observability_default = false
}
