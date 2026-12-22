output "static_nat_ips" {
  description = "Static public IP address(es) to allowlist in the Snowflake Network Policy."
  value       = google_compute_address.nat_ips[*].address
}

output "ilb_ip" {
  description = "Regional Internal Proxy NLB IP address registered in Service Directory."
  value       = google_compute_address.ilb_ip.address
}

output "service_directory_service_name" {
  description = "Full Service Directory resource path for --metadata-service-directory-name."
  value       = google_service_directory_service.snowflake_svc.name
}

output "next_step_create_catalog_command" {
  description = "Run this gcloud command after terraform apply to create the BigLake federated catalog (without refresh first)."
  value       = <<-EOT
    gcloud biglake iceberg catalogs create snowflake_neg_catalog \
      --project=${var.project_id} \
      --primary-location=${var.region} \
      --catalog-type=federated \
      --federated-catalog-type=snowflake \
      --snowflake-account-identifier=${var.snowflake_account_identifier} \
      --snowflake-warehouse=<SNOWFLAKE_DATABASE_NAME> \
      --snowflake-role=<SNOWFLAKE_READER_ROLE> \
      --metadata-service-directory-name=${google_service_directory_service.snowflake_svc.name}
  EOT
}
