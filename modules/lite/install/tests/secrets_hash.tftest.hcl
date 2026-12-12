# A changed Secret rolls LangSmith's pods: the hash of its Secrets on every pod moves with the license
# key. The generated passwords are fixed here so that only the key differs between the two plans.

mock_provider "random" {
  override_during = plan
  mock_resource "random_password" {
    defaults = { result = "fixed-for-the-test" }
  }
}

variables {
  settings    = { size = "m" }
  license_key = "lcl_first_key"
  platform = {
    storage_class         = "local-path-retain"
    scratch_storage_class = "local-path"
    ingress               = { enabled = true, class = "traefik", annotations = {}, namespaces = ["kube-system"] }
    fit                   = true
    observability_default = true
  }
}

run "first_key" {
  command = plan
}

run "a_changed_license_key_rolls_the_pods" {
  command = plan
  variables {
    license_key = "lcl_second_key"
  }
  assert {
    condition     = output.releases.each.langsmith.values.commonPodAnnotations["langsmith-lite/secrets"] != run.first_key.releases.each.langsmith.values.commonPodAnnotations["langsmith-lite/secrets"]
    error_message = "a new license key should change the pods' secrets hash, so helm rolls them."
  }
}
