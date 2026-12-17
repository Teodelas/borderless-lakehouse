#!/usr/bin/env bash
# =============================================================================
# GCP Fixed-IP Egress Setup for BigQuery / BigLake -> Snowflake Horizon
# Assumes BigQuery already exists in the target GCP project.
# =============================================================================
set -euo pipefail

# --- Required Environment Variables ---
: "${PROJECT_ID:?Set PROJECT_ID (e.g. export PROJECT_ID=my-gcp-project)}"
: "${SNOWFLAKE_ACCOUNT_ID:?Set SNOWFLAKE_ACCOUNT_ID in ORGNAME-ACCOUNTNAME format (e.g. MYORG-MYACCT)}"
: "${SNOWFLAKE_DATABASE:?Set SNOWFLAKE_DATABASE (passed to --snowflake-warehouse)}"
: "${SNOWFLAKE_ROLE:?Set SNOWFLAKE_ROLE (e.g. ICEBERG_READER_ROLE)}"

# --- Optional Overrides ---
REGION="${REGION:-us-east4}"
VPC_NAME="${VPC_NAME:-vpc-egress}"
SUBNET_NAME="${SUBNET_NAME:-subnet-egress}"
SUBNET_CIDR="${SUBNET_CIDR:-10.10.0.0/24}"
ILB_IP="${ILB_IP:-10.10.0.10}"
MACHINE_TYPE="${MACHINE_TYPE:-e2-small}"
MIG_SIZE="${MIG_SIZE:-2}"
SD_NAMESPACE="${SD_NAMESPACE:-lakehouse-egress-ns}"
SD_SERVICE="${SD_SERVICE:-snowflake-svc}"
CATALOG_NAME="${CATALOG_NAME:-snowflake_fixed_ip_catalog}"

SNOWFLAKE_HOST="$(echo "${SNOWFLAKE_ACCOUNT_ID}" | tr '[:upper:]' '[:lower:]').snowflakecomputing.com"
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')"

echo "==> Project: ${PROJECT_ID} (number: ${PROJECT_NUMBER}) | Region: ${REGION}"
echo "==> Target Snowflake Host: ${SNOWFLAKE_HOST}:443"

# -----------------------------------------------------------------------------
# 1. Enable Required APIs
# -----------------------------------------------------------------------------
echo "==> Enabling required GCP APIs..."
gcloud services enable \
  compute.googleapis.com \
  servicedirectory.googleapis.com \
  biglake.googleapis.com \
  logging.googleapis.com \
  iap.googleapis.com \
  iam.googleapis.com \
  --project="${PROJECT_ID}" --quiet

# -----------------------------------------------------------------------------
# 2. VPC, Subnet, Cloud Router, Static External IP, and Cloud NAT
# -----------------------------------------------------------------------------
echo "==> Creating VPC, subnet, Cloud Router, and Cloud NAT..."
gcloud compute networks create "${VPC_NAME}" \
  --project="${PROJECT_ID}" \
  --subnet-mode=custom --quiet

gcloud compute networks subnets create "${SUBNET_NAME}" \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" \
  --range="${SUBNET_CIDR}" \
  --enable-private-ip-google-access --quiet

gcloud compute addresses create nat-egress-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" --quiet

STATIC_NAT_IP="$(gcloud compute addresses describe nat-egress-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --format='value(address)')"

gcloud compute routers create router-egress \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" --quiet

gcloud compute routers nats create nat-egress \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --router=router-egress \
  --nat-all-subnet-ip-ranges \
  --nat-external-ip-pool=nat-egress-ip \
  --enable-logging --quiet

# -----------------------------------------------------------------------------
# 3. Least-Privilege Firewall Rules (No 0.0.0.0/0 Ingress)
# -----------------------------------------------------------------------------
echo "==> Creating least-privilege firewall rules..."
gcloud compute firewall-rules create allow-hc-egress \
  --project="${PROJECT_ID}" \
  --network="${VPC_NAME}" \
  --direction=INGRESS --action=ALLOW \
  --rules=tcp:443,tcp:8080 \
  --source-ranges=35.191.0.0/16,130.211.0.0/22 \
  --target-tags=egress-proxy --quiet

gcloud compute firewall-rules create allow-iap-ssh \
  --project="${PROJECT_ID}" \
  --network="${VPC_NAME}" \
  --direction=INGRESS --action=ALLOW \
  --rules=tcp:22 \
  --source-ranges=35.235.240.0/20 \
  --target-tags=egress-proxy --quiet

gcloud compute firewall-rules create allow-service-directory-egress \
  --project="${PROJECT_ID}" \
  --network="${VPC_NAME}" \
  --direction=INGRESS --action=ALLOW \
  --rules=tcp:443 \
  --source-ranges=35.199.192.0/19 \
  --target-tags=egress-proxy \
  --enable-logging --quiet

# -----------------------------------------------------------------------------
# 4. Dedicated Proxy SA & Shielded Nginx L4 Passthrough MIG (No External IPs)
# -----------------------------------------------------------------------------
echo "==> Creating proxy service account and Nginx L4 passthrough MIG..."
gcloud iam service-accounts create egress-proxy-sa \
  --project="${PROJECT_ID}" \
  --display-name="Lakehouse Egress Proxy MIG SA" --quiet

PROXY_SA="egress-proxy-sa@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${PROXY_SA}" \
  --role="roles/logging.logWriter" --quiet >/dev/null

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${PROXY_SA}" \
  --role="roles/monitoring.metricWriter" --quiet >/dev/null

STARTUP_SCRIPT="$(mktemp)"
trap 'rm -f "${STARTUP_SCRIPT}"' EXIT

cat <<EOF > "${STARTUP_SCRIPT}"
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx libnginx-mod-stream

cat <<'NGINX' > /etc/nginx/nginx.conf
user www-data;
worker_processes auto;
pid /run/nginx.pid;
include /etc/nginx/modules-enabled/*.conf;

events {
    worker_connections 2048;
}

stream {
    resolver 169.254.169.254 valid=60s;
    resolver_timeout 5s;

    map \$ssl_preread_server_name \$sf_backend {
        default ${SNOWFLAKE_HOST}:443;
    }

    server {
        listen 443;
        ssl_preread on;
        proxy_pass \$sf_backend;
        proxy_connect_timeout 10s;
        proxy_timeout 600s;
    }
}

http {
    server {
        listen 8080;
        location /healthz {
            access_log off;
            return 200 "ok\n";
        }
    }
}
NGINX

nginx -t
systemctl enable nginx
systemctl restart nginx
EOF

gcloud compute instance-templates create egress-proxy-tmpl \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --machine-type="${MACHINE_TYPE}" \
  --network="${VPC_NAME}" \
  --subnet="${SUBNET_NAME}" \
  --no-address \
  --tags=egress-proxy \
  --image-family=debian-12 \
  --image-project=debian-cloud \
  --shielded-secure-boot \
  --shielded-vtpm \
  --shielded-integrity-monitoring \
  --service-account="${PROXY_SA}" \
  --scopes=cloud-platform \
  --metadata=enable-oslogin=TRUE \
  --metadata-from-file="startup-script=${STARTUP_SCRIPT}" --quiet

gcloud compute health-checks create http hc-egress-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --port=8080 \
  --request-path=/healthz \
  --check-interval=5s \
  --timeout=3s \
  --healthy-threshold=2 \
  --unhealthy-threshold=3 --quiet

gcloud compute instance-groups managed create egress-proxy-mig \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --template=egress-proxy-tmpl \
  --size="${MIG_SIZE}" --quiet

# -----------------------------------------------------------------------------
# 5. Internal Regional Passthrough NLB & Service Directory
# -----------------------------------------------------------------------------
echo "==> Creating Internal Passthrough NLB and Service Directory endpoint..."
gcloud compute addresses create ilb-egress-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --subnet="${SUBNET_NAME}" \
  --addresses="${ILB_IP}" --quiet

gcloud compute backend-services create bs-egress-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --load-balancing-scheme=INTERNAL \
  --protocol=TCP \
  --health-checks=hc-egress-proxy \
  --health-checks-region="${REGION}" --quiet

gcloud compute backend-services add-backend bs-egress-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --instance-group=egress-proxy-mig \
  --instance-group-region="${REGION}" --quiet

gcloud compute forwarding-rules create fr-egress-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --load-balancing-scheme=INTERNAL \
  --network="${VPC_NAME}" \
  --subnet="${SUBNET_NAME}" \
  --address=ilb-egress-ip \
  --ip-protocol=TCP \
  --ports=443 \
  --backend-service=bs-egress-proxy \
  --backend-service-region="${REGION}" --quiet

gcloud service-directory namespaces create "${SD_NAMESPACE}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" --quiet

gcloud service-directory services create "${SD_SERVICE}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" \
  --namespace="${SD_NAMESPACE}" --quiet

gcloud service-directory endpoints create snowflake-ep \
  --project="${PROJECT_ID}" \
  --location="${REGION}" \
  --namespace="${SD_NAMESPACE}" \
  --service="${SD_SERVICE}" \
  --address="${ILB_IP}" \
  --port=443 \
  --network="projects/${PROJECT_NUMBER}/locations/global/networks/${VPC_NAME}" --quiet

SD_PATH="projects/${PROJECT_ID}/locations/${REGION}/namespaces/${SD_NAMESPACE}/services/${SD_SERVICE}"

# -----------------------------------------------------------------------------
# 6. Create BigLake Federated Catalog (Without Refresh First) & Bind IAM
# -----------------------------------------------------------------------------
echo "==> Creating BigLake federated catalog (background refresh initially disabled)..."
gcloud biglake iceberg catalogs create "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --primary-location="${REGION}" \
  --catalog-type=federated \
  --federated-catalog-type=snowflake \
  --snowflake-account-identifier="${SNOWFLAKE_ACCOUNT_ID}" \
  --snowflake-warehouse="${SNOWFLAKE_DATABASE}" \
  --snowflake-role="${SNOWFLAKE_ROLE}" \
  --metadata-service-directory-name="${SD_PATH}" --quiet

BIGLAKE_SA="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format='value(biglake-service-account)')"

BIGLAKE_SA_ID="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format='value(biglake-service-account-id)')"

echo "==> Granting Service Directory IAM roles to ${BIGLAKE_SA}..."
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.viewer" --quiet >/dev/null

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.pscAuthorizedService" --quiet >/dev/null

cat <<SUMMARY

=============================================================================
GCP SETUP COMPLETE — NEXT STEPS
=============================================================================
1. Allowlist this single static public IP in your Snowflake Network Policy:
     STATIC_NAT_IP = ${STATIC_NAT_IP}/32

2. Configure GCP Workload Identity Federation on your Snowflake service user:
     ALTER USER <SNOWFLAKE_SERVICE_USER>
       SET WORKLOAD_IDENTITY = (TYPE = GCP SUBJECT = '${BIGLAKE_SA_ID}');

3. Once Snowflake is configured, enable background metadata refresh on GCP:
     gcloud biglake iceberg catalogs update ${CATALOG_NAME} \\
       --project=${PROJECT_ID} \\
       --refresh-interval=300s

4. Query from BigQuery (in location ${REGION}):
     SELECT * FROM \`${PROJECT_ID}.${CATALOG_NAME}.<SCHEMA>.<TABLE>\` LIMIT 10;
=============================================================================
SUMMARY
