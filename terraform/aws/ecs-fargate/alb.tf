# ---- load balancer -----------------------------------------------------------

resource "aws_lb" "this" {
  name               = local.name
  internal           = local.alb_internal
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = local.alb_subnet_ids

  idle_timeout               = var.alb_config.idle_timeout
  enable_deletion_protection = var.alb_config.deletion_protection
  drop_invalid_header_fields = true

  tags = local.tags
}

# /readyz does one bounded SELECT 1; a dead worker must not unpublish the web
# tier, so nothing here looks at the task engine. Health checks come from the
# ALB ENIs (inside the VPC CIDR → covered by DATAFOLD_FORWARDED_ALLOW_IPS).
resource "aws_lb_target_group" "server" {
  name        = "${local.name}-server"
  port        = 5000
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = local.vpc_id

  deregistration_delay = var.alb_config.deregistration_delay

  health_check {
    enabled             = true
    path                = "/readyz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = local.tags
}

# :80 is a permanent redirect — there is no plain-HTTP path to the app.
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }

  tags = local.tags
}

# ---- TLS ---------------------------------------------------------------------
#
# Two sources (certificate_config.source): "managed" — ACM requests the
# certificate for the hostname here, validated through a CNAME the caller
# adds to their zone (this module manages no DNS); "imported" — a certificate
# obtained outside Terraform and imported into ACM in the same region. The
# listener only ever sees an ARN.

locals {
  certificate_managed = var.certificate_config.source == "managed"
  certificate_arn     = local.certificate_managed ? aws_acm_certificate.this[0].arn : var.certificate_config.arn

  # The validation CNAME(s), for the `acm_validation` and `dns_records` outputs.
  acm_validation = local.certificate_managed ? [
    for dvo in aws_acm_certificate.this[0].domain_validation_options : {
      name  = dvo.resource_record_name
      type  = dvo.resource_record_type
      value = dvo.resource_record_value
      ttl   = 300
    }
  ] : []
}

resource "aws_acm_certificate" "this" {
  count = local.certificate_managed ? 1 : 0

  domain_name       = var.butterfly_config.hostname
  validation_method = "DNS"

  tags = local.tags

  lifecycle {
    create_before_destroy = true
  }
}

# Blocks until the ACM certificate is ISSUED, i.e. until the validation CNAME
# from the `dns_records` output resolves (the apply pauses here for up to
# validation_timeout; a re-run resumes).
resource "aws_acm_certificate_validation" "this" {
  count = local.certificate_managed ? 1 : 0

  certificate_arn = aws_acm_certificate.this[0].arn

  timeouts {
    create = var.certificate_config.validation_timeout
  }
}

# The only listener that reaches the tasks. With an ACM-requested
# certificate the validation above must complete first; with an imported ARN
# it is created right away.
resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = var.alb_config.ssl_policy
  certificate_arn   = local.certificate_arn

  routing_http_response_strict_transport_security_header_value = var.alb_config.hsts_header

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.server.arn
  }

  tags = local.tags

  depends_on = [aws_acm_certificate_validation.this]
}
