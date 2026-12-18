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

  # A VPC someone else owns: the module reads it and changes nothing in it.
  # The ALB is internal (network_config.internal defaults to !create).
  network_config = {
    create             = false
    vpc_id             = var.vpc_id
    private_subnet_ids = var.private_subnet_ids
    alb_subnet_ids     = var.alb_subnet_ids
  }

  alb_config = {
    ingress_cidrs = var.ingress_cidrs
  }

  # A hostname in private DNS cannot pass ACM's DNS validation: import the
  # certificate into ACM in this region first.
  certificate_config = {
    source = "imported"
    arn    = var.certificate_arn
  }

  database_config = {
    kms_key_arn = var.rds_kms_key_arn
  }

  registry_config = {
    repository_url = var.repository_url
    tag            = var.image_tag
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
  }
}
