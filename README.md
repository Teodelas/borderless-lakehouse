# GCP Setup Guide: Fixed-IP Egress for BigQuery / BigLake to Snowflake Horizon

This repository provides **Terraform** and **`gcloud` CLI** deployment assets to configure **static public IP egress** on Google Cloud for **BigLake Federated Catalogs** connecting to **Snowflake Horizon** over the public internet.

It assumes **BigQuery already exists** in your target GCP project and provides **two verified architecture options**:

| | Option 1: Regional Internet NEG (Zero-VM / Serverless) | Option 2: Internal Passthrough NLB + Shielded Nginx MIG |
|---|---|---|
| **Assets** | [`terraform-internet-neg/`](terraform-internet-neg/) & [`gcloud/deploy-internet-neg.sh`](gcloud/deploy-internet-neg.sh) | [`terraform/`](terraform/) & [`gcloud/deploy.sh`](gcloud/deploy.sh) |
| **Proxy Layer** | Google-managed Envoy via Regional Internal Proxy NLB (`INTERNAL_MANAGED`, TCP) + Regional Internet NEG (`INTERNET_FQDN_PORT`) | Self-managed Shielded Debian/Nginx MIG (`--no-address`, L4 `ssl_preread`) behind Internal Passthrough NLB (`INTERNAL`, TCP) |
| **Cloud NAT Mode** | `ENDPOINT_TYPE_MANAGED_PROXY_LB` (dedicated to proxy-only subnet; supports 1 static IP for low-volume or 2–4 static IPs for HA) | `ENDPOINT_TYPE_VM` (standard VM NAT; 2+ VMs easily share 1 single static IP) |
| **Ops / Patching** | **None** (no VMs, no OS patching, no SSH) | Minimal (Managed Instance Group auto-healing + OS updates) |
| **Org Policy Note** | Requires `constraints/compute.disableInternetNetworkEndpointGroup` **disabled** | Works out-of-the-box even when `disableInternetNetworkEndpointGroup` is **enforced** |
| **TLS Handling** | TCP proxy — Snowflake TLS certificate passes through untouched | L4 TCP/SNI passthrough — Snowflake TLS certificate passes through untouched |

> Looking to demo or validate an existing deployment from BigQuery Studio? See **[BIGQUERY_TEST_WALKTHROUGH.md](BIGQUERY_TEST_WALKTHROUGH.md)**.

---

## Architecture Diagrams

### Option 1: Regional Internal Proxy NLB + Regional Internet NEG (Zero-VM)

```mermaid
flowchart TD
    subgraph GCP["1. Google-Managed Control & Query Plane"]
        direction LR
        BQ["BigQuery\nSQL Engine"] --> BL["BigLake Federated Catalog\n(Snowflake Horizon)"]
        BL -.->|"Lookup"| SD["Service Directory\n(snowflake-neg-svc)"]
    end

    subgraph VPC["2. Customer VPC: vpc-egress-neg"]
        direction TB
        ILB["Regional Internal Proxy NLB\n10.20.0.10:443 (INTERNAL_MANAGED, TCP)"]
        NEG["Regional Internet NEG\nINTERNET_FQDN_PORT -> Snowflake:443"]
        NAT["Cloud NAT (ENDPOINT_TYPE_MANAGED_PROXY_LB)\nProxy-Only Subnet -> Static Public IP(s)"]
        ILB --> NEG --> NAT
    end

    subgraph SF["3. Snowflake Account"]
        direction TB
        NP["Snowflake Network Policy\nAllow ONLY STATIC_NAT_IP/32"]
        USER["Service User\nGCP Workload Identity (WIF)"]
        TBL["Iceberg Tables"]
        NP --> USER --> TBL
    end

    BL ==>|"Service Directory Private Access"| ILB
    NAT ==>|"Public Internet from STATIC_NAT_IP"| NP
```

### Option 2: Internal Passthrough NLB + Shielded Nginx MIG (VM-Based)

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
        MIG["Shielded Nginx MIG\nPrivate IPs Only (--no-address)\nL4 TLS Passthrough"]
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
2. IAM permissions to enable APIs, create VPC/Compute/Service Directory/BigLake resources, and grant project IAM bindings (`roles/servicedirectory.viewer`, `roles/servicedirectory.pscAuthorizedService`, and for Option 2: `roles/logging.logWriter`, `roles/monitoring.metricWriter`).
3. Tools installed locally:
   - `gcloud` CLI (v500+ with `biglake iceberg catalogs` support)
   - `terraform` (>= 1.5.0) if using Terraform
4. Target Snowflake details:
   - **Account Identifier** in `ORGNAME-ACCOUNTNAME` format (e.g., `MYORG-MYACCT`)
   - **Database name** (passed to `--snowflake-warehouse`) and **Role** with `SELECT` on the Iceberg tables
   - **Region pairing:** Choose a GCP region proximate to your Snowflake region (e.g., `us-east4` for Snowflake `AWS_US_EAST_2` or `AWS_US_EAST_1`).

---

## Option 1 Deployment: Regional Internet NEG (Zero-VM)

### Via Terraform (`terraform-internet-neg/`)
```bash
cd terraform-internet-neg
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with your project_id, region, and snowflake_account_identifier

terraform init
terraform plan
terraform apply
```
After `terraform apply`, run the `gcloud biglake iceberg catalogs create` command printed in `next_step_create_catalog_command`, grant `roles/servicedirectory.viewer` and `roles/servicedirectory.pscAuthorizedService` to the catalog's BigLake SA, bind the SA ID in Snowflake WIF + allowlist `static_nat_ips`, and enable `--refresh-interval=300s`.

### Via `gcloud` CLI (`gcloud/deploy-internet-neg.sh`)
```bash
export PROJECT_ID="my-gcp-project-id"
export REGION="us-east4"
export SNOWFLAKE_ACCOUNT_ID="MYORG-MYACCT"
export SNOWFLAKE_DATABASE="DEMO_DB"
export SNOWFLAKE_ROLE="ICEBERG_READER_ROLE"

chmod +x gcloud/deploy-internet-neg.sh
./gcloud/deploy-internet-neg.sh
```

---

## Option 2 Deployment: Internal Passthrough NLB + Shielded Nginx MIG

### Via Terraform (`terraform/`)
```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with your project_id, region, and snowflake_account_identifier

terraform init
terraform plan
terraform apply
```
After `terraform apply`, follow the printed `next_step_create_catalog_command` output to create the BigLake catalog, grant Service Directory IAM roles, configure Snowflake WIF + Network Policy with `static_nat_ip`, and enable `--refresh-interval=300s`.

### Via `gcloud` CLI (`gcloud/deploy.sh`)
```bash
export PROJECT_ID="my-gcp-project-id"
export REGION="us-east4"
export SNOWFLAKE_ACCOUNT_ID="MYORG-MYACCT"
export SNOWFLAKE_DATABASE="DEMO_DB"
export SNOWFLAKE_ROLE="ICEBERG_READER_ROLE"

chmod +x gcloud/deploy.sh
./gcloud/deploy.sh
```

---

## BigLake Catalog & IAM Binding Steps (After Terraform Apply)

For **either** Terraform option:

```bash
export PROJECT_ID="my-gcp-project-id"
export REGION="us-east4"
export CATALOG_NAME="snowflake_fixed_ip_catalog"
export SNOWFLAKE_ACCOUNT_ID="MYORG-MYACCT"
export SNOWFLAKE_DATABASE="DEMO_DB"
export SNOWFLAKE_ROLE="ICEBERG_READER_ROLE"
export SD_PATH="$(terraform output -raw service_directory_service_name)"

# 1. Create catalog without refresh first
gcloud biglake iceberg catalogs create "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --primary-location="${REGION}" \
  --catalog-type=federated \
  --federated-catalog-type=snowflake \
  --snowflake-account-identifier="${SNOWFLAKE_ACCOUNT_ID}" \
  --snowflake-warehouse="${SNOWFLAKE_DATABASE}" \
  --snowflake-role="${SNOWFLAKE_ROLE}" \
  --metadata-service-directory-name="${SD_PATH}"

# 2. Extract per-catalog BigLake SA & unique ID
BIGLAKE_SA="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" --format='value(biglake-service-account)')"
BIGLAKE_SA_ID="$(gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" --format='value(biglake-service-account-id)')"

# 3. Grant Service Directory permissions
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.viewer"

gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BIGLAKE_SA}" \
  --role="roles/servicedirectory.pscAuthorizedService"

# 4. After configuring Snowflake WIF (SUBJECT = BIGLAKE_SA_ID) and Network Policy (STATIC_NAT_IP/32), enable refresh:
gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --refresh-interval=300s
```

---

## Testing & Verification from BigQuery

See **[BIGQUERY_TEST_WALKTHROUGH.md](BIGQUERY_TEST_WALKTHROUGH.md)** for the full step-by-step walkthrough covering BigQuery Studio UI queries, `bq` CLI commands, Cloud NAT log verification, Snowflake `LOGIN_HISTORY` verification, and optional negative/freshness tests.
