# ---- OpenTelemetry Collector → Azure Monitor (otel_config.collector) ----------
#
# A bridge, not part of the app: the app speaks plain OTLP to the collector,
# and the collector carries it to Azure Monitor's OTLP ingestion, which takes
# only Entra tokens (an SDK cannot refresh one from environment variables).
# The collector authenticates as the module's identity: no secret anywhere.
#
#   logs    → OTelLogs   in the module's Log Analytics workspace
#   traces  → OTelSpans  in the module's Log Analytics workspace
#   metrics → the Azure Monitor workspace below (managed Prometheus, PromQL)
#
# It reads only what the app sends it (no database, no customer data beyond
# what the app puts in its own telemetry).

resource "azurerm_monitor_workspace" "this" {
  count = local.collector_enabled ? 1 : 0

  name                = "${local.name}-amw"
  resource_group_name = local.resource_group_name
  location            = var.location
  tags                = local.tags
}

# Where the OTLP URLs live: logs and traces post to its logs host, metrics to
# its metrics host. Public, like Azure Monitor's own ingestion; the collector
# reaches it through the NAT gateway and authenticates with Entra.
resource "azurerm_monitor_data_collection_endpoint" "otlp" {
  count = local.collector_enabled ? 1 : 0

  name                          = "${local.name}-dce"
  resource_group_name           = local.resource_group_name
  location                      = var.location
  public_network_access_enabled = true
  tags                          = local.tags
}

# azurerm's data collection rule has no `directDataSources` (the OTLP
# sources), hence azapi. Stream names are Microsoft's: the OTLP logs and
# traces streams are fixed, a metrics stream is any `Custom-Metrics-*`.
resource "azapi_resource" "otlp_dcr" {
  count = local.collector_enabled ? 1 : 0

  type      = "Microsoft.Insights/dataCollectionRules@2024-03-11"
  name      = "${local.name}-otlp"
  parent_id = local.resource_group_id
  location  = var.location
  tags      = local.tags

  body = {
    properties = {
      description              = "OTLP from ${local.collector_name}"
      dataCollectionEndpointId = azurerm_monitor_data_collection_endpoint.otlp[0].id
      directDataSources = {
        otelLogs = [{
          name                         = "otelLogs"
          streams                      = ["Microsoft-OTel-Logs"]
          enrichWithResourceAttributes = ["*"]
        }]
        otelTraces = [{
          name                         = "otelTraces"
          streams                      = local.otlp_trace_streams
          enrichWithResourceAttributes = ["*"]
        }]
        otelMetrics = [{
          name                         = "otelMetrics"
          streams                      = [local.otlp_metrics_stream]
          enrichWithResourceAttributes = ["*"]
        }]
      }
      destinations = {
        logAnalytics       = [{ name = "logs", workspaceResourceId = azurerm_log_analytics_workspace.this.id }]
        monitoringAccounts = [{ name = "metrics", accountResourceId = azurerm_monitor_workspace.this[0].id }]
      }
      dataFlows = [
        { streams = concat(["Microsoft-OTel-Logs"], local.otlp_trace_streams), destinations = ["logs"] },
        { streams = [local.otlp_metrics_stream], destinations = ["metrics"] },
      ]
    }
  }

  response_export_values = ["properties.immutableId"]
}

locals {
  otlp_trace_streams  = ["Microsoft-OTel-Traces-Spans", "Microsoft-OTel-Traces-Events", "Microsoft-OTel-Traces-Resources"]
  otlp_metrics_stream = "Custom-Metrics-Otel"

  # Microsoft documents these URLs as built from the endpoint's hosts and the
  # rule's immutable id; the rule does not return them. Traces post to the
  # logs host. The URL stream names for logs and traces differ from the
  # rule's on purpose; the metrics one must match the rule's exactly.
  otlp_urls = local.collector_enabled ? {
    logs    = "${trimsuffix(azurerm_monitor_data_collection_endpoint.otlp[0].logs_ingestion_endpoint, "/")}/datacollectionRules/${azapi_resource.otlp_dcr[0].output.properties.immutableId}/streams/Microsoft-OTLP-Logs/otlp/v1/logs"
    traces  = "${trimsuffix(azurerm_monitor_data_collection_endpoint.otlp[0].logs_ingestion_endpoint, "/")}/datacollectionRules/${azapi_resource.otlp_dcr[0].output.properties.immutableId}/streams/Microsoft-OTLP-Traces/otlp/v1/traces"
    metrics = "${trimsuffix(azurerm_monitor_data_collection_endpoint.otlp[0].metrics_ingestion_endpoint, "/")}/datacollectionRules/${azapi_resource.otlp_dcr[0].output.properties.immutableId}/streams/${local.otlp_metrics_stream}/otlp/v1/metrics"
  } : null

  collector_port        = 4318
  collector_health_port = 13133

  collector_config = local.collector_enabled ? yamlencode({
    extensions = {
      health_check = { endpoint = "0.0.0.0:${local.collector_health_port}" }
      azure_auth = {
        managed_identity = { client_id = azurerm_user_assigned_identity.this.client_id }
        # Without it the extension asks for a token for the request's host,
        # which the ingestion endpoint refuses.
        scopes = ["https://monitor.azure.com/.default"]
      }
    }
    receivers = {
      otlp = { protocols = { http = { endpoint = "0.0.0.0:${local.collector_port}" } } }
    }
    processors = {
      batch = {}
    }
    exporters = {
      "otlp_http/azuremonitor" = {
        logs_endpoint    = local.otlp_urls.logs
        traces_endpoint  = local.otlp_urls.traces
        metrics_endpoint = local.otlp_urls.metrics
        auth             = { authenticator = "azure_auth" }
      }
    }
    service = {
      extensions = ["health_check", "azure_auth"]
      pipelines = {
        for signal in ["logs", "traces", "metrics"] : signal => {
          receivers  = ["otlp"]
          processors = ["batch"]
          exporters  = ["otlp_http/azuremonitor"]
        }
      }
    }
  }) : null

  # Pulled with the identity only from the module's own registry; any other
  # (Docker Hub's otel/ by default) anonymously.
  collector_from_registry = local.collector_enabled && var.registry_config.pull_with_identity && startswith(try(var.otel_config.collector.image, ""), "${var.registry_config.login_server}/")
}

resource "azurerm_role_assignment" "otlp_publisher" {
  count = local.collector_enabled ? 1 : 0

  scope                            = azapi_resource.otlp_dcr[0].id
  role_definition_name             = "Monitoring Metrics Publisher"
  principal_id                     = azurerm_user_assigned_identity.this.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
}

# PromQL needs a data role that Owner does not carry; the identity running
# Terraform gets it, as it gets Key Vault Secrets Officer.
resource "azurerm_role_assignment" "metrics_reader_deployer" {
  count = local.collector_enabled ? 1 : 0

  scope                = azurerm_monitor_workspace.this[0].id
  role_definition_name = "Monitoring Data Reader"
  principal_id         = data.azurerm_client_config.current.object_id
}

# The same role for the principals the caller names (a team's group, say),
# keyed by the caller's name so one entry's change never replaces another.
resource "azurerm_role_assignment" "metrics_reader" {
  for_each = local.collector_enabled ? var.otel_config.collector.metrics_readers : {}

  scope                = azurerm_monitor_workspace.this[0].id
  role_definition_name = "Monitoring Data Reader"
  principal_id         = each.value.principal_id
  principal_type       = each.value.principal_type

  lifecycle {
    precondition {
      condition     = lower(each.value.principal_id) != lower(data.azurerm_client_config.current.object_id)
      error_message = "otel_config.collector.metrics_readers[\"${each.key}\"] is the identity running Terraform, which already gets Monitoring Data Reader (metrics_reader_deployer); remove the entry."
    }
  }
}

resource "azurerm_container_app" "collector" {
  count = local.collector_enabled ? 1 : 0

  name                         = local.collector_name
  resource_group_name          = local.resource_group_name
  container_app_environment_id = azurerm_container_app_environment.this.id
  workload_profile_name        = "Consumption"
  revision_mode                = "Single"
  max_inactive_revisions       = 3

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  dynamic "registry" {
    for_each = local.collector_from_registry ? [1] : []
    content {
      server   = var.registry_config.login_server
      identity = azurerm_user_assigned_identity.this.id
    }
  }

  # Reachable from inside the environment only, TLS as everywhere.
  ingress {
    external_enabled           = false
    target_port                = local.collector_port
    transport                  = "http"
    allow_insecure_connections = false

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas = 1
    max_replicas = 1

    container {
      name   = "collector"
      image  = var.otel_config.collector.image
      args   = ["--config=env:OTELCOL_CONFIG"]
      cpu    = var.otel_config.collector.cpu
      memory = var.otel_config.collector.memory

      env {
        name  = "OTELCOL_CONFIG"
        value = local.collector_config
      }

      liveness_probe {
        transport               = "HTTP"
        path                    = "/"
        port                    = local.collector_health_port
        interval_seconds        = 30
        timeout                 = 5
        failure_count_threshold = 3
      }

      readiness_probe {
        transport               = "HTTP"
        path                    = "/"
        port                    = local.collector_health_port
        interval_seconds        = 5
        timeout                 = 5
        failure_count_threshold = 3
      }
    }
  }

  tags = local.tags

  depends_on = [azurerm_role_assignment.otlp_publisher, azurerm_role_assignment.acr_pull]
}
