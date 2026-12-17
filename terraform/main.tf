data "google_project" "current" {
  project_id = var.project_id
}

locals {
  required_apis = var.enable_apis ? toset([
    "compute.googleapis.com",
    "servicedirectory.googleapis.com",
    "biglake.googleapis.com",
    "logging.googleapis.com",
    "iap.googleapis.com",
    "iam.googleapis.com",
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
# 1. VPC, Subnet, Cloud Router, Static External IP, and Cloud NAT
# -----------------------------------------------------------------------------

resource "google_compute_network" "vpc" {
  name                    = var.vpc_name
  project                 = var.project_id
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "subnet" {
  name                     = "subnet-egress"
  project                  = var.project_id
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true
}

resource "google_compute_address" "nat_ip" {
  name         = "nat-egress-ip"
  project      = var.project_id
  region       = var.region
  address_type = "EXTERNAL"
  network_tier = "PREMIUM"

  depends_on = [google_project_service.apis]
}

resource "google_compute_router" "router" {
  name    = "router-egress"
  project = var.project_id
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  name                               = "nat-egress"
  project                            = var.project_id
  region                             = var.region
  router                             = google_compute_router.router.name
  nat_ip_allocate_option             = "MANUAL_ONLY"
  nat_ips                            = [google_compute_address.nat_ip.self_link]
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ALL"
  }
}

# -----------------------------------------------------------------------------
# 2. Least-Privilege Firewall Rules (No 0.0.0.0/0 ingress)
# -----------------------------------------------------------------------------

resource "google_compute_firewall" "allow_health_checks" {
  name          = "allow-hc-egress"
  project       = var.project_id
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["35.191.0.0/16", "130.211.0.0/22"]
  target_tags   = ["egress-proxy"]

  allow {
    protocol = "tcp"
    ports    = ["443", "8080"]
  }
}

resource "google_compute_firewall" "allow_iap_ssh" {
  name          = "allow-iap-ssh"
  project       = var.project_id
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["egress-proxy"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_firewall" "allow_service_directory" {
  name          = "allow-service-directory-egress"
  project       = var.project_id
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = ["35.199.192.0/19"]
  target_tags   = ["egress-proxy"]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# -----------------------------------------------------------------------------
# 3. Dedicated Proxy Service Account & Shielded Nginx MIG (No External IPs)
# -----------------------------------------------------------------------------

resource "google_service_account" "proxy_sa" {
  account_id   = "egress-proxy-sa"
  project      = var.project_id
  display_name = "Lakehouse Egress Proxy MIG Service Account"

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "proxy_sa_logging" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.proxy_sa.email}"
}

resource "google_project_iam_member" "proxy_sa_monitoring" {
  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.proxy_sa.email}"
}

resource "google_compute_instance_template" "proxy" {
  name_prefix  = "egress-proxy-tmpl-"
  project      = var.project_id
  region       = var.region
  machine_type = var.machine_type
  tags         = ["egress-proxy"]

  disk {
    source_image = "debian-cloud/debian-12"
    auto_delete  = true
    boot         = true
  }

  # Private IP only (no access_config block) to comply with vmExternalIpAccess org policy.
  network_interface {
    network    = google_compute_network.vpc.id
    subnetwork = google_compute_subnetwork.subnet.id
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  service_account {
    email  = google_service_account.proxy_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata = {
    enable-oslogin = "TRUE"
    startup-script = templatefile("${path.module}/templates/startup-nginx.sh.tftpl", {
      snowflake_host = local.snowflake_host
    })
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_compute_region_health_check" "proxy_hc" {
  name                = "hc-egress-proxy"
  project             = var.project_id
  region              = var.region
  check_interval_sec  = 5
  timeout_sec         = 3
  healthy_threshold   = 2
  unhealthy_threshold = 3

  http_health_check {
    port         = 8080
    request_path = "/healthz"
  }

  depends_on = [google_project_service.apis]
}

resource "google_compute_region_instance_group_manager" "proxy_mig" {
  name               = "egress-proxy-mig"
  project            = var.project_id
  region             = var.region
  base_instance_name = "egress-proxy"

  version {
    instance_template = google_compute_instance_template.proxy.id
  }

  auto_healing_policies {
    health_check      = google_compute_region_health_check.proxy_hc.id
    initial_delay_sec = 120
  }

  update_policy {
    type                         = "PROACTIVE"
    minimal_action               = "REPLACE"
    max_surge_fixed              = 3
    max_unavailable_fixed        = 0
    instance_redistribution_type = "PROACTIVE"
  }
}

resource "google_compute_region_autoscaler" "proxy_autoscaler" {
  name    = "egress-proxy-autoscaler"
  project = var.project_id
  region  = var.region
  target  = google_compute_region_instance_group_manager.proxy_mig.id

  autoscaling_policy {
    min_replicas    = var.mig_min_replicas
    max_replicas    = var.mig_max_replicas
    cooldown_period = 60

    cpu_utilization {
      target = 0.6
    }
  }
}

# -----------------------------------------------------------------------------
# 4. Internal Regional Passthrough Network Load Balancer (TCP:443)
# -----------------------------------------------------------------------------

resource "google_compute_address" "ilb_ip" {
  name         = "ilb-egress-ip"
  project      = var.project_id
  region       = var.region
  subnetwork   = google_compute_subnetwork.subnet.id
  address_type = "INTERNAL"
  address      = var.ilb_ip
}

resource "google_compute_region_backend_service" "proxy_bs" {
  name                  = "bs-egress-proxy"
  project               = var.project_id
  region                = var.region
  load_balancing_scheme = "INTERNAL"
  protocol              = "TCP"
  health_checks         = [google_compute_region_health_check.proxy_hc.id]

  backend {
    group = google_compute_region_instance_group_manager.proxy_mig.instance_group
  }
}

resource "google_compute_forwarding_rule" "proxy_fr" {
  name                  = "fr-egress-proxy"
  project               = var.project_id
  region                = var.region
  load_balancing_scheme = "INTERNAL"
  ip_protocol           = "TCP"
  ports                 = ["443"]
  network               = google_compute_network.vpc.id
  subnetwork            = google_compute_subnetwork.subnet.id
  ip_address            = google_compute_address.ilb_ip.address
  backend_service       = google_compute_region_backend_service.proxy_bs.id
}

# -----------------------------------------------------------------------------
# 5. Service Directory Registration (for BigLake Private Network Egress)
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
  endpoint_id = "snowflake-ep"
  service     = google_service_directory_service.snowflake_svc.id
  address     = google_compute_address.ilb_ip.address
  port        = 443
  network     = "projects/${data.google_project.current.number}/locations/global/networks/${google_compute_network.vpc.name}"
}
