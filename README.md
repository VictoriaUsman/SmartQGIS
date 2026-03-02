# Property Location Intelligence — Philippines

End-to-end pipeline that ingests OpenStreetMap amenity data, enriches property listings with barangay boundaries, and visualises the result in QGIS.

---

## Architecture

```
EventBridge (weekly)
      │
      ▼
 Glue Job (osm-philippines-amenity-ingest)
      │  1. Download Philippines PBF from Geofabrik
      │  2. Cache PBF to S3
      │  3. Parse amenities (pyosmium)
      │  4. TRUNCATE + bulk INSERT → osm_amenities (RDS PostGIS)
      │  5. Async invoke →
      ▼
 Lambda (property-enrichment)
      │  1. ST_Within join → assign barangay to each listing
      │  2. REFRESH MATERIALIZED VIEW CONCURRENTLY property_metrics
      │  3. Log unmatched listing count
      ▼
 QGIS (qgis_setup.py)
      │  Loads v_barangay_stats, v_amenities_display,
      │  v_properties_map, v_property_score_card
      └→ Styled map zoomed to Philippines extent
```

---

## Prerequisites (one-time AWS setup)

### 1. RDS PostGIS

- Provision a PostgreSQL RDS instance with the PostGIS extension enabled
- Place it in a **private VPC subnet**

### 2. Secrets Manager

Store RDS credentials as a JSON secret:

```json
{
  "host":     "<rds-endpoint>",
  "port":     5432,
  "dbname":   "<dbname>",
  "username": "<user>",
  "password": "<password>"
}
```

Note the ARN — used as `DB_SECRET_ARN` throughout.

### 3. SSL Certificate (global-bundle.pem)

Both Glue and Lambda connect to RDS with `sslmode=verify-full` and require the AWS RDS CA bundle.

**Download:**
```
https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
```

**Place it in your project:**
```
C:\Data Engineering\QGIS\
    certs\
        global-bundle.pem
```

The `certs/` folder is gitignored — do not commit the cert.

**For Lambda** — include `certs/` when zipping the deployment package:
```
zip lambda.zip lambda_enrichment.py certs/global-bundle.pem
```
Set the environment variable:
```
SSL_CERT_PATH=/var/task/certs/global-bundle.pem
```

**For Glue** — upload to your S3 staging bucket:
```
s3://<your-bucket>/certs/global-bundle.pem
```
In the Glue job config → **Extra files**, add that S3 path. Glue drops extra files into the job working directory. Set the job parameter:
```
--SSL_CERT_PATH /tmp/global-bundle.pem
```

### 4. S3 Bucket

Create a bucket for PBF caching. Referenced by `--S3_STAGING_BUCKET`.

### 4. Database Schema

Run the following SQL files against your RDS instance **before anything else**:

| File | Creates |
|---|---|
| `schema.sql` | `osm_amenities`, `property_listings`, `barangay_boundaries`, `property_metrics` (materialized view) |
| `qgis_views.sql` | `v_barangay_stats`, `v_amenities_display`, `v_properties_map`, `v_property_score_card` |

You will also need to populate `barangay_boundaries` with Philippine barangay polygon data (PSGC-coded) before the Lambda enrichment step is meaningful.

---

## Step 1 — Deploy the Lambda

Deploy `lambda_enrichment.py` as a Lambda function named **`property-enrichment`**.

| Setting | Value |
|---|---|
| Runtime | Python 3.12 |
| Memory | 256 MB |
| Timeout | 300 s |
| VPC | Same private subnets as RDS |

### Building the deployment package

Install dependencies for the Lambda runtime (Python 3.12 on Amazon Linux) — do **not** use your local Python version:

```bash
pip install -r requirements-lambda.txt \
  --platform manylinux2014_x86_64 \
  --target ./package \
  --python-version 3.12 \
  --only-binary=:all:
```

Zip the package with the handler and SSL cert:

```bash
cd package
zip -r ../lambda.zip .
cd ..
zip lambda.zip lambda_enrichment.py
zip -r lambda.zip certs/
```

Upload `lambda.zip` to your Lambda function via the AWS console or CLI:

```bash
aws lambda update-function-code \
  --function-name property-enrichment \
  --zip-file fileb://lambda.zip \
  --region ap-northeast-1
```

### Environment variables

```
DB_SECRET_ARN=<your secret ARN>
SSL_CERT_PATH=/var/task/certs/global-bundle.pem
```

### IAM role permissions required

- `secretsmanager:GetSecretValue`
- `ec2:CreateNetworkInterface` / `ec2:DescribeNetworkInterfaces` / `ec2:DeleteNetworkInterface` (for VPC access)

---

## Step 2 — Create the Glue Job

Create a **Python Shell** job named **`osm-philippines-amenity-ingest`** using `glue_osm_ingest.py` as the script.

| Setting | Value |
|---|---|
| Type | Python Shell (not Spark) |
| Capacity | 1 DPU |
| Timeout | 60 min |

**Additional Python modules** — add as a job parameter (NOT in the Python library path field):

| Key | Value |
|---|---|
| `--additional-python-modules` | `pyosmium==3.7.0,psycopg2-binary==2.9.9,requests==2.31.0,shapely==2.0.4` |

**Job parameters:**

| Parameter | Value |
|---|---|
| `--OSM_PBF_URL` | `https://download.geofabrik.de/asia/philippines-latest.osm.pbf` |
| `--DB_SECRET_ARN` | `<your secret ARN>` |
| `--ENRICHMENT_LAMBDA` | `property-enrichment` |
| `--S3_STAGING_BUCKET` | `<your bucket name>` |
| `--AWS_REGION` | `ap-northeast-1` |
| `--SSL_CERT_PATH` | `/tmp/global-bundle.pem` |

**IAM role permissions required:**

- `secretsmanager:GetSecretValue`
- `s3:PutObject` on your staging bucket
- `lambda:InvokeFunction` on `property-enrichment`

---

## Step 3 — Schedule with EventBridge

Create an EventBridge rule targeting the Glue job:

```
cron(0 2 ? * MON *)   →   Monday 02:00 UTC
```

To seed the database for the first time, run the Glue job manually from the AWS console without waiting for the schedule.

---

## What happens when the pipeline runs

### Glue job

1. Streams the Philippines PBF (~100–200 MB) from Geofabrik
2. Uploads the PBF to S3 (`osm/philippines-latest.osm.pbf`) for audit and caching
3. Parses amenity nodes and area centroids with pyosmium (~1 GB RAM in-memory location store)
4. Truncates `osm_amenities` and bulk-inserts rows in batches of 5,000
5. Asynchronously invokes the Lambda (`InvocationType=Event`) and exits — does not wait for enrichment

### Lambda

1. Spatial-joins every row in `property_listings` to `barangay_boundaries` using `ST_Within`, assigning `psgc_code`, `barangay_name`, `municipality`, `province`
2. Clears stale admin fields for any listings that fall outside all barangay polygons
3. Refreshes `property_metrics` materialized view (`CONCURRENTLY` — view stays queryable in QGIS during refresh)
4. Logs a warning if any listings remain unmatched

---

## Step 4 — QGIS Setup

### pg_service.conf

Create (or append to) `pg_service.conf` with a service block matching `PG_SERVICE = "property-intel"`:

```ini
[property-intel]
host=<rds-endpoint>
port=5432
dbname=<dbname>
user=<user>
password=<password>
sslmode=verify-full
sslrootcert=<path-to-global-bundle.pem>
```

File location:
- **Linux/macOS:** `~/.pg_service.conf`
- **Windows:** `%APPDATA%\postgresql\pg_service.conf`

**`sslrootcert` path by OS:**

| OS | Example path |
|---|---|
| Windows | `C:\Data Engineering\QGIS\certs\global-bundle.pem` |
| Linux/macOS | `/home/<user>/certs/global-bundle.pem` |

QGIS must be able to reach the cert file on disk. Use an absolute path.

### Run the setup script

In QGIS (3.16+):

```
Plugins → Python Console → Show Editor → paste qgis_setup.py → Run
```

This loads four layers into a group called **Property Location Intelligence**:

| Layer | Source view | Style |
|---|---|---|
| Barangay Boundaries | `v_barangay_stats` | Graduated choropleth on `avg_accessibility_score` |
| OSM Amenities | `v_amenities_display` | Categorized by `amenity_class` |
| Properties (Scored) | `v_properties_map` | Graduated on `accessibility_score` |
| Property Score Cards | `v_property_score_card` | Invisible — HTML popups via Identify tool |

The canvas zooms to the Philippines extent on load.

---

## Dependency order

```
schema.sql + qgis_views.sql applied to RDS
        │
        ▼
barangay_boundaries populated
        │
        ▼
Glue job runs  →  osm_amenities populated
        │
        ▼
Lambda fires   →  property_listings enriched
                  property_metrics refreshed
        │
        ▼
QGIS setup     →  all four views are queryable
```

---

## Amenity classes ingested

| Class | Types |
|---|---|
| Education | school, university, college, kindergarten, library |
| Healthcare | hospital, clinic, pharmacy, doctors, dentist |
| Commercial | mall, department store, supermarket, convenience store, market |
| Transport | bus stop, bus station, rail station, subway entrance |
| Recreation | park, playground, sports centre, garden |
| Finance | bank, ATM |
| Food | restaurant, fast food, cafe |
