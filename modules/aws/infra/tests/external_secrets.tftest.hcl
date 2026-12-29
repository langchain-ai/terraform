# External Secrets in the k8s-bootstrap module: the webhook runs two replicas behind
# a PodDisruptionBudget, so a node drain or a pod restart leaves one replica to answer
# the API server. The value names are those of chart 2.1.0, so a version change must
# check them. The run swaps in the child module, so the release is reachable.
# mock_provider means no cloud credentials, no state, and no API calls.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  postgres_connection_url = "postgresql://fixture:fixture@db.example.internal:5432/langsmith"
  redis_connection_url    = "redis://fixture@cache.example.internal:6379"
  eso_irsa_role_arn       = "arn:aws:iam::123456789012:role/fixture-eso"
}

run "external_secrets_webhook_keeps_a_replica_through_a_drain" {
  command = plan

  module {
    source = "./modules/k8s-bootstrap"
  }

  assert {
    condition = (
      helm_release.external_secrets.name == "external-secrets" && helm_release.external_secrets.namespace == "external-secrets" &&
      anytrue([for s in helm_release.external_secrets.set : s.name == "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn" && s.value == var.eso_irsa_role_arn])
    )
    error_message = "the External Secrets service account must match the ESO role's trust policy and carry its ARN"
  }

  assert {
    condition     = helm_release.external_secrets.version == "2.1.0"
    error_message = "The External Secrets chart is not pinned to 2.1.0, so check the webhook value names below"
  }

  assert {
    condition     = anytrue([for s in helm_release.external_secrets.set : s.name == "webhook.replicaCount" && s.value == "2"])
    error_message = "The External Secrets webhook does not run two replicas"
  }

  assert {
    condition     = anytrue([for s in helm_release.external_secrets.set : s.name == "webhook.podDisruptionBudget.enabled" && s.value == "true"])
    error_message = "The External Secrets webhook has no PodDisruptionBudget"
  }
}
