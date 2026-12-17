variable "project_id" {
  description = "Existing GCP Project ID where BigQuery and the egress VPC will reside."
  type        = string
}

variable "region" {
  description = "GCP region for the egress VPC, Cloud NAT, Service Directory, and BigLake catalog (should be proximate to Snowflake, e.g., us-east4 for AWS us-east-2)."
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
  default     = "vpc-egress"
}

variable "subnet_cidr" {
  description = "Primary CIDR range for the egress subnet."
  type        = string
  default     = "10.10.0.0/24"
}

variable "ilb_ip" {
  description = "Static internal IP address for the Internal Passthrough NLB (must fall within subnet_cidr)."
  type        = string
  default     = "10.10.0.10"
}

variable "machine_type" {
  description = "Compute Engine machine type for the Nginx L4 passthrough proxy VMs."
  type        = string
  default     = "e2-small"
}

variable "mig_min_replicas" {
  description = "Minimum number of proxy VM replicas in the regional MIG (use >= 2 for HA)."
  type        = number
  default     = 2
}

variable "mig_max_replicas" {
  description = "Maximum number of proxy VM replicas in the regional MIG."
  type        = number
  default     = 4
}

variable "service_directory_namespace" {
  description = "Service Directory namespace ID."
  type        = string
  default     = "lakehouse-egress-ns"
}

variable "service_directory_service" {
  description = "Service Directory service ID."
  type        = string
  default     = "snowflake-svc"
}

variable "enable_apis" {
  description = "Whether Terraform should enable required GCP APIs on the project."
  type        = bool
  default     = true
}
