# ---- global external Application Load Balancer -------------------------------
#
# Static IPv4 → :443 HTTPS proxy → URL map → backend service → serverless NEG
# → <name>-server. :80 is a separate, redirect-only URL map (301 to
# https); no forwarding rule ever reaches the NEG over plain HTTP. The whole
# chain exists from phase 1 (so the IP is known for the DNS record and the
# managed certificate can start provisioning); the NEG and the backend
# attachment appear with the service (create_services). Until then the
# backend service has no backends and the LB answers 502.

resource "google_compute_global_address" "lb" {
  project    = local.project
  name       = "${local.name}-lb"
  ip_version = "IPV4"
  labels     = var.labels

  depends_on = [google_project_service.this]
}

resource "google_compute_region_network_endpoint_group" "server" {
  count = var.butterfly_config.create_services ? 1 : 0

  project               = local.project
  name                  = "${local.name}-server"
  region                = local.region
  network_endpoint_type = "SERVERLESS"

  cloud_run {
    service = google_cloud_run_v2_service.server[0].name
  }
}

resource "google_compute_backend_service" "server" {
  project               = local.project
  name                  = "${local.name}-server"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  protocol              = "HTTP"

  dynamic "backend" {
    for_each = google_compute_region_network_endpoint_group.server
    content {
      group = backend.value.id
    }
  }

  log_config {
    enable      = true
    sample_rate = var.lb_config.log_sample_rate
  }

  depends_on = [google_project_service.this]
}

resource "google_compute_url_map" "https" {
  project         = local.project
  name            = "${local.name}-https"
  default_service = google_compute_backend_service.server.id
}

# :80 — permanent redirect to https, nothing else. There is no plain-HTTP
# path to the app.
resource "google_compute_url_map" "redirect" {
  project = local.project
  name    = "${local.name}-redirect"

  default_url_redirect {
    https_redirect         = true
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
    strip_query            = false
  }
}

# ---- TLS ---------------------------------------------------------------------
#
# Two sources (certificate_config.source): "managed" — a Google-managed
# certificate for the hostname, created here, provisioned once the A record
# the caller creates resolves to the LB IP (this module manages no DNS);
# "imported" — a certificate obtained outside Terraform and uploaded as a
# global compute ssl-certificate in this project (README → "Operations").
# The proxy only ever sees a self link.

locals {
  certificate_managed   = var.certificate_config.source == "managed"
  certificate_self_link = local.certificate_managed ? google_compute_managed_ssl_certificate.this[0].id : data.google_compute_ssl_certificate.imported[0].id
  certificate_name      = local.certificate_managed ? google_compute_managed_ssl_certificate.this[0].name : data.google_compute_ssl_certificate.imported[0].name
}

resource "google_compute_managed_ssl_certificate" "this" {
  count = local.certificate_managed ? 1 : 0

  project = local.project
  # Certificate names are ≤ 63 characters.
  name = trimsuffix(substr("${local.name}-${replace(var.butterfly_config.hostname, ".", "-")}", 0, 63), "-")

  managed {
    domains = [var.butterfly_config.hostname]
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [google_project_service.this]
}

data "google_compute_ssl_certificate" "imported" {
  count = local.certificate_managed ? 0 : 1

  project = local.project
  name    = var.certificate_config.name
}

resource "google_compute_ssl_policy" "this" {
  project         = local.project
  name            = local.name
  profile         = var.lb_config.ssl_policy_profile
  min_tls_version = var.lb_config.ssl_policy_min_tls

  depends_on = [google_project_service.this]
}

# The only proxy that reaches the backend.
resource "google_compute_target_https_proxy" "this" {
  project          = local.project
  name             = "${local.name}-https"
  url_map          = google_compute_url_map.https.id
  ssl_certificates = [local.certificate_self_link]
  ssl_policy       = google_compute_ssl_policy.this.id
}

resource "google_compute_target_http_proxy" "redirect" {
  project = local.project
  name    = "${local.name}-redirect"
  url_map = google_compute_url_map.redirect.id
}

resource "google_compute_global_forwarding_rule" "https" {
  project               = local.project
  name                  = "${local.name}-https"
  ip_address            = google_compute_global_address.lb.id
  ip_protocol           = "TCP"
  port_range            = "443"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  target                = google_compute_target_https_proxy.this.id
  labels                = var.labels
}

resource "google_compute_global_forwarding_rule" "http" {
  project               = local.project
  name                  = "${local.name}-http"
  ip_address            = google_compute_global_address.lb.id
  ip_protocol           = "TCP"
  port_range            = "80"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  target                = google_compute_target_http_proxy.redirect.id
  labels                = var.labels
}
