# ---- network -----------------------------------------------------------------

output "vpc_id" {
  description = "The VPC: the module's own, or network_config.vpc_id."
  value       = local.vpc_id
}

output "private_subnet_ids" {
  description = "Where the tasks and RDS run."
  value       = local.private_subnet_ids
}

output "public_subnet_ids" {
  description = "Where the ALB runs (and, in the module's own VPC, the NAT gateway(s)): the public subnets, or network_config.alb_subnet_ids."
  value       = local.alb_subnet_ids
}

output "nat_egress_ips" {
  description = "NAT gateway public IPs — the source addresses your data warehouses and git hosts see. Allow-list these. Empty in an existing VPC (network_config.create = false): egress follows that VPC's routing."
  value       = var.network_config.create ? module.vpc[0].nat_public_ips : []
}

output "security_group_ids" {
  description = "alb → tasks:5000 → rds:5432; with otel_config.collector also tasks → otel:4318 (`otel`, null otherwise)."
  value = {
    alb   = aws_security_group.alb.id
    tasks = aws_security_group.tasks.id
    rds   = aws_security_group.rds.id
    otel  = local.collector_enabled ? aws_security_group.collector[0].id : null
  }
}

# ---- database ----------------------------------------------------------------

output "rds" {
  description = "The RDS instance. Resolves to a private IP only."
  value = {
    identifier      = module.db.db_instance_identifier
    address         = module.db.db_instance_address
    port            = module.db.db_instance_port
    database        = var.database_config.database_name
    username        = var.database_config.username
    engine_version  = module.db.db_instance_engine_version_actual
    parameter_group = module.db.db_parameter_group_id
  }
}

# ---- image -------------------------------------------------------------------

output "image" {
  description = "The image reference every task definition uses."
  value       = local.image
}

# ---- compute -----------------------------------------------------------------

output "ecs_cluster_name" {
  description = "ECS cluster name."
  value       = aws_ecs_cluster.this.name
}

output "task_definitions" {
  description = "family:revision for server and migrate, and per worker class."
  value = {
    server  = "${aws_ecs_task_definition.server.family}:${aws_ecs_task_definition.server.revision}"
    migrate = "${aws_ecs_task_definition.migrate.family}:${aws_ecs_task_definition.migrate.revision}"
    workers = { for class, td in aws_ecs_task_definition.worker : class => "${td.family}:${td.revision}" }
  }
}

output "service_names" {
  description = "ECS service names (server, and one per worker class), null until butterfly_config.create_services = true."
  value = var.butterfly_config.create_services ? {
    server  = aws_ecs_service.server[0].name
    workers = { for class, s in aws_ecs_service.worker : class => s.name }
  } : null
}

output "worker_classes" {
  description = "Every worker class: its ECS service name (`name`, also the task definition family), queue list (`queues`, null = every non-explicit queue), fixed number of floor workers (`instances`) and task size (`cpu`, `memory`)."
  value = {
    for class, w in local.worker_classes : class => {
      name      = w.service
      queues    = w.queues
      instances = w.instances
      cpu       = w.cpu
      memory    = w.memory
    }
  }
}

output "environments" {
  description = "With butterfly_config.environments: the pool's service (`service`, null until create_services = true), its task definition (`task_definition`, an ARN with the revision), the capacity provider whose instances host its isolated tasks (`capacity_provider`), and the task's own role (`task_role`, no policy attached). Null without environments."
  value = local.environments_enabled ? {
    service           = one(aws_ecs_service.environments[*].name)
    task_definition   = awscc_ecs_task_definition.environments[0].task_definition_arn
    capacity_provider = awscc_ecs_capacity_provider.environments[0].name
    task_role         = aws_iam_role.environments_task[0].arn
  } : null
}

output "log_group" {
  description = "CloudWatch log group; stream prefix = role (server/, migrate/, worker-<class>/, otel/ for the collector)."
  value       = aws_cloudwatch_log_group.ecs.name
}

output "exec_log" {
  description = "The ECS Exec session log group (`log_group`), the KMS key that encrypts it (`kms_key_arn`; reading the log takes kms:Decrypt on it) and whether sessions are being recorded (`recording`, exec_config.session_logging). The group and key stay when recording is off, so earlier sessions remain readable until their retention ends."
  value = {
    log_group   = aws_cloudwatch_log_group.exec.name
    kms_key_arn = aws_kms_key.exec_logs.arn
    recording   = local.exec_logging
  }
}

output "iam_roles" {
  description = "Execution role (image pull, logs, secrets), task role (what the app may call; attach extra policies here) and, with otel_config.collector, the collector's role (`collector`: aps:RemoteWrite only; null otherwise)."
  value = {
    execution = aws_iam_role.execution.arn
    task      = aws_iam_role.task.arn
    collector = local.collector_enabled ? aws_iam_role.collector[0].arn : null
  }
}

output "telemetry" {
  description = "With otel_config.collector: the collector service `collector_name`, the URL every role sends its metrics to (`otlp_metrics_endpoint`), and the Amazon Managed Service for Prometheus workspace holding them (`prometheus_workspace_id`, `prometheus_workspace_arn`, `prometheus_endpoint` for PromQL: append api/v1/query, SigV4 service `aps`). Logs are in `log_group`. Null without a collector."
  value = local.collector_enabled ? {
    collector_name           = local.collector_name
    otlp_metrics_endpoint    = local.collector_metrics_url
    prometheus_workspace_id  = aws_prometheus_workspace.this[0].id
    prometheus_workspace_arn = aws_prometheus_workspace.this[0].arn
    prometheus_endpoint      = aws_prometheus_workspace.this[0].prometheus_endpoint
  } : null
}

# ---- ingress -----------------------------------------------------------------

output "alb_dns_name" {
  description = "The ALB's DNS name — target of the hostname's alias/CNAME record."
  value       = aws_lb.this.dns_name
}

output "alb_zone_id" {
  description = "The ALB's hosted zone id, for a Route 53 alias record."
  value       = aws_lb.this.zone_id
}

output "server_url" {
  description = "HTTPS on the ALB name (the certificate is for the hostname, so probe with `curl -k`, or `--resolve <hostname>:443:<alb ip>`). :80 only redirects."
  value       = "https://${aws_lb.this.dns_name}"
}

output "public_url" {
  description = "The URL users open once DNS points at the ALB."
  value       = "https://${var.butterfly_config.hostname}"
}

output "certificate" {
  description = "The certificate on the :443 listener."
  value = {
    source = var.certificate_config.source
    arn    = local.certificate_arn
  }
}

output "dns_records" {
  description = "Records to create in your DNS zone — this module manages no DNS."
  value = {
    server = {
      name  = var.butterfly_config.hostname
      type  = "A (alias)"
      value = "${aws_lb.this.dns_name} (alias hosted zone id ${aws_lb.this.zone_id}; or a plain CNAME to that name)"
      ttl   = "alias"
    }
    acm_validation = local.acm_validation
  }
}

output "acm_validation" {
  description = "The ACM validation CNAME(s) alone (empty with an imported certificate). Unlike `dns_records`, it refers only to the certificate, so a root output that passes it through is saved by the targeted certificate apply (README → \"Deployment flow\")."
  value       = local.acm_validation
}

# ---- secrets -----------------------------------------------------------------

output "secret_arns" {
  description = "Secrets Manager ARNs by key (db-url, db-password, db-encryption-key, install-password, and the sudo / otel-headers ones when enabled)."
  value       = local.secret_arns
}

# ---- operator one-liners -----------------------------------------------------
#
# Ready to paste: they use the default AWS credential chain (export
# AWS_PROFILE yourself if needed) and pin the region.

locals {
  cli          = "--region ${local.region} --cluster ${aws_ecs_cluster.this.name}"
  running_task = "$(aws ecs list-tasks ${local.cli} --service-name ${local.name}-%s --desired-status RUNNING --query 'taskArns[0]' --output text)"
}

output "commands" {
  description = "Operator one-liners with the right names filled in (README → \"Operations\")."
  value = merge(
    {
      migrate          = "aws ecs run-task ${local.cli} --task-definition ${aws_ecs_task_definition.migrate.family}:${aws_ecs_task_definition.migrate.revision} --launch-type FARGATE --platform-version LATEST --network-configuration 'awsvpcConfiguration={subnets=[${join(",", local.task_subnets)}],securityGroups=[${aws_security_group.tasks.id}],assignPublicIp=DISABLED}' --started-by migrate --query 'tasks[0].taskArn' --output text"
      migrate_logs     = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix migrate/ --since 1h --format short"
      server_shell     = "aws ecs execute-command ${local.cli} --task ${format(local.running_task, "server")} --container server --interactive --command bash"
      server_logs      = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix server/ --follow"
      worker_logs      = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix worker --follow"
      services         = "aws ecs describe-services ${local.cli} --services ${local.name}-server ${join(" ", [for w in values(local.worker_classes) : w.service])}${local.collector_enabled ? " ${local.collector_name}" : ""} --query 'services[].[serviceName,desiredCount,runningCount,deployments[0].rolloutState]' --output table"
      roll_server      = "aws ecs update-service ${local.cli} --service ${local.name}-server --force-new-deployment"
      roll_workers     = join(" && ", [for w in values(local.worker_classes) : "aws ecs update-service ${local.cli} --service ${w.service} --force-new-deployment"])
      install_password = "aws secretsmanager get-secret-value --region ${local.region} --secret-id ${aws_secretsmanager_secret.install_password.name} --query SecretString --output text"
      db_password      = "aws secretsmanager get-secret-value --region ${local.region} --secret-id ${aws_secretsmanager_secret.db_password.name} --query SecretString --output text"
    },
    local.sudo_enabled ? {
      set_sudo_client_id     = "aws secretsmanager put-secret-value --region ${local.region} --secret-id ${aws_secretsmanager_secret.sudo_google_client_id[0].name} --secret-string <client-id>"
      set_sudo_client_secret = "aws secretsmanager put-secret-value --region ${local.region} --secret-id ${aws_secretsmanager_secret.sudo_google_client_secret[0].name} --secret-string <client-secret>"
    } : {},
    var.otel_config.headers_secret ? {
      set_otel_headers = "aws secretsmanager put-secret-value --region ${local.region} --secret-id ${aws_secretsmanager_secret.otel_headers[0].name} --secret-string '<key=value,key=value>'"
    } : {},
    # PromQL with plain curl (≥ 7.75) signing SigV4 with whatever credentials
    # the CLI resolves (an SSO profile included); awscurl or Grafana work too.
    local.collector_enabled ? {
      collector_logs   = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix otel/ --follow"
      prometheus_query = "(eval \"$(aws configure export-credentials --format env)\" && curl -sG --aws-sigv4 'aws:amz:${local.region}:aps' --user \"$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY\" -H \"x-amz-security-token: $AWS_SESSION_TOKEN\" '${aws_prometheus_workspace.this[0].prometheus_endpoint}api/v1/query' --data-urlencode 'query=count by (__name__) ({__name__=~\"datafold_.+\"})')"
    } : {},
    # The probe runs in a small task of its own (1 vCPU / 4 GiB), beside the
    # hosts: it starts as the worker does (privileged, uid 1000, no-new-privs)
    # and builds one cell.
    local.environments_enabled ? {
      environments_logs  = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix burst-environments/ --follow"
      environments_probe = "aws ecs run-task ${local.cli} --task-definition ${local.environments_name} --capacity-provider-strategy capacityProvider=${awscc_ecs_capacity_provider.environments[0].name} --network-configuration 'awsvpcConfiguration={subnets=[${join(",", local.task_subnets)}],securityGroups=[${aws_security_group.tasks.id}],assignPublicIp=DISABLED}' --overrides '{\"cpu\":\"1024\",\"memory\":\"4096\",\"containerOverrides\":[{\"name\":\"worker\",\"command\":[\"setpriv\",\"--no-new-privs\",\"/app/bin/docker-entrypoint\",\"manage\",\"bolt\",\"cell-probe\"]}]}' --started-by cell-probe --query 'tasks[0].taskArn' --output text"
      roll_environments  = "aws ecs update-service ${local.cli} --service ${local.environments_name} --force-new-deployment"
    } : {},
    {
      exec_sessions = "aws logs tail ${aws_cloudwatch_log_group.exec.name} --region ${local.region} --since 1d --format short"
    },
  )
}

# Per worker class.
output "worker_commands" {
  description = "Per worker class: `shell` (ECS Exec into one running task), `logs` (that class's streams) and `roll` (force a new deployment: new tasks start beside the old ones, which stop once the new ones run)."
  value = {
    for class, w in local.worker_classes : class => {
      shell = "aws ecs execute-command ${local.cli} --task ${format(local.running_task, "worker-${class}")} --container worker --interactive --command bash"
      logs  = "aws logs tail ${aws_cloudwatch_log_group.ecs.name} --region ${local.region} --log-stream-name-prefix worker-${class}/ --follow"
      roll  = "aws ecs update-service ${local.cli} --service ${w.service} --force-new-deployment"
    }
  }
}
