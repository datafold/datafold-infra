terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.70, < 5.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.11, < 3.0"
    }
  }
}

# Authenticates with the Azure CLI session (`az login`) or ARM_* variables.
provider "azurerm" {
  subscription_id = var.subscription_id

  # A fresh subscription has none of these registered.
  resource_provider_registrations = "core"
  resource_providers_to_register = [
    "Microsoft.App",
    "Microsoft.DBforPostgreSQL",
    "Microsoft.OperationalInsights",
    "Microsoft.ManagedIdentity",
    "Microsoft.Insights", # otel_config.collector
    "Microsoft.Monitor",  # otel_config.collector
  ]

  features {
    key_vault {
      purge_soft_delete_on_destroy    = true
      recover_soft_deleted_key_vaults = true
    }
    postgresql_flexible_server {
      restart_server_on_configuration_value_change = true
    }
    resource_group {
      prevent_deletion_if_contains_resources = true
    }
  }
}

# The OTLP data collection rule of otel_config.collector.
provider "azapi" {
  subscription_id = var.subscription_id
}

module "butterfly" {
  source = "../.."

  name     = "butterfly"
  location = var.location
  tags     = var.tags

  # Deploy into a resource group you already own instead of creating one.
  resource_group = {
    create = false
    name   = var.resource_group_name
  }

  network_config = {
    vnet_cidr            = "10.62.0.0/16"
    aca_subnet_cidr      = "10.62.0.0/23"
    postgres_subnet_cidr = "10.62.2.0/24"
    sandbox_subnet_cidr  = "10.62.4.0/23" # only used with butterfly_config.environments
  }

  # General Purpose SKU with zone-redundant HA (Burstable SKUs cannot do HA).
  database_config = {
    sku_name              = "GP_Standard_D2ds_v5"
    storage_mb            = 262144
    backup_retention_days = 14
    zone                  = "1"
    # Every server instance may open ~210 connections, every worker its own
    # pools: 2 server instances, 2 floor workers, up to 2 burst workers and
    # the pool controller.
    max_connections = 800
    high_availability = {
      mode                      = "ZoneRedundant"
      standby_availability_zone = "2"
    }
  }

  registry_config = {
    login_server = var.registry_login_server
    repository   = var.registry_repository
    tag          = var.image_tag
    acr_id       = var.acr_id
  }

  # One dedicated 4 vCPU / 16 GiB node for the diffs floor worker, which
  # needs more memory than Consumption's 8 GiB; everything else stays on
  # Consumption.
  workload_profiles = [
    { name = "Consumption", workload_profile_type = "Consumption" },
    { name = "D4", workload_profile_type = "D4", minimum_count = 1, maximum_count = 1 },
  ]

  butterfly_config = {
    hostname        = var.hostname
    create_services = var.create_services
    environment     = "prod"

    # Web tier: a fixed two instances.
    server = {
      cpu       = 2
      memory    = "4Gi"
      instances = 2
    }

    # The module's three worker classes, split by what their work consumes.
    # Setting `workers` replaces the default map, so every class is listed.
    # The queue lists are disjoint and together cover every queue a stock
    # worker serves.
    workers = {
      # The scheduler class: crons, short work, the parents that mostly
      # wait, and KG builds. One floor worker, always up; it never bursts.
      scheduler = {
        queues    = "io,orchestration,monitors,compute,highmem"
        instances = 1
        cpu       = 4
        memory    = "8Gi"
      }
      # Every diff, large ones included, with their warehouse phases. One
      # floor worker on the dedicated D4 node: 16 GiB over 2 + 1 diff slots
      # is ~4 GiB a diff, twice what Consumption's 8 GiB gives.
      diffs = {
        queues           = "storage,storagehigh,warehouse"
        instances        = 1
        cpu              = 4
        memory           = "16Gi"
        workload_profile = "D4"
      }
      # Thunderbolt agent runs and goal runs: no floor worker, up to two burst
      # workers that the pool controller starts while that work is queued or
      # running and that exit once they are drained or idle for 300 s.
      thunderbolt = {
        queues    = "thunderbolt,ci"
        instances = 0
        cpu       = 4
        memory    = "8Gi"
        burst     = { max_jobs = 2 }
      }
    }

    # Agent environments stay off (environments = null): requests for one are
    # answered `no_cell`. To run them, one host at a time with its worker in a
    # Container Apps Sandbox of 8 vCPU, 16 GiB and 160 GiB (README →
    # "Environments"), uncomment this once the deployment runs a Butterfly
    # build that has the launcher (`datafold.dbos.sandbox_burst`); with an older build the requests
    # wait for a worker that never comes.
    # environments = { max_hosts = 1, cpu = 8 }

    # Admin panel stays off (sudo = null). To enable it:
    # sudo = { allowed_emails = ["admin@example.com"] }
  }

  # Certificate obtained outside Terraform and uploaded to the environment
  # (`terraform output commands` → certificate_upload).
  custom_domain_config = {
    enabled = var.certificate_id != null
    certificate = {
      source         = var.certificate_id == null ? "managed" : "imported"
      certificate_id = var.certificate_id
    }
  }

  key_vault_config = {
    soft_delete_retention_days = 30
    purge_protection_enabled   = true
  }

  log_config = {
    retention_in_days = 90
  }

  # Logs always go to stdout (Log Analytics). Logs, metrics and traces also go
  # over OTLP: to Azure Monitor through the module's collector, or, with
  # `otel_endpoint` set, to your own OpenTelemetry Collector instead.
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
