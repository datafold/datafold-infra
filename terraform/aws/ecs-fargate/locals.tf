data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name       = var.name
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region
  tags       = var.tags

  azs = coalescelist(
    var.network_config.azs == null ? [] : var.network_config.azs,
    slice(data.aws_availability_zones.available.names, 0, length(var.network_config.public_subnets)),
  )

  # single_az: tasks only in the first private subnet, the same AZ as the
  # RDS instance and, in the module's own VPC, the NAT gateway (first public
  # subnet).
  task_subnets = var.network_config.single_az ? [local.private_subnet_ids[0]] : local.private_subnet_ids

  image = "${var.registry_config.repository_url}:${var.registry_config.tag}"

  # Trusted proxy range for X-Forwarded-*: the ALB's ENIs live in this VPC.
  forwarded_allow_ips = coalesce(var.butterfly_config.forwarded_allow_ips, local.vpc_cidr)

  sudo_enabled = var.butterfly_config.sudo != null

  # The environments pool (environments.tf).
  environments_enabled = var.butterfly_config.environments != null

  # Worker classes → one task definition + one service each (ecs.tf), with
  # a fixed task count (`instances`) that Terraform owns. No executor id is
  # set: each process takes a unique one, and the executor lease hands a
  # stopped task's work to the workers still running (~1–2 min).
  worker_classes = {
    for class, w in var.butterfly_config.workers : class => merge(w, {
      service = "${local.name}-worker-${class}"
    })
  }

  # The module's own collector (telemetry.tf), when otel_config.collector is
  # set: every role sends its metrics, and only its metrics, to the
  # collector's private name over OTLP/HTTP (the per-signal endpoint is the
  # full URL; the SDK appends nothing). Logs stay on stdout → awslogs.
  collector_enabled     = var.otel_config.collector != null
  collector_name        = "${local.name}-otel"
  collector_namespace   = "${local.name}.internal"
  collector_port        = 4318
  collector_health_port = 13133
  collector_metrics_url = "http://otel.${local.collector_namespace}:${local.collector_port}/v1/metrics"
  metrics_readers       = local.collector_enabled ? var.otel_config.collector.metrics_readers : {}

  # OpenTelemetry (variables.tf → otel_config). The app leaves deployment-level
  # resource attributes to a collector; the module sets them through
  # OTEL_RESOURCE_ATTRIBUTES so they are there whichever way the data goes.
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
    local.collector_enabled ? { OTEL_EXPORTER_OTLP_METRICS_ENDPOINT = local.collector_metrics_url } : {},
    var.otel_config.env,
  )

  # Fargate memory is MiB; the app wants the ceiling in bytes.
  memory_limit_bytes = {
    server  = var.butterfly_config.server.memory * 1048576
    migrate = var.butterfly_config.migrate.memory * 1048576
  }

  # ECS `secrets[].valueFrom` → Secrets Manager ARN (whole secret string).
  secret_arns = merge(
    {
      db-url            = aws_secretsmanager_secret.db_url.arn
      db-password       = aws_secretsmanager_secret.db_password.arn
      db-encryption-key = aws_secretsmanager_secret.db_encryption_key.arn
      install-password  = aws_secretsmanager_secret.install_password.arn
    },
    local.sudo_enabled ? {
      sudo-google-client-id     = aws_secretsmanager_secret.sudo_google_client_id[0].arn
      sudo-google-client-secret = aws_secretsmanager_secret.sudo_google_client_secret[0].arn
    } : {},
    var.otel_config.headers_secret ? {
      otel-headers = aws_secretsmanager_secret.otel_headers[0].arn
    } : {},
  )

  # Secret-backed env, every role. Resolved by the ECS agent at task start
  # from the execution role → a changed secret needs a new deployment
  # (`aws ecs update-service --force-new-deployment`).
  container_secrets = concat(
    [
      { name = "DATAFOLD_DATABASE_URL", valueFrom = local.secret_arns["db-url"] },
      { name = "DATAFOLD_DB_ENCRYPTION_KEY", valueFrom = local.secret_arns["db-encryption-key"] },
      { name = "DATAFOLD_INSTALL_PASSWORD", valueFrom = local.secret_arns["install-password"] },
    ],
    local.sudo_enabled ? [
      { name = "DATAFOLD_SUDO_GOOGLE_CLIENT_ID", valueFrom = local.secret_arns["sudo-google-client-id"] },
      { name = "DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET", valueFrom = local.secret_arns["sudo-google-client-secret"] },
    ] : [],
    var.otel_config.headers_secret ? [
      { name = "OTEL_EXPORTER_OTLP_HEADERS", valueFrom = local.secret_arns["otel-headers"] },
    ] : [],
  )

  # Plain env shared by every role.
  env_common = concat(
    [
      { name = "DATAFOLD_HOST", value = "https://${var.butterfly_config.hostname}" },
      { name = "DATAFOLD_ENFORCE_HTTPS", value = "true" }, # not a variable: there is no plain-HTTP path
      { name = "DATAFOLD_FORWARDED_ALLOW_IPS", value = local.forwarded_allow_ips },
      { name = "DATAFOLD_ENV", value = var.butterfly_config.environment },
      { name = "DATAFOLD_LOG_LEVEL", value = var.butterfly_config.log_level },
    ],
    local.sudo_enabled ? [
      { name = "DATAFOLD_SUDO_ALLOWED_EMAILS", value = join(",", var.butterfly_config.sudo.allowed_emails) }
    ] : [],
    # Every role places an environment's host on the `environments` queue,
    # which only the pool's isolated tasks serve.
    local.environments_enabled ? [
      { name = "DATAFOLD_ACTOR_ENVIRONMENT_POOL", value = "environments" }
    ] : [],
    [for k, v in local.otel_env : { name = k, value = v } if !contains(keys(var.butterfly_config.extra_env_vars), k)],
    [for k, v in var.butterfly_config.extra_env_vars : { name = k, value = v }],
  )

  env_server = concat(local.env_common, [
    { name = "PORT", value = "5000" },
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(local.memory_limit_bytes.server) },
    { name = "DATAFOLD_WEB_WORKERS", value = tostring(var.butterfly_config.server.web_workers) },
  ])

  # Per class: every worker here is a floor worker (DATAFOLD_WORKER_ROLE,
  # long-lived, fires the crons) of the pool named by the class
  # (DATAFOLD_WORKER_POOL); the queue list (DATAFOLD_DBOS_QUEUES, with
  # optional `:slots` per queue) is the class's, unset = every non-explicit
  # queue. Never DATAFOLD_EXECUTOR_ID: a pinned id would be shared by every
  # task of the class.
  env_worker = {
    for class, w in local.worker_classes : class => concat(
      local.env_common,
      [
        { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(w.memory * 1048576) },
        { name = "DATAFOLD_WORKER_ROLE", value = "floor" },
        { name = "DATAFOLD_WORKER_POOL", value = class },
        { name = "DATAFOLD_WORKER_LIVENESS_PORT", value = tostring(w.liveness_port) },
      ],
      w.queues == null ? [] : [
        { name = "DATAFOLD_DBOS_QUEUES", value = w.queues }
      ],
    )
  }

  env_migrate = concat(local.env_common, [
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(local.memory_limit_bytes.migrate) },
  ])

  # awslogs → one group, stream prefix = role, `worker-<class>` per worker
  # class. The stream name becomes <prefix>/<container>/<task-id>, which the
  # log commands rely on: `worker` as a prefix filter matches every worker
  # class, `worker-diffs/` exactly one.
  log_configuration = {
    for prefix in concat(["server", "migrate"], [for class in keys(local.worker_classes) : "worker-${class}"]) : prefix => {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ecs.name
        awslogs-region        = local.region
        awslogs-stream-prefix = prefix
      }
    }
  }
}
