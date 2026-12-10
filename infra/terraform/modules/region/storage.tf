resource "aws_security_group" "data" {
  name   = "${var.name}-data"
  vpc_id = aws_vpc.this.id
}
resource "aws_vpc_security_group_ingress_rule" "data" {
  for_each                     = toset(["5432", "6379", "9094"])
  security_group_id            = aws_security_group.data.id
  referenced_security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = tonumber(each.key)
  to_port                      = tonumber(each.key)
}
resource "aws_vpc_security_group_ingress_rule" "data_internal" {
  security_group_id            = aws_security_group.data.id
  referenced_security_group_id = aws_security_group.data.id
  ip_protocol                  = "-1"
}
resource "aws_vpc_security_group_egress_rule" "data" {
  security_group_id = aws_security_group.data.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}
resource "aws_elasticache_subnet_group" "this" {
  name       = "${var.name}-cache"
  subnet_ids = [for z in var.zones : aws_subnet.private[z].id]
}
resource "random_password" "cache" {
  length  = 32
  special = false
}
resource "aws_secretsmanager_secret" "cache" {
  name                    = "${var.name}/cache"
  recovery_window_in_days = 30
}
resource "aws_secretsmanager_secret_version" "cache" {
  secret_id     = aws_secretsmanager_secret.cache.id
  secret_string = random_password.cache.result
}
resource "aws_elasticache_replication_group" "this" {
  replication_group_id       = "${var.name}-cache"
  description                = "Rebuildable work cache"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = var.cache_node_type
  num_node_groups            = local.prod ? var.cache_shards : null
  replicas_per_node_group    = local.prod ? 2 : null
  num_cache_clusters         = local.prod ? null : 1
  parameter_group_name       = local.prod ? "default.redis7.cluster.on" : "default.redis7"
  subnet_group_name          = aws_elasticache_subnet_group.this.name
  security_group_ids         = [aws_security_group.data.id]
  automatic_failover_enabled = local.prod
  multi_az_enabled           = local.prod
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  auth_token                 = random_password.cache.result
  snapshot_retention_limit   = local.prod ? 1 : 0
}
resource "aws_msk_configuration" "this" {
  name              = "${var.name}-kafka"
  kafka_versions    = ["3.8.x"]
  server_properties = <<-CONFIG
 auto.create.topics.enable=false
 default.replication.factor=${local.prod ? 3 : 2}
 min.insync.replicas=${local.prod ? 2 : 1}
 unclean.leader.election.enable=false
 log.retention.hours=${local.prod ? 24 : 6}
 num.partitions=${local.prod ? 256 : 3}
 CONFIG
}
resource "aws_msk_cluster" "this" {
  cluster_name           = "${var.name}-kafka"
  kafka_version          = "3.8.x"
  number_of_broker_nodes = length(var.zones)
  broker_node_group_info {
    instance_type   = var.kafka_node_type
    client_subnets  = [for z in var.zones : aws_subnet.private[z].id]
    security_groups = [aws_security_group.data.id]
    storage_info {
      ebs_storage_info {
        volume_size = var.kafka_storage_gib
      }
    }
  }
  client_authentication {
    unauthenticated = true
  }
  encryption_info {
    encryption_in_transit {
      client_broker = "TLS"
      in_cluster    = true
    }
  }
  configuration_info {
    arn      = aws_msk_configuration.this.arn
    revision = aws_msk_configuration.this.latest_revision
  }
}
resource "aws_s3_bucket" "files" {
  bucket = "${var.name}-files-${var.bucket_suffix}"
}
resource "aws_s3_bucket_public_access_block" "files" {
  bucket                  = aws_s3_bucket.files.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
resource "aws_s3_bucket_versioning" "files" {
  bucket = aws_s3_bucket.files.id
  versioning_configuration {
    status = "Enabled"
  }
}
resource "aws_s3_bucket_server_side_encryption_configuration" "files" {
  bucket = aws_s3_bucket.files.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}
resource "aws_s3_bucket_lifecycle_configuration" "files" {
  bucket = aws_s3_bucket.files.id
  rule {
    id     = "retention"
    status = "Enabled"
    filter {
    }
    expiration {
      days = 365
    }
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
  depends_on = [aws_s3_bucket_versioning.files]
}
