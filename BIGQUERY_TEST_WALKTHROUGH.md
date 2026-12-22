# Walkthrough: Testing Fixed-IP Snowflake Federation from BigQuery (Both Paths)

Use this guide to test and verify end-to-end **BigQuery → BigLake Federated Catalog → Fixed-IP Cloud NAT → Snowflake Horizon** connectivity from **BigQuery Studio** or the **`bq` CLI**, and to confirm which egress path your query is actually traversing.

---

## Quick Reference: How to Tell Which Path You Are Testing

The **catalog name** in your 4-part BigQuery table identifier (`` `<PROJECT_ID>.<CATALOG_NAME>.<SCHEMA>.<TABLE>` ``) determines which Service Directory endpoint and Cloud NAT IP BigLake uses:

| | Path 1: Regional Internet NEG (Zero-VM) | Path 2: Internal Passthrough NLB + Nginx MIG |
|---|---|---|
| **Default Catalog Name** | `snowflake_neg_catalog` | `snowflake_fixed_ip_catalog` |
| **Service Directory Service** | `lakehouse-egress-ns / snowflake-neg-svc` | `lakehouse-egress-ns / snowflake-svc` |
| **Internal LB IP** | `10.20.0.10:443` (`fr-neg-proxy`, `INTERNAL_MANAGED`) | `10.10.0.10:443` (`fr-egress-proxy`, `INTERNAL`) |
| **Cloud NAT Gateway** | `nat-egress-neg` (`ENDPOINT_TYPE_MANAGED_PROXY_LB`) | `nat-egress` (`ENDPOINT_TYPE_VM`) |
| **NAT Source Subnet (`src_ip`)** | Proxy-only subnet (`10.20.1.x`) | Proxy VM subnet (`10.10.0.x`) |
| **Snowflake Network Policy** | Allows ONLY `<NEG_STATIC_NAT_IP>/32` | Allows ONLY `<MIG_STATIC_NAT_IP>/32` |

---

## Step 1: Confirm the Catalog Binding & Sync Status

Pick the path you want to test and set `CATALOG_NAME` accordingly:

```bash
export PROJECT_ID="<YOUR_PROJECT_ID>"
export REGION="us-east4"
export SNOWFLAKE_SCHEMA="<YOUR_SCHEMA>"     # e.g. DEMO_NS

# Choose ONE:
export CATALOG_NAME="snowflake_neg_catalog"       # Path 1: Regional Internet NEG
# export CATALOG_NAME="snowflake_fixed_ip_catalog" # Path 2: Nginx MIG
```

Verify which Service Directory service the catalog is bound to, confirm the refresh succeeded, and list synced tables:

```bash
# 1. Confirm Service Directory binding & refresh status
gcloud biglake iceberg catalogs describe "${CATALOG_NAME}" \
  --project="${PROJECT_ID}" \
  --format="json(federated-catalog-options.metadata-service-directory-name,federated-catalog-options.refresh-status)"

# 2. List synced Iceberg tables
gcloud biglake iceberg tables list \
  --project="${PROJECT_ID}" \
  --catalog="${CATALOG_NAME}" \
  --namespace="${SNOWFLAKE_SCHEMA}"
```

Confirm that `metadata-service-directory-name` ends with:
- `.../services/snowflake-neg-svc` for **Path 1 (Regional Internet NEG)**
- `.../services/snowflake-svc` for **Path 2 (Nginx MIG)**

---

## Step 2: Query Snowflake from BigQuery

### Option A: BigQuery Studio (Google Cloud Console UI)
1. Open **BigQuery Studio** in `<YOUR_PROJECT_ID>`.
2. Click **More → Query settings** and set **Data location** to match the catalog's primary location (for example, `us-east4`).
3. Run the query for the path you want to test:

**Test Path 1 (Regional Internet NEG):**
```sql
SELECT *
FROM `<YOUR_PROJECT_ID>.snowflake_neg_catalog.<YOUR_SCHEMA>.<YOUR_TABLE>`
LIMIT 10;
```

**Test Path 2 (Nginx MIG):**
```sql
SELECT *
FROM `<YOUR_PROJECT_ID>.snowflake_fixed_ip_catalog.<YOUR_SCHEMA>.<YOUR_TABLE>`
LIMIT 10;
```

### Option B: `bq` CLI
```bash
bq query \
  --project_id="${PROJECT_ID}" \
  --location="${REGION}" \
  --use_legacy_sql=false \
  "SELECT * FROM \`${PROJECT_ID}.${CATALOG_NAME}.${SNOWFLAKE_SCHEMA}.<YOUR_TABLE>\` LIMIT 10"
```

---

## Step 3: Prove Which Egress Path & Static IP Were Used

### 1. Check GCP Cloud NAT Logs (Path-Specific Filter)

**Path 1 (Regional Internet NEG — `nat-egress-neg`):**
```bash
gcloud logging read "resource.type=nat_gateway AND resource.labels.gateway_name=nat-egress-neg" \
  --project="${PROJECT_ID}" \
  --limit=5 \
  --format="table(timestamp,jsonPayload.connection.src_ip,jsonPayload.connection.nat_ip,jsonPayload.connection.dest_ip,jsonPayload.connection.dest_port)"
```
Expected: `src_ip` is in your **proxy-only subnet** (e.g., `10.20.1.x`), `nat_ip` matches your **NEG static NAT IP**, and `dest_port` is `443`.

**Path 2 (Nginx MIG — `nat-egress`):**
```bash
gcloud logging read "resource.type=nat_gateway AND resource.labels.gateway_name=nat-egress" \
  --project="${PROJECT_ID}" \
  --limit=5 \
  --format="table(timestamp,jsonPayload.connection.src_ip,jsonPayload.connection.nat_ip,jsonPayload.connection.dest_ip,jsonPayload.connection.dest_port)"
```
Expected: `src_ip` is your **Nginx proxy VM** (e.g., `10.10.0.x`), `nat_ip` matches your **MIG static NAT IP**, and `dest_port` is `443`.

### 2. Check Snowflake `LOGIN_HISTORY`
In **Snowsight**, query the login history for the Snowflake service user bound to the path you tested:

```sql
SELECT
  EVENT_TIMESTAMP,
  USER_NAME,
  CLIENT_IP,
  IS_SUCCESS,
  ERROR_CODE,
  ERROR_MESSAGE
FROM TABLE(<YOUR_DATABASE>.INFORMATION_SCHEMA.LOGIN_HISTORY_BY_USER(
  USER_NAME => '<SNOWFLAKE_SERVICE_USER_FOR_PATH>'
))
ORDER BY EVENT_TIMESTAMP DESC
LIMIT 10;
```

Expected: `IS_SUCCESS = 'YES'` **exclusively** with `CLIENT_IP` matching the static NAT IP for that path.

---

## Step 4 (Optional): Live Negative Test & Data Freshness Demo

### Negative Test (Prove Snowflake Blocks Direct Egress)
1. Temporarily clear `--metadata-service-directory-name` on either catalog:
   ```bash
   gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
     --project="${PROJECT_ID}" \
     --metadata-service-directory-name=""
   ```
2. After the next refresh cycle, `gcloud biglake iceberg catalogs describe "${CATALOG_NAME}"` will show `code: 16` (`Connection blocked by Snowflake Network Policy`), and Snowflake `LOGIN_HISTORY` will record `ERROR_CODE = 390422 (INCOMING_REQUEST_BLOCKED)` from an ephemeral Google IP.
3. Restore `--metadata-service-directory-name`:
   ```bash
   # Use snowflake-neg-svc for Path 1 or snowflake-svc for Path 2
   gcloud biglake iceberg catalogs update "${CATALOG_NAME}" \
     --project="${PROJECT_ID}" \
     --metadata-service-directory-name="projects/${PROJECT_ID}/locations/${REGION}/namespaces/lakehouse-egress-ns/services/<SD_SERVICE>"
   ```

### Live Data Freshness Test
1. Insert a new row in Snowflake:
   ```sql
   INSERT INTO <YOUR_DATABASE>.<YOUR_SCHEMA>.<YOUR_TABLE> VALUES (...);
   ```
2. Re-run the BigQuery `SELECT *` query against either (or both) catalogs to confirm the new row appears via your fixed-IP egress path.
