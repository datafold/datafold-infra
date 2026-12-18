data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    # Confused-deputy guard: only tasks in this account/region's cluster.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ecs:${local.region}:${local.account_id}:*"]
    }
  }
}

# ---- execution role: what the ECS agent needs to start the task ------------
# Image pull from ECR (managed policy; same account as-is, another account
# once that repository's policy allows this role) + awslogs + the secret
# values. A private non-ECR registry would need `repositoryCredentials` on the
# container definition (not wired). The execution role reads secrets; the
# task role does not.

resource "aws_iam_role" "execution" {
  name               = "${local.name}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "execution_managed" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  statement {
    sid       = "ReadButterflySecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = values(local.secret_arns)
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}

# ---- task role: what the application itself may call -----------------------
# Only ECS Exec (`aws ecs execute-command`): the SSM channel, and with
# exec_config.session_logging the session log (logs.tf). LLM provider
# credentials are not wired through this module; attach extra policies to the
# `iam_roles.task` output if the app needs AWS APIs (e.g. Bedrock).

resource "aws_iam_role" "task" {
  name               = "${local.name}-ecs-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "task_exec" {
  statement {
    sid = "EcsExec"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "task_exec" {
  name   = "ecs-exec"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task_exec.json
}

# The SSM agent in the task writes the session log: it looks the group up
# (DescribeLogGroups takes no resource), then writes its own stream. The key
# is used only through CloudWatch Logs (kms:ViaService); the role cannot read
# any log.
data "aws_iam_policy_document" "task_exec_logs" {
  count = local.exec_logging ? 1 : 0

  statement {
    sid       = "FindExecLogGroup"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
  }

  statement {
    sid = "WriteExecSessions"
    actions = [
      "logs:CreateLogStream",
      "logs:DescribeLogStreams",
      "logs:PutLogEvents",
    ]
    resources = ["${aws_cloudwatch_log_group.exec.arn}:*"]
  }

  statement {
    sid = "EncryptExecSessions"
    actions = [
      "kms:Encrypt",
      "kms:ReEncrypt*",
      "kms:Decrypt",
      "kms:GenerateDataKey*",
      "kms:Describe*",
    ]
    resources = [aws_kms_key.exec_logs.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["logs.${local.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "task_exec_logs" {
  count = local.exec_logging ? 1 : 0

  name   = "ecs-exec-logs"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task_exec_logs[0].json
}
