# The root checks which stores exist. Plan the child modules here to inspect
# the RDS settings and the S3 lifecycle rules without exporting them.

mock_provider "aws" {
  source = "./tests/mocks/aws"
}

mock_provider "helm" {}
mock_provider "kubernetes" {}
mock_provider "kubectl" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  vpc_id = "vpc-00000000000000001"
  region = "us-east-2"

  # Platform PostgreSQL
  identifier     = "plantest-dev-pg"
  username       = "plantest"
  password       = "fixture-not-a-real-secret-Aa1"
  subnet_ids     = ["subnet-00000000000000001", "subnet-00000000000000002"]
  vpc_cidr_block = "10.0.0.0/16"
  ingress_cidrs  = ["10.0.0.0/16"]

  # SmithDB metastore
  name                       = "plantest-dev-smithdb"
  namespace                  = "langsmith"
  bucket_name                = "plantest-dev-smithdb"
  private_subnet_ids         = ["subnet-00000000000000001", "subnet-00000000000000002"]
  eks_node_security_group_id = "sg-00000000000000001"
  eks_oidc_provider_url      = "oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
  eks_oidc_provider_arn      = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/0123456789ABCDEF"
}

run "postgres_keeps_backups_and_a_final_snapshot_by_default" {
  command = plan

  module {
    source = "./modules/postgres"
  }

  assert {
    condition = (
      aws_db_instance.this.backup_retention_period == 7 && aws_db_instance.this.deletion_protection &&
      !aws_db_instance.this.skip_final_snapshot && aws_db_instance.this.final_snapshot_identifier == "plantest-dev-pg-final"
    )
    error_message = "RDS must default to seven days of backups, deletion protection and a named final snapshot"
  }
}

run "postgres_can_disable_backups_and_skip_the_final_snapshot" {
  command = plan

  module {
    source = "./modules/postgres"
  }

  variables {
    backup_retention_period = 0
    deletion_protection     = false
    skip_final_snapshot     = true
  }

  assert {
    condition = (
      aws_db_instance.this.backup_retention_period == 0 && !aws_db_instance.this.deletion_protection &&
      aws_db_instance.this.skip_final_snapshot && aws_db_instance.this.final_snapshot_identifier == null
    )
    error_message = "the RDS backup and deletion opt-outs must leave no final snapshot identifier"
  }
}

# Only the dedicated SmithDB PostgreSQL metastore offers Multi-AZ.
run "postgres_metastore_multi_az_and_backup_retention" {
  command = plan

  module {
    source = "./modules/smithdb"
  }

  variables {
    metastore_multi_az                = true
    metastore_backup_retention_period = 21
  }

  assert {
    condition = (
      aws_db_instance.metastore.multi_az && aws_db_instance.metastore.backup_retention_period == 21 &&
      aws_db_instance.metastore.deletion_protection && !aws_db_instance.metastore.skip_final_snapshot &&
      aws_db_instance.metastore.final_snapshot_identifier == "plantest-dev-smithdb-metastore-final"
    )
    error_message = "the metastore must honor Multi-AZ and custom retention without losing its final snapshot"
  }
}

run "postgres_metastore_single_az_without_backups" {
  command = plan

  module {
    source = "./modules/smithdb"
  }

  variables {
    metastore_backup_retention_period = 0
    metastore_deletion_protection     = false
    metastore_skip_final_snapshot     = true
  }

  assert {
    condition = (
      !aws_db_instance.metastore.multi_az && aws_db_instance.metastore.backup_retention_period == 0 &&
      !aws_db_instance.metastore.deletion_protection && aws_db_instance.metastore.skip_final_snapshot &&
      aws_db_instance.metastore.final_snapshot_identifier == null
    )
    error_message = "the metastore must default to single-AZ and honor the backup and deletion opt-outs"
  }
}

# wiring.tftest.hcl covers the root TTL switch in both directions. Only trace
# retention is configurable: raw values must still expire after a day.
run "s3_ttl_expires_each_prefix_on_its_own_schedule" {
  command = plan

  module {
    source = "./modules/storage"
  }

  variables {
    bucket_name        = "plantest-dev-traces"
    versioning_enabled = true
    s3_ttl_enabled     = true
    s3_ttl_short_days  = 5
    s3_ttl_long_days   = 90
  }

  assert {
    condition = {
      for rule in aws_s3_bucket_lifecycle_configuration.ttl[0].rule :
      rule.filter[0].prefix => rule.expiration[0].days if rule.status == "Enabled"
    } == { "ttl_s/" = 5, "ttl_l/" = 90, "ttl_1d/" = 1 }
    error_message = "trace TTLs must follow the short and long inputs without changing the one-day redaction rule"
  }
  assert {
    condition = one([
      for rule in aws_s3_bucket_lifecycle_configuration.ttl[0].rule :
      rule.noncurrent_version_expiration[0].noncurrent_days if rule.filter[0].prefix == "ttl_1d/"
    ]) == 1
    error_message = "the redaction rule must expire previous versions of the raw values too"
  }
}
