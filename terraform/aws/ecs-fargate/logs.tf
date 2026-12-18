resource "aws_cloudwatch_log_group" "ecs" {
  name              = "/ecs/${local.name}"
  retention_in_days = var.log_config.retention_in_days
  tags              = local.tags
}

# ---- ECS Exec session log (exec_config) --------------------------------------
#
# What a session shows goes here, encrypted with the module's own key. The key
# policy leaves reading to IAM (the account statement) and lets CloudWatch
# Logs use the key for this one log group only; a reader needs kms:Decrypt on
# the key besides the Logs permissions, which ReadOnlyAccess does not carry.
#
# The group and key exist whatever session_logging says: turning logging off
# must not delete the sessions already recorded (or the key that reads them).
# Only the cluster's logging mode and the task role's rights follow the flag.

locals {
  exec_logging   = var.exec_config.session_logging
  exec_log_group = "/ecs/${local.name}/exec"
}

data "aws_iam_policy_document" "exec_logs_key" {
  statement {
    sid       = "AccountAdministersAndGrantsThroughIAM"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }
  }

  statement {
    sid = "CloudWatchLogsForTheExecLogGroup"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
      "kms:Describe*",
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["logs.${local.region}.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = ["arn:aws:logs:${local.region}:${local.account_id}:log-group:${local.exec_log_group}"]
    }
  }
}

resource "aws_kms_key" "exec_logs" {
  description         = "Butterfly ${local.name}: ECS Exec session log ${local.exec_log_group}"
  enable_key_rotation = true
  policy              = data.aws_iam_policy_document.exec_logs_key.json
  tags                = local.tags
}

resource "aws_kms_alias" "exec_logs" {
  name          = "alias/${local.name}-ecs-exec-logs"
  target_key_id = aws_kms_key.exec_logs.key_id
}

resource "aws_cloudwatch_log_group" "exec" {
  name              = local.exec_log_group
  retention_in_days = var.exec_config.retention_in_days
  kms_key_id        = aws_kms_key.exec_logs.arn
  tags              = local.tags
}
