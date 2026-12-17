# GCP Setup Guide: Fixed-IP Egress for BigQuery / BigLake to Snowflake Horizon

This package provides both **Terraform** and **`gcloud` CLI** assets to configure **single static public IP egress** on Google Cloud for **BigLake Federated Catalogs** connecting to **Snowflake Horizon** over the public internet.

It assumes **BigQuery already exists** in your target GCP project and follows enterprise security / organization-policy best practices:
- **No VM External IPs** (`compute.vmExternalIpAccess` compliant)
- **Shielded VMs** (Secure Boot, vTPM, Integrity Monitoring) & **OS Login**
- **No Service Account Keys** (`iam.disableServiceAccountKeyCreation` compliant)
- **Least-Privilege Firewalls** (no `0.0.0.0/0` ingress rules; only GCP health checks, IAP SSH, and Google-managed Service Directory private network access `35.199.192.0/19`)
- **Zero TLS Termination** (Layer-4 TCP/SNI passthrough via Nginx `stream` + `ssl_preread`)

---

## Architecture

```mermaid
flowchart TD
    subgraph GCP["1. Google-Managed Control & Query Plane"]
        direction LR
        BQ["BigQuery\nSQL Engine"] --> BL["BigLake Federated Catalog\n(Snowflake Horizon)"]
        BL -.->|"Lookup"| SD["Service Directory\n(snowflake-svc)"]
    end

    subgraph VPC["2. Customer VPC: vpc-egress (10.10.0.0/24)"]
        direction TB
        ILB["Internal Passthrough NLB\n10.10.0.10:443 (TCP)"]
        MIG["Shielded Nginx MIG\nPrivate IPs Only\nL4 TLS Passthrough"]
        NAT["Cloud Router + Cloud NAT\nSingle Static Public IP"]
        ILB --> MIG --> NAT
    end

    subgraph SF["3. Snowflake Account"]
        direction TB
        NP["Snowflake Network Policy\nAllow ONLY STATIC_NAT_IP/32"]
        USER["Service User\nGCP Workload Identity (WIF)"]
        TBL["Iceberg Tables"]
        NP --> USER --> TBL
    end

    BL ==>|"Service Directory Private Access (35.199.192.0/19)"| ILB
    NAT ==>|"Public Internet from STATIC_NAT_IP"| NP
```

---

## Prerequisites

1. An existing GCP project with **BigQuery** already enabled.
2. IAM permissions to enable APIs, create VPC/Compute/Service Directory/BigLake resources, and grant project IAM bindings (`roles/servicedirectory.viewer`, `roles/servicedirectory.pscAuthorizedService`, `roles/logging.logWriter`, `roles/monitoring.metricWriter`).
3. Tools installed locally:
   - `gcloud` CLI (v500+ with `biglake iceberg catalogs` support)
   - `terraform` (>= 1.5.0) if using Option A
4. Target Snowflake details:
   - **Account Identifier** in `ORGNAME-ACCOUNTNAME` format (e.g., `MYORG-MYACCT`)
   - **Database name** (passed to `--snowflake-warehouse`) and **Role** with `SELECT` on the Iceberg tables
   - **Region pairing:** Choose a GCP region proximate to your Snowflake region (e.g., `us-east4` for Snowflake `AWS_US_EAST_2` or `AWS_US_EAST_1`).

---

## Option A: Terraform Deployment (Recommended)

The Terraform module in [`terraform/`](terraform/) provisions the VPC, subnet, Cloud Router, Cloud NAT with a static IP, least-privilege firewalls, Shielded Nginx L4 proxy MIG + autoscaler, Internal Passthrough NLB, and Service Directory endpoint.

### 1. Configure Variables
```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
```

Edit `terraform.tfvars` with your values:
```hcl
project_id                   = "my-gcp-project-id"
region                       = "us-east4"
snowflake_account_identifier = "MYORG-MYACCT"
```

### 2. Deploy the Egress Infrastructure
```bash
terraform init
terraform plan
terraform apply
```

Note the outputs printed by Terraform:
- `static_nat_ip` — the single static public IP to allowlist in Snowflake (`<STATIC_NAT_IP>/32`).
- `service_directory_service_name` — full Service Directory path for BigLake.
- `next_step_create_catalog_command` — ready-to-run `gcloud` command for Step 3.

### 3. Create the BigLake Federated Catalog (Without Refresh First)
Create the catalog with background refresh initially disabled so you can complete IAM and Snowflake Workload Identity Federation before the first sync:

```bash
export PROJECT_ID="my-gcp-project-id"
export REGION="us-east4"
export CATALOG_NAME="snowflake_fixed_ip_catalog"
export SNOWFLAKE_ACCOUNT_ID="MYORG-MYACCT"
export SNOWFLAKE_DATABASE="DEMO_DB"
export SNOWFLAKE_ROLE="ICEBERG_READER_ROLE"
export SD_PATH="$(terraform output -raw service_directory_service_name)"

gcloud biglake iceberg catalogs create "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --primary-location="${REGION}" \
  --catalog-type=federated \
  --federated-catalog-type=snowflake \
  --snowflake-account-identifier="${SNOWFLAKE_ACCOUNT_ID}" \
  --snowflake-warehouse="${SNOWFLAKE_DATABASE}" \
  --snowflake-role="${SNOWFLAKE_ROLE}" \
  --metadata-service-directory-name="${SD_PATH}"
```

### 4. Grant Service Directory IAM to the Per-Catalog BigLake Service Account
Extract the per-catalog service account and its unique ID:

```bash
BIGLAKE_SA="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format='value(biglake-service-account)')"

BIGLAKE_SA_ID="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format='value(biglake-service-account-id)')"

echo "BigLake SA:    ${BIGLAKE_SA}"
echo "BigLake SA ID: ${BIGLAKE_SA_ID}"

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.viewer"

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.pscAuthorizedService"
```

### 5. Complete Snowflake Binding & Enable Background Refresh
1. In Snowflake, allowlist `<STATIC_NAT_IP>/32` in the network policy applied to your service user, and bind `BIGLAKE_SA_ID` via GCP Workload Identity Federation:
   ```sql
   ALTER USER <SNOWFLAKE_SERVICE_USER>
     SET WORKLOAD_IDENTITY = (TYPE = GCP SUBJECT = '<BIGLAKE_SA_ID>');
   ```
2. Back on GCP, enable metadata refresh (`300s` is the minimum interval):
   ```bash
   gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
     --project="${PROJECT_ID}" \
     --refresh-interval=300s
   ```

---

## Option B: `gcloud` CLI Deployment

An end-to-end, parameterized script is provided in [`gcloud/deploy.sh`](gcloud/deploy.sh).

### Run the Script
```bash
export PROJECT_ID="my-gcp-project-id"
export REGION="us-east4"
export SNOWFLAKE_ACCOUNT_ID="MYORG-MYACCT"
export SNOWFLAKE_DATABASE="DEMO_DB"
export SNOWFLAKE_ROLE="ICEBERG_READER_ROLE"

chmod +x gcloud/deploy.sh
./gcloud/deploy.sh
```

The script automatically:
1. Enables required APIs (`compute`, `servicedirectory`, `biglake`, `logging`, `iap`, `iam`).
2. Provisions `vpc-egress`, `subnet-egress`, `router-egress`, `nat-egress` with a static external IP, and least-privilege firewall rules.
3. Deploys a Shielded Nginx L4 TLS passthrough MIG (`--no-address`, OS Login enabled) behind an Internal Passthrough NLB (`10.10.0.10:443`) and registers it in Service Directory.
4. Creates the BigLake federated catalog (without `--refresh-interval`) and grants `roles/servicedirectory.viewer` and `roles/servicedirectory.pscAuthorizedService` to the per-catalog BigLake service account.
5. Prints the `STATIC_NAT_IP`, `BIGLAKE_SA_ID`, and the exact command to enable `--refresh-interval=300s` once Snowflake WIF and the Network Policy are in place.

---

## Validation

### 1. Verify Proxy Backend Health
```bash
gcloud compute backend-services get-health bs-egress-proxy \
  --project="${PROJECT_ID}" \
  --region="${REGION}"
```
Confirm all instances report `healthState: HEALTHY`.

### 2. Verify Catalog Sync & Tables
```bash
gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format="json(federated-catalog-options.refresh-status)"

gcloud biglake iceberg tables list \
  --project="${PROJECT_ID}" \
  --catalog="${CATALOG_NAME}" \
  --namespace="<SNOWFLAKE_SCHEMA>"
```

### 3. Query from BigQuery
Run the query in the **same region** as the catalog (`--location="${REGION}"`):
```bash
bq query \
  --project_id="${PROJECT_ID}" \
  --location="${REGION}" \
  --use_legacy_sql=false \
  "SELECT * FROM \`${PROJECT_ID}.${CATALOG_NAME}.<SNOWFLAKE_SCHEMA>.<TABLE>\` LIMIT 10"
```

### 4. Verify Static Egress IP in Cloud NAT Logs
```bash
gcloud logging read "resource.type=nat_gateway" \
  --project="${PROJECT_ID}" \
  --limit=5 \
  --format="table(timestamp,jsonPayload.connection.src_ip,jsonPayload.connection.nat_ip,jsonPayload.connection.dest_ip,jsonPayload.connection.dest_port)"
```
Confirm `nat_ip` matches your reserved `STATIC_NAT_IP` on outbound TCP `443` connections to Snowflake.
