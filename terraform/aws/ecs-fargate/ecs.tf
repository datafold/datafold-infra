# ---- cluster -----------------------------------------------------------------

resource "aws_ecs_cluster" "this" {
  name = local.name
  tags = local.tags

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  # ECS Exec session logging is a decision (exec_config): OVERRIDE to the
  # encrypted /ecs/<name>/exec (logs.tf), or explicitly NONE. Never DEFAULT,
  # which would put sessions in the readable /ecs/<name> group as soon as the
  # task role could write there.
  configuration {
    execute_command_configuration {
      logging = local.exec_logging ? "OVERRIDE" : "NONE"

      dynamic "log_configuration" {
        for_each = local.exec_logging ? [1] : []
        content {
          cloud_watch_log_group_name     = aws_cloudwatch_log_group.exec.name
          cloud_watch_encryption_enabled = true
        }
      }
    }
  }
}

# ---- container definitions ---------------------------------------------------
#
# One image, three roles; role = the container command (argv[1] to the image's
# entrypoint). Env/secrets come from locals.tf so the roles can never drift.
# Fargate ignores the image HEALTHCHECK, so server and worker declare theirs
# here; startPeriod covers the 40–60 s boot.

locals {
  container_base = {
    image     = local.image
    essential = true
    linuxParameters = {
      initProcessEnabled = true # reaps the SSM agent's children (ECS Exec)
    }
  }

  container_definitions = {
    server = merge(local.container_base, {
      name        = "server"
      command     = ["server"]
      environment = local.env_server
      secrets     = local.container_secrets
      portMappings = [
        { containerPort = 5000, hostPort = 5000, protocol = "tcp" },
      ]
      healthCheck = {
        command     = ["CMD-SHELL", "curl -sf http://localhost:5000/livez || exit 1"]
        interval    = 30
        timeout     = 5
        retries     = 3
        startPeriod = 120
      }
      stopTimeout      = var.butterfly_config.server.stop_timeout
      logConfiguration = local.log_configuration.server
    })

    migrate = merge(local.container_base, {
      name             = "migrate"
      command          = ["migrate"]
      environment      = local.env_migrate
      secrets          = local.container_secrets
      logConfiguration = local.log_configuration.migrate
    })
  }

  # One per worker class (locals.tf → worker_classes): same container,
  # different DATAFOLD_WORKER_POOL, queue list and size.
  worker_container_definitions = {
    for class, w in local.worker_classes : class => merge(local.container_base, {
      name        = "worker"
      command     = ["dbos_worker"]
      environment = local.env_worker[class]
      secrets     = local.container_secrets
      portMappings = [
        { containerPort = w.liveness_port, hostPort = w.liveness_port, protocol = "tcp" },
      ]
      # Worker HTTP /livez: 200 while crons fire, 503 after 300 s without
      # one; passes while nothing has fired yet.
      healthCheck = {
        command     = ["CMD-SHELL", "curl -sf http://localhost:${w.liveness_port}/livez || exit 1"]
        interval    = 30
        timeout     = 10
        retries     = 3
        startPeriod = 120
      }
      # SIGTERM → up to 90 s drain inside (120 s is the Fargate maximum);
      # workflows still running stay PENDING, and once the stopped worker's
      # executor lease has been free for a while (~1–2 min) another worker
      # re-enqueues them for the workers serving their queue.
      stopTimeout      = w.stop_timeout
      logConfiguration = local.log_configuration["worker-${class}"]
    })
  }
}

# ---- task definitions --------------------------------------------------------
# Always registered (also with create_services=false) so the migrate task can
# run before the services exist. Container reservation == task reservation:
# only task-level cpu/memory are set.

resource "aws_ecs_task_definition" "server" {
  family                   = "${local.name}-server"
  cpu                      = var.butterfly_config.server.cpu
  memory                   = var.butterfly_config.server.memory
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64" # the image is linux/amd64 only
  }

  container_definitions = jsonencode([local.container_definitions.server])

  tags = local.tags
}

# One family per class (`<name>-worker-<class>`), one container: the worker.
resource "aws_ecs_task_definition" "worker" {
  for_each = local.worker_classes

  family                   = each.value.service
  cpu                      = each.value.cpu
  memory                   = each.value.memory
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  # Scratch for chunked-diff spill, DuckDB, repo checkouts and Thunderbolt
  # clones. The image's /data and /var/lib/datafold are on the writable layer,
  # which Fargate backs with this ephemeral volume — no bind mount needed. It
  # is per task: a replacement task starts clean, which every disk-bound
  # workflow tolerates (a recovered diff starts over; caches re-clone).
  ephemeral_storage {
    size_in_gib = each.value.ephemeral_storage_gib
  }

  container_definitions = jsonencode([local.worker_container_definitions[each.key]])

  tags = local.tags
}

resource "aws_ecs_task_definition" "migrate" {
  family                   = "${local.name}-migrate"
  cpu                      = var.butterfly_config.migrate.cpu
  memory                   = var.butterfly_config.migrate.memory
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([local.container_definitions.migrate])

  tags = local.tags
}

# ---- services ----------------------------------------------------------------

# The web tier: a fixed number of tasks that Terraform owns
# (butterfly_config.server.instances). A deploy starts the new tasks before it
# stops the old ones; the ALB drains the old ones.
resource "aws_ecs_service" "server" {
  count = var.butterfly_config.create_services ? 1 : 0

  name             = "${local.name}-server"
  cluster          = aws_ecs_cluster.this.id
  task_definition  = aws_ecs_task_definition.server.arn
  desired_count    = var.butterfly_config.server.instances
  launch_type      = "FARGATE"
  platform_version = "LATEST"

  enable_execute_command            = true
  health_check_grace_period_seconds = var.alb_config.health_check_grace_period_seconds
  propagate_tags                    = "SERVICE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.task_subnets
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.server.arn
    container_name   = "server"
    container_port   = 5000
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [aws_lb_listener.https, aws_ecs_service.collector]
}

# One service per worker class: `instances` floor workers, a fixed count that
# Terraform owns (no autoscaling, no ignore_changes).
#
# Deployments start the new tasks beside the old ones (minimum healthy 100 %,
# maximum 200 %) and stop the old ones once the new ones run, so the class's
# queues are never unserved during a deploy. The overlap is safe: every
# process takes a unique executor id and holds a Postgres lease, so old and
# new tasks dequeue side by side without claiming each other's work, and work
# an old task did not finish in its 90 s drain is recovered through that
# lease (~1–2 min).
resource "aws_ecs_service" "worker" {
  for_each = var.butterfly_config.create_services ? local.worker_classes : {}

  name             = each.value.service
  cluster          = aws_ecs_cluster.this.id
  task_definition  = aws_ecs_task_definition.worker[each.key].arn
  desired_count    = each.value.instances
  launch_type      = "FARGATE"
  platform_version = "LATEST"

  enable_execute_command = true
  propagate_tags         = "SERVICE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.task_subnets
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  tags = local.tags

  # With otel_config.collector, the collector answers before the first export.
  depends_on = [aws_ecs_service.collector]
}

# Releases before worker classes ran one worker task definition and one
# service, named `<name>-worker`. It becomes the scheduler class. Both names
# change (`<name>-worker-scheduler`), so both are still replaced; the moves keep
# the plan a replacement instead of an unrelated destroy and create.
moved {
  from = aws_ecs_task_definition.worker
  to   = aws_ecs_task_definition.worker["scheduler"]
}

moved {
  from = aws_ecs_service.worker[0]
  to   = aws_ecs_service.worker["scheduler"]
}
