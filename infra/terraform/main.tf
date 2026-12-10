locals {
  prod = var.environment == "prod"
  name = "mentoria-${var.environment}"
  shards = {
    for i in range(var.pg_shards) : format("%03d", i) => i
  }
}
module "primary" {
  source             = "./modules/region"
  name               = local.name
  environment        = var.environment
  region             = var.region
  zones              = var.zones
  node_zones         = local.prod ? var.zones : slice(var.zones, 0, 1)
  cidr               = "10.10.0.0/16"
  nodes_per_zone     = var.nodes_per_zone
  node_type          = var.node_type
  kubernetes_version = var.kubernetes_version
  cache_shards       = var.cache_shards
  cache_node_type    = var.cache_node_type
  kafka_node_type    = var.kafka_node_type
  kafka_storage_gib  = var.kafka_storage_gib
  bucket_suffix      = var.bucket_suffix
}
module "dr" {
  count  = local.prod ? 1 : 0
  source = "./modules/region"
  providers = {
    aws = aws.dr
  }
  name               = "${local.name}-dr"
  environment        = var.environment
  region             = var.dr_region
  zones              = var.dr_zones
  node_zones         = var.dr_zones
  cidr               = "10.20.0.0/16"
  nodes_per_zone     = var.nodes_per_zone
  node_type          = var.node_type
  kubernetes_version = var.kubernetes_version
  cache_shards       = var.cache_shards
  cache_node_type    = var.cache_node_type
  kafka_node_type    = var.kafka_node_type
  kafka_storage_gib  = var.kafka_storage_gib
  bucket_suffix      = var.bucket_suffix
}
resource "aws_vpc_peering_connection" "dr" {
  count       = local.prod ? 1 : 0
  vpc_id      = module.primary.vpc_id
  peer_vpc_id = module.dr[0].vpc_id
  peer_region = var.dr_region
}
resource "aws_vpc_peering_connection_accepter" "dr" {
  provider                  = aws.dr
  count                     = local.prod ? 1 : 0
  vpc_peering_connection_id = aws_vpc_peering_connection.dr[0].id
  auto_accept               = true
}
resource "aws_route" "to_dr" {
  for_each = local.prod ? {
    for i in range(length(var.zones)) : tostring(i) => i
    } : {
  }
  route_table_id            = module.primary.private_route_tables[each.value]
  destination_cidr_block    = "10.20.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.dr[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.dr]
}
resource "aws_route" "from_dr" {
  provider = aws.dr
  for_each = local.prod ? {
    for i in range(length(var.dr_zones)) : tostring(i) => i
    } : {
  }
  route_table_id            = module.dr[0].private_route_tables[each.value]
  destination_cidr_block    = "10.10.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.dr[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.dr]
}
