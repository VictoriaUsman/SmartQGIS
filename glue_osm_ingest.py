#!/usr/bin/env python3
"""
AWS Glue Python Shell Job: OSM Philippines Amenity Ingest
=========================================================
Job name   : osm-philippines-amenity-ingest
Type       : Python Shell (not Spark)
Schedule   : EventBridge cron(0 2 ? * MON *)  →  Monday 02:00 UTC
Timeout    : 60 min
Capacity   : 1 DPU

Additional Python modules (set in Glue job config):
    pyosmium==3.7.0, psycopg2-binary==2.9.9, requests==2.31.0, shapely==2.0.4

Job parameters:
    --OSM_PBF_URL         https://download.geofabrik.de/asia/philippines-latest.osm.pbf
    --DB_SECRET_ARN       arn:aws:secretsmanager:ap-southeast-1:ACCT:secret:rds/postgis-XXXXX
    --ENRICHMENT_LAMBDA   property-enrichment
    --S3_STAGING_BUCKET   your-bucket-name
    --AWS_REGION          ap-southeast-1

Flow:
    EventBridge → Glue Job → parse OSM PBF → TRUNCATE + INSERT osm_amenities
                                           → invoke enrichment Lambda
"""

import sys
import os
import json
import logging
import tempfile
import time
from datetime import datetime, timezone

import requests
import boto3
import psycopg2
import psycopg2.extras
import osmium
import osmium.geom
from shapely import wkb as shapely_wkb
from awsglue.utils import getResolvedOptions

# ── Logging ───────────────────────────────────────────────────────────────────
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    datefmt="%Y-%m-%dT%H:%M:%SZ",
)
logger = logging.getLogger(__name__)


# ── Job Parameters ────────────────────────────────────────────────────────────
args = getResolvedOptions(sys.argv, [
    "OSM_PBF_URL",
    "DB_SECRET_ARN",
    "ENRICHMENT_LAMBDA",
    "S3_STAGING_BUCKET",
    "AWS_REGION",
])

OSM_PBF_URL       = args["OSM_PBF_URL"]
DB_SECRET_ARN     = args["DB_SECRET_ARN"]
ENRICHMENT_LAMBDA = args["ENRICHMENT_LAMBDA"]
S3_BUCKET         = args["S3_STAGING_BUCKET"]
AWS_REGION        = args["AWS_REGION"]

# S3 key where we cache the PBF (cheap re-use if Lambda re-triggers)
S3_PBF_KEY        = "osm/philippines-latest.osm.pbf"

# Batch size for psycopg2 execute_values
INSERT_BATCH_SIZE = 5_000


# ── Amenity Classification Map ────────────────────────────────────────────────
# key: (osm_tag_key, osm_tag_value)
# value: (amenity_class, amenity_type)
AMENITY_MAP: dict[tuple[str, str], tuple[str, str]] = {
    # Education
    ("amenity", "school"):            ("education",  "school"),
    ("amenity", "university"):        ("education",  "university"),
    ("amenity", "college"):           ("education",  "college"),
    ("amenity", "kindergarten"):      ("education",  "kindergarten"),
    ("amenity", "library"):           ("education",  "library"),
    # Healthcare
    ("amenity", "hospital"):          ("healthcare", "hospital"),
    ("amenity", "clinic"):            ("healthcare", "clinic"),
    ("amenity", "pharmacy"):          ("healthcare", "pharmacy"),
    ("amenity", "doctors"):           ("healthcare", "clinic"),
    ("amenity", "dentist"):           ("healthcare", "clinic"),
    # Commercial
    ("shop",    "mall"):              ("commercial", "mall"),
    ("shop",    "department_store"):  ("commercial", "mall"),
    ("shop",    "supermarket"):       ("commercial", "supermarket"),
    ("shop",    "convenience"):       ("commercial", "convenience"),
    ("amenity", "marketplace"):       ("commercial", "market"),
    # Transport
    ("highway", "bus_stop"):          ("transport",  "bus_stop"),
    ("amenity", "bus_station"):       ("transport",  "bus_station"),
    ("railway", "station"):           ("transport",  "station"),
    ("railway", "subway_entrance"):   ("transport",  "station"),
    # Recreation
    ("leisure", "park"):              ("recreation", "park"),
    ("leisure", "playground"):        ("recreation", "playground"),
    ("leisure", "sports_centre"):     ("recreation", "sports_centre"),
    ("leisure", "garden"):            ("recreation", "park"),
    # Finance
    ("amenity", "bank"):              ("finance",    "bank"),
    ("amenity", "atm"):               ("finance",    "atm"),
    # Food
    ("amenity", "restaurant"):        ("food",       "restaurant"),
    ("amenity", "fast_food"):         ("food",       "fast_food"),
    ("amenity", "cafe"):              ("food",       "cafe"),
}


# ── OSM Handler ───────────────────────────────────────────────────────────────
class AmenityHandler(osmium.SimpleHandler):
    """
    Extracts amenity nodes and area centroids from an OSM PBF.

    Nodes  → direct POINT geometry.
    Areas  → centroid of multipolygon (catches schools/hospitals mapped
              as building footprints, closed ways, and multipolygons).

    Requires pyosmium to be applied with:
        handler.apply_file(pbf_path, locations=True, idx="flex_mem")
    """

    def __init__(self, amenity_map: dict):
        super().__init__()
        self.wkbfab      = osmium.geom.WKBFactory()
        self.amenity_map = amenity_map
        self.rows: list[tuple] = []
        self._seen_ids: set[int] = set()   # deduplicate (node + area can overlap)

    # ── Internal helpers ─────────────────────────────────────────────────────

    def _classify(self, tags) -> tuple[str | None, str | None, dict]:
        tag_dict = dict(tags)
        for (key, value), (cls, typ) in self.amenity_map.items():
            if tag_dict.get(key) == value:
                return cls, typ, tag_dict
        return None, None, {}

    def _append(
        self,
        osm_id:   int,
        osm_type: str,
        cls:      str,
        typ:      str,
        tags:     dict,
        wkb_hex:  str,
    ) -> None:
        if osm_id in self._seen_ids:
            return
        self._seen_ids.add(osm_id)
        self.rows.append((
            osm_id,
            osm_type,
            cls,
            typ,
            tags.get("name", "") or None,
            tags.get("name:tl", "") or None,  # Tagalog name
            f"SRID=4326;{wkb_hex}",           # PostGIS EWKT from hex
            json.dumps(tags),
        ))

    # ── OSM element handlers ─────────────────────────────────────────────────

    def node(self, n: osmium.osm.Node) -> None:
        cls, typ, tags = self._classify(n.tags)
        if cls is None:
            return
        try:
            wkb_hex = self.wkbfab.create_point(n)
            self._append(n.id, "N", cls, typ, tags, wkb_hex)
        except Exception as exc:
            logger.debug("Skipped node %d: %s", n.id, exc)

    def area(self, a: osmium.osm.Area) -> None:
        """
        Handles closed ways and multipolygon relations.
        orig_id() returns the original way/relation ID.
        from_way() is True if this area came from a closed way.
        """
        cls, typ, tags = self._classify(a.tags)
        if cls is None:
            return
        try:
            mp_wkb = self.wkbfab.create_multipolygon(a)
            mp_geom = shapely_wkb.loads(bytes.fromhex(mp_wkb))
            centroid = mp_geom.centroid
            # Re-encode as WKB hex (PostGIS-compatible)
            centroid_hex = shapely_wkb.dumps(centroid).hex()
            osm_type = "W" if a.from_way() else "R"
            self._append(a.orig_id(), osm_type, cls, typ, tags, centroid_hex)
        except Exception as exc:
            logger.debug("Skipped area %d: %s", a.orig_id(), exc)


# ── AWS Helpers ───────────────────────────────────────────────────────────────

def get_db_credentials(secret_arn: str, region: str) -> dict:
    """Fetch RDS credentials from Secrets Manager."""
    client = boto3.client("secretsmanager", region_name=region)
    secret = client.get_secret_value(SecretId=secret_arn)
    return json.loads(secret["SecretString"])


def get_db_connection(creds: dict) -> psycopg2.extensions.connection:
    return psycopg2.connect(
        host=creds["host"],
        port=creds.get("port", 5432),
        dbname=creds["dbname"],
        user=creds["username"],
        password=creds["password"],
        connect_timeout=30,
        options="-c statement_timeout=300000",  # 5-min query timeout
        sslmode="verify-full",
        sslrootcert=os.environ.get("SSL_CERT_PATH", "/certs/global-bundle.pem"),
    )


# ── Download PBF ──────────────────────────────────────────────────────────────

def download_pbf(url: str, dest_path: str) -> None:
    """
    Stream-download the OSM PBF.
    Philippines PBF is ~100-200 MB; streaming avoids memory blow-up.
    """
    logger.info("Downloading PBF from %s", url)
    t0 = time.monotonic()

    with requests.get(url, stream=True, timeout=600) as r:
        r.raise_for_status()
        total = int(r.headers.get("content-length", 0))
        downloaded = 0

        with open(dest_path, "wb") as f:
            for chunk in r.iter_content(chunk_size=8 * 1024 * 1024):  # 8 MB chunks
                f.write(chunk)
                downloaded += len(chunk)

        elapsed = time.monotonic() - t0
        size_mb = downloaded / 1_048_576
        logger.info("Downloaded %.1f MB in %.0f s", size_mb, elapsed)

    if total and downloaded != total:
        raise RuntimeError(
            f"Download incomplete: got {downloaded} bytes, expected {total}"
        )


def upload_pbf_to_s3(local_path: str, bucket: str, key: str) -> None:
    """Cache PBF in S3 for audit and potential re-use."""
    logger.info("Uploading PBF to s3://%s/%s", bucket, key)
    s3 = boto3.client("s3")
    s3.upload_file(
        local_path,
        bucket,
        key,
        ExtraArgs={"StorageClass": "STANDARD_IA"},  # infrequent-access = cheaper
    )
    logger.info("PBF uploaded to S3")


# ── Parse PBF ─────────────────────────────────────────────────────────────────

def parse_pbf(pbf_path: str) -> list[tuple]:
    """
    Run pyosmium over the PBF and return amenity rows.

    locations=True  → loads node coords for way/area centroid computation
    idx='flex_mem'  → in-memory location store (fastest; ~1 GB RAM for Philippines)
    """
    logger.info("Parsing PBF: %s", pbf_path)
    t0 = time.monotonic()

    handler = AmenityHandler(AMENITY_MAP)
    handler.apply_file(pbf_path, locations=True, idx="flex_mem")

    elapsed = time.monotonic() - t0
    logger.info(
        "Parsed %d amenities in %.0f s  (nodes=%d, ways/rels=%d)",
        len(handler.rows),
        elapsed,
        sum(1 for r in handler.rows if r[1] == "N"),
        sum(1 for r in handler.rows if r[1] != "N"),
    )
    return handler.rows


# ── Load to RDS ───────────────────────────────────────────────────────────────

def load_to_rds(rows: list[tuple], conn: psycopg2.extensions.connection) -> int:
    """
    Atomic weekly full-replace:
        1. TRUNCATE osm_amenities
        2. Bulk INSERT in batches
    Wrapped in a single transaction — RDS stays consistent if anything fails.
    """
    insert_sql = """
        INSERT INTO osm_amenities
            (id, osm_type, amenity_class, amenity_type,
             name, name_local, geom, tags, loaded_at)
        VALUES %s
        ON CONFLICT (id) DO UPDATE SET
            osm_type      = EXCLUDED.osm_type,
            amenity_class = EXCLUDED.amenity_class,
            amenity_type  = EXCLUDED.amenity_type,
            name          = EXCLUDED.name,
            name_local    = EXCLUDED.name_local,
            geom          = EXCLUDED.geom,
            tags          = EXCLUDED.tags,
            loaded_at     = EXCLUDED.loaded_at
    """

    template = """(
        %s, %s, %s, %s, %s, %s,
        ST_GeomFromEWKT(%s),
        %s::jsonb,
        NOW()
    )"""

    total_inserted = 0
    t0 = time.monotonic()

    with conn:                          # transaction boundary
        with conn.cursor() as cur:
            logger.info("Truncating osm_amenities ...")
            cur.execute("TRUNCATE TABLE osm_amenities RESTART IDENTITY")

            for i in range(0, len(rows), INSERT_BATCH_SIZE):
                batch = rows[i : i + INSERT_BATCH_SIZE]
                psycopg2.extras.execute_values(
                    cur,
                    insert_sql,
                    batch,
                    template=template,
                    page_size=INSERT_BATCH_SIZE,
                )
                total_inserted += len(batch)
                logger.info(
                    "Inserted %d / %d rows", total_inserted, len(rows)
                )

    elapsed = time.monotonic() - t0
    logger.info("Load complete: %d rows in %.0f s", total_inserted, elapsed)
    return total_inserted


# ── Trigger Enrichment Lambda ─────────────────────────────────────────────────

def invoke_enrichment_lambda(function_name: str, region: str, row_count: int) -> None:
    """
    Asynchronously invoke the enrichment Lambda.
    InvocationType='Event' = fire-and-forget (Glue doesn't wait).
    """
    client = boto3.client("lambda", region_name=region)
    payload = {
        "trigger":    "glue_osm_ingest",
        "row_count":  row_count,
        "timestamp":  datetime.now(timezone.utc).isoformat(),
    }
    response = client.invoke(
        FunctionName=function_name,
        InvocationType="Event",         # async
        Payload=json.dumps(payload),
    )
    status = response["StatusCode"]
    logger.info(
        "Lambda %s invoked → HTTP %d", function_name, status
    )
    if status not in (200, 202):
        raise RuntimeError(f"Lambda invoke returned unexpected status {status}")


# ── Main ──────────────────────────────────────────────────────────────────────

def main() -> None:
    job_start = datetime.now(timezone.utc)
    logger.info("=" * 60)
    logger.info("osm-philippines-amenity-ingest  started  %s", job_start.isoformat())
    logger.info("=" * 60)

    with tempfile.TemporaryDirectory() as tmpdir:
        pbf_path = os.path.join(tmpdir, "philippines-latest.osm.pbf")

        # 1. Download
        download_pbf(OSM_PBF_URL, pbf_path)

        # 2. Cache to S3
        upload_pbf_to_s3(pbf_path, S3_BUCKET, S3_PBF_KEY)

        # 3. Parse
        rows = parse_pbf(pbf_path)
        if not rows:
            raise RuntimeError("Parsed 0 amenities — aborting to avoid empty truncation")

        # 4. Load to RDS
        creds = get_db_credentials(DB_SECRET_ARN, AWS_REGION)
        conn  = get_db_connection(creds)
        try:
            row_count = load_to_rds(rows, conn)
        finally:
            conn.close()

    # 5. Trigger enrichment Lambda
    invoke_enrichment_lambda(ENRICHMENT_LAMBDA, AWS_REGION, row_count)

    elapsed = (datetime.now(timezone.utc) - job_start).total_seconds()
    logger.info("=" * 60)
    logger.info("Job complete in %.0f s  |  %d amenities loaded", elapsed, row_count)
    logger.info("=" * 60)


if __name__ == "__main__":
    main()
