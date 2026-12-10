terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  backend "s3" {
  }
  required_providers {
    aws = {
      source  = "hashicorp/aws",
      version = "6.20.0"
    }
    random = {
      source  = "hashicorp/random",
      version = "3.7.2"
    }
  }
}
provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = "Mentoria",
      Environment = var.environment
    }
  }
}
provider "aws" {
  alias  = "dr"
  region = var.dr_region
  default_tags {
    tags = {
      Project     = "Mentoria",
      Environment = var.environment,
      Role        = "DR"
    }
  }
}
