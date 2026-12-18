locals {
  name = var.name
  tags = var.tags

  image = "${var.registry_config.login_server}/${var.registry_config.repository}:${var.registry_config.tag}"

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
    local.otel_endpoint == null ? {} : { OTEL_EXPORTER_OTLP_ENDPOINT = local.otel_endpoint },
    var.otel_config.env,
  )

  # The module's own collector (telemetry.tf), when otel_config.collector is
  # set: every role exports to its internal FQDN over https (http/protobuf;
  # the SDK appends /v1/<signal>), which the environment's ingress forwards
  # to the collector's OTLP receiver on 4318.
  collector_enabled = var.otel_config.collector != null
  collector_name    = "${local.name}-otel"
  collector_url     = "https://${local.collector_name}.internal.${azurerm_container_app_environment.this.default_domain}"
  otel_endpoint     = local.collector_enabled ? local.collector_url : var.otel_config.endpoint

  # ACA memory strings are "<n>Gi"; the app wants the ceiling in bytes.
  memory_limit_bytes = {
    for role, cfg in {
      server     = var.butterfly_config.server
      migrate    = var.butterfly_config.migrate
      controller = local.controller_size
    } : role => floor(tonumber(trimsuffix(cfg.memory, "Gi")) * 1073741824)
  }

  # Worker classes (aca.tf). A class runs `instances` floor workers in one
  # container app (none at 0) and, with `burst`, a burst pool: one
  # event-driven job that the pool controller sizes. No executor id is
  # pinned anywhere: each process takes a unique one, and the executor
  # lease hands a stopped worker's work to the others.
  worker_classes = {
    for class, w in var.butterfly_config.workers : class => merge(w, {
      app_name           = "${local.name}-worker-${class}"
      job_name           = w.burst == null ? null : "${local.name}-burst-${class}"
      memory_limit_bytes = floor(tonumber(trimsuffix(w.memory, "Gi")) * 1073741824)
    })
  }
  floor_classes = { for class, w in local.worker_classes : class => w if w.instances > 0 }
  burst_classes = { for class, w in local.worker_classes : class => w if w.burst != null }

  # The pool controller (aca.tf), only with a burst pool or the environments
  # pool. DATAFOLD_BURST_POOLS is `class=queues;…`, one entry per bursting
  # class in key order (a `for` over a map walks its keys sorted), then the
  # environments pool.
  controller_enabled = length(local.burst_classes) > 0 || local.environments_enabled
  controller_name    = "${local.name}-controller"
  controller_port    = 8092
  controller_size    = { cpu = 0.5, memory = "1Gi" } # Consumption's 1:2; it polls the database every 15 s
  burst_pools = join(";", concat(
    [for class, w in local.burst_classes : "${class}=${w.queues}"],
    # The environments pool, capped (`name@cap`): the controller never asks
    # for more hosts than `max_hosts`.
    local.environments_enabled ? ["${local.environments_pool}@${var.butterfly_config.environments.max_hosts}=${local.environments_queues}"] : [],
  ))

  # The environments pool (sandbox.tf): agent environments, each host's worker
  # in a Container Apps Sandbox. The pool, its queue and the job's name are the
  # app's: `DATAFOLD_ACTOR_ENVIRONMENT_POOL=environments` places an
  # environment's host on the `environments` queue, one slot a worker.
  environments_enabled  = var.butterfly_config.environments != null
  environments_pool     = "environments"
  environments_queues   = "environments:1"
  environments_job_name = "${local.name}-burst-${local.environments_pool}"
  environments_pool_url = "https://${local.controller_name}.internal.${azurerm_container_app_environment.this.default_domain}/pools/${local.environments_pool}"
  # A sandbox's size is its vCPUs: the platform gives at most 2 GiB of memory
  # and 20 GiB of disk per vCPU, and the pool takes all of both.
  sandbox_cpu       = local.environments_enabled ? var.butterfly_config.environments.cpu : null
  sandbox_memory_gb = local.environments_enabled ? var.butterfly_config.environments.cpu * 2 : null
  sandbox_disk_gb   = local.environments_enabled ? var.butterfly_config.environments.cpu * 20 : null
  sandbox_group     = "${local.name}-sandboxes"

  # What each burst job's scale rule polls: the controller's internal FQDN,
  # the form Microsoft documents for reaching an internal ingress from
  # inside the environment, built from the environment's default domain.
  # TLS ends at the environment's ingress, which forwards to port 8092.
  # Unverified live: that the platform's scaler resolves and reaches it.
  burst_pool_url = {
    for class, w in local.burst_classes : class => "https://${local.controller_name}.internal.${azurerm_container_app_environment.this.default_domain}/pools/${class}"
  }

  # A burst job's replica timeout: the longest the platform accepts. Microsoft
  # documents no maximum, the API types it int32 and the provider checks
  # only ≥ 1, so this is int32's maximum (about 68 years). A burst ends on its
  # own once drained or idle; a diff can run for many hours, and a timeout
  # would kill it mid-run.
  burst_replica_timeout_seconds = 2147483647

  # Container Apps secret names (lowercase, dashes) → Key Vault secrets.
  secrets = merge(
    {
      db-url            = local.db_url_secret_id
      db-encryption-key = azurerm_key_vault_secret.db_encryption_key.versionless_id
      install-password  = azurerm_key_vault_secret.install_password.versionless_id
    },
    local.sudo_enabled ? {
      sudo-google-client-id     = azurerm_key_vault_secret.sudo_google_client_id[0].versionless_id
      sudo-google-client-secret = azurerm_key_vault_secret.sudo_google_client_secret[0].versionless_id
    } : {},
    var.otel_config.headers_secret ? {
      otel-headers = azurerm_key_vault_secret.otel_headers[0].versionless_id
    } : {},
  )

  # Environment shared by every role. Secret-backed entries carry
  # `secret_name`; plain entries carry `value`.
  env_common = concat(
    [
      { name = "DATAFOLD_DATABASE_URL", secret_name = "db-url" },
      { name = "DATAFOLD_DB_ENCRYPTION_KEY", secret_name = "db-encryption-key" },
      { name = "DATAFOLD_INSTALL_PASSWORD", secret_name = "install-password" },
      { name = "DATAFOLD_HOST", value = "https://${var.butterfly_config.hostname}" },
      { name = "DATAFOLD_ENFORCE_HTTPS", value = "true" }, # not a variable: there is no plain-HTTP path
      { name = "DATAFOLD_FORWARDED_ALLOW_IPS", value = var.butterfly_config.forwarded_allow_ips },
      { name = "DATAFOLD_ENV", value = var.butterfly_config.environment },
      { name = "DATAFOLD_LOG_LEVEL", value = var.butterfly_config.log_level },
    ],
    local.sudo_enabled ? [
      { name = "DATAFOLD_SUDO_GOOGLE_CLIENT_ID", secret_name = "sudo-google-client-id" },
      { name = "DATAFOLD_SUDO_GOOGLE_CLIENT_SECRET", secret_name = "sudo-google-client-secret" },
      { name = "DATAFOLD_SUDO_ALLOWED_EMAILS", value = join(",", var.butterfly_config.sudo.allowed_emails) },
    ] : [],
    var.otel_config.headers_secret ? [
      { name = "OTEL_EXPORTER_OTLP_HEADERS", secret_name = "otel-headers" },
    ] : [],
    [for k, v in local.otel_env : { name = k, value = v } if !contains(keys(var.butterfly_config.extra_env_vars), k)],
    # Every role places actors, so every role is told where environments run.
    local.environments_enabled && !contains(keys(var.butterfly_config.extra_env_vars), "DATAFOLD_ACTOR_ENVIRONMENT_POOL") ? [
      { name = "DATAFOLD_ACTOR_ENVIRONMENT_POOL", value = local.environments_pool },
    ] : [],
    [for k, v in var.butterfly_config.extra_env_vars : { name = k, value = v }],
  )

  env_server = concat(local.env_common, [
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(local.memory_limit_bytes.server) },
    { name = "DATAFOLD_WEB_WORKERS", value = tostring(var.butterfly_config.server.web_workers) },
  ])

  # Every worker of a class, floor or burst: its memory ceiling, its pool
  # (the class) and its queue list (DATAFOLD_DBOS_QUEUES, with optional
  # `:slots` per queue; unset = every non-explicit queue). Never
  # DATAFOLD_EXECUTOR_ID: workers of one class must not share an id.
  env_worker = {
    for class, w in local.worker_classes : class => concat(
      local.env_common,
      [
        { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(w.memory_limit_bytes) },
        { name = "DATAFOLD_WORKER_POOL", value = class },
        { name = "DATAFOLD_WORKER_LIVENESS_PORT", value = tostring(w.liveness_port) },
      ],
      w.queues == null ? [] : [
        { name = "DATAFOLD_DBOS_QUEUES", value = w.queues }
      ],
    )
  }

  # Floor workers fire the scheduled crons and never exit on their own.
  env_floor = {
    for class, w in local.floor_classes : class => concat(local.env_worker[class], [
      { name = "DATAFOLD_WORKER_ROLE", value = "floor" },
    ])
  }

  # Burst workers take no scheduled work and exit 0 once drained, or once
  # idle for the linger time.
  env_burst = {
    for class, w in local.burst_classes : class => concat(local.env_worker[class], [
      { name = "DATAFOLD_WORKER_ROLE", value = "burst" },
      { name = "DATAFOLD_WORKER_LINGER_SECONDS", value = tostring(w.burst.linger_seconds) },
    ])
  }

  # The environments pool's worker, which runs in a sandbox: a one-shot burst
  # (it takes one host's workflow and exits when the host ends) with the waits
  # of the app's own environments burst. A stop gives the host 660 s: 60 s for
  # its running commands, the rest for each environment's save.
  #
  # Its plain variables only. No secret is among them: the worker reads its
  # secrets itself, from Key Vault (`sandbox_secrets`, below).
  #
  # Not the module's collector's address: it is internal to the environment,
  # and from the sandboxes subnet it answers 404, so the worker would log a
  # failed export for every batch (measured). A caller's own
  # `otel_config.endpoint` is passed on like every other variable.
  env_environments_worker = local.environments_enabled ? concat([
    for e in local.env_common : e
    if lookup(e, "secret_name", null) == null && !(local.collector_enabled && e.name == "OTEL_EXPORTER_OTLP_ENDPOINT")
    ], [
    { name = "DATAFOLD_WORKER_POOL", value = local.environments_pool },
    { name = "DATAFOLD_DBOS_QUEUES", value = local.environments_queues },
    { name = "DATAFOLD_WORKER_ROLE", value = "burst" },
    { name = "DATAFOLD_WORKER_ONE_SHOT", value = "true" },
    { name = "DATAFOLD_WORKER_LINGER_SECONDS", value = tostring(var.butterfly_config.environments.linger_seconds) },
    { name = "DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS", value = "720" },
    { name = "DATAFOLD_ACTOR_HOST_SHUTDOWN_WAIT_SECONDS", value = "660" },
    { name = "DATAFOLD_ACTOR_HOST_SHUTDOWN_ACTIONS_SECONDS", value = "60" },
  ]) : []

  # The secrets the worker in a sandbox needs, variable → Key Vault secret
  # name: the database and the key of its encrypted columns, and the OTLP
  # headers where the caller's own endpoint needs them. Not the install
  # password nor the admin panel's OAuth client: only the server uses those.
  # The sandbox's identity may read exactly these (sandbox.tf), and the worker
  # fetches them itself: no secret's value is ever sent to the sandbox API.
  sandbox_secrets = merge(
    {
      DATAFOLD_DATABASE_URL      = "db-url"
      DATAFOLD_DB_ENCRYPTION_KEY = azurerm_key_vault_secret.db_encryption_key.name
    },
    var.otel_config.headers_secret ? { OTEL_EXPORTER_OTLP_HEADERS = azurerm_key_vault_secret.otel_headers[0].name } : {},
  )

  # The job's container is the launcher (`sandbox_burst`). It
  # holds no secret: the worker's plain variables, which it copies into the
  # sandbox it creates (DATAFOLD_SANDBOX_WORKER_ENV names them, and it fails
  # at start if one is unset), and names, ids and sizes. It sets the worker's
  # DATAFOLD_MEMORY_LIMIT_BYTES itself, from the sandbox's size.
  env_environments = local.environments_enabled ? concat(local.env_environments_worker, [
    # The launcher itself runs inside the environment and reaches the collector.
    for e in local.env_common : e if local.collector_enabled && e.name == "OTEL_EXPORTER_OTLP_ENDPOINT"
    ], [
    { name = "DATAFOLD_SANDBOX_WORKER_ENV", value = join(",", [for e in local.env_environments_worker : e.name]) },
    { name = "DATAFOLD_SANDBOX_WORKER_SECRETS", value = join(",", [for name, secret in local.sandbox_secrets : "${name}=${secret}"]) },
    { name = "DATAFOLD_SANDBOX_KEY_VAULT_URI", value = azurerm_key_vault.this.vault_uri },
    { name = "DATAFOLD_SANDBOX_GROUP_ID", value = azapi_resource.sandbox_group[0].id },
    # The group's API is regional (`management.<region>.…`): the region's name
    # in one lowercase word, whichever form `location` was given in.
    { name = "DATAFOLD_SANDBOX_REGION", value = lower(replace(var.location, " ", "")) },
    { name = "DATAFOLD_SANDBOX_VNET_CONNECTION", value = azapi_resource.sandbox_vnet_connection[0].name },
    # Which image a sandbox boots is the launcher's to settle: the job's own
    # image moves without Terraform when the image is promoted by tag
    # (examples/image-sync), so the tag of the last apply may be an older
    # build than the one that runs. The launcher takes the repository's tag
    # named after its own build, which a sync writes, and only where the
    # registry has none, the tag given here.
    { name = "DATAFOLD_SANDBOX_IMAGE_REPOSITORY", value = "${var.registry_config.login_server}/${var.registry_config.repository}" },
    { name = "DATAFOLD_SANDBOX_IMAGE_TAG", value = var.registry_config.tag },
    # The sandbox's own identity: it pulls the image for the sandbox's disk and
    # is the worker's identity in the sandbox. The launcher's own calls are the
    # deployment's identity's (AZURE_CLIENT_ID), which no sandbox can use.
    { name = "DATAFOLD_SANDBOX_IDENTITY_ID", value = azurerm_user_assigned_identity.sandbox[0].id },
    { name = "DATAFOLD_SANDBOX_IDENTITY_CLIENT_ID", value = azurerm_user_assigned_identity.sandbox[0].client_id },
    { name = "AZURE_CLIENT_ID", value = azurerm_user_assigned_identity.this.client_id },
    { name = "DATAFOLD_SANDBOX_CPU", value = tostring(local.sandbox_cpu) },
    { name = "DATAFOLD_SANDBOX_MEMORY_GB", value = tostring(local.sandbox_memory_gb) },
    { name = "DATAFOLD_SANDBOX_DISK_GB", value = tostring(local.sandbox_disk_gb) },
  ]) : []

  # The controller is a database client like the server: it runs no DBOS.
  env_controller = concat(local.env_common, [
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(local.memory_limit_bytes.controller) },
    { name = "DATAFOLD_BURST_POOLS", value = local.burst_pools },
    { name = "DATAFOLD_CONTROLLER_PORT", value = tostring(local.controller_port) },
  ])

  env_migrate = concat(local.env_common, [
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(local.memory_limit_bytes.migrate) },
  ])

  # ACR name for the `az acr` commands in outputs.commands.
  acr_name = split(".", var.registry_config.login_server)[0]

  # Every printed `az` command names its subscription, so it never acts on the
  # CLI's default one. The registry may live in another subscription: its id
  # comes from registry_config.acr_id, and without acr_id it is a placeholder.
  subscription_id     = data.azurerm_client_config.current.subscription_id
  acr_subscription_id = var.registry_config.acr_id == null ? "<acr-subscription>" : split("/", var.registry_config.acr_id)[2]
}
