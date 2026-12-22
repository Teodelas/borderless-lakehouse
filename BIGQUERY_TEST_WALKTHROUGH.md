# Walkthrough: Testing Fixed-IP Snowflake Federation from BigQuery

Use this guide to demonstrate and verify end-to-end **BigQuery → BigLake Federated Catalog → Fixed-IP Cloud NAT → Snowflake Horizon** connectivity directly from the **BigQuery Studio UI** or the **`bq` CLI**.

---

## Prerequisites
Before running the test:
1. You have deployed either:
   - **Option 1 (Zero-VM):** Regional Internal Proxy NLB + Regional Internet NEG (`terraform-internet-neg/` or `gcloud/deploy-internet-neg.sh`), **or**
   - **Option 2 (VM-Based):** Internal Passthrough NLB + Shielded Nginx MIG (`terraform/` or `gcloud/deploy.sh`).
2. Your Snowflake service user has:
   - GCP Workload Identity Federation (`WORKLOAD_IDENTITY = (TYPE = GCP SUBJECT = '<BIGLAKE_SA_ID>')`)
   - A Network Policy allowing **only** `<STATIC_NAT_IP>/32`
3. Background refresh (`--refresh-interval=300s`) is enabled on the BigLake catalog and has completed its first sync.

---

## Step 1: Confirm the Catalog Synced (CLI)

Verify that BigLake successfully connected to Snowflake through your static NAT IP and synced your Iceberg namespaces and tables:

```bash
export PROJECT_ID="<YOUR_PROJECT_ID>"
export REGION="us-east4"
export CATALOG_NAME="<YOUR_CATALOG_NAME>"   # e.g. snowflake_neg_catalog or snowflake_fixed_ip_catalog
export SNOWFLAKE_SCHEMA="<YOUR_SCHEMA>"     # e.g. DEMO_NS

# 1. Check catalog refresh status
gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format="json(federated-catalog-options.metadata-service-directory-name,federated-catalog-options.refresh-status)"

# 2. List synced Iceberg tables
gcloud biglake iceberg tables list \
  --project="${PROJECT_ID}" \
  --catalog="${CATALOG_NAME}" \
  --namespace="${SNOWFLAKE_SCHEMA}"
```

Expected: `refresh-status` shows `"Refresh completed."` (or no error), and `tables list` returns your Snowflake Iceberg tables.

---

## Step 2: Query Snowflake Iceberg Tables from BigQuery

### Option A: BigQuery Studio (Google Cloud Console UI)
1. Open **BigQuery Studio** in the Google Cloud Console for `<YOUR_PROJECT_ID>`.
2. Click **More → Query settings** and set **Data location** to match your BigLake catalog's primary location (for example, `us-east4`).
   > **Important:** Federated catalog queries must run in the exact same region as the BigLake catalog (`--primary-location`).
3. Run a SQL query using the 4-part federated table identifier `` `<PROJECT_ID>.<CATALOG_NAME>.<SCHEMA>.<TABLE>` ``:
   ```sql
   SELECT *
   FROM `<YOUR_PROJECT_ID>.<YOUR_CATALOG_NAME>.<YOUR_SCHEMA>.<YOUR_TABLE>`
   LIMIT 10;
   ```
4. *(Optional)* In the left **Explorer** pane, expand your project → **External catalogs / BigLake catalogs** → `<YOUR_CATALOG_NAME>` to browse synced schemas and table schemas visually.

### Option B: `bq` Command-Line Tool
```bash
bq query \
  --project_id="${PROJECT_ID}" \
  --location="${REGION}" \
  --use_legacy_sql=false \
  "SELECT * FROM \`${PROJECT_ID}.${CATALOG_NAME}.${SNOWFLAKE_SCHEMA}.<YOUR_TABLE>\` LIMIT 10"
```

---

## Step 3: Prove Traffic Originated Strictly from Your Static NAT IP

### 1. Check GCP Cloud NAT Logs
Run this query in Cloud Logging (or via `gcloud`) to confirm outbound TCP `443` traffic to Snowflake used your exact reserved static NAT IP:

```bash
# For Option 1 (Regional Internet NEG): gateway_name=nat-egress-neg
# For Option 2 (Nginx MIG):             gateway_name=nat-egress
gcloud logging read "resource.type=nat_gateway" \
  --project="${PROJECT_ID}" \
  --limit=10 \
  --format="table(timestamp,resource.labels.gateway_name,jsonPayload.connection.src_ip,jsonPayload.connection.nat_ip,jsonPayload.connection.dest_ip,jsonPayload.connection.dest_port)"
```

Look for:
- `nat_ip` == your reserved `STATIC_NAT_IP`
- `dest_port` == `443`
- `src_ip` inside your proxy-only subnet (Option 1) or proxy VM subnet (Option 2)

### 2. Check Snowflake `LOGIN_HISTORY`
In **Snowsight**, run:

```sql
SELECT
  EVENT_TIMESTAMP,
  USER_NAME,
  CLIENT_IP,
  IS_SUCCESS,
  ERROR_CODE,
  ERROR_MESSAGE
FROM TABLE(<YOUR_DATABASE>.INFORMATION_SCHEMA.LOGIN_HISTORY_BY_USER(
  USER_NAME => '<YOUR_SNOWFLAKE_SERVICE_USER>'
))
ORDER BY EVENT_TIMESTAMP DESC
LIMIT 10;
```

Look for:
- `IS_SUCCESS = 'YES'` **exclusively** from `CLIENT_IP = '<STATIC_NAT_IP>'`.

---

## Step 4 (Optional): Live Demo — Negative Test & Data Freshness

### Negative Test (Prove Snowflake Blocks Direct Egress)
To demonstrate to stakeholders that Snowflake's Network Policy actively blocks non-NAT traffic:
1. Temporarily clear `--metadata-service-directory-name`:
   ```bash
   gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
     --project="${PROJECT_ID}" \
     --metadata-service-directory-name=""
   ```
2. After the next refresh cycle, `gcloud biglake iceberg catalogs describe "${CATALOG_NAME}"` will report `code: 16` (`Connection blocked by Snowflake Network Policy`), and Snowflake `LOGIN_HISTORY` will show `ERROR_CODE = 390422 (INCOMING_REQUEST_BLOCKED)` from an ephemeral Google IP.
3. Restore `--metadata-service-directory-name`:
   ```bash
   gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
     --project="${PROJECT_ID}" \
     --metadata-service-directory-name="projects/${PROJECT_ID}/locations/${REGION}/namespaces/<SD_NAMESPACE>/services/<SD_SERVICE>"
   ```

### Live Data Freshness Test
1. Insert a new row into your Iceberg table in Snowflake:
   ```sql
   INSERT INTO <YOUR_DATABASE>.<YOUR_SCHEMA>.<YOUR_TABLE> VALUES (...);
   ```
2. Re-run the `SELECT *` query in BigQuery (after the catalog metadata refreshes) and confirm the new row appears immediately.
