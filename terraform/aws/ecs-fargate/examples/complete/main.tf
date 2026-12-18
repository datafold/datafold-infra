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
    tags = var.tags
  }
}

# The module uses awscc for the two resources of butterfly_config.environments.
# Terraform configures it also when environments is off.
provider "awscc" {
  region = var.region
}

module "butterfly" {
  source = "../.."

  name = var.name
  tags = var.tags

  network_config = {
    vpc_cidr           = "10.42.0.0/16"
    public_subnets     = ["10.42.0.0/24", "10.42.1.0/24", "10.42.2.0/24"]
    private_subnets    = ["10.42.10.0/24", "10.42.11.0/24", "10.42.12.0/24"]
    single_az          = false # tasks spread over all three AZs
    single_nat_gateway = false # one NAT gateway per AZ
  }

  database_config = {
    instance_class          = "db.m7g.large"
    allocated_storage       = 100
    max_allocated_storage   = 500
    multi_az                = true
    backup_retention_period = 14
    # Every server task may open ~210 connections, every worker task its own
    # pool: budget for server.instances plus every class's instances.
    max_connections = 800
  }

  registry_config = {
    repository_url = var.repository_url
    tag            = var.image_tag
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
    environment     = "prod"

    # Web tier: a fixed two tasks behind the ALB.
    server = {
      cpu         = 4096
      memory      = 16384
      instances   = 2
      web_workers = 8
    }

    # Agent environments: one waiting worker in an ECS isolated task, which
    # can build the sandbox an environment runs commands in (README →
    # "Environments"). Each host serves one organisation; raise `hosts` for
    # more organisations with environments in use at once.
    environments = {
      hosts = 1
    }

    # The module's three worker classes, split by what their work consumes,
    # each one ECS service of fixed size (`butterfly-worker-diffs`, …). Setting
    # `workers` replaces the default map, so every class is listed. The queue
    # lists are disjoint and cover every queue a stock worker serves: on ECS
    # every queue needs a class with tasks, since there are no burst workers yet.
    workers = {
      # The scheduler class: the one class that names `io`, with
      # `orchestration` beside it (its parents start their children on
      # `io`). Crons, short work, the diff/monitor parents that mostly wait,
      # and KG builds.
      scheduler = {
        queues                = "io,orchestration,monitors,compute,highmem"
        instances             = 1
        cpu                   = 2048
        memory                = 8192
        ephemeral_storage_gib = 30
      }
      # Every diff, large ones included, with their warehouse phases. An OOM
      # in a diff stops one task of this class only. Raise `instances` for
      # more concurrent diffs.
      diffs = {
        queues                = "storage,storagehigh,warehouse"
        instances             = 1
        cpu                   = 4096
        memory                = 30720
        ephemeral_storage_gib = 200
      }
      # Thunderbolt agent runs and goal runs.
      thunderbolt = {
        queues                = "thunderbolt,ci"
        instances             = 1
        cpu                   = 2048
        memory                = 16384
        ephemeral_storage_gib = 50
      }
    }

    # The admin panel stays off (sudo = null). Enable only when Datafold asks:
    # sudo = { allowed_emails = ["admin@example.com"] }
  }

  alb_config = {
    ingress_cidrs       = var.ingress_cidrs
    deletion_protection = true
  }

  # A certificate already in ACM (same region), e.g. imported from your CA.
  certificate_config = {
    source = "imported"
    arn    = var.certificate_arn
  }

  log_config = {
    retention_in_days = 90
  }

  # Logs always go to stdout (CloudWatch Logs). Metrics go to an Amazon
  # Managed Service for Prometheus workspace through the module's collector,
  # or, with `otel_endpoint` set, logs, metrics and traces go to your own
  # OpenTelemetry Collector instead.
  otel_config = {
    collector           = var.otel_endpoint == null ? {} : null
    endpoint            = var.otel_endpoint
    resource_attributes = { "service.namespace" = "data-platform" }
    env = {
      OTEL_TRACES_SAMPLER     = "parentbased_traceidratio"
      OTEL_TRACES_SAMPLER_ARG = "0.1"
    }
  }
}
