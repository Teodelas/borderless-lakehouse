variable "project_id" {
  description = "Existing GCP Project ID where BigQuery and the egress VPC will reside."
  type        = string
}

variable "region" {
  description = "GCP region for the egress VPC, Cloud NAT, Regional Internet NEG, Service Directory, and BigLake catalog."
  type        = string
  default     = "us-east4"
}

variable "snowflake_account_identifier" {
  description = "Snowflake account identifier in ORGNAME-ACCOUNTNAME format (e.g., MYORG-MYACCT). Used to construct <account>.snowflakecomputing.com."
  type        = string
}

variable "vpc_name" {
  description = "Name of the isolated egress VPC network."
  type        = string
  default     = "vpc-egress-neg"
}

variable "subnet_cidr" {
  description = "Primary CIDR range for the standard subnet hosting the Internal Proxy NLB forwarding rule."
  type        = string
  default     = "10.20.0.0/24"
}

variable "proxy_only_subnet_cidr" {
  description = "CIDR range for the REGIONAL_MANAGED_PROXY proxy-only subnet (minimum /26, recommended /24)."
  type        = string
  default     = "10.20.1.0/24"
}

variable "ilb_ip" {
  description = "Static internal IP address for the Regional Internal Proxy NLB forwarding rule (must fall within subnet_cidr)."
  type        = string
  default     = "10.20.0.10"
}

variable "nat_ip_count" {
  description = "Number of static external NAT IP addresses to reserve for the managed proxy Cloud NAT gateway (1 for low-volume/POC, 2-4 recommended for production HA)."
  type        = number
  default     = 1
}

variable "service_directory_namespace" {
  description = "Service Directory namespace ID."
  type        = string
  default     = "lakehouse-egress-ns"
}

variable "service_directory_service" {
  description = "Service Directory service ID."
  type        = string
  default     = "snowflake-neg-svc"
}

variable "enable_apis" {
  description = "Whether Terraform should enable required GCP APIs on the project."
  type        = bool
  default     = true
}
