# ---- VPC ---------------------------------------------------------------------
#
# One custom-mode VPC, one regional subnet. Cloud Run reaches it with Direct
# VPC egress (a network interface per instance in this subnet — no
# Serverless VPC Access connector to size or pay for); Private Google Access
# lets `ALL_TRAFFIC` egress still reach Artifact Registry, Secret Manager and
# Cloud Logging over Google's network.

resource "google_compute_network" "this" {
  project                 = local.project
  name                    = local.name
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.this]
}

resource "google_compute_subnetwork" "this" {
  project                  = local.project
  name                     = local.name
  region                   = local.region
  network                  = google_compute_network.this.id
  ip_cidr_range            = var.network_config.subnet_cidr
  private_ip_google_access = true
}

# ---- Private Service Access (Cloud SQL private IP) ---------------------------
#
# Cloud SQL lives in a Google-managed producer VPC peered to ours; the
# instance's private IP comes out of this allocated range.

resource "google_compute_global_address" "psa" {
  project       = local.project
  name          = "${local.name}-psa"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  address       = cidrhost(var.network_config.psa_cidr, 0)
  prefix_length = tonumber(split("/", var.network_config.psa_cidr)[1])
  network       = google_compute_network.this.id
  labels        = var.labels
}

resource "google_service_networking_connection" "psa" {
  network                 = google_compute_network.this.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.psa.name]

  depends_on = [google_project_service.this]
}

# ---- egress: Cloud Router + Cloud NAT ----------------------------------------
#
# Direct VPC egress instances have no external IP. With a static NAT address
# every outbound connection (data warehouses, git hosts, LLM APIs) comes from
# one IP that can be allow-listed on the other side.

resource "google_compute_router" "this" {
  project = local.project
  name    = local.name
  region  = local.region
  network = google_compute_network.this.id
}

resource "google_compute_address" "nat" {
  count = var.network_config.nat_static_ip ? 1 : 0

  project      = local.project
  name         = "${local.name}-nat"
  region       = local.region
  address_type = "EXTERNAL"
  labels       = var.labels
}

resource "google_compute_router_nat" "this" {
  project = local.project
  name    = local.name
  router  = google_compute_router.this.name
  region  = local.region

  nat_ip_allocate_option = var.network_config.nat_static_ip ? "MANUAL_ONLY" : "AUTO_ONLY"
  nat_ips                = google_compute_address.nat[*].self_link

  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"
  subnetwork {
    name                    = google_compute_subnetwork.this.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  log_config {
    enable = true
    filter = var.network_config.nat_log_filter
  }
}
