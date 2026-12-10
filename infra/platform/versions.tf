terraform {
  required_version = ">= 1.10, < 2.0"
  backend "s3" {
  }
  required_providers {
    helm = {
      source  = "hashicorp/helm",
      version = "2.17.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes",
      version = "2.38.0"
    }
  }
}
provider "helm" {
  kubernetes {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = var.primary_context
  }
}
provider "helm" {
  alias = "dr"
  kubernetes {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = var.dr_context
  }
}
provider "kubernetes" {
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = var.primary_context
}
provider "kubernetes" {
  alias          = "dr"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = var.dr_context
}
