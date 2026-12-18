# Plan-only tests against mocked providers: no Azure credentials needed.
# Run from the module root: terraform init -backend=false && terraform test

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      object_id       = "00000000-0000-0000-0000-000000000001"
      subscription_id = "11111111-1111-1111-1111-111111111111"
    }
  }
  mock_resource "azurerm_key_vault" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/kv" }
  }
  mock_resource "azurerm_subnet" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Network/virtualNetworks/v/subnets/s" }
  }
  mock_resource "azurerm_private_dns_zone" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Network/privateDnsZones/z" }
  }
  # Known at plan time, so the burst jobs' identity can be compared with the floors'.
  mock_resource "azurerm_user_assigned_identity" {
    override_during = plan
    defaults        = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/i", principal_id = "00000000-0000-0000-0000-000000000002" }
  }
  # Known at plan time, so the collector's OTLP URLs can be asserted.
  mock_resource "azurerm_monitor_data_collection_endpoint" {
    override_during = plan
    defaults = {
      id                         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Insights/dataCollectionEndpoints/dce"
      logs_ingestion_endpoint    = "https://butterfly-dce-abcd.eastus2-1.ingest.monitor.azure.com"
      metrics_ingestion_endpoint = "https://butterfly-dce-abcd.eastus2-1.metrics.ingest.monitor.azure.com"
    }
  }
  # Known at plan time, so the burst jobs' scale rule URL can be asserted.
  mock_resource "azurerm_container_app_environment" {
    override_during = plan
    defaults = {
      id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/managedEnvironments/env"
      default_domain = "happyhill-00000000.eastus2.azurecontainerapps.io"
    }
  }
}
mock_provider "azapi" {
  # Known at plan time, so the collector's OTLP URLs can be asserted.
  mock_resource "azapi_resource" {
    override_during = plan
    defaults = {
      id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Insights/dataCollectionRules/dcr"
      output = { properties = { immutableId = "dcr-00000000000000000000000000000000" } }
    }
  }
}
mock_provider "random" {}
mock_provider "time" {}

variables {
  location         = "eastus2"
  registry_config  = { login_server = "myregistry.azurecr.io", repository = "datafold/butterfly", tag = "t1" }
  butterfly_config = { hostname = "butterfly.example.com" }
}

run "minimal_phase1" {
  command = plan
  assert {
    condition     = length(azurerm_container_app.server) == 0 && length(azurerm_key_vault_secret.sudo_google_client_id) == 0 && length(azurerm_role_assignment.acr_pull) == 0
    error_message = "phase 1 should have no services, no sudo secrets, no AcrPull"
  }
  assert {
    condition     = contains([for e in local.env_migrate : lookup(e, "value", "")], "prod")
    error_message = "DATAFOLD_ENV should default to prod"
  }
  assert {
    condition     = azurerm_container_app_environment.this.logs_destination == "azure-monitor" && azurerm_container_app_environment.this.log_analytics_workspace_id == null
    error_message = "the environment sends logs through Azure Monitor (a diagnostic setting), not straight to a workspace"
  }
  assert {
    condition     = join(",", sort([for l in azurerm_monitor_diagnostic_setting.environment.enabled_log : l.category])) == "ContainerAppConsoleLogs,ContainerAppSystemLogs"
    error_message = "the diagnostic setting carries the console and system logs into the workspace"
  }
}

run "full" {
  command = plan
  variables {
    resource_group       = { create = false, name = "existing-rg" }
    registry_config      = { login_server = "myregistry.azurecr.io", repository = "datafold/butterfly", tag = "t1", acr_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/r/providers/Microsoft.ContainerRegistry/registries/myregistry" }
    database_config      = { sku_name = "GP_Standard_D2ds_v5", high_availability = { mode = "ZoneRedundant" } }
    butterfly_config     = { hostname = "butterfly.example.com", create_services = true, sudo = { allowed_emails = ["a@example.com", "b@example.com"] } }
    custom_domain_config = { enabled = true, certificate = { source = "imported", certificate_id = "/subscriptions/x/resourceGroups/r/providers/Microsoft.App/managedEnvironments/e/certificates/c" } }
  }
  assert {
    condition     = length(azurerm_container_app.server) == 1 && length(azurerm_key_vault_secret.sudo_google_client_id) == 1 && length(azurerm_role_assignment.acr_pull) == 1 && length(azurerm_resource_group.this) == 0 && length(azurerm_container_app_custom_domain.server_imported) == 1
    error_message = "full config mismatch"
  }
  assert {
    condition     = contains([for e in local.env_server : lookup(e, "value", "")], "a@example.com,b@example.com")
    error_message = "sudo emails not joined into env"
  }
  assert {
    condition     = azurerm_container_app.server[0].template[0].min_replicas == 1 && azurerm_container_app.server[0].template[0].max_replicas == 1 && length(azurerm_container_app.server[0].template[0].http_scale_rule) == 0
    error_message = "the server runs a fixed server.instances (default 1) replicas: min = max, no scale rule of its own"
  }
  assert {
    condition     = join(",", sort(keys(azurerm_container_app.worker))) == "diffs,scheduler,thunderbolt" && azurerm_container_app.worker["diffs"].name == "butterfly-worker-diffs" && alltrue([for w in azurerm_container_app.worker : w.template[0].min_replicas == 1 && w.template[0].max_replicas == 1])
    error_message = "workers defaults to three classes, scheduler, diffs and thunderbolt: one container app each, fixed at one floor worker"
  }
  assert {
    condition = (
      output.worker_classes["scheduler"].queues == "io,orchestration,monitors,compute,highmem" &&
      output.worker_classes["diffs"].queues == "storage,storagehigh,warehouse" &&
      output.worker_classes["thunderbolt"].queues == "thunderbolt,ci"
    )
    error_message = "the default classes split the queues by what their work consumes: every diff queue in `diffs` and in no other class"
  }
  assert {
    condition = alltrue([for w in azurerm_container_app.worker :
      w.workload_profile_name == "Consumption" && w.template[0].container[0].cpu == 4 && w.template[0].container[0].memory == "8Gi"
    ])
    error_message = "every default class runs at Consumption's largest size, 4 vCPU / 8 GiB"
  }
  assert {
    condition = alltrue([for w in azurerm_container_app.worker :
      length(w.ingress) == 0 && length(w.template[0].custom_scale_rule) == 0 && length(w.template[0].http_scale_rule) == 0 && length(w.template[0].container[0].liveness_probe) == 1 && w.template[0].container[0].liveness_probe[0].port == 8091
    ])
    error_message = "a floor worker has no ingress and no scale rule, and keeps its /livez probe on 8091"
  }
  assert {
    condition = alltrue([for class, env in local.env_floor :
      ({ for e in env : e.name => try(e.value, null) })["DATAFOLD_WORKER_ROLE"] == "floor" &&
      ({ for e in env : e.name => try(e.value, null) })["DATAFOLD_WORKER_POOL"] == class &&
      ({ for e in env : e.name => try(e.value, null) })["DATAFOLD_DBOS_QUEUES"] == output.worker_classes[class].queues &&
      !contains([for e in env : e.name], "DATAFOLD_EXECUTOR_ID") &&
      !contains([for e in env : e.name], "DATAFOLD_WORKER_CLASS")
    ])
    error_message = "every default class is a floor worker of its own pool with its queues: no executor id, no DATAFOLD_WORKER_CLASS"
  }
  assert {
    condition     = length(azurerm_container_app.controller) == 0 && length(azurerm_container_app_job.burst) == 0 && output.controller == null && alltrue([for c in values(output.worker_classes) : c.burst == null])
    error_message = "no class with burst: no controller and no burst jobs"
  }
}

run "server_instances" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", create_services = true, server = { instances = 3 } }
  }
  assert {
    condition     = azurerm_container_app.server[0].template[0].min_replicas == 3 && azurerm_container_app.server[0].template[0].max_replicas == 3
    error_message = "server.instances is the server's fixed replica count (min = max)"
  }
}

run "worker_classes" {
  command = plan
  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler = { queues = "io,orchestration,monitors" }
        diffs     = { instances = 2, queues = "storage:3,storagehigh:2,warehouse", cpu = 4, memory = "16Gi", workload_profile = "D4" }
      }
    }
  }
  assert {
    condition     = join(",", sort(keys(azurerm_container_app.worker))) == "diffs,scheduler" && azurerm_container_app.worker["diffs"].name == "butterfly-worker-diffs" && azurerm_container_app.worker["diffs"].workload_profile_name == "D4"
    error_message = "one container app per class, named <name>-worker-<class>, on the class's workload profile"
  }
  assert {
    condition     = azurerm_container_app.worker["diffs"].template[0].min_replicas == 2 && azurerm_container_app.worker["diffs"].template[0].max_replicas == 2 && azurerm_container_app.worker["scheduler"].template[0].min_replicas == 1 && azurerm_container_app.worker["scheduler"].template[0].max_replicas == 1
    error_message = "a class runs `instances` floor workers: min = max replicas"
  }
  assert {
    condition     = alltrue([for class, app in azurerm_container_app.worker : length(app.ingress) == 0 && length(app.template[0].custom_scale_rule) == 0 && length(app.template[0].http_scale_rule) == 0])
    error_message = "no floor worker has an ingress or a scale rule"
  }
  assert {
    condition     = ({ for e in local.env_floor["diffs"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_POOL"] == "diffs" && ({ for e in local.env_floor["diffs"] : e.name => try(e.value, null) })["DATAFOLD_DBOS_QUEUES"] == "storage:3,storagehigh:2,warehouse" && ({ for e in local.env_floor["diffs"] : e.name => try(e.value, null) })["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(16 * 1073741824)
    error_message = "each class gets its pool name, its queue list and its memory ceiling"
  }
  assert {
    condition     = alltrue([for class, env in local.env_floor : !contains([for e in env : e.name], "DATAFOLD_EXECUTOR_ID") && !contains([for e in env : e.name], "DATAFOLD_WORKER_CLASS")])
    error_message = "no worker pins DATAFOLD_EXECUTOR_ID or sets DATAFOLD_WORKER_CLASS"
  }
  assert {
    condition     = length(azurerm_container_app.controller) == 0 && length(azurerm_container_app_job.burst) == 0
    error_message = "no class with burst: no controller and no burst jobs"
  }
  assert {
    condition     = output.worker_classes["diffs"].instances == 2 && output.worker_classes["diffs"].burst == null && join(",", sort(keys(output.worker_commands))) == "diffs,scheduler" && strcontains(output.worker_commands["diffs"].replicas, "az containerapp replica list -n butterfly-worker-diffs")
    error_message = "outputs and operator commands are per class"
  }
}

# The layout of examples/complete.
run "burst_pool" {
  command = plan
  variables {
    workload_profiles = [
      { name = "Consumption", workload_profile_type = "Consumption" },
      { name = "D4", workload_profile_type = "D4", minimum_count = 1, maximum_count = 1 },
    ]
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler   = { queues = "io,orchestration,monitors,compute,highmem", instances = 1, cpu = 4, memory = "8Gi" }
        diffs       = { queues = "storage,storagehigh,warehouse", instances = 1, cpu = 4, memory = "16Gi", workload_profile = "D4" }
        thunderbolt = { queues = "thunderbolt,ci", instances = 0, cpu = 4, memory = "8Gi", burst = { max_jobs = 2 } }
      }
    }
  }
  assert {
    condition     = join(",", sort(keys(azurerm_container_app.worker))) == "diffs,scheduler" && azurerm_container_app.worker["diffs"].workload_profile_name == "D4" && join(",", keys(azurerm_container_app_job.burst)) == "thunderbolt" && azurerm_container_app_job.burst["thunderbolt"].name == "butterfly-burst-thunderbolt" && azurerm_container_app_job.burst["thunderbolt"].workload_profile_name == "Consumption"
    error_message = "instances = 0 creates no floor app; burst creates one job, <name>-burst-<class>"
  }
  assert {
    condition = (
      azurerm_container_app_job.burst["thunderbolt"].replica_retry_limit == 2 &&
      azurerm_container_app_job.burst["thunderbolt"].replica_timeout_in_seconds == 2147483647 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].parallelism == 1 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].replica_completion_count == 1 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].min_executions == 0 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].max_executions == 2 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].polling_interval_in_seconds == 15
    )
    error_message = "the burst job: one replica per execution, 0 to max_jobs executions, polled every 15 s, 2 retries, the longest replica timeout"
  }
  assert {
    condition = (
      length(azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].rules) == 1 &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].rules[0].custom_rule_type == "metrics-api" &&
      endswith(azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].rules[0].metadata["url"], "/pools/thunderbolt") &&
      azurerm_container_app_job.burst["thunderbolt"].event_trigger_config[0].scale[0].rules[0].metadata == tomap({
        url           = "https://butterfly-controller.internal.happyhill-00000000.eastus2.azurecontainerapps.io/pools/thunderbolt"
        valueLocation = "jobs"
        targetValue   = "1"
      })
    )
    error_message = "the job scales on one metrics-api rule reading the controller's GET /pools/<class> through its internal FQDN, `jobs` at a target of 1"
  }
  assert {
    condition = (
      length(azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].liveness_probe) == 0 &&
      length(azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].readiness_probe) == 0 &&
      length(azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].startup_probe) == 0
    )
    error_message = "a burst worker has no probes (it fires no crons, so /livez would fail and kill running work)"
  }
  assert {
    condition = (
      azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].args == tolist(["dbos_worker"]) &&
      azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].cpu == 4 &&
      azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].memory == "8Gi" &&
      join(",", [for v in azurerm_container_app_job.burst["thunderbolt"].template[0].volume : "${v.name}:${v.storage_type}"]) == "data:EmptyDir,var-lib-datafold:EmptyDir" &&
      join(",", [for m in azurerm_container_app_job.burst["thunderbolt"].template[0].container[0].volume_mounts : m.path]) == "/data,/var/lib/datafold"
    )
    error_message = "a burst worker runs dbos_worker at the class's size with the floor's scratch volumes"
  }
  assert {
    condition = (
      ({ for e in local.env_burst["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_ROLE"] == "burst" &&
      ({ for e in local.env_burst["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_POOL"] == "thunderbolt" &&
      ({ for e in local.env_burst["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_DBOS_QUEUES"] == "thunderbolt,ci" &&
      ({ for e in local.env_burst["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_LINGER_SECONDS"] == "300" &&
      !contains([for e in local.env_burst["thunderbolt"] : e.name], "DATAFOLD_EXECUTOR_ID") &&
      !contains([for e in local.env_burst["thunderbolt"] : e.name], "DATAFOLD_WORKER_CLASS")
    )
    error_message = "a burst worker sets role burst, its pool, its queues and the linger time; no executor id, no DATAFOLD_WORKER_CLASS"
  }
  assert {
    condition = (
      azurerm_container_app_job.burst["thunderbolt"].identity[0].identity_ids == azurerm_container_app.worker["scheduler"].identity[0].identity_ids &&
      azurerm_container_app_job.burst["thunderbolt"].registry[0].server == azurerm_container_app.worker["scheduler"].registry[0].server &&
      azurerm_container_app_job.burst["thunderbolt"].registry[0].identity == azurerm_container_app.worker["scheduler"].registry[0].identity &&
      join(",", sort([for s in azurerm_container_app_job.burst["thunderbolt"].secret : s.name])) == join(",", sort([for s in azurerm_container_app.worker["scheduler"].secret : s.name]))
    )
    error_message = "burst jobs use the floors' identity, registry and secrets"
  }
  assert {
    condition = (
      length(azurerm_container_app.controller) == 1 &&
      azurerm_container_app.controller[0].name == "butterfly-controller" &&
      azurerm_container_app.controller[0].template[0].min_replicas == 1 &&
      azurerm_container_app.controller[0].template[0].max_replicas == 1 &&
      azurerm_container_app.controller[0].template[0].container[0].args == tolist(["dbos_controller"]) &&
      azurerm_container_app.controller[0].ingress[0].external_enabled == false &&
      azurerm_container_app.controller[0].ingress[0].target_port == 8092 &&
      azurerm_container_app.controller[0].ingress[0].allow_insecure_connections == false
    )
    error_message = "the controller: one fixed replica running dbos_controller, an internal-only TLS ingress on 8092"
  }
  assert {
    condition = (
      azurerm_container_app.controller[0].template[0].container[0].liveness_probe[0].path == "/livez" &&
      azurerm_container_app.controller[0].template[0].container[0].liveness_probe[0].port == 8092 &&
      azurerm_container_app.controller[0].template[0].container[0].readiness_probe[0].path == "/livez" &&
      azurerm_container_app.controller[0].template[0].container[0].readiness_probe[0].port == 8092
    )
    error_message = "the controller has liveness and readiness probes on GET /livez :8092"
  }
  assert {
    condition = (
      ({ for e in local.env_controller : e.name => try(e.value, null) })["DATAFOLD_BURST_POOLS"] == "thunderbolt=thunderbolt,ci" &&
      ({ for e in local.env_controller : e.name => try(e.value, null) })["DATAFOLD_CONTROLLER_PORT"] == "8092"
    )
    error_message = "the controller sizes the bursting classes named in DATAFOLD_BURST_POOLS"
  }
  assert {
    condition = (
      output.worker_classes["thunderbolt"].name == null &&
      output.worker_classes["thunderbolt"].instances == 0 &&
      output.worker_classes["thunderbolt"].burst.max_jobs == 2 &&
      output.worker_classes["thunderbolt"].burst.linger_seconds == 300 &&
      output.worker_classes["thunderbolt"].burst.job_name == "butterfly-burst-thunderbolt" &&
      output.controller.name == "butterfly-controller" &&
      !contains(keys(output.worker_commands["thunderbolt"]), "replicas") &&
      strcontains(output.worker_commands["thunderbolt"].burst_pool, "curl -s http://127.0.0.1:8092/pools/thunderbolt") &&
      contains(keys(output.commands), "controller_logs")
    )
    error_message = "outputs show the burst pool, its job and the controller; a class without floors has no floor commands"
  }
}

run "burst_pools_in_key_order" {
  command = plan
  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler   = { queues = "io,orchestration,monitors" }
        thunderbolt = { queues = "thunderbolt:8,ci", burst = { max_jobs = 3, linger_seconds = 600 } }
        compute     = { instances = 0, queues = "compute:4,highmem:2", burst = { max_jobs = 1 } }
      }
    }
  }
  assert {
    condition     = ({ for e in local.env_controller : e.name => try(e.value, null) })["DATAFOLD_BURST_POOLS"] == "compute=compute:4,highmem:2;thunderbolt=thunderbolt:8,ci"
    error_message = "DATAFOLD_BURST_POOLS has one entry per bursting class, in key order"
  }
  assert {
    condition     = join(",", sort(keys(azurerm_container_app.worker))) == "scheduler,thunderbolt" && join(",", sort(keys(azurerm_container_app_job.burst))) == "compute,thunderbolt" && length(azurerm_container_app.controller) == 1
    error_message = "a class may run floors and bursts; one controller for every burst pool"
  }
  assert {
    condition     = ({ for e in local.env_floor["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_ROLE"] == "floor" && !contains([for e in local.env_floor["thunderbolt"] : e.name], "DATAFOLD_WORKER_LINGER_SECONDS") && ({ for e in local.env_burst["thunderbolt"] : e.name => try(e.value, null) })["DATAFOLD_WORKER_LINGER_SECONDS"] == "600"
    error_message = "a class's floor runs role floor without a linger time; its bursts carry linger_seconds"
  }
}

run "burst_needs_create_services" {
  command = plan
  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers = {
        scheduler = { queues = "io,orchestration,monitors" }
        diffs     = { instances = 0, queues = "storage:2,warehouse:4", burst = { max_jobs = 2 } }
      }
    }
  }
  assert {
    condition     = length(azurerm_container_app.controller) == 0 && length(azurerm_container_app_job.burst) == 0 && length(azurerm_container_app.worker) == 0
    error_message = "phase 1 creates no controller and no burst jobs"
  }
}

run "worker_classes_need_queues" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = {}, diffs = { queues = "storage,storagehigh,warehouse" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_classes_overlap" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { queues = "io,orchestration,storage" }, diffs = { queues = "storage:3,storagehigh" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_queue_syntax" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { queues = "io,orchestration:0" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_class_name" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { Default = {} } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_app_name_too_long" {
  command = plan
  variables {
    name             = "butterflylong1"
    butterfly_config = { hostname = "butterfly.example.com", workers = { thunderbolt = {} } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_instances_whole" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { instances = 1.5 } } }
  }
  expect_failures = [var.butterfly_config]
}

run "worker_instances_zero_needs_burst" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,orchestration" }, diffs = { instances = 0, queues = "storage" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "scheduler_class_missing" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { general = { queues = "compute,highmem" }, diffs = { queues = "storage" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "scheduler_class_missing_single" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { queues = "orchestration,storage,warehouse" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "scheduler_class_without_orchestration" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,monitors" }, rest = { queues = "orchestration,storage" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "scheduler_class_bursts" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,orchestration", burst = { max_jobs = 2 } }, diffs = { queues = "storage" } } }
  }
  expect_failures = [var.butterfly_config]
}

run "scheduler_class_needs_a_floor" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { instances = 0, burst = { max_jobs = 2 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "burst_needs_queues" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { burst = { max_jobs = 2 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "burst_not_on_orchestration" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,monitors" }, waits = { queues = "orchestration", burst = { max_jobs = 2 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "burst_max_jobs_at_least_one" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,orchestration" }, diffs = { queues = "storage", burst = { max_jobs = 0 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "burst_max_jobs_whole" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,orchestration" }, diffs = { queues = "storage", burst = { max_jobs = 1.5 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "burst_linger_not_negative" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { scheduler = { queues = "io,orchestration" }, diffs = { queues = "storage", burst = { max_jobs = 2, linger_seconds = -1 } } } }
  }
  expect_failures = [var.butterfly_config]
}

run "server_instances_at_least_one" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { instances = 0 } }
  }
  expect_failures = [var.butterfly_config]
}

run "bad_ha_on_burstable" {
  command = plan
  variables {
    database_config = { high_availability = { mode = "ZoneRedundant" } }
  }
  expect_failures = [var.database_config]
}

run "bad_name" {
  command = plan
  variables { name = "this-name-is-way-too-long" }
  expect_failures = [var.name]
}

run "bad_hostname" {
  command = plan
  variables { butterfly_config = { hostname = "https://Butterfly.example.com/" } }
  expect_failures = [var.butterfly_config]
}

run "otel_defaults" {
  command = plan

  assert {
    condition     = ({ for e in local.env_common : e.name => try(e.value, null) })["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=prod"
    error_message = "OTEL_RESOURCE_ATTRIBUTES must carry the deployment's environment and name by default (the app no longer emits them)."
  }

  assert {
    condition     = !contains(keys(({ for e in local.env_common : e.name => try(e.value, null) })), "OTEL_EXPORTER_OTLP_ENDPOINT") && length(azurerm_key_vault_secret.otel_headers) == 0 && !contains([for e in local.env_common : e.name if try(e.secret_name, null) == "otel-headers"], "OTEL_EXPORTER_OTLP_HEADERS")
    error_message = "No endpoint and no headers secret by default: nothing is exported."
  }
}

run "otel_export" {
  command = plan

  variables {
    otel_config = {
      endpoint            = "https://collector.example.com:4318"
      headers_secret      = true
      resource_attributes = { "deployment.environment.name" = "staging", "service.namespace" = "data" }
      env                 = { OTEL_LOGS_EXPORTER = "otlp" }
    }
  }

  assert {
    condition     = ({ for e in local.env_common : e.name => try(e.value, null) })["OTEL_EXPORTER_OTLP_ENDPOINT"] == "https://collector.example.com:4318" && ({ for e in local.env_common : e.name => try(e.value, null) })["OTEL_LOGS_EXPORTER"] == "otlp"
    error_message = "endpoint and env must reach the containers as OTEL_* variables."
  }

  assert {
    condition     = ({ for e in local.env_common : e.name => try(e.value, null) })["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=staging,service.namespace=data"
    error_message = "resource_attributes must extend and override the defaults."
  }

  assert {
    condition     = length(azurerm_key_vault_secret.otel_headers) == 1 && contains([for e in local.env_common : e.name if try(e.secret_name, null) == "otel-headers"], "OTEL_EXPORTER_OTLP_HEADERS") && contains(keys(local.secrets), "otel-headers")
    error_message = "headers_secret must create the secret, grant it to the runtime identity and inject OTEL_EXPORTER_OTLP_HEADERS."
  }
}

run "otel_rejects_headers_in_env" {
  command = plan

  variables {
    otel_config = { env = { OTEL_EXPORTER_OTLP_HEADERS = "api-key=secret" } }
  }

  expect_failures = [var.otel_config]
}

run "otel_collector_off_by_default" {
  command = plan

  assert {
    condition     = length(azurerm_container_app.collector) == 0 && length(azapi_resource.otlp_dcr) == 0 && length(azurerm_monitor_workspace.this) == 0 && length(azurerm_monitor_data_collection_endpoint.otlp) == 0
    error_message = "no collector, rule, endpoint or Azure Monitor workspace unless otel_config.collector is set"
  }
}

run "otel_collector" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", create_services = true }
    otel_config      = { collector = {} }
  }

  assert {
    condition     = ({ for e in local.env_common : e.name => try(e.value, null) })["OTEL_EXPORTER_OTLP_ENDPOINT"] == "https://butterfly-otel.internal.happyhill-00000000.eastus2.azurecontainerapps.io"
    error_message = "every role exports to the collector's internal FQDN over https"
  }

  assert {
    condition = (
      length(azurerm_container_app.collector) == 1 &&
      azurerm_container_app.collector[0].ingress[0].external_enabled == false &&
      azurerm_container_app.collector[0].ingress[0].allow_insecure_connections == false &&
      azurerm_container_app.collector[0].ingress[0].target_port == 4318 &&
      azurerm_container_app.collector[0].template[0].min_replicas == 1 &&
      azurerm_container_app.collector[0].template[0].max_replicas == 1 &&
      azurerm_container_app.collector[0].template[0].container[0].image == "otel/opentelemetry-collector-contrib:0.161.0" &&
      length(azurerm_container_app.collector[0].registry) == 0
    )
    error_message = "the collector is one internal, TLS-only replica on 4318, the pinned contrib image, pulled anonymously from outside the module's registry"
  }

  assert {
    condition = (
      yamldecode(local.collector_config).exporters["otlp_http/azuremonitor"].metrics_endpoint == "https://butterfly-dce-abcd.eastus2-1.metrics.ingest.monitor.azure.com/datacollectionRules/dcr-00000000000000000000000000000000/streams/Custom-Metrics-Otel/otlp/v1/metrics" &&
      yamldecode(local.collector_config).exporters["otlp_http/azuremonitor"].logs_endpoint == "https://butterfly-dce-abcd.eastus2-1.ingest.monitor.azure.com/datacollectionRules/dcr-00000000000000000000000000000000/streams/Microsoft-OTLP-Logs/otlp/v1/logs" &&
      yamldecode(local.collector_config).exporters["otlp_http/azuremonitor"].traces_endpoint == "https://butterfly-dce-abcd.eastus2-1.ingest.monitor.azure.com/datacollectionRules/dcr-00000000000000000000000000000000/streams/Microsoft-OTLP-Traces/otlp/v1/traces" &&
      yamldecode(local.collector_config).extensions.azure_auth.scopes[0] == "https://monitor.azure.com/.default"
    )
    error_message = "the collector posts each signal to its OTLP URL on the rule, with an Azure Monitor token"
  }

  assert {
    condition     = azurerm_role_assignment.otlp_publisher[0].role_definition_name == "Monitoring Metrics Publisher" && azurerm_role_assignment.otlp_publisher[0].scope == azapi_resource.otlp_dcr[0].id
    error_message = "the module's identity publishes to the rule"
  }

  assert {
    condition     = join(",", sort([for f in azapi_resource.otlp_dcr[0].body.properties.dataFlows : join("+", f.destinations)])) == "logs,metrics"
    error_message = "logs and traces flow to the Log Analytics workspace, metrics to the Azure Monitor workspace"
  }
}

run "otel_collector_from_own_registry" {
  command = plan

  variables {
    otel_config = { collector = { image = "myregistry.azurecr.io/otel/opentelemetry-collector-contrib:0.161.0" } }
  }

  assert {
    condition     = length(azurerm_container_app.collector[0].registry) == 1
    error_message = "a collector image in the module's registry is pulled with the identity"
  }
}

run "otel_collector_and_endpoint" {
  command = plan

  variables {
    otel_config = { endpoint = "https://collector.example.com:4318", collector = {} }
  }

  expect_failures = [var.otel_config]
}

run "metrics_readers_off_by_default" {
  command = plan

  variables {
    otel_config = { collector = {} }
  }

  assert {
    condition     = length(azurerm_role_assignment.metrics_reader) == 0 && length(azurerm_role_assignment.metrics_reader_deployer) == 1
    error_message = "without metrics_readers only the identity running Terraform reads the workspace"
  }
}

run "metrics_readers" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = {
      engineers = { principal_id = "22222222-2222-2222-2222-222222222222", principal_type = "Group" }
      grafana   = { principal_id = "33333333-3333-3333-3333-333333333333", principal_type = "ServicePrincipal" }
    } } }
  }

  assert {
    condition = (
      join(",", sort(keys(azurerm_role_assignment.metrics_reader))) == "engineers,grafana" &&
      azurerm_role_assignment.metrics_reader["engineers"].role_definition_name == "Monitoring Data Reader" &&
      azurerm_role_assignment.metrics_reader["engineers"].principal_id == "22222222-2222-2222-2222-222222222222" &&
      azurerm_role_assignment.metrics_reader["engineers"].principal_type == "Group" &&
      azurerm_role_assignment.metrics_reader["grafana"].principal_type == "ServicePrincipal" &&
      length(azurerm_role_assignment.metrics_reader_deployer) == 1
    )
    error_message = "each metrics_readers entry gets Monitoring Data Reader, keyed by its name, beside the deployer's grant"
  }
}

run "metrics_readers_principal_type" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = {
      engineers = { principal_id = "22222222-2222-2222-2222-222222222222", principal_type = "group" }
    } } }
  }

  expect_failures = [var.otel_config]
}

run "metrics_readers_principal_id" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = {
      engineers = { principal_id = "Datafold engineers", principal_type = "Group" }
    } } }
  }

  expect_failures = [var.otel_config]
}

# Every printed az command, nested $(az ...) included, names its subscription.
run "commands_name_the_subscription" {
  command = plan

  variables {
    registry_config = {
      login_server = "myregistry.azurecr.io"
      repository   = "datafold/butterfly"
      tag          = "t1"
      acr_id       = "/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/acr-rg/providers/Microsoft.ContainerRegistry/registries/myregistry"
    }
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler   = { queues = "io,orchestration,monitors,compute,highmem" }
        diffs       = { queues = "storage,storagehigh,warehouse", burst = { max_jobs = 2 } }
        thunderbolt = { queues = "thunderbolt,ci" }
      }
    }
    otel_config     = { collector = {}, headers_secret = true }
    database_config = { create = false }
  }

  # Known at plan time, so the Key Vault and Prometheus commands can be read.
  override_resource {
    target          = random_string.suffix
    override_during = plan
    values          = { result = "abcd" }
  }
  override_resource {
    target          = azurerm_monitor_workspace.this
    override_during = plan
    values = {
      id             = "/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg/providers/Microsoft.Monitor/accounts/amw"
      query_endpoint = "https://butterfly-amw-abcd.eastus2.prometheus.monitor.azure.com"
    }
  }

  assert {
    condition = alltrue([
      for c in concat(values(output.commands), flatten([for w in values(output.worker_commands) : values(w)])) :
      length(regexall("\\baz ", c)) > 0 && length(regexall("\\baz ", c)) == length(regexall("--(subscription|tenant) [0-9a-f-]{36}( |$)", c))
    ])
    error_message = "every az command in commands and worker_commands carries --subscription <id> (--tenant for the Prometheus token)"
  }

  assert {
    condition     = length(output.commands) == 17 && length(output.worker_commands["diffs"]) == 8
    error_message = "the test covers every optional command (controller, otel headers, collector, bursts, set_database_url)"
  }

  assert {
    condition     = strcontains(output.commands.image_import, "--subscription 44444444-4444-4444-4444-444444444444") && strcontains(output.commands.migrate_start, "--subscription 11111111-1111-1111-1111-111111111111")
    error_message = "az acr import names the registry's subscription (from acr_id); the rest name the deployment's"
  }
}

run "image_import_subscription_without_acr_id" {
  command = plan

  assert {
    condition     = strcontains(output.commands.image_import, "--subscription <acr-subscription>")
    error_message = "without acr_id, az acr import leaves the registry's subscription for the operator to fill in"
  }
}

run "metrics_readers_once_each" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = {
      alice  = { principal_id = "22222222-2222-2222-2222-222222222222", principal_type = "User" }
      oncall = { principal_id = "22222222-2222-2222-2222-222222222222", principal_type = "User" }
    } } }
  }

  expect_failures = [var.otel_config]
}

run "metrics_readers_not_the_deployer" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = {
      me = { principal_id = "00000000-0000-0000-0000-000000000001", principal_type = "User" }
    } } }
  }

  expect_failures = [azurerm_role_assignment.metrics_reader]
}

# ---- existing network / existing database -----------------------------------

run "default_network_is_created_and_external" {
  command = plan

  assert {
    condition     = length(azurerm_virtual_network.this) == 1 && length(azurerm_subnet.aca) == 1 && length(azurerm_subnet.postgres) == 1 && length(azurerm_nat_gateway.this) == 1 && length(azurerm_subnet_nat_gateway_association.aca) == 1 && length(azurerm_private_dns_zone.postgres) == 1 && length(azurerm_private_dns_zone_virtual_network_link.postgres) == 1
    error_message = "network_config.create defaults to true: VNet, both subnets, NAT gateway, DNS zone and link"
  }
  assert {
    condition     = azurerm_container_app_environment.this.internal_load_balancer_enabled == false && output.internal_ingress == null
    error_message = "the default environment keeps its external ingress"
  }
  assert {
    condition     = length(azurerm_postgresql_flexible_server.this) == 1 && length(azurerm_key_vault_secret.db_url) == 1 && length(azurerm_key_vault_secret.db_url_external) == 0
    error_message = "database_config.create defaults to true: the module's Flexible Server and its generated db-url"
  }
}

run "existing_network_touches_nothing" {
  command = plan

  variables {
    network_config = {
      create                       = false
      aca_subnet_id                = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
      postgres_subnet_id           = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-pg"
      postgres_private_dns_zone_id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/dns-rg/providers/Microsoft.Network/privateDnsZones/butterfly.private.postgres.database.azure.com"
    }
    butterfly_config = { hostname = "butterfly.example.com", create_services = true }
  }

  assert {
    condition = (
      length(azurerm_virtual_network.this) + length(azurerm_subnet.aca) + length(azurerm_subnet.postgres) +
      length(azurerm_public_ip.nat) + length(azurerm_nat_gateway.this) + length(azurerm_nat_gateway_public_ip_association.this) +
      length(azurerm_subnet_nat_gateway_association.aca) + length(azurerm_private_dns_zone.postgres) +
      length(azurerm_private_dns_zone_virtual_network_link.postgres)
    ) == 0
    error_message = "network_config.create = false creates nothing in the network: no VNet, subnet, NAT gateway, DNS zone or VNet link"
  }
  assert {
    condition     = azurerm_container_app_environment.this.infrastructure_subnet_id == var.network_config.aca_subnet_id
    error_message = "the environment joins the caller's aca subnet"
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.this[0].delegated_subnet_id == var.network_config.postgres_subnet_id && azurerm_postgresql_flexible_server.this[0].private_dns_zone_id == var.network_config.postgres_private_dns_zone_id
    error_message = "the Flexible Server joins the caller's postgres subnet and registers in the caller's zone"
  }
  assert {
    condition     = azurerm_container_app_environment.this.internal_load_balancer_enabled == true
    error_message = "an existing network defaults to an internal environment behind the caller's load balancer"
  }
  assert {
    condition     = output.egress_ip == null
    error_message = "without the module's NAT gateway there is no module egress IP"
  }
  assert {
    condition     = output.internal_ingress.backend.port == 443 && output.internal_ingress.backend.host == "butterfly.example.com" && output.internal_ingress.private_dns.zone == "happyhill-00000000.eastus2.azurecontainerapps.io"
    error_message = "internal_ingress tells the caller's load balancer and DNS what to point at"
  }
  assert {
    condition     = output.dns_records.cname.value == "<your load balancer's public name>"
    error_message = "with an internal environment the hostname points at the caller's load balancer"
  }
}

run "existing_network_and_database" {
  command = plan

  variables {
    network_config = {
      create        = false
      aca_subnet_id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
    }
    database_config = { create = false }
  }

  assert {
    condition     = length(azurerm_postgresql_flexible_server.this) == 0 && length(random_password.db) == 0 && length(azurerm_postgresql_flexible_server_configuration.max_connections) == 0 && length(azurerm_key_vault_secret.db_url) == 0
    error_message = "database_config.create = false creates no server, password or generated db-url"
  }
  assert {
    condition     = length(azurerm_key_vault_secret.db_url_external) == 1 && azurerm_key_vault_secret.db_url_external[0].name == "db-url" && azurerm_key_vault_secret.db_url_external[0].value == null && azurerm_key_vault_secret.db_url_external[0].value_wo_version == 1
    error_message = "an existing database gets a write-only db-url placeholder (value_wo), so the hand-set URL never reaches state"
  }
  assert {
    condition     = output.postgres_fqdn == null && output.postgres_server_name == null && contains(keys(output.commands), "set_database_url")
    error_message = "no Flexible Server outputs; set_database_url says how to set the secret"
  }
}

run "existing_database_in_created_network" {
  command = plan

  variables {
    database_config = { create = false }
  }

  assert {
    condition     = length(azurerm_subnet.aca) == 1 && length(azurerm_subnet.postgres) == 0 && length(azurerm_private_dns_zone.postgres) == 0 && length(azurerm_nat_gateway.this) == 1
    error_message = "without the module's database there is no postgres subnet or zone; the rest of the network stays"
  }
}

run "existing_network_needs_aca_subnet" {
  command = plan

  variables {
    network_config = { create = false }
  }

  expect_failures = [var.network_config]
}

run "existing_network_rejects_nat" {
  command = plan

  variables {
    network_config = {
      create              = false
      aca_subnet_id       = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
      nat_gateway_enabled = true
    }
    database_config = { create = false }
  }

  expect_failures = [var.network_config]
}

run "created_network_rejects_subnet_ids" {
  command = plan

  variables {
    network_config = {
      aca_subnet_id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
    }
  }

  expect_failures = [var.network_config]
}

run "existing_network_module_database_needs_subnet_and_zone" {
  command = plan

  variables {
    network_config = {
      create        = false
      aca_subnet_id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
    }
  }

  expect_failures = [var.database_config]
}

run "postgres_zone_name_checked" {
  command = plan

  variables {
    network_config = {
      create                       = false
      aca_subnet_id                = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-aca"
      postgres_subnet_id           = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/hub/subnets/butterfly-pg"
      postgres_private_dns_zone_id = "/subscriptions/33333333-3333-3333-3333-333333333333/resourceGroups/dns-rg/providers/Microsoft.Network/privateDnsZones/example.com"
    }
  }

  expect_failures = [var.network_config]
}

run "internal_environment_needs_imported_certificate" {
  command = plan

  variables {
    network_config       = { internal = true }
    custom_domain_config = { enabled = true }
  }

  expect_failures = [var.custom_domain_config]
}

run "internal_environment_in_created_network" {
  command = plan

  variables {
    network_config = { internal = true }
  }

  assert {
    condition     = azurerm_container_app_environment.this.internal_load_balancer_enabled == true && length(azurerm_virtual_network.this) == 1 && output.internal_ingress != null
    error_message = "network_config.internal also works in a network the module builds"
  }
}

# ---- the environments pool (sandbox.tf) ------------------------------------------

run "environments_off_by_default" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", create_services = true }
  }
  assert {
    condition     = length(azapi_resource.sandbox_group) == 0 && length(azapi_resource.sandbox_vnet_connection) == 0 && length(azurerm_subnet.sandbox) == 0 && length(azurerm_container_app_job.environments) == 0 && length(azurerm_role_assignment.sandbox_data_owner) == 0 && length(azurerm_container_app.controller) == 0
    error_message = "without butterfly_config.environments there is no sandbox group, subnet, job, role or controller"
  }
  assert {
    condition     = !contains([for e in local.env_common : e.name], "DATAFOLD_ACTOR_ENVIRONMENT_POOL") && output.environments == null
    error_message = "without the pool no role is told to place environments on it"
  }
}

run "environments_pool" {
  command = plan
  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      environments    = { max_hosts = 2, cpu = 4 }
    }
  }
  assert {
    condition     = azapi_resource.sandbox_group[0].type == "Microsoft.App/sandboxGroups@2026-07-01" && azapi_resource.sandbox_group[0].name == "butterfly-sandboxes" && azapi_resource.sandbox_group[0].identity[0].type == "UserAssigned" && azapi_resource.sandbox_group[0].identity[0].identity_ids == tolist([azurerm_user_assigned_identity.sandbox[0].id]) && azurerm_user_assigned_identity.sandbox[0].name == "butterfly-sandbox-id"
    error_message = "the sandbox group carries the sandbox's own identity, and no other"
  }
  assert {
    condition     = azapi_resource.sandbox_vnet_connection[0].type == "Microsoft.App/sandboxGroups/vnetConnections@2026-07-01" && azapi_resource.sandbox_vnet_connection[0].location == "eastus2" && azapi_resource.sandbox_vnet_connection[0].name == "sandboxes"
    error_message = "the VNet connection names its location (the API refuses it without)"
  }
  assert {
    condition     = azurerm_subnet.sandbox[0].name == "sandboxes" && azurerm_subnet.sandbox[0].address_prefixes == tolist(["10.62.4.0/23"]) && azurerm_subnet.sandbox[0].delegation[0].service_delegation[0].name == "Microsoft.App/environments" && length(azurerm_subnet_nat_gateway_association.sandbox) == 1
    error_message = "the sandboxes subnet is delegated to Microsoft.App/environments and behind the NAT gateway"
  }
  assert {
    condition     = azurerm_role_assignment.sandbox_data_owner[0].role_definition_name == "Container Apps SandboxGroup Data Owner" && azurerm_role_assignment.sandbox_data_owner[0].principal_id == azurerm_user_assigned_identity.this.principal_id
    error_message = "the launcher's identity may create and delete sandboxes in the group"
  }
  assert {
    condition = (
      join(",", sort(keys(azurerm_role_assignment.sandbox_secret))) == "DATAFOLD_DATABASE_URL,DATAFOLD_DB_ENCRYPTION_KEY" &&
      alltrue([for r in values(azurerm_role_assignment.sandbox_secret) : r.role_definition_name == "Key Vault Secrets User" && r.principal_id == azurerm_user_assigned_identity.sandbox[0].principal_id]) &&
      length(azurerm_role_assignment.sandbox_acr_pull) == 0
    )
    error_message = "the sandbox's identity reads exactly the worker's two secrets, each by a role on that secret alone; AcrPull only with registry_config.acr_id"
  }
  assert {
    condition = (
      length(azurerm_container_app_job.environments[0].secret) == 0 &&
      alltrue([for e in azurerm_container_app_job.environments[0].template[0].container[0].env : e.secret_name == null || e.secret_name == ""]) &&
      ({ for e in local.env_environments : e.name => e.value })["DATAFOLD_SANDBOX_WORKER_SECRETS"] == "DATAFOLD_DATABASE_URL=db-url,DATAFOLD_DB_ENCRYPTION_KEY=db-encryption-key" &&
      contains([for e in local.env_environments : e.name], "DATAFOLD_SANDBOX_KEY_VAULT_URI") &&
      length([for e in local.env_environments : e.name if contains(["DATAFOLD_DATABASE_URL", "DATAFOLD_DB_ENCRYPTION_KEY", "DATAFOLD_INSTALL_PASSWORD"], e.name)]) == 0
    )
    error_message = "the launcher's job holds no secret: the worker's secrets are named for it to fetch (variable=secret), with the vault's address"
  }
  assert {
    condition = (
      azurerm_container_app_job.environments[0].name == "butterfly-burst-environments" &&
      azurerm_container_app_job.environments[0].template[0].container[0].args == tolist(["sandbox_burst"]) &&
      azurerm_container_app_job.environments[0].template[0].container[0].cpu == 0.25 &&
      azurerm_container_app_job.environments[0].template[0].container[0].memory == "0.5Gi" &&
      length(azurerm_container_app_job.environments[0].template[0].volume) == 0 &&
      azurerm_container_app_job.environments[0].replica_timeout_in_seconds == 2147483647 &&
      azurerm_container_app_job.environments[0].event_trigger_config[0].scale[0].max_executions == 8 &&
      azurerm_container_app_job.environments[0].event_trigger_config[0].scale[0].rules[0].metadata == tomap({
        url           = "https://butterfly-controller.internal.happyhill-00000000.eastus2.azurecontainerapps.io/pools/environments"
        valueLocation = "jobs"
        targetValue   = "1"
      })
    )
    error_message = "the environments job runs the launcher, small and without scratch, up to 4 x max_hosts executions on the controller's /pools/environments"
  }
  assert {
    condition     = length(azurerm_container_app.controller) == 1 && ({ for e in local.env_controller : e.name => try(e.value, null) })["DATAFOLD_BURST_POOLS"] == "environments@2=environments:1"
    error_message = "the pool alone brings the controller, which caps it at max_hosts"
  }
  assert {
    condition = alltrue([
      for env in [local.env_server, local.env_floor["scheduler"], local.env_controller, local.env_migrate, local.env_environments] :
      ({ for e in env : e.name => try(e.value, null) })["DATAFOLD_ACTOR_ENVIRONMENT_POOL"] == "environments"
    ])
    error_message = "every role is told that environments run on the pool"
  }
  assert {
    condition = (
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_CPU"] == "4" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_MEMORY_GB"] == "8" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_DISK_GB"] == "80" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_REGION"] == "eastus2" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_VNET_CONNECTION"] == "sandboxes" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_IMAGE_REPOSITORY"] == "myregistry.azurecr.io/datafold/butterfly" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_IMAGE_TAG"] == "t1" &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_IDENTITY_ID"] == azurerm_user_assigned_identity.sandbox[0].id &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_IDENTITY_CLIENT_ID"] == azurerm_user_assigned_identity.sandbox[0].client_id &&
      ({ for e in local.env_environments : e.name => try(e.value, null) })["AZURE_CLIENT_ID"] == azurerm_user_assigned_identity.this.client_id
    )
    error_message = "the launcher is told the sandbox's size (2 GiB and 20 GiB per vCPU), region, VNet connection, image repository, applied tag, and the sandbox's identity; its own calls are the deployment's identity's"
  }
  assert {
    condition = (
      ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["DATAFOLD_WORKER_ROLE"] == "burst" &&
      ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["DATAFOLD_WORKER_POOL"] == "environments" &&
      ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["DATAFOLD_DBOS_QUEUES"] == "environments:1" &&
      ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["DATAFOLD_WORKER_ONE_SHOT"] == "true" &&
      ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS"] == "720"
    )
    error_message = "the sandboxed worker is a one-shot burst of the environments pool with the app's own shutdown waits"
  }
  assert {
    condition = (
      ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_WORKER_ENV"] == join(",", [for e in local.env_environments_worker : e.name]) &&
      contains([for e in local.env_environments_worker : e.name], "DATAFOLD_HOST") &&
      !contains([for e in local.env_environments_worker : e.name], "DATAFOLD_DATABASE_URL") &&
      !contains([for e in local.env_environments_worker : e.name], "AZURE_CLIENT_ID") &&
      !contains([for e in local.env_environments_worker : e.name], "DATAFOLD_MEMORY_LIMIT_BYTES") &&
      length([for e in local.env_environments_worker : e.name if startswith(e.name, "DATAFOLD_SANDBOX_")]) == 0
    )
    error_message = "DATAFOLD_SANDBOX_WORKER_ENV names exactly the worker's plain variables: no secret, no launcher setting, no identity (the launcher sets the sandbox's), no memory ceiling (it sets that from the sandbox's size)"
  }
  assert {
    condition     = output.environments.job_name == "butterfly-burst-environments" && output.environments.sandbox_group.name == "butterfly-sandboxes" && output.environments.memory_gb == 8 && output.environments.disk_gb == 80 && output.controller.burst_pools == "environments@2=environments:1"
    error_message = "outputs.environments names the job, the group and the sandbox's size"
  }
  assert {
    condition = length(output.environments.commands) == 3 && alltrue([
      for c in values(output.environments.commands) :
      length(regexall("\\baz ", c)) == 1 && length(regexall("--subscription [0-9a-f-]{36}( |$)", c)) == 1
    ])
    error_message = "every az command of the environments pool carries --subscription <id>"
  }
}

run "environments_beside_a_burst_class" {
  command = plan
  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      environments    = {}
      workers = {
        scheduler   = { queues = "io,orchestration,monitors,compute,highmem,storage,storagehigh,warehouse" }
        thunderbolt = { queues = "thunderbolt,ci", instances = 0, burst = { max_jobs = 2 } }
      }
    }
  }
  assert {
    condition     = ({ for e in local.env_controller : e.name => try(e.value, null) })["DATAFOLD_BURST_POOLS"] == "thunderbolt=thunderbolt,ci;environments@1=environments:1" && azurerm_container_app_job.environments[0].event_trigger_config[0].scale[0].max_executions == 4
    error_message = "the environments pool is listed after the bursting classes, capped at its default of one host"
  }
  assert {
    condition     = ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_CPU"] == "8" && ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_MEMORY_GB"] == "16" && ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_DISK_GB"] == "160"
    error_message = "a sandbox defaults to 8 vCPU, 16 GiB, 160 GiB: the memory of the app's Kubernetes environments burst"
  }
}

run "environments_no_collector_address_in_the_sandbox" {
  command = plan
  variables {
    otel_config      = { collector = {} }
    butterfly_config = { hostname = "butterfly.example.com", create_services = true, environments = {} }
  }
  assert {
    condition     = !contains([for e in local.env_environments_worker : e.name], "OTEL_EXPORTER_OTLP_ENDPOINT") && !strcontains(({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_WORKER_ENV"], "OTEL_EXPORTER_OTLP_ENDPOINT") && contains([for e in local.env_environments_worker : e.name], "OTEL_RESOURCE_ATTRIBUTES")
    error_message = "the module's collector does not answer from the sandboxes subnet: the sandboxed worker is not given its address"
  }
  assert {
    condition     = length([for e in local.env_environments : e if e.name == "OTEL_EXPORTER_OTLP_ENDPOINT"]) == 1 && length(distinct([for e in local.env_environments : e.name])) == length(local.env_environments)
    error_message = "the launcher, inside the environment, keeps the collector's address; no variable is set twice"
  }
}

run "environments_own_otlp_endpoint_reaches_the_sandbox" {
  command = plan
  variables {
    otel_config      = { endpoint = "https://otel.example.com" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = ({ for e in local.env_environments_worker : e.name => try(e.value, null) })["OTEL_EXPORTER_OTLP_ENDPOINT"] == "https://otel.example.com" && length([for e in local.env_environments : e if e.name == "OTEL_EXPORTER_OTLP_ENDPOINT"]) == 1
    error_message = "a caller's own OTLP endpoint is passed to the sandboxed worker"
  }
}

run "environments_otlp_headers_are_fetched_too" {
  command = plan
  variables {
    otel_config      = { endpoint = "https://otel.example.com", headers_secret = true }
    registry_config  = { login_server = "myregistry.azurecr.io", repository = "datafold/butterfly", tag = "t1", acr_id = "/subscriptions/44444444-4444-4444-4444-444444444444/resourceGroups/r/providers/Microsoft.ContainerRegistry/registries/myregistry" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = ({ for e in local.env_environments : e.name => e.value })["DATAFOLD_SANDBOX_WORKER_SECRETS"] == "DATAFOLD_DATABASE_URL=db-url,DATAFOLD_DB_ENCRYPTION_KEY=db-encryption-key,OTEL_EXPORTER_OTLP_HEADERS=otel-headers" && length(azurerm_role_assignment.sandbox_secret) == 3 && !contains([for e in local.env_environments : e.name], "OTEL_EXPORTER_OTLP_HEADERS")
    error_message = "with secret OTLP headers on the caller's own endpoint, the worker fetches them like its other secrets"
  }
  assert {
    condition     = azurerm_role_assignment.sandbox_acr_pull[0].role_definition_name == "AcrPull" && azurerm_role_assignment.sandbox_acr_pull[0].scope == var.registry_config.acr_id && azurerm_role_assignment.sandbox_acr_pull[0].principal_id == azurerm_user_assigned_identity.sandbox[0].principal_id
    error_message = "with the registry's id, the sandbox's identity gets AcrPull for the sandbox's disk image"
  }
}

run "environments_extra_env_wins" {
  command = plan
  variables {
    butterfly_config = {
      hostname       = "butterfly.example.com"
      environments   = {}
      extra_env_vars = { DATAFOLD_ACTOR_ENVIRONMENT_POOL = "floor" }
    }
  }
  assert {
    condition     = [for e in local.env_common : e.value if e.name == "DATAFOLD_ACTOR_ENVIRONMENT_POOL"] == ["floor"]
    error_message = "extra_env_vars may hold the pool back (the build that knows the pool must run everywhere first); the name is set once"
  }
}

run "environments_needs_create_services_for_the_job" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = length(azapi_resource.sandbox_group) == 1 && length(azurerm_container_app_job.environments) == 0
    error_message = "phase 1 makes the sandbox group and its network; the job waits for create_services like every app"
  }
}

run "environments_existing_network_needs_a_subnet" {
  command = plan
  variables {
    network_config = {
      create        = false
      aca_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/aca"
    }
    database_config      = { create = false }
    custom_domain_config = { certificate = { source = "imported", certificate_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/managedEnvironments/env/certificates/c" } }
    butterfly_config     = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [var.butterfly_config]
}

run "environments_existing_network_joins_the_given_subnet" {
  command = plan
  variables {
    network_config = {
      create            = false
      aca_subnet_id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/aca"
      sandbox_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/sandboxes"
    }
    database_config      = { create = false }
    custom_domain_config = { certificate = { source = "imported", certificate_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/managedEnvironments/env/certificates/c" } }
    butterfly_config     = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = length(azurerm_subnet.sandbox) == 0 && length(azurerm_subnet_nat_gateway_association.sandbox) == 0 && azapi_resource.sandbox_vnet_connection[0].body.properties.subnetId == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/sandboxes"
    error_message = "in someone else's network the module creates no subnet and joins the one it is given"
  }
}

run "environments_sandbox_subnet_id_is_a_subnet_id" {
  command = plan
  variables {
    network_config = {
      create            = false
      aca_subnet_id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/aca"
      sandbox_subnet_id = "sandboxes"
    }
    database_config      = { create = false }
    custom_domain_config = { certificate = { source = "imported", certificate_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/managedEnvironments/env/certificates/c" } }
    butterfly_config     = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [var.network_config]
}

run "environments_sandbox_subnet_outside_a_custom_vnet" {
  command = plan
  variables {
    network_config   = { vnet_cidr = "10.20.0.0/16", aca_subnet_cidr = "10.20.0.0/23", postgres_subnet_cidr = "10.20.2.0/24" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [azurerm_subnet.sandbox]
}

run "environments_sandbox_subnet_over_the_aca_subnet" {
  command = plan
  variables {
    network_config   = { aca_subnet_cidr = "10.62.0.0/21" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [azurerm_subnet.sandbox]
}

run "environments_sandbox_subnet_in_a_custom_vnet" {
  command = plan
  variables {
    network_config   = { vnet_cidr = "10.20.0.0/16", aca_subnet_cidr = "10.20.0.0/23", postgres_subnet_cidr = "10.20.2.0/24", sandbox_subnet_cidr = "10.20.4.0/23" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = azurerm_subnet.sandbox[0].address_prefixes == tolist(["10.20.4.0/23"])
    error_message = "a sandboxes subnet inside the caller's VNet and beside its other subnets is accepted"
  }
}

run "environments_sandbox_subnet_id_only_without_create" {
  command = plan
  variables {
    network_config   = { sandbox_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/sandboxes" }
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [var.network_config]
}

run "environments_class_name_taken" {
  command = plan
  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = {}
      workers = {
        scheduler    = { queues = "io,orchestration,monitors,compute,highmem,storage,storagehigh,warehouse,thunderbolt,ci" }
        environments = { queues = "environments:1", instances = 0, burst = { max_jobs = 1 } }
      }
    }
  }
  expect_failures = [var.butterfly_config]
}

run "environments_region_in_one_word" {
  command = plan
  variables {
    location         = "France Central"
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  assert {
    condition     = ({ for e in local.env_environments : e.name => try(e.value, null) })["DATAFOLD_SANDBOX_REGION"] == "francecentral"
    error_message = "the launcher gets the region as the sandbox API's host name needs it"
  }
}

run "environments_cpu_is_a_sandbox_size" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", environments = { cpu = 3 } }
  }
  expect_failures = [var.butterfly_config]
}

run "environments_max_hosts_at_least_one" {
  command = plan
  variables {
    butterfly_config = { hostname = "butterfly.example.com", environments = { max_hosts = 0 } }
  }
  expect_failures = [var.butterfly_config]
}

run "environments_name_too_long" {
  command = plan
  variables {
    name             = "butterfly-prod"
    butterfly_config = { hostname = "butterfly.example.com", environments = {} }
  }
  expect_failures = [var.butterfly_config]
}
