terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.16, < 7.0"
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = ">= 1.112, < 2.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "butterfly"
      Terraform = "true"
    }
  }
}

# The module uses awscc for the two resources of butterfly_config.environments.
# Terraform configures it also when environments is off.
provider "awscc" {
  region = var.region
}

module "butterfly" {
  source = "../.."

  registry_config = {
    repository_url = var.repository_url
    tag            = var.image_tag
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
  }
}
