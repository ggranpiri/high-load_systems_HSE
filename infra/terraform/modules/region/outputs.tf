output "vpc_id" {
  value = aws_vpc.this.id
}
output "private_subnets" {
  value = [for z in var.zones : aws_subnet.private[z].id]
}
output "private_route_tables" {
  value = [for z in var.zones : aws_route_table.private[z].id]
}
output "data_security_group" {
  value = aws_security_group.data.id
}
output "connection" {
  value = {
    cluster_name     = aws_eks_cluster.this.name
    region           = var.region
    vpc_id           = aws_vpc.this.id
    public_subnets   = [for z in var.zones : aws_subnet.public[z].id]
    ingress_eips     = [for z in var.zones : aws_eip.ingress[z].id]
    ebs_role_arn     = aws_iam_role.ebs.arn
    lb_role_arn      = aws_iam_role.lb.arn
    app_role_arn     = aws_iam_role.apps.arn
    kafka_brokers    = aws_msk_cluster.this.bootstrap_brokers_tls
    cache_endpoint   = local.prod ? aws_elasticache_replication_group.this.configuration_endpoint_address : aws_elasticache_replication_group.this.primary_endpoint_address
    cache_secret_arn = aws_secretsmanager_secret.cache.arn
    bucket           = aws_s3_bucket.files.id
  }
}
