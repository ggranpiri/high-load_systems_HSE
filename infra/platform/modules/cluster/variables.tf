variable "environment" {
  type = string
}
variable "active" {
  type = bool
}
variable "connection" {
  type = any
}
variable "peer_bucket" {
  type = string
}
variable "monitoring_values_file" {
  type = string
}
variable "domain" {
  type = string
}
variable "certificate_secret" {
  type = string
}
variable "runtime_secrets" {
  type      = map(string)
  sensitive = true
}
