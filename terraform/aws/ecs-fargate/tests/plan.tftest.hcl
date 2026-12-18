# Plan-only tests with mocked providers: no AWS credentials needed.
#   terraform init -backend=false && terraform test

mock_provider "aws" {
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-east-1a", "us-east-1b", "us-east-1c"] }
  }
  override_data {
    target = data.aws_region.current
    values = { region = "us-east-1" }
  }
  override_data {
    target = data.aws_caller_identity.current
    values = { account_id = "123456789012" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
}

mock_provider "random" {}

mock_provider "awscc" {}

variables {
  registry_config  = { repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/butterfly", tag = "v1" }
  butterfly_config = { hostname = "butterfly.example.com" }
}

run "defaults" {
  command = plan

  assert {
    condition     = join(",", local.azs) == "us-east-1a,us-east-1b"
    error_message = "azs = null must pick the first N available zones (N = number of subnets)."
  }

  assert {
    condition     = length(local.task_subnets) == 1 && length(module.vpc[0].private_subnets) == 2
    error_message = "single_az defaults to true: tasks in the first private subnet only, the VPC still has two (ALB/RDS need two AZs)."
  }

  assert {
    condition     = length(aws_secretsmanager_secret.sudo_google_client_id) == 0 && length(local.container_secrets) == 3
    error_message = "sudo = null must create no sudo secrets and inject only the three base secrets."
  }

  assert {
    condition     = length(aws_ecs_service.server) == 0 && length(aws_ecs_service.worker) == 0
    error_message = "create_services defaults to false (phase 1): no ECS services."
  }

  assert {
    condition     = contains([for e in local.env_common : e.value if e.name == "DATAFOLD_ENV"], "prod")
    error_message = "DATAFOLD_ENV defaults to prod."
  }

  assert {
    condition     = join(",", sort(keys(local.worker_classes))) == "diffs,scheduler,thunderbolt" && aws_ecs_task_definition.worker["scheduler"].family == "butterfly-worker-scheduler"
    error_message = "workers defaults to three classes, scheduler, diffs and thunderbolt: one task definition each, family butterfly-worker-<class>."
  }

  assert {
    condition = (
      local.worker_classes["scheduler"].queues == "io,orchestration,monitors,compute,highmem"
      && local.worker_classes["diffs"].queues == "storage,storagehigh,warehouse"
      && local.worker_classes["thunderbolt"].queues == "thunderbolt,ci"
    )
    error_message = "The default classes split the queues by what their work consumes: every diff queue in `diffs` and in no other class."
  }

  assert {
    condition = (
      aws_ecs_task_definition.worker["diffs"].cpu == "4096" && aws_ecs_task_definition.worker["diffs"].memory == "30720" && aws_ecs_task_definition.worker["diffs"].ephemeral_storage[0].size_in_gib == 200
      && aws_ecs_task_definition.worker["scheduler"].memory == "8192" && aws_ecs_task_definition.worker["thunderbolt"].memory == "16384"
      && alltrue([for c in values(local.worker_classes) : c.instances == 1])
    )
    error_message = "The default classes keep their own sizes (diffs 4 vCPU / 30 GiB / 200 GiB, scheduler 8 GiB, thunderbolt 16 GiB) at one task each."
  }

  assert {
    condition = (
      alltrue([for class, env in local.env_worker : ({ for e in env : e.name => e.value })["DATAFOLD_WORKER_ROLE"] == "floor" && ({ for e in env : e.name => e.value })["DATAFOLD_WORKER_POOL"] == class])
      && ({ for e in local.env_worker["diffs"] : e.name => e.value })["DATAFOLD_DBOS_QUEUES"] == "storage,storagehigh,warehouse"
      && ({ for e in local.env_worker["diffs"] : e.name => e.value })["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(30720 * 1048576)
    )
    error_message = "Every default class is a floor worker of its own pool with its queues, and a diff sizes itself from its class's memory."
  }

  assert {
    condition     = alltrue([for class, env in local.env_worker : !contains([for e in env : e.name], "DATAFOLD_EXECUTOR_ID") && !contains([for e in env : e.name], "DATAFOLD_WORKER_CLASS")])
    error_message = "Workers set neither DATAFOLD_EXECUTOR_ID (every task of a class would share it) nor DATAFOLD_WORKER_CLASS (gone from the app)."
  }

  # No autoscaling, sidecar or burst path: the worker task runs the worker
  # alone, and the only log streams are the roles'.
  assert {
    condition = (
      local.worker_container_definitions["scheduler"].name == "worker"
      && join(" ", local.worker_container_definitions["scheduler"].command) == "dbos_worker"
      && local.worker_container_definitions["scheduler"].essential
      && join(",", sort(keys(local.log_configuration))) == "migrate,server,worker-diffs,worker-scheduler,worker-thunderbolt"
    )
    error_message = "The worker task runs one essential container, `worker` (dbos_worker); log streams are server/, migrate/ and worker-<class>/ only."
  }

  assert {
    condition     = alltrue([for d in values(local.worker_container_definitions) : d.stopTimeout == 120 && strcontains(d.healthCheck.command[1], "localhost:8091/livez")])
    error_message = "Every floor worker keeps its /livez health check on 8091 and the 120 s stop timeout (90 s drain inside)."
  }
}

run "sudo_and_services" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      sudo            = { allowed_emails = ["a@example.com", "b@example.com"] }
    }
    certificate_config = { source = "imported", arn = "arn:aws:acm:us-east-1:123456789012:certificate/0000-aa" }
  }

  assert {
    condition     = length(local.container_secrets) == 5 && contains([for e in local.env_common : e.value if e.name == "DATAFOLD_SUDO_ALLOWED_EMAILS"], "a@example.com,b@example.com")
    error_message = "sudo set must add both OAuth secrets and the comma-joined allow-list."
  }

  assert {
    condition     = length(aws_ecs_service.server) == 1 && length(aws_ecs_service.worker) == 3 && length(aws_acm_certificate.this) == 0
    error_message = "create_services = true must create the server service and one service per worker class; an imported certificate must skip the ACM request."
  }

  assert {
    condition     = length(output.acm_validation) == 0 && length(output.dns_records.acm_validation) == 0
    error_message = "An imported certificate has no validation records, in acm_validation or dns_records."
  }

  assert {
    condition     = aws_ecs_service.server[0].desired_count == 1 && aws_ecs_service.server[0].deployment_minimum_healthy_percent == 100
    error_message = "The server runs server.instances (default 1) tasks and rolls without a gap."
  }

  assert {
    condition     = aws_ecs_service.worker["diffs"].name == "butterfly-worker-diffs" && alltrue([for s in aws_ecs_service.worker : s.desired_count == 1])
    error_message = "Every default class is one service, butterfly-worker-<class>, with instances (default 1) tasks."
  }

  assert {
    condition     = alltrue([for s in aws_ecs_service.worker : s.deployment_minimum_healthy_percent == 100 && s.deployment_maximum_percent == 200])
    error_message = "Worker deployments start the new tasks beside the old ones (100 % / 200 %), so the class's queues are never unserved."
  }
}

run "server_instances" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      server          = { instances = 3 }
    }
    certificate_config = { source = "imported", arn = "arn:aws:acm:us-east-1:123456789012:certificate/0000-aa" }
  }

  assert {
    condition     = aws_ecs_service.server[0].desired_count == 3
    error_message = "server.instances must be the server service's desired_count."
  }
}

run "server_instances_zero" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { instances = 0 } }
  }

  expect_failures = [var.butterfly_config]
}

run "server_instances_fraction" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { instances = 1.5 } }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_classes" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler = { queues = "io,orchestration,monitors" }
        diffs     = { instances = 3, queues = "storage:2,warehouse:4", cpu = 4096, memory = 30720, ephemeral_storage_gib = 200 }
      }
    }
    certificate_config = { source = "imported", arn = "arn:aws:acm:us-east-1:123456789012:certificate/0000-aa" }
  }

  assert {
    condition     = length(aws_ecs_task_definition.worker) == 2 && length(aws_ecs_service.worker) == 2
    error_message = "Every class gets one task definition and one service."
  }

  assert {
    condition     = aws_ecs_task_definition.worker["diffs"].family == "butterfly-worker-diffs" && aws_ecs_service.worker["diffs"].name == "butterfly-worker-diffs" && aws_ecs_service.worker["scheduler"].name == "butterfly-worker-scheduler"
    error_message = "A class's task family and service are named <name>-worker-<class>."
  }

  assert {
    condition     = aws_ecs_service.worker["diffs"].desired_count == 3 && aws_ecs_service.worker["scheduler"].desired_count == 1
    error_message = "A class's instances must be its service's desired_count."
  }

  assert {
    condition     = alltrue([for s in aws_ecs_service.worker : s.deployment_minimum_healthy_percent == 100 && s.deployment_maximum_percent == 200])
    error_message = "Every worker class rolls new tasks beside the old ones (100 % / 200 %)."
  }

  assert {
    condition     = aws_ecs_task_definition.worker["diffs"].cpu == "4096" && aws_ecs_task_definition.worker["diffs"].memory == "30720" && aws_ecs_task_definition.worker["diffs"].ephemeral_storage[0].size_in_gib == 200
    error_message = "A class's size and ephemeral storage go to its own task definition."
  }

  assert {
    condition = (
      ({ for e in local.env_worker["diffs"] : e.name => e.value })["DATAFOLD_WORKER_POOL"] == "diffs"
      && ({ for e in local.env_worker["diffs"] : e.name => e.value })["DATAFOLD_DBOS_QUEUES"] == "storage:2,warehouse:4"
      && ({ for e in local.env_worker["scheduler"] : e.name => e.value })["DATAFOLD_WORKER_POOL"] == "scheduler"
      && ({ for e in local.env_worker["scheduler"] : e.name => e.value })["DATAFOLD_DBOS_QUEUES"] == "io,orchestration,monitors"
    )
    error_message = "Each class's worker gets its class as DATAFOLD_WORKER_POOL and its queue list as DATAFOLD_DBOS_QUEUES."
  }

  assert {
    condition     = alltrue([for class, env in local.env_worker : ({ for e in env : e.name => e.value })["DATAFOLD_WORKER_ROLE"] == "floor"])
    error_message = "Every worker on ECS is a floor worker (no burst workers yet)."
  }

  assert {
    condition     = alltrue([for class, env in local.env_worker : !contains([for e in env : e.name], "DATAFOLD_EXECUTOR_ID") && !contains([for e in env : e.name], "DATAFOLD_WORKER_CLASS")])
    error_message = "No worker pins DATAFOLD_EXECUTOR_ID or sets DATAFOLD_WORKER_CLASS."
  }

  assert {
    condition     = ({ for e in local.env_worker["diffs"] : e.name => e.value })["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(30720 * 1048576) && ({ for e in local.env_worker["scheduler"] : e.name => e.value })["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(16384 * 1048576)
    error_message = "The worker's memory ceiling is its class's task memory."
  }

  assert {
    condition     = join(",", sort(keys(local.log_configuration))) == "migrate,server,worker-diffs,worker-scheduler" && local.log_configuration["worker-diffs"].options.awslogs-stream-prefix == "worker-diffs"
    error_message = "Every class logs under its own stream prefix, worker-<class>."
  }

  assert {
    condition = (
      output.worker_classes["diffs"].name == "butterfly-worker-diffs"
      && output.worker_classes["diffs"].instances == 3
      && output.worker_classes["diffs"].queues == "storage:2,warehouse:4"
      && strcontains(output.worker_commands["diffs"].roll, "--service butterfly-worker-diffs")
      && strcontains(output.worker_commands["diffs"].logs, "worker-diffs/")
    )
    error_message = "worker_classes and worker_commands are keyed by class and name its service, queues and instances."
  }
}

run "worker_class_bad_name" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { Default = {} }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_instances_zero" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { instances = 0 } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_instances_fraction" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { instances = 1.5 } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_classes_need_queues" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = {}, scheduler = { queues = "io,orchestration" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_classes_overlap" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { scheduler = { queues = "io,orchestration,storage" }, diffs = { queues = "storage:2,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_bad_queue_entry" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { queues = "io,orchestration,storage:0" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_scheduler_missing" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { general = { queues = "orchestration,monitors" }, diffs = { queues = "storage:2,warehouse:4" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_single_class_without_io" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { queues = "storage:2,warehouse:4" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_scheduler_without_orchestration" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { scheduler = { queues = "io,monitors" }, parents = { queues = "orchestration,storage:2,warehouse:4" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_ephemeral_storage_too_large" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { ephemeral_storage_gib = 201 } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_stop_timeout_too_long" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { stop_timeout = 121 } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "bad_hostname" {
  command = plan

  variables {
    butterfly_config = { hostname = "https://Butterfly.example.com/" }
  }

  expect_failures = [var.butterfly_config]
}

run "bad_fargate_size" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { cpu = 1024, memory = 16384 } }
  }

  expect_failures = [var.butterfly_config]
}

run "bad_fargate_size_worker" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", workers = { all = { cpu = 2048, memory = 30720 } } }
  }

  expect_failures = [var.butterfly_config]
}

run "multi_az" {
  command = plan

  variables {
    network_config = {
      public_subnets     = ["10.60.0.0/24", "10.60.1.0/24", "10.60.2.0/24"]
      private_subnets    = ["10.60.10.0/24", "10.60.11.0/24", "10.60.12.0/24"]
      single_az          = false
      single_nat_gateway = false
    }
    database_config = { multi_az = true }
  }

  assert {
    condition     = length(local.task_subnets) == 3
    error_message = "single_az = false must spread the tasks over every private subnet."
  }
}

run "single_az_with_nat_per_az" {
  command = plan

  variables {
    network_config = { single_nat_gateway = false }
  }

  expect_failures = [var.network_config]
}

run "single_az_with_multi_az_db" {
  command = plan

  variables {
    database_config = { multi_az = true }
  }

  expect_failures = [var.database_config]
}

run "otel_defaults" {
  command = plan

  assert {
    condition     = ({ for e in local.env_common : e.name => e.value })["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=prod"
    error_message = "OTEL_RESOURCE_ATTRIBUTES must carry the deployment's environment and name by default (the app no longer emits them)."
  }

  assert {
    condition     = !contains(keys(({ for e in local.env_common : e.name => e.value })), "OTEL_EXPORTER_OTLP_ENDPOINT") && length(aws_secretsmanager_secret.otel_headers) == 0 && !contains([for s in local.container_secrets : s.name], "OTEL_EXPORTER_OTLP_HEADERS")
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
    condition     = ({ for e in local.env_common : e.name => e.value })["OTEL_EXPORTER_OTLP_ENDPOINT"] == "https://collector.example.com:4318" && ({ for e in local.env_common : e.name => e.value })["OTEL_LOGS_EXPORTER"] == "otlp"
    error_message = "endpoint and env must reach the containers as OTEL_* variables."
  }

  assert {
    condition     = ({ for e in local.env_common : e.name => e.value })["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=staging,service.namespace=data"
    error_message = "resource_attributes must extend and override the defaults."
  }

  assert {
    condition     = length(aws_secretsmanager_secret.otel_headers) == 1 && contains([for s in local.container_secrets : s.name], "OTEL_EXPORTER_OTLP_HEADERS") && contains(keys(local.secret_arns), "otel-headers")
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

# ---- collector (otel_config.collector) ----------------------------------------

run "collector_off_by_default" {
  command = plan

  assert {
    condition = (
      length(aws_prometheus_workspace.this) == 0 && length(aws_ecs_service.collector) == 0
      && length(aws_iam_role.collector) == 0 && length(aws_service_discovery_private_dns_namespace.this) == 0
      && !contains(keys(({ for e in local.env_common : e.name => e.value })), "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT")
    )
    error_message = "Without otel_config.collector the module creates no collector, workspace or namespace, and sets no metrics endpoint."
  }
}

run "collector" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", create_services = true }
    otel_config      = { collector = {} }
  }

  assert {
    condition = (
      length(aws_prometheus_workspace.this) == 1 && aws_prometheus_workspace.this[0].alias == "butterfly"
      && aws_ecs_service.collector[0].name == "butterfly-otel" && aws_ecs_service.collector[0].desired_count == 1
      && aws_service_discovery_private_dns_namespace.this[0].name == "butterfly.internal"
      && aws_service_discovery_service.collector[0].name == "otel"
    )
    error_message = "collector = {} must create the workspace, the butterfly-otel service and its private name otel.butterfly.internal."
  }

  assert {
    condition = (
      ({ for e in local.env_common : e.name => e.value })["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] == "http://otel.butterfly.internal:4318/v1/metrics"
      && !contains(keys(({ for e in local.env_common : e.name => e.value })), "OTEL_EXPORTER_OTLP_ENDPOINT")
    )
    error_message = "With the collector, every role sends only its metrics to the collector (the per-signal endpoint), not logs or traces."
  }

  assert {
    condition = (
      aws_iam_role.collector[0].name == "butterfly-ecs-otel" && aws_ecs_task_definition.collector[0].family == "butterfly-otel"
      && aws_ecs_task_definition.collector[0].cpu == "256" && aws_ecs_task_definition.collector[0].memory == "512"
    )
    error_message = "The collector runs with its own task role (remote write only), not the app's, at 0.25 vCPU / 512 MiB by default."
  }

  assert {
    condition = (
      local.collector_settings.exporters.prometheus_remote_write.resource_constant_labels.included == ["*"]
      && local.collector_settings.extensions.sigv4auth.service == "aps"
      && keys(local.collector_settings.service.pipelines) == ["metrics"]
    )
    error_message = "The collector has one pipeline, metrics → AMP remote write signed with SigV4 (aps), with resource attributes as labels."
  }

  assert {
    condition     = length(aws_prometheus_resource_policy.metrics_readers) == 0
    error_message = "No metrics_readers, no resource policy."
  }

  assert {
    condition     = output.telemetry.collector_name == "butterfly-otel" && output.telemetry.otlp_metrics_endpoint == "http://otel.butterfly.internal:4318/v1/metrics"
    error_message = "The telemetry output must name the collector and the endpoint the roles use."
  }
}

run "collector_readers" {
  command = plan

  variables {
    otel_config = {
      collector = {
        metrics_readers = {
          monitoring = "arn:aws:iam::210987654321:root"
          grafana    = "arn:aws:iam::123456789012:role/grafana"
        }
      }
    }
  }

  assert {
    condition     = length(aws_prometheus_resource_policy.metrics_readers) == 1
    error_message = "metrics_readers must put a resource policy on the workspace."
  }
}

run "collector_and_endpoint" {
  command = plan

  variables {
    otel_config = { endpoint = "http://collector.example.com:4318", collector = {} }
  }

  expect_failures = [var.otel_config]
}

run "collector_bad_reader" {
  command = plan

  variables {
    otel_config = { collector = { metrics_readers = { team = "123456789012" } } }
  }

  expect_failures = [var.otel_config]
}

run "collector_bad_size" {
  command = plan

  variables {
    otel_config = { collector = { cpu = 256, memory = 4096 } }
  }

  expect_failures = [var.otel_config]
}

run "collector_metrics_endpoint_in_env" {
  command = plan

  variables {
    otel_config = { collector = {}, env = { OTEL_EXPORTER_OTLP_METRICS_ENDPOINT = "http://elsewhere:4318/v1/metrics" } }
  }

  expect_failures = [var.otel_config]
}

# ---- ECS Exec session logging (exec_config) ------------------------------------

run "exec_logging_default" {
  command = plan

  assert {
    condition = (
      aws_ecs_cluster.this.configuration[0].execute_command_configuration[0].logging == "OVERRIDE"
      && aws_ecs_cluster.this.configuration[0].execute_command_configuration[0].log_configuration[0].cloud_watch_encryption_enabled
      && aws_ecs_cluster.this.configuration[0].execute_command_configuration[0].log_configuration[0].cloud_watch_log_group_name == "/ecs/butterfly/exec"
    )
    error_message = "Sessions are recorded by default, on purpose: OVERRIDE to the encrypted /ecs/<name>/exec, never DEFAULT."
  }

  assert {
    condition = (
      aws_cloudwatch_log_group.exec.retention_in_days == 365 && length(aws_iam_role_policy.task_exec_logs) == 1
    )
    error_message = "The session log group keeps 365 days, has its own KMS key, and the task role may write it."
  }
}

run "exec_logging_off" {
  command = plan

  variables {
    exec_config = { session_logging = false }
  }

  assert {
    condition = (
      aws_ecs_cluster.this.configuration[0].execute_command_configuration[0].logging == "NONE"
      && length(aws_ecs_cluster.this.configuration[0].execute_command_configuration[0].log_configuration) == 0
      && length(aws_iam_role_policy.task_exec_logs) == 0 && !output.exec_log.recording
      && aws_cloudwatch_log_group.exec.name == "/ecs/butterfly/exec"
    )
    error_message = "session_logging = false is an explicit NONE and takes the task role's Logs rights away, but keeps the group and key: sessions recorded earlier must stay readable."
  }
}

run "collector_metrics_endpoint_in_extra_env" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", extra_env_vars = { OTEL_EXPORTER_OTLP_METRICS_ENDPOINT = "http://elsewhere:4318/v1/metrics" } }
    otel_config      = { collector = {} }
  }

  expect_failures = [var.otel_config]
}

run "collector_grpc" {
  command = plan

  variables {
    otel_config = { collector = {}, env = { OTEL_EXPORTER_OTLP_PROTOCOL = "grpc" } }
  }

  expect_failures = [var.otel_config]
}

run "endpoint_grpc" {
  command = plan

  variables {
    otel_config = { endpoint = "http://collector.example.com:4317", env = { OTEL_EXPORTER_OTLP_PROTOCOL = "grpc" } }
  }

  assert {
    condition     = ({ for e in local.env_common : e.name => e.value })["OTEL_EXPORTER_OTLP_PROTOCOL"] == "grpc"
    error_message = "grpc stays allowed with your own endpoint."
  }
}

# ---- existing network (network_config.create = false) ------------------------

run "existing_network" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
    alb_config         = { ingress_cidrs = ["10.0.0.0/8"] }
    certificate_config = { source = "imported", arn = "arn:aws:acm:us-east-1:123456789012:certificate/00000000-0000-0000-0000-000000000000" }
    database_config    = { kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-2222-3333-4444-555555555555" }
  }

  assert {
    condition     = length(module.vpc) == 0
    error_message = "create = false must not build a VPC (no subnets, NAT or internet gateway)."
  }

  assert {
    condition     = aws_lb.this.internal && join(",", aws_lb.this.subnets) == "subnet-0bbb0001,subnet-0bbb0002"
    error_message = "create = false defaults to an internal ALB in alb_subnet_ids."
  }

  assert {
    condition     = join(",", local.task_subnets) == "subnet-0aaa0001"
    error_message = "single_az in an existing VPC: tasks in the first private subnet only."
  }

  assert {
    condition     = local.first_private_az == "us-east-1b"
    error_message = "single_az's zone is the first private subnet's, not the region's first zone."
  }

  assert {
    condition     = aws_security_group.tasks.vpc_id == "vpc-0a1b2c3d" && aws_lb_target_group.server.vpc_id == "vpc-0a1b2c3d"
    error_message = "Security groups and the target group belong to the existing VPC."
  }

  assert {
    condition     = contains([for e in local.env_common : e.value if e.name == "DATAFOLD_FORWARDED_ALLOW_IPS"], "10.20.0.0/20")
    error_message = "forwarded_allow_ips defaults to the existing VPC's CIDR."
  }

  assert {
    condition     = output.nat_egress_ips == []
    error_message = "An existing VPC has no module NAT gateway."
  }
}

run "existing_network_internet_facing" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
      internal           = false
      single_az          = false
    }
  }

  assert {
    condition     = !aws_lb.this.internal && length(local.task_subnets) == 2
    error_message = "internal = false overrides the default; single_az = false spreads the tasks."
  }
}

run "defaults_internet_facing" {
  command = plan

  assert {
    condition     = !aws_lb.this.internal
    error_message = "create = true defaults to an internet-facing ALB."
  }
}

run "existing_network_subnet_elsewhere" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0ffffff0", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
  }

  expect_failures = [aws_security_group.tasks]
}

run "existing_network_missing_subnets" {
  command = plan

  variables {
    network_config = { create = false, vpc_id = "vpc-0a1b2c3d", private_subnet_ids = ["subnet-0aaa0001"] }
  }

  expect_failures = [var.network_config]
}

run "created_network_with_vpc_id" {
  command = plan

  variables {
    network_config = { vpc_id = "vpc-0a1b2c3d" }
  }

  expect_failures = [var.network_config]
}

run "existing_network_bad_ids" {
  command = plan

  variables {
    network_config = {
      create             = false
      vpc_id             = "my-vpc"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "sn-2"]
    }
  }

  expect_failures = [var.network_config]
}

run "rds_kms_alias_rejected" {
  command = plan

  variables {
    database_config = { kms_key_arn = "alias/my-rds-key" }
  }

  expect_failures = [var.database_config]
}

run "rds_kms_multi_region_key" {
  command = plan

  variables {
    database_config = { kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/mrk-1234567890abcdef1234567890abcdef" }
  }

  assert {
    condition     = module.db.db_instance_identifier != null
    error_message = "A multi-Region key ARN (key/mrk-…) is a valid kms_key_arn."
  }
}

run "existing_network_secondary_cidr" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }, { association_id = "vpc-cidr-assoc-02", cidr_block = "100.64.0.0/22", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
  }

  assert {
    condition     = contains([for e in local.env_common : e.value if e.name == "DATAFOLD_FORWARDED_ALLOW_IPS"], "10.20.0.0/20,100.64.0.0/22")
    error_message = "forwarded_allow_ips defaults to every CIDR of the existing VPC, secondary blocks included."
  }
}

run "existing_network_task_az_without_alb" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1a" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
  }

  expect_failures = [aws_security_group.tasks]
}

run "existing_network_single_az_subnets" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = true }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
  }

  expect_failures = [aws_security_group.tasks]
}

run "existing_network_collector_without_dns_hostnames" {
  command = plan

  override_data {
    target = data.aws_vpc.existing[0]
    values = { id = "vpc-0a1b2c3d", cidr_block = "10.20.0.0/20", cidr_block_associations = [{ association_id = "vpc-cidr-assoc-01", cidr_block = "10.20.0.0/20", state = "associated" }], enable_dns_support = true, enable_dns_hostnames = false }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0001"]
    values = { id = "subnet-0aaa0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.private["subnet-0aaa0002"]
    values = { id = "subnet-0aaa0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0001"]
    values = { id = "subnet-0bbb0001", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1b" }
  }
  override_data {
    target = data.aws_subnet.alb["subnet-0bbb0002"]
    values = { id = "subnet-0bbb0002", vpc_id = "vpc-0a1b2c3d", availability_zone = "us-east-1c" }
  }

  variables {
    network_config = {
      create             = false
      vpc_id             = "vpc-0a1b2c3d"
      private_subnet_ids = ["subnet-0aaa0001", "subnet-0aaa0002"]
      alb_subnet_ids     = ["subnet-0bbb0001", "subnet-0bbb0002"]
    }
    otel_config = { collector = {} }
  }

  expect_failures = [aws_service_discovery_private_dns_namespace.this]
}

# ---- the environments pool (environments.tf) ---------------------------------

run "environments_off_by_default" {
  command = plan

  assert {
    condition     = length(awscc_ecs_capacity_provider.environments) == 0 && length(awscc_ecs_task_definition.environments) == 0 && length(aws_ecs_service.environments) == 0 && length(aws_iam_role.environments_task) == 0 && length(aws_ecs_cluster_capacity_providers.environments) == 0
    error_message = "environments = null must create nothing of the pool: no capacity provider, task definition, service or role."
  }

  assert {
    condition     = !contains([for e in local.env_common : e.name], "DATAFOLD_ACTOR_ENVIRONMENT_POOL")
    error_message = "environments = null must leave DATAFOLD_ACTOR_ENVIRONMENT_POOL unset: hosts stay on the floor."
  }

  assert {
    condition     = output.environments == null
    error_message = "The environments output is null without the pool."
  }
}

run "environments_pool" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      environments    = {}
    }
  }

  assert {
    condition     = contains([for e in local.env_server : e.value if e.name == "DATAFOLD_ACTOR_ENVIRONMENT_POOL"], "environments") && alltrue([for class, env in local.env_worker : contains([for e in env : e.value if e.name == "DATAFOLD_ACTOR_ENVIRONMENT_POOL"], "environments")]) && contains([for e in local.env_migrate : e.name], "DATAFOLD_ACTOR_ENVIRONMENT_POOL")
    error_message = "With environments, every role places environment hosts on the environments queue."
  }

  assert {
    condition = (
      awscc_ecs_task_definition.environments[0].family == "butterfly-burst-environments"
      && awscc_ecs_task_definition.environments[0].trusted_execution_configuration.isolation_mode == "ISOLATED_SANDBOX"
      && contains(awscc_ecs_task_definition.environments[0].requires_compatibilities, "MANAGED_INSTANCES")
      && awscc_ecs_task_definition.environments[0].cpu == "2048" && awscc_ecs_task_definition.environments[0].memory == "16384"
    )
    error_message = "The pool's task is an isolated task on Managed Instances, 2 vCPU and 16 GiB by default, family <name>-burst-environments."
  }

  assert {
    condition = (
      local.environments_container.privileged == true && !contains(keys(local.environments_container), "user")
      && join(" ", local.environments_container.command) == "setpriv --no-new-privs /app/bin/docker-entrypoint dbos_worker"
      && local.environments_container.stop_timeout == 780
      && !contains(keys(local.environments_container), "linux_parameters") && !contains(keys(local.environments_container), "health_check")
    )
    error_message = "The container is privileged but runs as the image's own user (no `user`, never root), starts through `setpriv --no-new-privs` and the image's entrypoint, has a 780 s stop, no init process (the entrypoint must be PID 1) and no health check."
  }

  assert {
    condition     = local.environments_container.cpu == 0 && length(local.environments_container.docker_labels) == 0 && local.environments_container.version_consistency == "enabled"
    error_message = "cpu, docker_labels and version_consistency stay written out: without them awscc plans a new revision, a stop of every host, on each apply."
  }

  assert {
    condition     = length(terraform_data.environments_container) == 1
    error_message = "The task definition ignores its container on refresh (Cloud Control returns `command` sorted), so the container's hash must be what replaces it."
  }

  assert {
    condition = {
      for e in local.env_environments : e.name => e.value
      if contains(["DATAFOLD_WORKER_ROLE", "DATAFOLD_WORKER_POOL", "DATAFOLD_DBOS_QUEUES", "DATAFOLD_WORKER_ONE_SHOT", "DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS", "DATAFOLD_ACTOR_HOST_SHUTDOWN_WAIT_SECONDS", "DATAFOLD_ACTOR_HOST_SHUTDOWN_ACTIONS_SECONDS", "DATAFOLD_ACTOR_ENVIRONMENT_POOL"], e.name)
      } == {
      DATAFOLD_WORKER_ROLE                         = "burst"
      DATAFOLD_WORKER_POOL                         = "environments"
      DATAFOLD_DBOS_QUEUES                         = "environments:1"
      DATAFOLD_WORKER_ONE_SHOT                     = "true"
      DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS        = "720"
      DATAFOLD_ACTOR_HOST_SHUTDOWN_WAIT_SECONDS    = "660"
      DATAFOLD_ACTOR_HOST_SHUTDOWN_ACTIONS_SECONDS = "60"
      DATAFOLD_ACTOR_ENVIRONMENT_POOL              = "environments"
    }
    error_message = "The pool's worker is a one-shot burst on environments:1 with the app's shutdown waits (720 / 660 / 60 s under a 780 s stop)."
  }

  assert {
    condition     = tonumber(one([for e in local.env_environments : e.value if e.name == "DATAFOLD_WORKER_LINGER_SECONDS"])) > 86400 * 365
    error_message = "A waiting worker must not idle out: no controller relaunches it, the service would restart it every 15 minutes."
  }

  assert {
    condition     = !contains([for e in local.env_environments : e.name], "DATAFOLD_EXECUTOR_ID")
    error_message = "The pool's worker takes its own executor id."
  }

  assert {
    condition     = awscc_ecs_capacity_provider.environments[0].managed_instances_provider.instance_launch_template.nitro_enclaves_enabled == true && join(",", awscc_ecs_capacity_provider.environments[0].managed_instances_provider.instance_launch_template.instance_requirements.allowed_instance_types) == "r7i.xlarge"
    error_message = "The pool's instances can host isolated tasks (nitro_enclaves_enabled) and default to r7i.xlarge."
  }

  assert {
    condition = (
      aws_ecs_service.environments[0].name == "butterfly-burst-environments"
      && aws_ecs_service.environments[0].desired_count == 1
      && aws_ecs_service.environments[0].enable_execute_command == false
      && aws_ecs_service.environments[0].deployment_minimum_healthy_percent == 0
      && aws_ecs_service.environments[0].deployment_maximum_percent == 100
      && one(aws_ecs_service.environments[0].capacity_provider_strategy[*].capacity_provider) == "butterfly-environments"
    )
    error_message = "The pool's service keeps `hosts` tasks (1), has ECS Exec off (a session enters as root in a privileged container) and stops the old task before it starts the new one."
  }

  assert {
    condition     = aws_iam_role.environments_task[0].name == "butterfly-environments-task" && aws_iam_role.environments_instance[0].name == "ecsInstanceRole-butterfly-environments"
    error_message = "The task has its own role, and the instance role keeps the ecsInstanceRole prefix the managed infrastructure policy may pass."
  }

  assert {
    condition     = length(aws_ecs_service.worker) == 3 && alltrue([for s in aws_ecs_service.worker : s.launch_type == "FARGATE"])
    error_message = "The floor workers stay on Fargate."
  }
}

run "environments_without_services" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = { hosts = 2, stop_timeout = 900 }
    }
  }

  assert {
    condition     = length(aws_ecs_service.environments) == 0 && length(awscc_ecs_task_definition.environments) == 1 && output.environments.service == null
    error_message = "Phase 1 (create_services = false) registers the pool's task definition and capacity, and no service."
  }

  assert {
    condition     = one([for e in local.env_environments : e.value if e.name == "DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS"]) == "840" && one([for e in local.env_environments : e.value if e.name == "DATAFOLD_ACTOR_HOST_SHUTDOWN_WAIT_SECONDS"]) == "780"
    error_message = "The shutdown waits follow stop_timeout: the worker's 60 s under it, the host's 120 s under it."
  }
}

# A class with the default queues (`queues = null`) must still validate.
run "environments_with_a_single_default_class" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = {}
      workers      = { all = {} }
    }
  }

  assert {
    condition     = length(awscc_ecs_task_definition.environments) == 1 && length(aws_ecs_task_definition.worker) == 1
    error_message = "environments must plan beside a single worker class that takes the default queues."
  }
}

run "environments_hosts_must_be_whole" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = { hosts = 0 }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "environments_stop_timeout_too_short" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = { stop_timeout = 240 } # the host would get 120 s: 60 for commands, 60 to save
    }
  }

  expect_failures = [var.butterfly_config]
}

run "environments_queue_not_on_a_fargate_class" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = {}
      workers = {
        scheduler = { queues = "io,orchestration,monitors,compute,highmem,storage,storagehigh,warehouse,thunderbolt,ci,environments" }
      }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "environments_class_name_taken" {
  command = plan

  variables {
    butterfly_config = {
      hostname     = "butterfly.example.com"
      environments = {}
      workers = {
        scheduler    = { queues = "io,orchestration,monitors,compute,highmem,storage,storagehigh,warehouse" }
        environments = { queues = "thunderbolt,ci" }
      }
    }
  }

  expect_failures = [var.butterfly_config]
}
