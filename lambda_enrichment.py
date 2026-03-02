"""
Lambda: property-enrichment
===========================
Triggered by: Glue job osm-philippines-amenity-ingest  (async / Event)
Runtime:      Python 3.12
Memory:       256 MB
Timeout:      5 min (300 s)
VPC:          Same private subnets as RDS

What it does (in order):
  1. Assign barangay to every listing that sits inside a barangay polygon
  2. Refresh the property_metrics materialized view (CONCURRENTLY)
  3. Return a summary of rows affected

Environment variables:
  DB_SECRET_ARN   Secrets Manager ARN for RDS credentials
  AWS_REGION      e.g. ap-southeast-1  (injected automatically by Lambda)
"""

import json
import logging
import os
import time
from datetime import datetime, timezone
from typing import Any

import boto3
import psycopg2
import psycopg2.extras

# ── Logging ───────────────────────────────────────────────────────────────────
logger = logging.getLogger()
logger.setLevel(logging.INFO)

# ── SQL ───────────────────────────────────────────────────────────────────────

# Step 1a: assign barangay for listings that have no assignment yet,
#          OR whose geometry moved (psgc_code would differ from spatial join).
SQL_ASSIGN_BARANGAY = """
    UPDATE property_listings p
    SET
        psgc_code     = b.psgc_code,
        barangay_name = b.barangay_name,
        municipality  = COALESCE(b.city, b.municipality),
        province      = b.province,
        updated_at    = NOW()
    FROM barangay_boundaries b
    WHERE ST_Within(p.geom, b.geom)
      AND p.psgc_code IS DISTINCT FROM b.psgc_code
"""

# Step 1b: listings that fall outside all barangay polygons (edge cases, water, etc.)
#          → null out stale admin fields rather than leaving wrong values
SQL_CLEAR_UNMATCHED = """
    UPDATE property_listings
    SET
        psgc_code     = NULL,
        barangay_name = NULL,
        municipality  = NULL,
        province      = NULL,
        updated_at    = NOW()
    WHERE id NOT IN (
        SELECT p.id
        FROM property_listings p
        JOIN barangay_boundaries b ON ST_Within(p.geom, b.geom)
    )
    AND psgc_code IS NOT NULL
"""

# Step 2: refresh precomputed metrics
SQL_REFRESH = "REFRESH MATERIALIZED VIEW CONCURRENTLY property_metrics"

# Diagnostic: how many listings are still unmatched after enrichment
SQL_UNMATCHED_COUNT = """
    SELECT COUNT(*) AS unmatched
    FROM property_listings
    WHERE psgc_code IS NULL
"""


# ── DB helpers ────────────────────────────────────────────────────────────────

def _get_credentials(secret_arn: str) -> dict:
    region = os.environ.get("AWS_REGION", "ap-southeast-1")
    sm = boto3.client("secretsmanager", region_name=region)
    secret = sm.get_secret_value(SecretId=secret_arn)
    return json.loads(secret["SecretString"])


def _connect(creds: dict) -> psycopg2.extensions.connection:
    return psycopg2.connect(
        host=creds["host"],
        port=creds.get("port", 5432),
        dbname=creds["dbname"],
        user=creds["username"],
        password=creds["password"],
        connect_timeout=30,
        # Per-statement timeout: barangay join is fast, MV refresh is the slow one
        options="-c statement_timeout=280000",   # 280 s  < Lambda 300 s timeout
        sslmode="verify-full",
        sslrootcert=os.environ.get("SSL_CERT_PATH", "/certs/global-bundle.pem"),
    )


# ── Enrichment steps ──────────────────────────────────────────────────────────

def assign_barangay(cur: psycopg2.extensions.cursor) -> dict[str, int]:
    """
    Spatial join: ST_Within(listing.geom, barangay.geom).
    Uses GiST indexes on both columns — fast even without bounding-box pre-filter
    because listing count is < 100.
    """
    t0 = time.monotonic()

    cur.execute(SQL_ASSIGN_BARANGAY)
    assigned = cur.rowcount

    cur.execute(SQL_CLEAR_UNMATCHED)
    cleared = cur.rowcount

    elapsed = time.monotonic() - t0
    logger.info(
        "Barangay assignment: %d updated, %d cleared of stale values  (%.2f s)",
        assigned, cleared, elapsed,
    )
    return {"assigned": assigned, "cleared": cleared}


def refresh_metrics(cur: psycopg2.extensions.cursor) -> float:
    """
    CONCURRENTLY keeps the view queryable in QGIS while refreshing.
    Requires a UNIQUE index on property_metrics(property_id) — created in schema.sql.
    """
    t0 = time.monotonic()
    cur.execute(SQL_REFRESH)
    elapsed = time.monotonic() - t0
    logger.info("property_metrics refreshed  (%.2f s)", elapsed)
    return elapsed


def count_unmatched(cur: psycopg2.extensions.cursor) -> int:
    cur.execute(SQL_UNMATCHED_COUNT)
    row = cur.fetchone()
    n = row[0] if row else 0
    if n > 0:
        logger.warning(
            "%d listing(s) could not be matched to a barangay — "
            "check coordinates or barangay boundary coverage", n
        )
    return n


# ── Handler ───────────────────────────────────────────────────────────────────

def handler(event: dict, context: Any) -> dict:
    start = datetime.now(timezone.utc)
    logger.info(
        "property-enrichment started  |  trigger=%s  |  osm_rows=%s",
        event.get("trigger", "unknown"),
        event.get("row_count", "unknown"),
    )

    secret_arn = os.environ["DB_SECRET_ARN"]
    result: dict[str, Any] = {
        "status":     "ok",
        "started_at": start.isoformat(),
    }

    conn = None
    try:
        creds = _get_credentials(secret_arn)
        conn  = _connect(creds)

        # ── Step 1: barangay assignment ─────────────────────────────────────
        with conn:                          # auto-commit on success, rollback on error
            with conn.cursor() as cur:
                barangay_result = assign_barangay(cur)

        result["barangay"] = barangay_result

        # ── Step 2: metrics refresh ─────────────────────────────────────────
        # Separate transaction: REFRESH MATERIALIZED VIEW CONCURRENTLY
        # cannot run inside an explicit transaction block in older PG versions.
        conn.autocommit = True
        with conn.cursor() as cur:
            refresh_secs = refresh_metrics(cur)

        result["metrics_refresh_s"] = round(refresh_secs, 2)

        # ── Step 3: diagnostic ──────────────────────────────────────────────
        conn.autocommit = False
        with conn.cursor() as cur:
            result["unmatched_listings"] = count_unmatched(cur)

    except Exception as exc:
        logger.exception("Enrichment failed: %s", exc)
        result["status"] = "error"
        result["error"]  = str(exc)
        raise   # re-raise so Lambda marks invocation as failed → CloudWatch alarm fires

    finally:
        if conn:
            conn.close()

    elapsed = (datetime.now(timezone.utc) - start).total_seconds()
    result["elapsed_s"]  = round(elapsed, 2)
    result["finished_at"] = datetime.now(timezone.utc).isoformat()

    logger.info("Enrichment complete: %s", json.dumps(result))
    return result
