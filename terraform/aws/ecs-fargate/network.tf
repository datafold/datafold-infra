# ---- VPC ---------------------------------------------------------------------
#
# network_config.create: the module's own VPC (below), or an existing one it
# only reads. Everything after this section uses the locals, never the
# module or the data sources directly.

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"
  count   = var.network_config.create ? 1 : 0

  name = local.name
  cidr = var.network_config.vpc_cidr
  azs  = local.azs

  public_subnets  = var.network_config.public_subnets
  private_subnets = var.network_config.private_subnets

  enable_nat_gateway     = true
  single_nat_gateway     = var.network_config.single_nat_gateway
  one_nat_gateway_per_az = !var.network_config.single_nat_gateway

  enable_dns_hostnames    = true
  enable_dns_support      = true
  map_public_ip_on_launch = false

  public_subnet_tags  = { Tier = "public" }
  private_subnet_tags = { Tier = "private" }

  tags = local.tags
}

# The VPC was unconditional before network_config.create; keep its state.
moved {
  from = module.vpc
  to   = module.vpc[0]
}

data "aws_vpc" "existing" {
  count = var.network_config.create ? 0 : 1
  id    = var.network_config.vpc_id
}

data "aws_subnet" "private" {
  for_each = toset(var.network_config.create ? [] : var.network_config.private_subnet_ids)
  id       = each.value
}

data "aws_subnet" "alb" {
  for_each = toset(var.network_config.create ? [] : var.network_config.alb_subnet_ids)
  id       = each.value
}

locals {
  vpc_id = var.network_config.create ? module.vpc[0].vpc_id : data.aws_vpc.existing[0].id
  # Every CIDR of an existing VPC (primary and secondary associations): the
  # ALB subnets may be carved from a secondary block. Comma-separated.
  vpc_cidr = var.network_config.create ? var.network_config.vpc_cidr : join(",", distinct(concat(
    [data.aws_vpc.existing[0].cidr_block],
    [for a in data.aws_vpc.existing[0].cidr_block_associations : a.cidr_block],
  )))

  # Order matters: with single_az the first private subnet is the zone of
  # the tasks and RDS.
  private_subnet_ids = var.network_config.create ? module.vpc[0].private_subnets : var.network_config.private_subnet_ids
  alb_subnet_ids     = var.network_config.create ? module.vpc[0].public_subnets : var.network_config.alb_subnet_ids
  first_private_az   = var.network_config.create ? local.azs[0] : data.aws_subnet.private[var.network_config.private_subnet_ids[0]].availability_zone

  alb_internal = coalesce(var.network_config.internal, !var.network_config.create)

  # Existing network only (empty with create): the zones of the given subnets.
  existing_private_azs = distinct([for s in values(data.aws_subnet.private) : s.availability_zone])
  existing_alb_azs     = distinct([for s in values(data.aws_subnet.alb) : s.availability_zone])
  existing_task_azs    = var.network_config.create ? [] : distinct([for id in local.task_subnets : data.aws_subnet.private[id].availability_zone])
}

# ---- security groups ---------------------------------------------------------
#
# alb ──:5000──▶ tasks ──:5432──▶ rds. Rules are separate resources so the
# alb↔tasks cross-reference is not a cycle.

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "Butterfly ALB: HTTP/HTTPS from the internet, egress to the task SG only"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${local.name}-alb" })
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  for_each = toset(var.alb_config.ingress_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTP"
  cidr_ipv4         = each.value
  from_port         = 80
  to_port           = 80
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  for_each = toset(var.alb_config.ingress_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTPS"
  cidr_ipv4         = each.value
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "alb_to_tasks" {
  security_group_id            = aws_security_group.alb.id
  description                  = "to the server tasks"
  referenced_security_group_id = aws_security_group.tasks.id
  from_port                    = 5000
  to_port                      = 5000
  ip_protocol                  = "tcp"
}

resource "aws_security_group" "tasks" {
  name        = "${local.name}-tasks"
  description = "Butterfly ECS tasks (server, worker, migrate)"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${local.name}-tasks" })

  lifecycle {
    precondition {
      condition = alltrue([
        for s in concat(values(data.aws_subnet.private), values(data.aws_subnet.alb)) : s.vpc_id == local.vpc_id
      ])
      error_message = "network_config: every private_subnet_ids and alb_subnet_ids entry must be a subnet of vpc_id."
    }
    precondition {
      condition     = var.network_config.create || (length(local.existing_private_azs) >= 2 && length(local.existing_alb_azs) >= 2)
      error_message = "network_config: private_subnet_ids and alb_subnet_ids must each span at least two availability zones (the ALB and the RDS subnet group need two AZs), not just two subnets."
    }
    precondition {
      condition     = length(setsubtract(local.existing_task_azs, local.existing_alb_azs)) == 0
      error_message = "network_config: every AZ the tasks run in (with single_az, the first private subnet's) needs an alb_subnet_ids subnet in the same AZ; the ALB does not route to targets in AZs it is not enabled for."
    }
  }
}

resource "aws_vpc_security_group_ingress_rule" "tasks_from_alb" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "server port from the ALB"
  referenced_security_group_id = aws_security_group.alb.id
  from_port                    = 5000
  to_port                      = 5000
  ip_protocol                  = "tcp"
}

# Egress: RDS, and through the NAT gateway (or, in an existing VPC, its own
# routing) ECR/Secrets Manager/CloudWatch at boot plus LLM APIs, git hosts
# and data warehouses at runtime.
resource "aws_vpc_security_group_egress_rule" "tasks_all" {
  security_group_id = aws_security_group.tasks.id
  description       = "all egress"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_security_group" "rds" {
  name        = "${local.name}-rds"
  description = "Butterfly RDS: 5432 from the task SG only"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${local.name}-rds" })
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_tasks" {
  security_group_id            = aws_security_group.rds.id
  description                  = "postgres from the tasks"
  referenced_security_group_id = aws_security_group.tasks.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}
