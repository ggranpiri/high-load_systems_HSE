resource "aws_db_subnet_group" "primary" {
  name       = "${local.name}-postgres"
  subnet_ids = module.primary.private_subnets
}
resource "aws_db_subnet_group" "dr" {
  provider   = aws.dr
  count      = local.prod ? 1 : 0
  name       = "${local.name}-postgres-dr"
  subnet_ids = module.dr[0].private_subnets
}
resource "random_password" "postgres" {
  for_each = local.shards
  length   = 32
  special  = false
}
resource "aws_secretsmanager_secret" "postgres" {
  for_each                = local.shards
  name                    = "${local.name}/postgres/${each.key}"
  recovery_window_in_days = 30
  dynamic "replica" {
    for_each = local.prod ? [var.dr_region] : []
    content { region = replica.value }
  }
}
resource "aws_secretsmanager_secret_version" "postgres" {
  for_each  = local.shards
  secret_id = aws_secretsmanager_secret.postgres[each.key].id
  secret_string = jsonencode({
    username = "mentoria",
    password = random_password.postgres[each.key].result
  })
}
resource "aws_db_parameter_group" "postgres" {
  name   = "${local.name}-postgres17"
  family = "postgres17"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "synchronous_commit"
    value = "on"
  }
}
resource "aws_db_instance" "primary" {
  for_each                  = local.shards
  identifier                = "${local.name}-pg-${each.key}"
  engine                    = "postgres"
  engine_version            = "17"
  instance_class            = var.pg_instance_type
  allocated_storage         = var.pg_storage_gib
  storage_type              = "gp3"
  iops                      = var.pg_iops == 0 ? null : var.pg_iops
  storage_throughput        = var.pg_throughput_mib == 0 ? null : var.pg_throughput_mib
  storage_encrypted         = true
  multi_az                  = local.prod
  db_name                   = "mentoria"
  username                  = "mentoria"
  password                  = random_password.postgres[each.key].result
  db_subnet_group_name      = aws_db_subnet_group.primary.name
  vpc_security_group_ids    = [module.primary.data_security_group]
  parameter_group_name      = aws_db_parameter_group.postgres.name
  backup_retention_period   = local.prod ? 30 : 1
  publicly_accessible       = false
  deletion_protection       = local.prod
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name}-pg-${each.key}-final"
}
resource "aws_kms_key" "dr_database" {
  provider            = aws.dr
  count               = local.prod ? 1 : 0
  description         = "Mentoria cross-region PostgreSQL replicas"
  enable_key_rotation = true
}
resource "aws_db_instance" "dr" {
  provider = aws.dr
  for_each = local.prod ? local.shards : {
  }
  identifier                = "${local.name}-pg-dr-${each.key}"
  replicate_source_db       = aws_db_instance.primary[each.key].arn
  instance_class            = var.pg_instance_type
  storage_type              = "gp3"
  iops                      = var.pg_iops
  storage_throughput        = var.pg_throughput_mib
  storage_encrypted         = true
  kms_key_id                = aws_kms_key.dr_database[0].arn
  multi_az                  = true
  db_subnet_group_name      = aws_db_subnet_group.dr[0].name
  vpc_security_group_ids    = [module.dr[0].data_security_group]
  backup_retention_period   = 30
  publicly_accessible       = false
  deletion_protection       = true
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name}-pg-dr-${each.key}-final"
}
resource "aws_vpc_security_group_ingress_rule" "replica_probe" {
  provider          = aws.dr
  count             = local.prod ? 1 : 0
  security_group_id = module.dr[0].data_security_group
  cidr_ipv4         = "10.10.0.0/16"
  from_port         = 5432
  to_port           = 5432
  ip_protocol       = "tcp"
}
