# ---- the environments pool: ECS isolated tasks ----------------------------------
#
# Only with `butterfly_config.environments`. An agent environment runs every
# command in a cell (a bubblewrap sandbox the worker builds), and a cell needs
# unprivileged user namespaces, which Fargate refuses and plain ECS Managed
# Instances turn off in the kernel (both measured). An ECS isolated task, a
# microVM with its own kernel on a Managed Instance, allows them. So the
# environments pool's worker runs in one:
#
#   an environment's host -> queue `environments` (DATAFOLD_ACTOR_ENVIRONMENT_POOL)
#   the service below     -> `hosts` one-shot workers waiting on that queue,
#                            each in its own isolated task
#   a worker              -> takes one host (one organisation's), runs it
#                            until it ends, exits; the service starts the next
#
# Inside the microVM the container runtime still filters the system calls a
# cell needs, and the one task setting that lifts the filter is `privileged`,
# which applies inside the microVM only. The container runs as the image's
# own user (uid 1000, no capability) all the same; `setpriv --no-new-privs`
# in front of the entrypoint makes the image's setuid files inert, which ECS
# cannot be asked to do for this launch type (README -> "Environments").
#
# `aws` has neither the capacity provider's `nitroEnclavesEnabled` nor the
# task definition's `trustedExecutionConfiguration` yet, hence `awscc` for
# these two resources. Everything else here is `aws`.

locals {
  environments_name = "${local.name}-burst-environments"

  # How every container of the pool starts: no-new-privileges, then the
  # image's entrypoint. `dockerSecurityOptions = ["no-new-privileges"]` would
  # say the same, but ECS refuses that field on Managed Instances. `setpriv`
  # (util-linux) is in the image; without it the task fails at start.
  environments_start = ["setpriv", "--no-new-privs", "/app/bin/docker-entrypoint"]

  # The worker of the pool, as the app's Kubernetes overlay runs it: a
  # one-shot burst that serves one host and nothing else. No pool controller
  # runs on ECS, so nothing drains it and nothing launches it: the service
  # keeps it, and the linger (a burst's own idle exit, 15 min by default) is
  # set out of reach so a waiting worker waits.
  env_environments = local.environments_enabled ? concat(local.env_common, [
    { name = "DATAFOLD_MEMORY_LIMIT_BYTES", value = tostring(var.butterfly_config.environments.memory * 1048576) },
    { name = "DATAFOLD_WORKER_ROLE", value = "burst" },
    { name = "DATAFOLD_WORKER_POOL", value = "environments" },
    { name = "DATAFOLD_DBOS_QUEUES", value = "environments:1" },
    { name = "DATAFOLD_WORKER_ONE_SHOT", value = "true" },
    { name = "DATAFOLD_WORKER_LINGER_SECONDS", value = "315360000" },
    # SIGTERM: running commands get 60 s, then every loaded environment is
    # saved against one deadline (660 s for both); the worker waits 720 s,
    # inside the default 780 s stop timeout. The app's own numbers.
    { name = "DATAFOLD_WORKER_SHUTDOWN_WAIT_SECONDS", value = tostring(var.butterfly_config.environments.stop_timeout - 60) },
    { name = "DATAFOLD_ACTOR_HOST_SHUTDOWN_WAIT_SECONDS", value = tostring(var.butterfly_config.environments.stop_timeout - 120) },
    { name = "DATAFOLD_ACTOR_HOST_SHUTDOWN_ACTIONS_SECONDS", value = "60" },
  ]) : []

  # awscc's spelling of a container definition (snake_case). Nothing else is
  # set: no linux_parameters (no init process) and no health_check, see the
  # task definition below.
  environments_container = local.environments_enabled ? {
    name                = "worker"
    image               = local.image
    essential           = true
    command             = concat(local.environments_start, ["dbos_worker"])
    privileged          = true
    cpu                 = 0
    docker_labels       = {}
    version_consistency = "enabled"
    stop_timeout        = var.butterfly_config.environments.stop_timeout
    environment         = local.env_environments
    secrets             = [for s in local.container_secrets : { name = s.name, value_from = s.valueFrom }]
    # Streams `burst-environments/worker/<task-id>` in the deployment's group.
    log_configuration = {
      log_driver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ecs.name
        awslogs-region        = local.region
        awslogs-stream-prefix = "burst-environments"
      }
    }
  } : null
}

# ---- roles -----------------------------------------------------------------

# The task's own role, apart from the other tasks' (iam.tf): code in the
# microVM can ask for this role's credentials, so it carries no policy at all.
# No ECS Exec either: a session enters as root, in a privileged container.
resource "aws_iam_role" "environments_task" {
  count = local.environments_enabled ? 1 : 0

  name               = "${local.name}-environments-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "environments_assume" {
  for_each = local.environments_enabled ? toset(["ecs.amazonaws.com", "ec2.amazonaws.com"]) : toset([])

  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = [each.key]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

# What ECS uses to launch, patch and terminate the pool's instances.
resource "aws_iam_role" "environments_infrastructure" {
  count = local.environments_enabled ? 1 : 0

  name               = "${local.name}-environments-infra"
  assume_role_policy = data.aws_iam_policy_document.environments_assume["ecs.amazonaws.com"].json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "environments_infrastructure" {
  count = local.environments_enabled ? 1 : 0

  role       = aws_iam_role.environments_infrastructure[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECSInfrastructureRolePolicyForManagedInstances"
}

# The instances' own role. The managed policy above may pass only roles
# named `ecsInstanceRole*`, hence the name.
resource "aws_iam_role" "environments_instance" {
  count = local.environments_enabled ? 1 : 0

  name               = "ecsInstanceRole-${local.name}-environments"
  assume_role_policy = data.aws_iam_policy_document.environments_assume["ec2.amazonaws.com"].json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "environments_instance" {
  count = local.environments_enabled ? 1 : 0

  role       = aws_iam_role.environments_instance[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECSInstanceRolePolicyForManagedInstances"
}

resource "aws_iam_instance_profile" "environments_instance" {
  count = local.environments_enabled ? 1 : 0

  name = "ecsInstanceRole-${local.name}-environments"
  role = aws_iam_role.environments_instance[0].name
  tags = local.tags
}

# IAM takes a few seconds to honour a new role's policy. Without the wait ECS
# validates the capacity provider as the new infrastructure role too early
# and the first apply fails ("not authorized to perform
# ec2:DescribeInstanceTypeOfferings", measured); a second apply then passes.
resource "time_sleep" "environments_iam" {
  count = local.environments_enabled ? 1 : 0

  create_duration = "30s"

  depends_on = [
    aws_iam_role_policy_attachment.environments_infrastructure,
    aws_iam_role_policy_attachment.environments_instance,
    aws_iam_instance_profile.environments_instance,
  ]
}

# ---- capacity: Managed Instances that can host microVMs --------------------------

# ECS launches an instance when a task needs room and terminates it some time
# after its last task stopped. No AMI, launch template or Auto Scaling group
# is ours. `nitro_enclaves_enabled` is what lets an instance host isolated
# tasks; it excludes the `.large` sizes.
resource "awscc_ecs_capacity_provider" "environments" {
  count = local.environments_enabled ? 1 : 0

  name         = "${local.name}-environments"
  cluster_name = aws_ecs_cluster.this.name

  managed_instances_provider = {
    infrastructure_role_arn = aws_iam_role.environments_infrastructure[0].arn
    propagate_tags          = "CAPACITY_PROVIDER"
    instance_launch_template = {
      ec_2_instance_profile_arn = aws_iam_instance_profile.environments_instance[0].arn
      nitro_enclaves_enabled    = true
      network_configuration = {
        subnets         = local.task_subnets
        security_groups = [aws_security_group.tasks.id]
      }
      # The instance's own disk: the image and each task's 20 GiB disk live on it.
      storage_configuration = { storage_size_gi_b = 100 }
      instance_requirements = {
        allowed_instance_types = var.butterfly_config.environments.instance_types
        v_cpu_count            = { min = 4 }
        memory_mi_b            = { min = var.butterfly_config.environments.memory }
      }
    }
  }

  tags = [for k, v in local.tags : { key = k, value = v }]

  depends_on = [time_sleep.environments_iam]
}

# The cluster's other services name their launch type (Fargate) and need no
# provider here; this lists the pool's alone.
resource "aws_ecs_cluster_capacity_providers" "environments" {
  count = local.environments_enabled ? 1 : 0

  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [awscc_ecs_capacity_provider.environments[0].name]
}

# ---- the task --------------------------------------------------------------------

# One container, the worker. What differs from a Fargate worker (ecs.tf):
#   * `ISOLATED_SANDBOX`: the task is a microVM with its own kernel. Its disk
#     is 20 GiB, fixed by ECS, and holds every environment of the host.
#   * `privileged`, and no `user`: see the header. Never add `user = "0"`.
#   * No init process: the entrypoint must be PID 1 so that it hands PID 1 to
#     tini, which keeps PID 1's environment from the worker's children. No
#     ECS Exec, so nothing else needs the init process.
#   * No health check: a waiting or busy burst fires no cron, and an
#     unhealthy verdict would stop a host with loaded environments.
#   * `cpu`, `docker_labels` and `version_consistency` are written out: the
#     API returns them.
#   * `ignore_changes` + `replace_triggered_by`: Cloud Control reads a
#     container's `command` back sorted (ECS itself keeps the order), so
#     `awscc` sees a change on every plan and would register a new revision,
#     and with it stop every host, on each apply (measured). The container is
#     therefore ignored on refresh, and a change of ours replaces the task
#     definition through `terraform_data.environments_container`.
resource "terraform_data" "environments_container" {
  count = local.environments_enabled ? 1 : 0

  input = sha256(jsonencode(local.environments_container))
}

resource "awscc_ecs_task_definition" "environments" {
  count = local.environments_enabled ? 1 : 0

  family                   = local.environments_name
  requires_compatibilities = ["MANAGED_INSTANCES"]
  network_mode             = "awsvpc"
  cpu                      = tostring(var.butterfly_config.environments.cpu)
  memory                   = tostring(var.butterfly_config.environments.memory)
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.environments_task[0].arn

  trusted_execution_configuration = { isolation_mode = "ISOLATED_SANDBOX" }

  runtime_platform = {
    cpu_architecture        = "X86_64" # the image is linux/amd64 only
    operating_system_family = "LINUX"
  }

  container_definitions = local.environments_container == null ? [] : [local.environments_container]

  tags = [for k, v in local.tags : { key = k, value = v }]

  lifecycle {
    ignore_changes       = [container_definitions]
    replace_triggered_by = [terraform_data.environments_container]
  }
}

# ---- the service -----------------------------------------------------------------

# `hosts` waiting or busy workers, a fixed count that Terraform owns, like
# every other count in this module. A worker that finished its host exits 0
# and the service starts the next one.
#
# A deploy stops the old tasks first and starts the new ones after (minimum
# healthy 0 %, maximum 100 %): a new task would otherwise wait for room behind
# the old one's stop on the same instance (measured: 11 min 30 s behind a
# 780 s stop, and ECS added no second instance). In that window a request for
# an environment waits on the queue. The old host saves its environments
# before it stops; the new build's host restores them at their next use.
#
# No circuit breaker: its rollback would start the old build again, whose
# workers leave at once when a newer build exists.
resource "aws_ecs_service" "environments" {
  count = local.environments_enabled && var.butterfly_config.create_services ? 1 : 0

  name            = local.environments_name
  cluster         = aws_ecs_cluster.this.id
  task_definition = awscc_ecs_task_definition.environments[0].task_definition_arn
  desired_count   = var.butterfly_config.environments.hosts

  capacity_provider_strategy {
    capacity_provider = awscc_ecs_capacity_provider.environments[0].name
    weight            = 1
  }

  enable_execute_command = false
  propagate_tags         = "SERVICE"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = local.task_subnets
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  tags = local.tags

  depends_on = [aws_ecs_cluster_capacity_providers.environments, aws_ecs_service.collector]
}
