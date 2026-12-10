variable "environment" {
  type = string
}
variable "region" {
  type    = string
  default = "eu-central-1"
}
variable "dr_region" {
  type    = string
  default = "eu-west-1"
}
variable "zones" {
  type = list(string)
}
variable "dr_zones" {
  type = list(string)
}
variable "nodes_per_zone" {
  type = number
}
variable "node_type" {
  type = string
}
variable "pg_shards" {
  type = number
}
variable "pg_instance_type" {
  type = string
}
variable "pg_storage_gib" {
  type = number
}
variable "pg_iops" {
  type = number
}
variable "pg_throughput_mib" {
  type = number
}
variable "cache_shards" {
  type = number
}
variable "cache_node_type" {
  type = string
}
variable "kafka_node_type" {
  type = string
}
variable "kafka_storage_gib" {
  type = number
}
variable "bucket_suffix" {
  type = string
}
variable "kubernetes_version" {
  type    = string
  default = "1.35"
}
check "environment" {
  assert {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be dev or prod"
  }
}
