# postgres: Provisions an RDS PostgreSQL instance in a private subnet.
# https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_PostgreSQL.html
# IAM auth: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html

resource "aws_db_subnet_group" "this" {
  name       = "${var.identifier}-subnet-group"
  subnet_ids = var.subnet_ids
}

locals {
  byo_security_group = var.existing_security_group_id != null && var.existing_security_group_id != ""
  security_group_id  = local.byo_security_group ? var.existing_security_group_id : aws_security_group.this[0].id
}

# Preserves state: without this, existing deployments would see their RDS
# security group destroyed and recreated just from the count above changing
# its address from aws_security_group.this to aws_security_group.this[0].
moved {
  from = aws_security_group.this
  to   = aws_security_group.this[0]
}

# Skipped when var.existing_security_group_id is set. Terraform never
# writes rules onto a customer-supplied security group (attach-only BYO).
resource "aws_security_group" "this" {
  count = local.byo_security_group ? 0 : 1

  name        = "${var.identifier}-sg"
  description = "Allow PostgreSQL access"
  vpc_id      = var.vpc_id

  ingress {
    description     = "Postgres ingress"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    cidr_blocks     = var.ingress_cidrs
    security_groups = var.ingress_security_group_ids
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [var.vpc_cidr_block]
  }
}

resource "aws_db_instance" "this" {
  identifier            = var.identifier
  db_name               = var.db_name
  engine                = "postgres"
  engine_version        = var.engine_version
  instance_class        = var.instance_type
  allocated_storage     = var.storage_gb
  max_allocated_storage = var.max_storage_gb
  username              = var.username
  password              = var.password

  db_subnet_group_name    = aws_db_subnet_group.this.name
  vpc_security_group_ids  = [local.security_group_id]
  publicly_accessible     = false
  deletion_protection     = var.deletion_protection
  storage_encrypted       = true
  backup_retention_period = var.backup_retention_period
  # Automated and final snapshots carry the instance's tags, default_tags included.
  copy_tags_to_snapshot = true

  iam_database_authentication_enabled = var.iam_database_authentication_enabled
  skip_final_snapshot                 = var.skip_final_snapshot
  final_snapshot_identifier           = var.skip_final_snapshot ? null : "${var.identifier}-final"

  # Prevents terraform from trying to downsize a database that scaled up automatically.
  # To manually increase the storage, you can use the AWS console.
  lifecycle {
    ignore_changes = [allocated_storage]
  }
}

# IAM policy for RDS IAM authentication
# This policy allows connecting to the database using IAM credentials
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_iam_policy" "rds_iam_auth" {
  count = var.iam_database_authentication_enabled && var.iam_database_user != null ? 1 : 0

  name        = "${var.identifier}-rds-iam-auth"
  description = "Allows IAM authentication to RDS PostgreSQL instance ${var.identifier}"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "rds-db:connect"
        Resource = "arn:aws:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.this.resource_id}/${var.iam_database_user}"
      }
    ]
  })
}

# Attach the policy to the specified IAM role (e.g., IRSA role for K8s pods)
resource "aws_iam_role_policy_attachment" "rds_iam_auth" {
  count = var.iam_database_authentication_enabled && var.iam_database_user != null && var.iam_auth_role_name != null ? 1 : 0

  role       = var.iam_auth_role_name
  policy_arn = aws_iam_policy.rds_iam_auth[0].arn
}

# NOTE: The IAM database user must be created manually in PostgreSQL.
# Connect as the admin user and run:
#
#   CREATE USER <iam_database_user>;
#   GRANT rds_iam TO <iam_database_user>;
#   GRANT ALL PRIVILEGES ON DATABASE <db_name> TO <iam_database_user>;
#   GRANT USAGE ON SCHEMA public TO <iam_database_user>;
#   GRANT ALL PRIVILEGES ON SCHEMA public TO <iam_database_user>;
#   GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO <iam_database_user>;
#   GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO <iam_database_user>;
#   ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO <iam_database_user>;
#   ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO <iam_database_user>;
