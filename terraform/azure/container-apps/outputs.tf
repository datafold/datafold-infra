output "resource_group_name" {
  description = "Resource group holding the deployment."
  value       = local.resource_group_name
}

output "egress_ip" {
  description = "NAT gateway public IP — the address databases and warehouses see Butterfly connect from. Null without the module's NAT gateway (network_config.nat_gateway_enabled = false, or network_config.create = false, where egress follows the network's own routing)."
  value       = local.nat_gateway_enabled ? azurerm_public_ip.nat[0].ip_address : null
}

output "postgres_fqdn" {
  description = "Flexible Server FQDN. Resolves only inside the VNet (private DNS zone). Null with database_config.create = false."
  value       = local.create_database ? azurerm_postgresql_flexible_server.this[0].fqdn : null
}

output "postgres_server_name" {
  description = "Flexible Server name. Null with database_config.create = false."
  value       = local.create_database ? azurerm_postgresql_flexible_server.this[0].name : null
}

output "key_vault_name" {
  description = "Key Vault holding the generated secrets."
  value       = azurerm_key_vault.this.name
}

output "identity" {
  description = "User-assigned identity of the apps and the migrate job. Grant AcrPull to `principal_id` on your registry when registry_config.acr_id is not set."
  value = {
    id           = azurerm_user_assigned_identity.this.id
    principal_id = azurerm_user_assigned_identity.this.principal_id
    client_id    = azurerm_user_assigned_identity.this.client_id
  }
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace (customer) id receiving the Container Apps logs."
  value       = azurerm_log_analytics_workspace.this.workspace_id
}

output "environment" {
  description = "Container Apps environment."
  value = {
    id                            = azurerm_container_app_environment.this.id
    name                          = azurerm_container_app_environment.this.name
    default_domain                = azurerm_container_app_environment.this.default_domain
    static_ip_address             = azurerm_container_app_environment.this.static_ip_address
    custom_domain_verification_id = azurerm_container_app_environment.this.custom_domain_verification_id
  }
}

output "image" {
  description = "Image reference every role ran at the last apply. Something that deploys without Terraform (examples/image-sync) moves the apps on; `commands.running_image` shows what the server runs now."
  value       = local.image
}

output "server_fqdn" {
  description = "Platform FQDN of the server app (valid TLS from the start). Null until create_services = true."
  value       = var.butterfly_config.create_services ? azurerm_container_app.server[0].ingress[0].fqdn : null
}

output "server_url" {
  description = "https URL on the platform FQDN. Null until create_services = true. With an internal environment it resolves and answers only inside the VNet (outputs.internal_ingress)."
  value       = var.butterfly_config.create_services ? "https://${azurerm_container_app.server[0].ingress[0].fqdn}" : null
}

output "url" {
  description = "Public URL on butterfly_config.hostname (serves once the DNS records exist and custom_domain_config.enabled = true)."
  value       = "https://${var.butterfly_config.hostname}"
}

output "dns_records" {
  description = "Records to create in your DNS zone before enabling custom_domain_config. The module manages no DNS. With an internal environment the hostname points at your own load balancer (outputs.internal_ingress), not at the server app."
  value = {
    txt = {
      name  = "asuid.${var.butterfly_config.hostname}"
      type  = "TXT"
      value = azurerm_container_app_environment.this.custom_domain_verification_id
      ttl   = 300
    }
    cname = {
      name  = var.butterfly_config.hostname
      type  = "CNAME"
      value = local.internal ? "<your load balancer's public name>" : (var.butterfly_config.create_services ? azurerm_container_app.server[0].ingress[0].fqdn : "<server fqdn — apply with create_services = true first>")
      ttl   = 300
    }
  }
}

output "commands" {
  description = "Ready-to-run operator commands (Azure CLI), each with its `--subscription` (`prometheus_query`'s token: `--tenant`, since the token is tenant-wide). `<...>` marks values you fill in, such as `image_import`'s `<acr-subscription>` when registry_config.acr_id is not set. `image_import` names the tag of the last apply; `running_image` (read-only) shows the image the server runs now."
  value = merge(
    {
      image_import       = "az acr import --name ${local.acr_name} --subscription ${local.acr_subscription_id} --source <source-registry>/<repository>:${var.registry_config.tag} --image ${var.registry_config.repository}:${var.registry_config.tag}"
      migrate_start      = "az containerapp job start -n ${azurerm_container_app_job.migrate.name} -g ${local.resource_group_name} --subscription ${local.subscription_id}"
      migrate_status     = "az containerapp job execution list -n ${azurerm_container_app_job.migrate.name} -g ${local.resource_group_name} --subscription ${local.subscription_id} -o table"
      migrate_logs       = "az containerapp job logs show -n ${azurerm_container_app_job.migrate.name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --container migrate"
      server_logs        = "az containerapp logs show -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} --follow"
      server_shell       = "az containerapp exec -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} --command bash"
      server_restart     = "az containerapp revision restart -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} --revision $(az containerapp revision list -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} --query '[0].name' -o tsv)"
      running_image      = "az containerapp show -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} --query 'properties.template.containers[0].image' -o tsv"
      server_replicas    = "az containerapp replica list -n ${local.name}-server -g ${local.resource_group_name} --subscription ${local.subscription_id} -o table"
      install_password   = "az keyvault secret show --vault-name ${azurerm_key_vault.this.name} --subscription ${local.subscription_id} -n install-password --query value -o tsv"
      certificate_upload = "az containerapp env certificate upload -g ${local.resource_group_name} --subscription ${local.subscription_id} -n ${azurerm_container_app_environment.this.name} --certificate-name <name> --certificate-file <cert.pfx> --password <pfx-password> --query id -o tsv"
    },
    local.controller_enabled ? {
      controller_logs    = "az containerapp logs show -n ${local.controller_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --follow"
      controller_restart = "az containerapp revision restart -n ${local.controller_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --revision $(az containerapp revision list -n ${local.controller_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --query '[0].name' -o tsv)"
    } : {},
    local.create_database ? {} : {
      set_database_url = "az keyvault secret set --vault-name ${azurerm_key_vault.this.name} --subscription ${local.subscription_id} -n db-url --value 'postgresql://<user>:<password>@<host>:5432/<database>?sslmode=require' --query id -o tsv"
    },
    var.otel_config.headers_secret ? {
      set_otel_headers = "az keyvault secret set --vault-name ${azurerm_key_vault.this.name} --subscription ${local.subscription_id} -n otel-headers --value '<key=value,key=value>' --query id -o tsv"
    } : {},
    local.collector_enabled ? {
      collector_logs   = "az containerapp logs show -n ${local.collector_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --follow"
      prometheus_query = "curl -sG '${azurerm_monitor_workspace.this[0].query_endpoint}/api/v1/query' -H \"Authorization: Bearer $(az account get-access-token --tenant ${data.azurerm_client_config.current.tenant_id} --resource https://prometheus.monitor.azure.com --query accessToken -o tsv)\" --data-urlencode 'query={\"datafold.dbos.pool.target\"}'"
    } : {},
  )
}

output "internal_ingress" {
  description = <<-EOT
    With an internal environment (network_config.internal), what your load
    balancer and your private DNS need; null otherwise. The module creates
    neither.

    - `backend`: point the load balancer's backend pool at `ip_address`,
      https on `port`, sending the original `host` (the bound custom domain,
      with its imported certificate) as Host and SNI; probe `probe_path`.
    - `private_dns`: for clients inside the network that call the platform
      FQDNs (server_url): a private DNS zone named `zone`, linked to the
      VNet, with A records `*` and `@` to `ip_address`. Apps inside the
      environment do not need it.
  EOT
  value = local.internal ? {
    backend = {
      ip_address = azurerm_container_app_environment.this.static_ip_address
      port       = 443
      protocol   = "https"
      host       = var.butterfly_config.hostname
      probe_path = "/livez"
    }
    private_dns = {
      zone    = azurerm_container_app_environment.this.default_domain
      records = [for n in ["*", "@"] : { name = n, type = "A", value = azurerm_container_app_environment.this.static_ip_address, ttl = 300 }]
    }
  } : null
}

output "telemetry" {
  description = "With otel_config.collector: the collector app `collector_name` and its `otlp_endpoint` (what every role exports to), the Azure Monitor workspace holding the metrics (`monitor_workspace_id`, `prometheus_query_endpoint` for PromQL) and the OTLP data collection rule (`data_collection_rule_id`). Logs and traces are in the Log Analytics workspace (OTelLogs, OTelSpans). Null without a collector."
  value = local.collector_enabled ? {
    collector_name            = local.collector_name
    otlp_endpoint             = local.collector_url
    monitor_workspace_id      = azurerm_monitor_workspace.this[0].id
    prometheus_query_endpoint = azurerm_monitor_workspace.this[0].query_endpoint
    data_collection_rule_id   = azapi_resource.otlp_dcr[0].id
  } : null
}

output "worker_classes" {
  description = "Every worker class: its floor container app (`name`, null when `instances` = 0), queue list (null = every non-explicit queue), `instances` (fixed floor workers), size and workload profile, and `burst` (null without a burst pool): `max_jobs`, `linger_seconds`, the job's name and the URL its scale rule polls."
  value = {
    for class, w in local.worker_classes : class => {
      name             = w.instances > 0 ? w.app_name : null
      queues           = w.queues
      instances        = w.instances
      cpu              = w.cpu
      memory           = w.memory
      workload_profile = w.workload_profile
      burst = w.burst == null ? null : {
        max_jobs       = w.burst.max_jobs
        linger_seconds = w.burst.linger_seconds
        job_name       = w.job_name
        pool_url       = local.burst_pool_url[class]
      }
    }
  }
}

output "environments" {
  description = "The environments pool, null when `butterfly_config.environments` is unset: the launcher `job_name`, the controller's `pool_url`, `max_hosts`, the `sandbox_group` (name and id) its sandboxes are made in, the `sandbox_identity` they run as (`id`, `principal_id`, `client_id`; grant it AcrPull yourself without `registry_config.acr_id`), their `subnet_id`, a sandbox's size (`cpu`, `memory_gb`, `disk_gb`), and `commands`, each with its `--subscription`: `executions` (hosts now and recently), `logs` (the latest host's worker, through its launcher) and `pool` (the number the scale rule reads)."
  value = local.environments_enabled ? {
    job_name  = local.environments_job_name
    pool_url  = local.environments_pool_url
    max_hosts = var.butterfly_config.environments.max_hosts
    sandbox_group = {
      name = local.sandbox_group
      id   = azapi_resource.sandbox_group[0].id
    }
    sandbox_identity = {
      id           = azurerm_user_assigned_identity.sandbox[0].id
      principal_id = azurerm_user_assigned_identity.sandbox[0].principal_id
      client_id    = azurerm_user_assigned_identity.sandbox[0].client_id
    }
    subnet_id = local.sandbox_subnet_id
    cpu       = local.sandbox_cpu
    memory_gb = local.sandbox_memory_gb
    disk_gb   = local.sandbox_disk_gb
    commands = {
      executions = "az containerapp job execution list -n ${local.environments_job_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} -o table"
      logs       = "az containerapp job logs show -n ${local.environments_job_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --container launcher"
      pool       = "az containerapp exec -n ${local.controller_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --command 'curl -s http://127.0.0.1:${local.controller_port}/pools/${local.environments_pool}'"
    }
  } : null
}

output "controller" {
  description = "The pool controller, null when no class has `burst` and there is no environments pool: its container app `name` and the `burst_pools` it sizes (DATAFOLD_BURST_POOLS)."
  value = local.controller_enabled ? {
    name        = local.controller_name
    burst_pools = local.burst_pools
  } : null
}

# Per worker class, keyed by class name.
output "worker_commands" {
  description = "Per worker class, each command with its `--subscription`. With floor workers: `logs`, `shell` (az containerapp exec), `restart` (restarts the current revision; SIGTERM drains, the executor lease hands the rest to the new replicas) and `replicas` (what runs now). With a burst pool: `burst_executions` (running and recent executions), `burst_logs` (the latest execution's console), `burst_scale` (the trigger the platform applies) and `burst_pool` (what the controller's GET /pools/<class> answers, asked from inside it)."
  value = {
    for class, w in local.worker_classes : class => merge(
      w.instances > 0 ? {
        logs     = "az containerapp logs show -n ${w.app_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --follow"
        shell    = "az containerapp exec -n ${w.app_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --command bash"
        restart  = "az containerapp revision restart -n ${w.app_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --revision $(az containerapp revision list -n ${w.app_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --query '[0].name' -o tsv)"
        replicas = "az containerapp replica list -n ${w.app_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} -o table"
      } : {},
      w.burst != null ? {
        burst_executions = "az containerapp job execution list -n ${w.job_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} -o table"
        burst_logs       = "az containerapp job logs show -n ${w.job_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --container worker"
        burst_scale      = "az containerapp job show -n ${w.job_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --query properties.configuration.eventTriggerConfig"
        burst_pool       = "az containerapp exec -n ${local.controller_name} -g ${local.resource_group_name} --subscription ${local.subscription_id} --command 'curl -s http://127.0.0.1:${local.controller_port}/pools/${class}'"
      } : {},
    )
  }
}
