# Password in state on purpose: the app needs a static credential (no IAM
# token auth, no rotation). No specials so the URL needs no percent-encoding.
resource "random_password" "db" {
  length  = 32
  special = false
}

module "db" {
  source  = "terraform-aws-modules/rds/aws"
  version = "~> 6.10"

  identifier = local.name

  engine               = "postgres"
  engine_version       = var.database_config.engine_version
  family               = var.database_config.family
  major_engine_version = split(".", var.database_config.engine_version)[0]
  instance_class       = var.database_config.instance_class
  ca_cert_identifier   = var.database_config.ca_cert_identifier

  allocated_storage     = var.database_config.allocated_storage
  max_allocated_storage = var.database_config.max_allocated_storage
  storage_type          = var.database_config.storage_type
  storage_encrypted     = true
  kms_key_id            = var.database_config.kms_key_arn

  db_name                     = var.database_config.database_name
  username                    = var.database_config.username
  password                    = random_password.db.result
  manage_master_user_password = false
  port                        = 5432

  multi_az = var.database_config.multi_az
  # single_az pins the instance next to the tasks; Multi-AZ must not name a zone.
  availability_zone      = var.network_config.single_az ? local.first_private_az : null
  create_db_subnet_group = true
  db_subnet_group_name   = "${local.name}-subnets"
  subnet_ids             = local.private_subnet_ids
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false

  # Postgres has no option groups.
  create_db_option_group = false

  # Parameter group. `rds.force_ssl` is already 1 on PG ≥ 15;
  # pinned so the URL's `sslmode=require` is never optional. DBOS's system
  # schema does `CREATE EXTENSION "uuid-ossp"` — allowed by default on RDS
  # (`rds.allowed_extensions = *`), unlike Flexible Server.
  create_db_parameter_group       = true
  parameter_group_name            = "${local.name}-pg${split(".", var.database_config.engine_version)[0]}"
  parameter_group_use_name_prefix = false
  parameter_group_description     = "Butterfly on ECS Fargate"
  parameters = [
    { name = "max_connections", value = tostring(var.database_config.max_connections), apply_method = "pending-reboot" },
    { name = "idle_in_transaction_session_timeout", value = tostring(var.database_config.idle_in_transaction_session_timeout) },
    { name = "rds.force_ssl", value = "1", apply_method = "pending-reboot" }, # RDS reports this one as pending-reboot whatever is asked; matching it avoids a perpetual diff
    { name = "autovacuum", value = "1" },
    { name = "client_encoding", value = "utf8" },
  ]

  apply_immediately          = true
  auto_minor_version_upgrade = true
  maintenance_window         = var.database_config.maintenance_window
  backup_window              = var.database_config.backup_window
  backup_retention_period    = var.database_config.backup_retention_period
  copy_tags_to_snapshot      = true
  skip_final_snapshot        = var.database_config.skip_final_snapshot
  deletion_protection        = var.database_config.deletion_protection

  enabled_cloudwatch_logs_exports        = ["postgresql", "upgrade"]
  create_cloudwatch_log_group            = true
  cloudwatch_log_group_retention_in_days = var.database_config.log_retention_in_days

  performance_insights_enabled = var.database_config.performance_insights_enabled
  create_monitoring_role       = false
  monitoring_interval          = 0

  tags = merge(local.tags, { Name = local.name })
}

locals {
  database_url = "postgresql://${var.database_config.username}:${random_password.db.result}@${module.db.db_instance_address}:5432/${var.database_config.database_name}?sslmode=require"
}
