variable "environment" {
  type = string
}
variable "region" {
  type = string
}
variable "kubeconfig_path" {
  type = string
}
variable "primary_context" {
  type = string
}
variable "dr_context" {
  type = string
}
variable "cloud_state_bucket" {
  type = string
}
variable "cloud_state_key" {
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
  validation {
    condition     = alltrue([for k in ["TLS_CERT", "TLS_KEY", "LLM_API_KEY", "MEDIA_API_KEY", "JWT_ISSUER", "JWT_JWKS_URL"] : try(length(var.runtime_secrets[k]) > 0, false)])
    error_message = "Supply TLS_CERT, TLS_KEY, LLM_API_KEY, MEDIA_API_KEY, JWT_ISSUER and JWT_JWKS_URL via a secure input."
  }
}
