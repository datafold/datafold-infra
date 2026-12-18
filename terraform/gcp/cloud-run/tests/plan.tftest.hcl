# Plan-only tests against mocked providers: no credentials, no API calls.
#   terraform init -backend=false && terraform test

mock_provider "google" {}
mock_provider "random" {}

variables {
  project_id = "my-project"

  registry_config = {
    repository_url = "us-central1-docker.pkg.dev/my-project/butterfly/butterfly"
    tag            = "1.0.0"
  }

  butterfly_config = {
    hostname = "butterfly.example.com"
  }
}

run "phase1_minimal" {
  command = plan

  assert {
    condition     = length(google_cloud_run_v2_service.server) == 0 && length(google_cloud_run_v2_worker_pool.worker) == 0 && length(google_cloud_run_v2_service.worker) == 0
    error_message = "create_services = false must create no server or worker."
  }

  assert {
    condition     = length(google_compute_region_network_endpoint_group.server) == 0
    error_message = "The serverless NEG appears only with the server."
  }

  assert {
    condition     = google_cloud_run_v2_job.migrate.name == "butterfly-migrate" && google_cloud_run_v2_job.manage.name == "butterfly-manage"
    error_message = "The migrate and manage jobs exist from phase 1."
  }

  assert {
    condition     = length(google_compute_managed_ssl_certificate.this) == 1 && length(data.google_compute_ssl_certificate.imported) == 0
    error_message = "The default certificate source is a Google-managed certificate."
  }

  assert {
    condition     = google_sql_database_instance.this.settings[0].ip_configuration[0].ssl_mode == "ENCRYPTED_ONLY" && google_sql_database_instance.this.settings[0].ip_configuration[0].ipv4_enabled == false
    error_message = "Cloud SQL must be private-IP only with TLS required."
  }

  assert {
    condition     = output.public_url == "https://butterfly.example.com"
    error_message = "public_url must follow the hostname."
  }

  assert {
    condition     = !contains(local.apis, "monitoring.googleapis.com") && !contains(local.apis, "parametermanager.googleapis.com")
    error_message = "Nothing scales on a metric: the module enables neither Cloud Monitoring nor Parameter Manager."
  }
}

run "phase2_sudo_imported_cert_worker_service" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      sudo            = { allowed_emails = ["admin@example.com"] }
      workers         = { all = { mode = "service", instances = 2 } }
    }

    certificate_config = {
      source = "imported"
      name   = "butterfly-2026-10"
    }
  }

  assert {
    condition     = length(google_cloud_run_v2_service.server) == 1 && length(google_compute_region_network_endpoint_group.server) == 1
    error_message = "create_services = true must create the server and its NEG."
  }

  assert {
    condition     = keys(google_cloud_run_v2_service.worker) == ["all"] && length(google_cloud_run_v2_worker_pool.worker) == 0 && google_cloud_run_v2_service.worker["all"].name == "butterfly-worker-all"
    error_message = "workers.all.mode = \"service\" must create one v2 service for the class and no worker pool."
  }

  assert {
    condition     = google_cloud_run_v2_service.worker["all"].template[0].scaling[0].min_instance_count == 2 && google_cloud_run_v2_service.worker["all"].template[0].scaling[0].max_instance_count == 2
    error_message = "A service-mode class runs exactly `instances` instances (min = max)."
  }

  assert {
    condition     = { for e in google_cloud_run_v2_service.worker["all"].template[0].containers[0].env : e.name => e.value if contains(["DATAFOLD_WORKER_ROLE", "DATAFOLD_WORKER_POOL"], e.name) } == { DATAFOLD_WORKER_ROLE = "floor", DATAFOLD_WORKER_POOL = "all" }
    error_message = "A service-mode class runs floor workers of its pool, like a worker pool does."
  }

  assert {
    condition     = length(google_secret_manager_secret.sudo_google_client_id) == 1 && length(google_secret_manager_secret.sudo_google_client_secret) == 1
    error_message = "sudo set must create both sudo secrets."
  }

  assert {
    condition     = length(google_secret_manager_secret_iam_member.run) == 6 && contains(keys(output.secret_ids), "sudo-google-client-id")
    error_message = "The run service account must read the four base secrets plus the two sudo ones."
  }

  assert {
    condition     = length(google_compute_managed_ssl_certificate.this) == 0 && length(data.google_compute_ssl_certificate.imported) == 1
    error_message = "certificate_config.source = \"imported\" must look up the named certificate and create none."
  }
}

run "defaults_fixed_server_three_floor_classes" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
    }
  }

  assert {
    condition     = google_cloud_run_v2_service.server[0].template[0].scaling[0].min_instance_count == 1 && google_cloud_run_v2_service.server[0].template[0].scaling[0].max_instance_count == 1
    error_message = "The server defaults to exactly one instance (min = max = server.instances)."
  }

  assert {
    condition     = length(google_secret_manager_secret.sudo_google_client_id) == 0 && length(google_secret_manager_secret.sudo_google_client_secret) == 0
    error_message = "sudo = null must create no sudo secrets."
  }

  assert {
    condition     = length(google_secret_manager_secret_iam_member.run) == 4 && !contains(keys(output.secret_ids), "sudo-google-client-id")
    error_message = "sudo = null must grant access to the four base secrets only."
  }

  assert {
    condition     = join(",", sort(keys(google_cloud_run_v2_worker_pool.worker))) == "diffs,scheduler,thunderbolt" && length(google_cloud_run_v2_service.worker) == 0
    error_message = "workers defaults to three classes, scheduler, diffs and thunderbolt: one worker pool each, no v2 service."
  }

  assert {
    condition = (
      output.worker_classes["scheduler"].queues == "io,orchestration,monitors,compute,highmem"
      && output.worker_classes["diffs"].queues == "storage,storagehigh,warehouse"
      && output.worker_classes["thunderbolt"].queues == "thunderbolt,ci"
    )
    error_message = "The default classes split the queues by what their work consumes: every diff queue in `diffs` and in no other class."
  }

  assert {
    condition = (
      output.worker_classes["scheduler"].memory == "8Gi"
      && output.worker_classes["diffs"].memory == "32Gi"
      && output.worker_classes["thunderbolt"].memory == "16Gi"
      && local.env_worker["diffs"]["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(32 * 1073741824)
    )
    error_message = "The default classes keep their own sizes (scheduler 8 GiB, diffs 32 GiB, thunderbolt 16 GiB), and a diff sizes itself from its class's memory."
  }

  assert {
    condition     = google_cloud_run_v2_worker_pool.worker["diffs"].name == "butterfly-worker-diffs" && alltrue([for w in google_cloud_run_v2_worker_pool.worker : w.scaling[0].manual_instance_count == 1 && w.scaling[0].scaling_mode == "MANUAL"])
    error_message = "Every default class is pool `<name>-worker-<class>` at a Terraform-owned manual count of 1."
  }

  assert {
    condition     = alltrue([for w in google_cloud_run_v2_worker_pool.worker : length(w.template[0].containers) == 1 && join(" ", w.template[0].containers[0].args) == "dbos_worker"])
    error_message = "A worker pool runs the worker container alone (no sidecar), with args [\"dbos_worker\"]."
  }

  assert {
    condition = alltrue([for w in google_cloud_run_v2_worker_pool.worker :
      w.template[0].containers[0].liveness_probe[0].http_get[0].path == "/livez"
      && w.template[0].containers[0].liveness_probe[0].http_get[0].port == 8091
      && w.template[0].containers[0].startup_probe[0].http_get[0].port == 8091
    ])
    error_message = "A floor worker keeps its startup and liveness probes on GET /livez, port 8091."
  }

  assert {
    condition = alltrue([for class, env in local.env_worker :
      env["DATAFOLD_WORKER_ROLE"] == "floor"
      && env["DATAFOLD_WORKER_POOL"] == class
      && env["DATAFOLD_WORKER_LIVENESS_PORT"] == "8091"
      && env["DATAFOLD_DBOS_QUEUES"] == output.worker_classes[class].queues
      && !contains(keys(env), "DATAFOLD_EXECUTOR_ID")
      && !contains(keys(env), "DATAFOLD_WORKER_CLASS")
    ])
    error_message = "Every worker is a floor worker of its class's pool with the class's queues, no DATAFOLD_EXECUTOR_ID and no DATAFOLD_WORKER_CLASS."
  }

  assert {
    condition     = output.worker_classes["scheduler"].name == "butterfly-worker-scheduler" && output.worker_classes["scheduler"].mode == "pool" && output.worker_classes["scheduler"].instances == 1
    error_message = "worker_classes is keyed by class and reports name, mode, queues, instances and size."
  }

  assert {
    condition     = keys(output.worker_commands["scheduler"]) == ["describe", "logs", "roll"]
    error_message = "Each class has logs, describe and roll commands, nothing about an autoscaler."
  }
}

run "server_instances_fixed" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      server          = { instances = 3 }
    }
  }

  assert {
    condition     = google_cloud_run_v2_service.server[0].template[0].scaling[0].min_instance_count == 3 && google_cloud_run_v2_service.server[0].template[0].scaling[0].max_instance_count == 3
    error_message = "server.instances = 3 must pin the service at min = max = 3."
  }
}

run "scheduler_and_diffs_classes" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers = {
        scheduler = { queues = "io,orchestration,monitors", instances = 1 }
        diffs     = { queues = "storage:2,warehouse:4", instances = 2, cpu = "6", memory = "24Gi" }
      }
    }
  }

  assert {
    condition     = keys(google_cloud_run_v2_worker_pool.worker) == ["diffs", "scheduler"]
    error_message = "Every class gets its own worker pool."
  }

  assert {
    condition     = google_cloud_run_v2_worker_pool.worker["diffs"].name == "butterfly-worker-diffs" && google_cloud_run_v2_worker_pool.worker["diffs"].scaling[0].manual_instance_count == 2 && google_cloud_run_v2_worker_pool.worker["scheduler"].scaling[0].manual_instance_count == 1
    error_message = "Each pool runs exactly its class's `instances`."
  }

  assert {
    condition = (
      local.env_worker["diffs"]["DATAFOLD_WORKER_ROLE"] == "floor"
      && local.env_worker["diffs"]["DATAFOLD_WORKER_POOL"] == "diffs"
      && local.env_worker["diffs"]["DATAFOLD_DBOS_QUEUES"] == "storage:2,warehouse:4"
      && local.env_worker["diffs"]["DATAFOLD_MEMORY_LIMIT_BYTES"] == tostring(24 * 1073741824)
      && local.env_worker["scheduler"]["DATAFOLD_WORKER_POOL"] == "scheduler"
      && local.env_worker["scheduler"]["DATAFOLD_DBOS_QUEUES"] == "io,orchestration,monitors"
    )
    error_message = "Each class gets role floor, its pool name, its queue list and its memory ceiling."
  }

  assert {
    condition     = alltrue([for env in values(local.env_worker) : !contains(keys(env), "DATAFOLD_EXECUTOR_ID") && !contains(keys(env), "DATAFOLD_WORKER_CLASS")])
    error_message = "No worker may pin DATAFOLD_EXECUTOR_ID or set DATAFOLD_WORKER_CLASS."
  }

  assert {
    condition     = alltrue([for p in values(google_cloud_run_v2_worker_pool.worker) : length(p.template[0].containers) == 1])
    error_message = "No pool runs a sidecar."
  }

  assert {
    condition     = output.worker_classes["diffs"].instances == 2 && output.worker_classes["diffs"].queues == "storage:2,warehouse:4" && keys(output.worker_commands) == ["diffs", "scheduler"]
    error_message = "Outputs and operator commands are per class."
  }
}

# ---- validations ---------------------------------------------------------------

run "rejects_bad_class_name" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { Default = {} }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_instances_zero" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { instances = 0 } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_fractional_instances" {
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
      workers  = { all = {}, diffs = { queues = "storage,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_bad_queue_syntax" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { queues = "io,orchestration,storage:0" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "worker_classes_overlap" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { scheduler = { queues = "io,orchestration,storage" }, diffs = { queues = "storage:3,storagehigh" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "single_class_with_explicit_queues" {
  command = plan

  variables {
    butterfly_config = {
      hostname        = "butterfly.example.com"
      create_services = true
      workers         = { all = { queues = "io,orchestration,monitors,storage:2" } }
    }
  }

  assert {
    condition     = local.env_worker["all"]["DATAFOLD_DBOS_QUEUES"] == "io,orchestration,monitors,storage:2"
    error_message = "A single class may name its queues when they include io and orchestration."
  }
}

run "rejects_single_class_without_io" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { queues = "orchestration,storage,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_single_class_without_orchestration" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { queues = "io,storage,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_no_scheduler_class" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { general = { queues = "compute,orchestration" }, diffs = { queues = "storage,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_scheduler_class_without_orchestration" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { scheduler = { queues = "io,monitors" }, diffs = { queues = "storage,warehouse,orchestration" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_scheduler_class_without_floor" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { scheduler = { queues = "io,orchestration", instances = 0 }, diffs = { queues = "storage,warehouse" } }
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_server_instances_zero" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { instances = 0 } }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_fractional_server_instances" {
  command = plan

  variables {
    butterfly_config = { hostname = "butterfly.example.com", server = { instances = 1.5 } }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_max_connections_below_floor" {
  command = plan

  variables {
    database_config = { max_connections = 300 }
  }

  expect_failures = [var.database_config]
}

run "rejects_bad_hostname" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "Not A Hostname"
    }
  }

  expect_failures = [var.butterfly_config]
}

run "rejects_invalid_cpu_memory" {
  command = plan

  variables {
    butterfly_config = {
      hostname = "butterfly.example.com"
      workers  = { all = { cpu = "2", memory = "16Gi" } } # > 8 GiB needs ≥ 4 vCPU on Cloud Run
    }
  }

  expect_failures = [var.butterfly_config]
}

run "otel_defaults" {
  command = plan

  assert {
    condition     = local.env_common["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=prod"
    error_message = "OTEL_RESOURCE_ATTRIBUTES must carry the deployment's environment and name by default (the app no longer emits them)."
  }

  assert {
    condition     = !contains(keys(local.env_common), "OTEL_EXPORTER_OTLP_ENDPOINT") && length(google_secret_manager_secret.otel_headers) == 0 && !contains(keys(local.secret_env), "OTEL_EXPORTER_OTLP_HEADERS")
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
    condition     = local.env_common["OTEL_EXPORTER_OTLP_ENDPOINT"] == "https://collector.example.com:4318" && local.env_common["OTEL_LOGS_EXPORTER"] == "otlp"
    error_message = "endpoint and env must reach the containers as OTEL_* variables."
  }

  assert {
    condition     = local.env_common["OTEL_RESOURCE_ATTRIBUTES"] == "datafold.deployment=butterfly,deployment.environment.name=staging,service.namespace=data"
    error_message = "resource_attributes must extend and override the defaults."
  }

  assert {
    condition     = length(google_secret_manager_secret.otel_headers) == 1 && contains(keys(local.secret_env), "OTEL_EXPORTER_OTLP_HEADERS") && contains(keys(google_secret_manager_secret_iam_member.run), "otel-headers")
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
