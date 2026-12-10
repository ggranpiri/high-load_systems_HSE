variable "name" {
  type = string
}
variable "environment" {
  type = string
}
variable "region" {
  type = string
}
variable "zones" {
  type = list(string)
}
variable "node_zones" {
  type = list(string)
}
variable "cidr" {
  type = string
}
variable "nodes_per_zone" {
  type = number
}
variable "node_type" {
  type = string
}
variable "kubernetes_version" {
  type = string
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
