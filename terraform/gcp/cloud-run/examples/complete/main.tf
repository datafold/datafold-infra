terraform {
  required_version = ">= 1.11"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 7.18, < 8.0"
    }
  }

  # The state holds the database password and the encryption key: use a
  # remote backend with encryption and restricted access, e.g.
  # backend "gcs" { bucket = "my-terraform-state" prefix = "butterfly" }
}

provider "google" {
  project = var.project_id
  region  = var.region

  default_labels = var.labels
}

module "butterfly" {
  source = "../.."
  # From another configuration:
  # source = "git::https://github.com/datafold/datafold-infra.git//terraform/gcp/cloud-run?ref=terraform-gcp-cloud-run-v0.1.0"

  project_id = var.project_id
  region     = var.region
  name       = var.name
  labels     = var.labels

  # APIs managed by your project factory? Set false.
  enable_apis = true

  network_config = {
    subnet_cidr = "10.61.0.0/20"
    psa_cidr    = "10.61.16.0/20"
  }

  # High availability: a standby in a second zone, a larger tier and disk.
  # Raise max_connections with server.instances and the workers' instances.
  database_config = {
    tier                  = "db-custom-4-15360" # 4 vCPU / 15 GiB
    availability_type     = "REGIONAL"
    disk_size             = 100
    disk_autoresize_limit = 500
    retained_backups      = 14
    max_connections       = 1000 # ~210 per server instance (2) plus every worker instance's own pool (3)
  }

  registry_config = {
    repository_url = var.image_repository
    tag            = var.image_tag # a sha256:<digest> pins the exact image
  }

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
    environment     = "prod"
    log_level       = "INFO"

    # Datafold support panel; leave unset unless Datafold support asks.
    sudo = null

    # Web tier: a fixed two instances (Terraform owns the count).
    server = {
      cpu         = "4"
      memory      = "16Gi"
      instances   = 2
      web_workers = 8
    }

    # The module's three worker classes, one worker pool each
    # (`butterfly-worker-scheduler`, …), every one a fixed count of floor
    # workers that Terraform owns (module README → "Scaling"). Setting
    # `workers` replaces the default map, so every class is listed. Together
    # they serve every stock queue: Cloud Run has no burst workers yet, so a
    # queue no class names waits for ever.
    workers = {
      # The scheduler class: `io` with `orchestration` (orchestration
      # parents dispatch their children onto io), the drain-only `monitors`,
      # and KG builds. Its floor worker fires the crons.
      scheduler = {
        queues    = "io,orchestration,monitors,compute,highmem"
        instances = 1
        cpu       = "2"
        memory    = "8Gi"
      }
      # Every diff, large ones included, with their warehouse phases. The
      # largest instance, because a diff's scratch is memory on Cloud Run.
      # Raise `instances` for more concurrent diffs.
      diffs = {
        queues    = "storage,storagehigh,warehouse"
        instances = 1
        cpu       = "8"
        memory    = "32Gi"
      }
      # Thunderbolt agent runs and goal runs.
      thunderbolt = {
        queues    = "thunderbolt,ci"
        instances = 1
        cpu       = "4"
        memory    = "16Gi"
      }
    }
  }

  lb_config = {
    ssl_policy_profile = "MODERN"
    ssl_policy_min_tls = "TLS_1_2"
    log_sample_rate    = 0.5
  }

  # A certificate you uploaded yourself (README → "Operations"); the private
  # key never enters Terraform state.
  certificate_config = {
    source = "imported"
    name   = var.certificate_name
  }

  # Logs always go to stdout (the platform's log service). Setting an endpoint
  # also exports logs, metrics and traces to your OpenTelemetry Collector.
  otel_config = {
    endpoint            = var.otel_endpoint
    resource_attributes = { "service.namespace" = "data-platform" }
    env = {
      OTEL_TRACES_SAMPLER     = "parentbased_traceidratio"
      OTEL_TRACES_SAMPLER_ARG = "0.1"
    }
  }
}
