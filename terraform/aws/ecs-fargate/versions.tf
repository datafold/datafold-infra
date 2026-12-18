terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.16, < 7.0" # 6.16: aws_prometheus_resource_policy
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = ">= 1.112, < 2.0" # the two fields of an ECS isolated task (environments.tf), which aws does not have yet
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9, < 1.0" # the wait before the environments capacity provider (environments.tf)
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6, < 4.0"
    }
  }
}
