terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "butterfly"
      Terraform = "true"
    }
  }
}

# A CodeBuild project, started by EventBridge Scheduler, that copies the newest
# Datafold build into an ECR repository and (deploy = true) moves the Butterfly
# deployment onto it. sync.sh is what it runs; README.md has the flow.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  name    = "${var.butterfly_name}-image-sync"
  account = data.aws_caller_identity.current.account_id
  arn     = "arn:${data.aws_partition.current.partition}"

  # The job's tools come with the CodeBuild image (aws, jq, python3); sync.sh
  # adds crane, checked against this checksum.
  build_image   = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
  crane_version = "v0.22.1"
  crane_sha256  = "0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0"

  # What the Butterfly module names after its `name`: the cluster, the migrate
  # task definition family and the roles its tasks run with.
  cluster        = "${local.arn}:ecs:${var.region}:${local.account}:cluster/${var.butterfly_name}"
  butterfly_role = "${local.arn}:iam::${local.account}:role/${var.butterfly_name}-ecs-"
}

# ---- registry ----------------------------------------------------------------

# Every build keeps its own, immutable tag; only `current` moves. Scanned on push.
resource "aws_ecr_repository" "butterfly" {
  name                 = var.butterfly_name
  image_tag_mutability = "IMMUTABLE_WITH_EXCLUSION"

  image_tag_mutability_exclusion_filter {
    filter      = "current"
    filter_type = "WILDCARD"
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# Datafold's pull key: a `REPLACE_ME` placeholder Terraform never overwrites.
# Store the key with commands.set_source_key; the next run reads it.
resource "aws_secretsmanager_secret" "source_key" {
  name        = "${local.name}/source-key"
  description = "Datafold's pull key for the Butterfly image — set by hand"
}

resource "aws_secretsmanager_secret_version" "source_key" {
  secret_id     = aws_secretsmanager_secret.source_key.id
  secret_string = "REPLACE_ME"

  lifecycle {
    ignore_changes = [secret_string]
  }
}

# ---- identity ----------------------------------------------------------------

resource "aws_iam_role" "sync" {
  name = local.name

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
}

resource "aws_iam_role_policy" "sync" {
  name = "image-sync"
  role = aws_iam_role.sync.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.sync.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = "secretsmanager:GetSecretValue"
        Resource = aws_secretsmanager_secret.source_key.arn
      },
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:CompleteLayerUpload",
          "ecr:DescribeImages",
          "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload",
          "ecr:PutImage",
          "ecr:UploadLayerPart",
        ]
        Resource = aws_ecr_repository.butterfly.arn
      },
    ]
  })
}

# Deploys: run the migrate task and redeploy the services of the Butterfly
# cluster. Only once the deployment exists.
resource "aws_iam_role_policy" "sync_deploy" {
  count = var.deploy ? 1 : 0

  name = "deploy"
  role = aws_iam_role.sync.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "ecs:ListServices"
        Resource  = "*"
        Condition = { ArnEquals = { "ecs:cluster" = local.cluster } }
      },
      {
        Effect   = "Allow"
        Action   = ["ecs:DescribeServices", "ecs:UpdateService"]
        Resource = "${local.arn}:ecs:${var.region}:${local.account}:service/${var.butterfly_name}/*"
      },
      {
        # The one-off revision of the migrate task definition (sync.sh → migrate).
        Effect   = "Allow"
        Action   = ["ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition", "ecs:DeregisterTaskDefinition"]
        Resource = "*"
      },
      {
        Effect    = "Allow"
        Action    = "ecs:RunTask"
        Resource  = "${local.arn}:ecs:${var.region}:${local.account}:task-definition/${var.butterfly_name}-migrate:*"
        Condition = { ArnEquals = { "ecs:cluster" = local.cluster } }
      },
      {
        Effect   = "Allow"
        Action   = "ecs:DescribeTasks"
        Resource = "${local.arn}:ecs:${var.region}:${local.account}:task/${var.butterfly_name}/*"
      },
      {
        Effect = "Allow"
        Action = "iam:PassRole"
        # execution and task: the migrate revision; otel: the module's
        # collector (otel_config.collector), whose service the roll also
        # redeploys. A role that does not exist grants nothing.
        Resource  = ["${local.butterfly_role}execution", "${local.butterfly_role}task", "${local.butterfly_role}otel"]
        Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } }
      },
    ]
  })
}

# ---- job and schedule --------------------------------------------------------

resource "aws_cloudwatch_log_group" "sync" {
  name              = "/aws/codebuild/${local.name}"
  retention_in_days = 30
}

# One build at a time; a failed build is not retried, the next scheduled one
# is. The timeout covers the migrate task's 30 min plus the rollouts.
resource "aws_codebuild_project" "sync" {
  name                   = local.name
  description            = "Copies the newest Datafold Butterfly build into ECR and deploys it"
  service_role           = aws_iam_role.sync.arn
  build_timeout          = 60
  concurrent_build_limit = 1

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = local.build_image
    type         = "LINUX_CONTAINER"

    dynamic "environment_variable" {
      for_each = {
        SOURCE_IMAGE   = var.source_image
        FOLLOW_TAG     = var.follow_tag
        DEST_IMAGE     = aws_ecr_repository.butterfly.repository_url
        DEPLOY         = tostring(var.deploy)
        BUTTERFLY_NAME = var.butterfly_name
        CRANE_VERSION  = local.crane_version
        CRANE_SHA256   = local.crane_sha256
      }
      content {
        name  = environment_variable.key
        value = environment_variable.value
      }
    }

    environment_variable {
      name  = "SOURCE_KEY"
      type  = "SECRETS_MANAGER"
      value = aws_secretsmanager_secret.source_key.arn
    }
  }

  # No source: the buildspec writes sync.sh out and runs it.
  source {
    type = "NO_SOURCE"
    buildspec = yamlencode({
      version = "0.2"
      phases = {
        build = {
          commands = [
            "cat > /tmp/sync.sh <<'SYNC'\n${file("${path.module}/sync.sh")}\nSYNC",
            "bash /tmp/sync.sh",
          ]
        }
      }
    })
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.sync.name
    }
  }

  depends_on = [aws_iam_role_policy.sync]
}

resource "aws_iam_role" "scheduler" {
  name = "${local.name}-scheduler"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "start-build"
  role = aws_iam_role.scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "codebuild:StartBuild"
      Resource = aws_codebuild_project.sync.arn
    }]
  })
}

resource "aws_scheduler_schedule" "sync" {
  name                         = local.name
  schedule_expression          = var.schedule
  schedule_expression_timezone = "UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "${local.arn}:scheduler:::aws-sdk:codebuild:startBuild"
    role_arn = aws_iam_role.scheduler.arn
    input    = jsonencode({ ProjectName = aws_codebuild_project.sync.name })

    retry_policy {
      maximum_retry_attempts = 0
    }
  }
}
