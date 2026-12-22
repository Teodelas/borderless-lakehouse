#!/usr/bin/env bash
# =============================================================================
# GCP Fixed-IP Egress Setup (Zero-VM / Regional Internet NEG Option)
# BigQuery / BigLake -> Regional Internal Proxy NLB -> Regional Internet NEG
#                    -> Cloud NAT (Static IP) -> Snowflake Horizon
#
# Assumes BigQuery already exists in the target GCP project and that
# constraints/compute.disableInternetNetworkEndpointGroup is not enforced.
# =============================================================================
set -euo pipefail

# --- Required Environment Variables ---
: "${PROJECT_ID:?Set PROJECT_ID (e.g. export PROJECT_ID=my-gcp-project)}"
: "${SNOWFLAKE_ACCOUNT_ID:?Set SNOWFLAKE_ACCOUNT_ID in ORGNAME-ACCOUNTNAME format (e.g. MYORG-MYACCT)}"
: "${SNOWFLAKE_DATABASE:?Set SNOWFLAKE_DATABASE (passed to --snowflake-warehouse)}"
: "${SNOWFLAKE_ROLE:?Set SNOWFLAKE_ROLE (e.g. ICEBERG_READER_ROLE)}"

# --- Optional Overrides ---
REGION="${REGION:-us-east4}"
VPC_NAME="${VPC_NAME:-vpc-egress-neg}"
SUBNET_NAME="${SUBNET_NAME:-subnet-egress-neg}"
SUBNET_CIDR="${SUBNET_CIDR:-10.20.0.0/24}"
PROXY_SUBNET_NAME="${PROXY_SUBNET_NAME:-subnet-proxy-only}"
PROXY_SUBNET_CIDR="${PROXY_SUBNET_CIDR:-10.20.1.0/24}"
ILB_IP="${ILB_IP:-10.20.0.10}"
SD_NAMESPACE="${SD_NAMESPACE:-lakehouse-egress-ns}"
SD_SERVICE="${SD_SERVICE:-snowflake-neg-svc}"
CATALOG_NAME="${CATALOG_NAME:-snowflake_neg_catalog}"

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
  --project="${PROJECT_ID}" --quiet

# -----------------------------------------------------------------------------
# 2. VPC, Standard Subnet, Proxy-Only Subnet, Cloud Router, and Cloud NAT
# -----------------------------------------------------------------------------
echo "==> Creating VPC, subnets, Cloud Router, and managed-proxy Cloud NAT..."
gcloud compute networks create "${VPC_NAME}" \
  --project="${PROJECT_ID}" \
  --subnet-mode=custom --quiet

gcloud compute networks subnets create "${SUBNET_NAME}" \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" \
  --range="${SUBNET_CIDR}" \
  --enable-private-ip-google-access --quiet

gcloud compute networks subnets create "${PROXY_SUBNET_NAME}" \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" \
  --range="${PROXY_SUBNET_CIDR}" \
  --purpose=REGIONAL_MANAGED_PROXY \
  --role=ACTIVE --quiet

gcloud compute addresses create nat-neg-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" --quiet

STATIC_NAT_IP="$(gcloud compute addresses describe nat-neg-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --format='value(address)')"

gcloud compute routers create router-egress-neg \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" --quiet

gcloud compute routers nats create nat-egress-neg \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --router=router-egress-neg \
  --endpoint-types=ENDPOINT_TYPE_MANAGED_PROXY_LB \
  --nat-custom-subnet-ip-ranges="${PROXY_SUBNET_NAME}" \
  --nat-external-ip-pool=nat-neg-ip \
  --enable-dynamic-port-allocation \
  --enable-logging --quiet

# -----------------------------------------------------------------------------
# 3. Regional Internet NEG & Regional Internal Proxy NLB (TCP:443)
# -----------------------------------------------------------------------------
echo "==> Creating Regional Internet NEG and Internal Proxy NLB..."
gcloud compute network-endpoint-groups create neg-snowflake-internet \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network="${VPC_NAME}" \
  --network-endpoint-type=internet-fqdn-port --quiet

gcloud compute network-endpoint-groups update neg-snowflake-internet \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --add-endpoint="fqdn=${SNOWFLAKE_HOST},port=443" --quiet

gcloud compute backend-services create bs-neg-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --load-balancing-scheme=INTERNAL_MANAGED \
  --protocol=TCP --quiet

gcloud compute backend-services add-backend bs-neg-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --network-endpoint-group=neg-snowflake-internet \
  --network-endpoint-group-region="${REGION}" --quiet

gcloud compute target-tcp-proxies create tp-neg-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --load-balancing-scheme=INTERNAL_MANAGED \
  --backend-service=bs-neg-proxy \
  --backend-service-region="${REGION}" --quiet

gcloud compute addresses create ilb-neg-ip \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --subnet="${SUBNET_NAME}" \
  --addresses="${ILB_IP}" --quiet

gcloud compute forwarding-rules create fr-neg-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}" \
  --load-balancing-scheme=INTERNAL_MANAGED \
  --network="${VPC_NAME}" \
  --subnet="${SUBNET_NAME}" \
  --address=ilb-neg-ip \
  --ip-protocol=TCP \
  --ports=443 \
  --target-tcp-proxy=tp-neg-proxy \
  --target-tcp-proxy-region="${REGION}" --quiet

# -----------------------------------------------------------------------------
# 4. Service Directory Registration
# -----------------------------------------------------------------------------
echo "==> Registering Internal Proxy NLB in Service Directory..."
gcloud service-directory namespaces create "${SD_NAMESPACE}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" --quiet 2>/dev/null || true

gcloud service-directory services create "${SD_SERVICE}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" \
  --namespace="${SD_NAMESPACE}" --quiet

gcloud service-directory endpoints create snowflake-neg-ep \
  --project="${PROJECT_ID}" \
  --location="${REGION}" \
  --namespace="${SD_NAMESPACE}" \
  --service="${SD_SERVICE}" \
  --address="${ILB_IP}" \
  --port=443 \
  --network="projects/${PROJECT_NUMBER}/locations/global/networks/${VPC_NAME}" --quiet

SD_PATH="projects/${PROJECT_ID}/locations/${REGION}/namespaces/${SD_NAMESPACE}/services/${SD_SERVICE}"

# -----------------------------------------------------------------------------
# 5. Create BigLake Federated Catalog (Without Refresh First) & Bind IAM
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
GCP SETUP COMPLETE (REGIONAL INTERNET NEG OPTION) — NEXT STEPS
=============================================================================
1. Allowlist this static public IP in your Snowflake Network Policy:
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
