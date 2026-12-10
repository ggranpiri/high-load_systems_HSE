output "primary" {
  value = merge(module.primary.connection, {
    postgres = {
      for k, v in aws_db_instance.primary : k => v.address
    }
    postgres_secret_arns = {
      for k, v in aws_secretsmanager_secret.postgres : k => v.arn
    }
    postgres_dr = {
      for k, v in aws_db_instance.dr : k => v.address
    }
  })
}
output "dr" {
  value = local.prod ? merge(module.dr[0].connection, {
    postgres = {
      for k, v in aws_db_instance.dr : k => v.address
    }
    postgres_secret_arns = {
      for k, v in aws_secretsmanager_secret.postgres : k => replace(v.arn, var.region, var.dr_region)
    }
    postgres_dr = {
      for k, v in aws_db_instance.primary : k => v.address
    }
  }) : null
}
