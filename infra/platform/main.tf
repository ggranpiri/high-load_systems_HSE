data "terraform_remote_state" "cloud" {
  backend = "s3"
  config = {
    bucket  = var.cloud_state_bucket,
    key     = var.cloud_state_key,
    region  = var.region,
    encrypt = true
  }
}
module "primary" {
  source                 = "./modules/cluster"
  environment            = var.environment
  active                 = true
  connection             = data.terraform_remote_state.cloud.outputs.primary
  peer_bucket            = var.environment == "prod" ? data.terraform_remote_state.cloud.outputs.dr.bucket : ""
  monitoring_values_file = abspath("${path.module}/${var.monitoring_values_file}")
  domain                 = var.domain
  certificate_secret     = var.certificate_secret
  runtime_secrets        = var.runtime_secrets
}
module "dr" {
  count  = var.environment == "prod" ? 1 : 0
  source = "./modules/cluster"
  providers = {
    helm       = helm.dr,
    kubernetes = kubernetes.dr
  }
  environment            = var.environment
  active                 = false
  connection             = data.terraform_remote_state.cloud.outputs.dr
  peer_bucket            = data.terraform_remote_state.cloud.outputs.primary.bucket
  monitoring_values_file = abspath("${path.module}/${var.monitoring_values_file}")
  domain                 = var.domain
  certificate_secret     = var.certificate_secret
  runtime_secrets        = var.runtime_secrets
}
