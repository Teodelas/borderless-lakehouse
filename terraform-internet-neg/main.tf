data "google_project" "current" {
  project_id = var.project_id
}

locals {
  required_apis = var.enable_apis ? toset([
    "compute.googleapis.com",
    "servicedirectory.googleapis.com",
    "biglake.googleapis.com",
    "logging.googleapis.com",
  ]) : toset([])

  snowflake_host = "${lower(var.snowflake_account_identifier)}.snowflakecomputing.com"
}

resource "google_project_service" "apis" {
  for_each           = local.required_apis
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# -----------------------------------------------------------------------------
# 1. VPC, Standard Subnet, Proxy-Only Subnet, Cloud Router, and Cloud NAT
# -----------------------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = var.vpc_name
  project                 = var.project_id
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "subnet" {
  name                     = "subnet-egress-neg"
  project                  = var.project_id
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true
}

resource "google_compute_subnetwork" "proxy_only" {
  name          = "subnet-proxy-only"
  project       = var.project_id
  region        = var.region
  network       = google_compute_network.vpc.id
  ip_cidr_range = var.proxy_only_subnet_cidr
  purpose       = "REGIONAL_MANAGED_PROXY"
  role          = "ACTIVE"
}

resource "google_compute_address" "nat_ips" {
  count        = var.nat_ip_count
  name         = "nat-neg-ip-${count.index + 1}"
  project      = var.project_id
  region       = var.region
  address_type = "EXTERNAL"
  network_tier = "PREMIUM"

  depends_on = [google_project_service.apis]
}

resource "google_compute_router" "router" {
  name    = "router-egress-neg"
  project = var.project_id
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "nat-egress-neg"
  project                            = var.project_id
  region                             = var.region
  router                             = google_compute_router.router.name
  endpoint_types                     = ["ENDPOINT_TYPE_MANAGED_PROXY_LB"]
  nat_ip_allocate_option             = "MANUAL_ONLY"
  nat_ips                            = google_compute_address.nat_ips[*].self_link
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"
  enable_dynamic_port_allocation     = true

  subnetwork {
    name                    = google_compute_subnetwork.proxy_only.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  log_config {
    enable = true
    filter = "ALL"
  }
}

# -----------------------------------------------------------------------------
# 2. Regional Internet NEG (INTERNET_FQDN_PORT -> Snowflake:443)
# Note: Requires constraints/compute.disableInternetNetworkEndpointGroup to be disabled.
# -----------------------------------------------------------------------------

resource "google_compute_region_network_endpoint_group" "snowflake_neg" {
  name                  = "neg-snowflake-internet"
  project               = var.project_id
  region                = var.region
  network               = google_compute_network.vpc.id
  network_endpoint_type = "INTERNET_FQDN_PORT"
}

resource "google_compute_region_network_endpoint" "snowflake_endpoint" {
  region_network_endpoint_group = google_compute_region_network_endpoint_group.snowflake_neg.name
  project                       = var.project_id
  region                        = var.region
  fqdn                          = local.snowflake_host
  port                          = 443
}

# -----------------------------------------------------------------------------
# 3. Regional Internal Proxy Network Load Balancer (INTERNAL_MANAGED, TCP:443)
# -----------------------------------------------------------------------------

resource "google_compute_address" "ilb_ip" {
  name         = "ilb-neg-ip"
  project      = var.project_id
  region       = var.region
  subnetwork   = google_compute_subnetwork.subnet.id
  address_type = "INTERNAL"
  address      = var.ilb_ip
}

resource "google_compute_region_backend_service" "proxy_bs" {
  name                  = "bs-neg-proxy"
  project               = var.project_id
  region                = var.region
  load_balancing_scheme = "INTERNAL_MANAGED"
  protocol              = "TCP"

  backend {
    group = google_compute_region_network_endpoint_group.snowflake_neg.id
  }
}

resource "google_compute_region_target_tcp_proxy" "proxy_tcp" {
  name                  = "tp-neg-proxy"
  project               = var.project_id
  region                = var.region
  load_balancing_scheme = "INTERNAL_MANAGED"
  backend_service       = google_compute_region_backend_service.proxy_bs.id
}

resource "google_compute_forwarding_rule" "proxy_fr" {
  name                  = "fr-neg-proxy"
  project               = var.project_id
  region                = var.region
  load_balancing_scheme = "INTERNAL_MANAGED"
  ip_protocol           = "TCP"
  port_range            = "443"
  network               = google_compute_network.vpc.id
  subnetwork            = google_compute_subnetwork.subnet.id
  ip_address            = google_compute_address.ilb_ip.address
  target                = google_compute_region_target_tcp_proxy.proxy_tcp.id

  depends_on = [google_compute_subnetwork.proxy_only]
}

# -----------------------------------------------------------------------------
# 4. Service Directory Registration (for BigLake Private Network Egress)
# -----------------------------------------------------------------------------

resource "google_service_directory_namespace" "egress_ns" {
  namespace_id = var.service_directory_namespace
  project      = var.project_id
  location     = var.region

  depends_on = [google_project_service.apis]
}

resource "google_service_directory_service" "snowflake_svc" {
  service_id = var.service_directory_service
  parent     = google_service_directory_namespace.egress_ns.id
}

resource "google_service_directory_endpoint" "snowflake_ep" {
  endpoint_id = "snowflake-neg-ep"
  service     = google_service_directory_service.snowflake_svc.id
  address     = google_compute_address.ilb_ip.address
  port        = 443
  network     = "projects/${data.google_project.current.number}/locations/global/networks/${google_compute_network.vpc.name}"
}
