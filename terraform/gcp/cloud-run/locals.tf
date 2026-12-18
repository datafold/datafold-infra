locals {
  name    = var.name
  project = var.project_id
  region  = var.region

  # A digest pins with `@`, a tag with `:`.
  image = startswith(var.registry_config.tag, "sha256:") ? "${var.registry_config.repository_url}@${var.registry_config.tag}" : "${var.registry_config.repository_url}:${var.registry_config.tag}"

  sudo_enabled = var.butterfly_config.sudo != null

  # OpenTelemetry (variables.tf → otel_config). The app leaves deployment-level
  # resource attributes to a collector; this module runs none, so it sets them.
  otel_resource_attributes = merge(
    {
      "deployment.environment.name" = var.butterfly_config.environment
      "datafold.deployment"         = var.name
    },
    var.otel_config.resource_attributes,
  )
  otel_env = merge(
    { OTEL_RESOURCE_ATTRIBUTES = join(",", [for k, v in local.otel_resource_attributes : "${k}=${v}"]) },
    var.otel_config.endpoint == null ? {} : { OTEL_EXPORTER_OTLP_ENDPOINT = var.otel_config.endpoint },
    var.otel_config.env,
  )

  # Cloud Run memory is "<n>Gi"/"<n>Mi"; the app wants the ceiling in bytes.
  memory_limit_bytes = {
    for role, m in {
      server  = var.butterfly_config.server.memory
      migrate = var.butterfly_config.migrate.memory
      manage  = var.butterfly_config.manage.memory
    } : role => tonumber(regex("^([0-9]+)", m)[0]) * (endswith(m, "Gi") ? 1073741824 : 1048576)
  }

  # Worker classes: one worker pool (or v2 service) each, `<name>-worker-<class>`
  # (run.tf), at a fixed `instances` that Terraform owns. No executor id is
  # set: every worker process takes a unique one, and the executor lease
  # hands a stopped worker's work to the survivors (~1–2 min).
  worker_classes = {
    for class, w in var.butterfly_config.workers : class => merge(w, {
      name               = "${var.name}-worker-${class}"
      memory_limit_bytes = tonumber(regex("^([0-9]+)", w.memory)[0]) * (endswith(w.memory, "Gi") ? 1073741824 : 1048576)
    })
  }

  # Secret Manager secret ids (short names, same project) → Cloud Run
  # `env.value_source.secret_key_ref`. Cloud Run resolves them at instance
  # start, so a changed secret needs a new revision (README → "Secrets").
  secret_ids = merge(
    {
      db-url            = google_secret_manager_secret.db_url.secret_id
      db-password       = google_secret_manager_secret.db_password.secret_id
      db-encryption-key = google_secret_manager_secret.db_encryption_key.secret_id
      install-password  = google_secret_manager_secret.install_password.secret_id
    },
    local.sudo_enabled ? {
      sudo-google-client-id     = google_secret_manager_secret.sudo_google_client_id[0].secret_id
      sudo-google-client-secret = google_secret_manager_secret.sudo_google_client_secret[0].secret_id
    } : {},
    var.otel_config.headers_secret ? {
      otel-headers = google_secret_manager_secret.otel_headers[0].secret_id
    } : {},
  )

  # Secret-backed env, every role.
  secret_env = merge(
    {
      DATAFOLD_DATABASE_URL      = local.secret_ids["db-url"]
      DATAFOLD_DB_ENCRYPTION_KEY = local.secret_ids["db-encryption-key"]
      DATAFOLD_INSTALL_PASSWORD  = local.secret_ids["install-password"]
    },
    local.sudo_enabled ? {
      DATAFOLD_SUDO_GOOGLE_CLIENT_ID     = local.secret_ids["sudo-google-client-id"]
      DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET = local.secret_ids["sudo-google-client-secret"]
    } : {},
    var.otel_config.headers_secret ? {
      OTEL_EXPORTER_OTLP_HEADERS = local.secret_ids["otel-headers"]
    } : {},
  )

  # Plain env shared by every role. `PORT` is never set here: Cloud Run
  # reserves it on services and injects the container port (5000 for the
  # server, which honours it); jobs and worker pools don't need it.
  env_common = merge(
    {
      DATAFOLD_HOST                = "https://${var.butterfly_config.hostname}"
      DATAFOLD_ENFORCE_HTTPS       = "true" # not a variable: there is no plain-HTTP path
      DATAFOLD_FORWARDED_ALLOW_IPS = var.butterfly_config.forwarded_allow_ips
      DATAFOLD_ENV                 = var.butterfly_config.environment
      DATAFOLD_LOG_LEVEL           = var.butterfly_config.log_level
    },
    local.sudo_enabled ? {
      DATAFOLD_SUDO_ALLOWED_EMAILS = join(",", var.butterfly_config.sudo.allowed_emails)
    } : {},
    local.otel_env,
    var.butterfly_config.extra_env_vars,
  )

  env_server = merge(local.env_common, {
    DATAFOLD_MEMORY_LIMIT_BYTES = tostring(local.memory_limit_bytes.server)
    DATAFOLD_WEB_WORKERS        = tostring(var.butterfly_config.server.web_workers)
  })

  # Per class. Every worker here is a floor worker (DATAFOLD_WORKER_ROLE,
  # set explicitly although it is the app's default): it fires the crons and
  # never exits on its own. DATAFOLD_WORKER_POOL names its class; the queue
  # list (DATAFOLD_DBOS_QUEUES, with optional `:slots` per queue) is the
  # class's, unset = every non-explicit queue. Never DATAFOLD_EXECUTOR_ID: a
  # pinned id would run twice as soon as a class has two instances.
  env_worker = {
    for class, w in local.worker_classes : class => merge(
      local.env_common,
      {
        DATAFOLD_MEMORY_LIMIT_BYTES   = tostring(w.memory_limit_bytes)
        DATAFOLD_WORKER_ROLE          = "floor"
        DATAFOLD_WORKER_POOL          = class
        DATAFOLD_WORKER_LIVENESS_PORT = tostring(w.liveness_port)
      },
      w.queues == null ? {} : {
        DATAFOLD_DBOS_QUEUES = w.queues
      },
      w.scratch_env,
    )
  }

  env_migrate = merge(local.env_common, {
    DATAFOLD_MEMORY_LIMIT_BYTES = tostring(local.memory_limit_bytes.migrate)
  })

  env_manage = merge(local.env_common, {
    DATAFOLD_MEMORY_LIMIT_BYTES = tostring(local.memory_limit_bytes.manage)
  })

  # Server exposure (variables.tf → butterfly_config.server.access_mode).
  server_ingress              = var.butterfly_config.server.access_mode == "lb" ? "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER" : "INGRESS_TRAFFIC_ALL"
  server_invoker_iam_disabled = var.butterfly_config.server.access_mode == "lb"

  # Classes by platform shape (run.tf).
  worker_pools    = { for c, w in local.worker_classes : c => w if w.mode == "pool" }
  worker_services = { for c, w in local.worker_classes : c => w if w.mode == "service" }
}
