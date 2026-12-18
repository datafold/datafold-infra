# ---- OpenTelemetry Collector → Amazon Managed Service for Prometheus ---------
# (otel_config.collector)
#
# A bridge, not part of the app: the app pushes its metrics as plain OTLP to
# the collector, and the collector remote-writes them to the module's AMP
# workspace, signing each request with SigV4 as its own task role (an SDK
# cannot sign SigV4 from environment variables). No secret anywhere.
#
#   metrics → the AMP workspace below (managed Prometheus, PromQL)
#   logs    → stay on stdout → awslogs → /ecs/<name> (the app is not pointed
#             at the collector for logs or traces)
#
# It reads only what the app sends it (no database, no customer data beyond
# what the app puts in its own metrics).

resource "aws_prometheus_workspace" "this" {
  count = local.collector_enabled ? 1 : 0

  alias = local.name
  tags  = local.tags
}

# Who may query besides principals whose own IAM policies allow it (in this
# account, `ReadOnlyAccess` and administrators already carry
# aps:QueryMetrics). Only Prometheus-compatible actions are honoured here.
data "aws_iam_policy_document" "metrics_readers" {
  count = local.collector_enabled && length(local.metrics_readers) > 0 ? 1 : 0

  statement {
    sid = "QueryMetrics"
    actions = [
      "aps:QueryMetrics",
      "aps:GetSeries",
      "aps:GetLabels",
      "aps:GetMetricMetadata",
    ]
    resources = [aws_prometheus_workspace.this[0].arn]

    principals {
      type        = "AWS"
      identifiers = sort(distinct(values(local.metrics_readers)))
    }
  }
}

resource "aws_prometheus_resource_policy" "metrics_readers" {
  count = local.collector_enabled && length(local.metrics_readers) > 0 ? 1 : 0

  workspace_id    = aws_prometheus_workspace.this[0].id
  policy_document = data.aws_iam_policy_document.metrics_readers[0].json
}

# ---- the collector's own task role: remote write to this workspace only -----
# Not the app's task role: that one is reachable through ECS Exec.

resource "aws_iam_role" "collector" {
  count = local.collector_enabled ? 1 : 0

  name               = "${local.name}-ecs-otel"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "collector" {
  count = local.collector_enabled ? 1 : 0

  statement {
    sid       = "RemoteWrite"
    actions   = ["aps:RemoteWrite"]
    resources = [aws_prometheus_workspace.this[0].arn]
  }
}

resource "aws_iam_role_policy" "collector" {
  count = local.collector_enabled ? 1 : 0

  name   = "remote-write"
  role   = aws_iam_role.collector[0].id
  policy = data.aws_iam_policy_document.collector[0].json
}

# ---- network: OTLP from the tasks only, a private name in the VPC -----------

resource "aws_security_group" "collector" {
  count = local.collector_enabled ? 1 : 0

  name        = "${local.name}-otel"
  description = "Butterfly OTel collector: OTLP 4318 from the task SG; egress to AMP"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${local.name}-otel" })
}

resource "aws_vpc_security_group_ingress_rule" "collector_from_tasks" {
  count = local.collector_enabled ? 1 : 0

  security_group_id            = aws_security_group.collector[0].id
  description                  = "OTLP/HTTP from the tasks"
  referenced_security_group_id = aws_security_group.tasks.id
  from_port                    = local.collector_port
  to_port                      = local.collector_port
  ip_protocol                  = "tcp"
}

# Through the NAT gateway: AMP's remote-write endpoint, the image registry and
# CloudWatch Logs.
resource "aws_vpc_security_group_egress_rule" "collector_all" {
  count = local.collector_enabled ? 1 : 0

  security_group_id = aws_security_group.collector[0].id
  description       = "all egress"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# A private DNS namespace (a Route 53 private hosted zone attached to the
# module's VPC, nothing public): ECS registers the collector task's IP as
# otel.<name>.internal.
resource "aws_service_discovery_private_dns_namespace" "this" {
  count = local.collector_enabled ? 1 : 0

  name        = local.collector_namespace
  description = "Butterfly ${local.name}: private names for the OTel collector"
  vpc         = local.vpc_id
  tags        = local.tags

  lifecycle {
    # A private hosted zone resolves only with both VPC DNS attributes on.
    # The module's own VPC sets them; an existing one may not.
    precondition {
      condition     = var.network_config.create || (data.aws_vpc.existing[0].enable_dns_support && data.aws_vpc.existing[0].enable_dns_hostnames)
      error_message = "otel_config.collector in an existing VPC needs enableDnsSupport and enableDnsHostnames on the VPC: the collector's private name (otel.<name>.internal) does not resolve otherwise."
    }
  }
}

resource "aws_service_discovery_service" "collector" {
  count = local.collector_enabled ? 1 : 0

  name = "otel"

  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this[0].id
    routing_policy = "MULTIVALUE"

    dns_records {
      type = "A"
      ttl  = 10
    }
  }

  # ECS deregisters its tasks itself; this only lets a destroy go through
  # while a task is still registered.
  force_destroy = true

  tags = local.tags
}

# ---- the collector ------------------------------------------------------------

locals {
  collector_settings = local.collector_enabled ? {
    extensions = {
      health_check = { endpoint = "0.0.0.0:${local.collector_health_port}" }
      sigv4auth    = { region = local.region, service = "aps" }
    }
    receivers = {
      otlp = { protocols = { http = { endpoint = "0.0.0.0:${local.collector_port}" } } }
    }
    processors = {
      batch = {}
    }
    exporters = {
      prometheus_remote_write = {
        endpoint = "${aws_prometheus_workspace.this[0].prometheus_endpoint}api/v1/remote_write"
        auth     = { authenticator = "sigv4auth" }
        # Every resource attribute (datafold.deployment, datafold.role,
        # service.instance.id, …) becomes a label on every series, as on
        # Azure; otherwise they would only be on target_info.
        resource_constant_labels = { included = ["*"] }
      }
    }
    service = {
      extensions = ["health_check", "sigv4auth"]
      pipelines = {
        metrics = {
          receivers  = ["otlp"]
          processors = ["batch"]
          exporters  = ["prometheus_remote_write"]
        }
      }
    }
  } : null
  collector_config = local.collector_enabled ? yamlencode(local.collector_settings) : null
}

resource "aws_ecs_task_definition" "collector" {
  count = local.collector_enabled ? 1 : 0

  family                   = local.collector_name
  cpu                      = var.otel_config.collector.cpu
  memory                   = var.otel_config.collector.memory
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.collector[0].arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  # The contrib image is distroless (no shell), so there is no container
  # health check: ECS replaces the task when the process exits.
  container_definitions = jsonencode([{
    name      = "collector"
    image     = var.otel_config.collector.image
    essential = true
    command   = ["--config=env:OTELCOL_CONFIG"]
    environment = [
      { name = "OTELCOL_CONFIG", value = local.collector_config },
    ]
    portMappings = [
      { containerPort = local.collector_port, hostPort = local.collector_port, protocol = "tcp" },
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ecs.name
        awslogs-region        = local.region
        awslogs-stream-prefix = "otel"
      }
    }
  }])

  tags = local.tags
}

# One task. A deploy starts the new task beside the old one; for a few seconds
# the name resolves to both, and the app's next export (every 60 s) goes to
# either. The image-sync job's roll restarts it with every Butterfly deploy
# (it rolls every service in the cluster), which costs at most one export.
resource "aws_ecs_service" "collector" {
  count = local.collector_enabled ? 1 : 0

  name             = local.collector_name
  cluster          = aws_ecs_cluster.this.id
  task_definition  = aws_ecs_task_definition.collector[0].arn
  desired_count    = 1
  launch_type      = "FARGATE"
  platform_version = "LATEST"
  propagate_tags   = "SERVICE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.task_subnets
    security_groups  = [aws_security_group.collector[0].id]
    assign_public_ip = false
  }

  service_registries {
    registry_arn = aws_service_discovery_service.collector[0].arn
  }

  tags = local.tags

  depends_on = [aws_iam_role_policy.collector]
}
