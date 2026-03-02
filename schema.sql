-- =============================================================
-- Property Location Intelligence Engine
-- PostGIS Schema for Philippines
-- SRID: 4326 (WGS84) stored | geography cast for metric distances
-- =============================================================

-- -------------------------------------------------------------
-- 0. Extensions
-- -------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS postgis_topology;
CREATE EXTENSION IF NOT EXISTS btree_gist;   -- composite GiST indexes


-- =============================================================
-- 1. BARANGAY BOUNDARIES  (static, load once)
-- =============================================================
CREATE TABLE IF NOT EXISTS barangay_boundaries (
    id              SERIAL PRIMARY KEY,
    psgc_code       VARCHAR(20)  UNIQUE NOT NULL,   -- 10-digit PSGC code
    barangay_name   VARCHAR(100) NOT NULL,
    municipality    VARCHAR(100),
    city            VARCHAR(100),
    province        VARCHAR(100),
    region          VARCHAR(10),                    -- e.g. 'NCR', 'III', 'IVA'
    island_group    VARCHAR(20),                    -- Luzon / Visayas / Mindanao
    area_sqkm       NUMERIC(12, 4),
    population      INTEGER,
    geom            GEOMETRY(MULTIPOLYGON, 4326) NOT NULL,
    loaded_at       TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_barangay_geom
    ON barangay_boundaries USING GIST (geom);

CREATE INDEX IF NOT EXISTS idx_barangay_psgc
    ON barangay_boundaries (psgc_code);

CREATE INDEX IF NOT EXISTS idx_barangay_province
    ON barangay_boundaries (province, municipality);


-- =============================================================
-- 2. PROPERTY LISTINGS  (< 100 rows, your core table)
-- =============================================================
CREATE TABLE IF NOT EXISTS property_listings (
    id              SERIAL PRIMARY KEY,
    listing_id      VARCHAR(50)  UNIQUE NOT NULL,
    title           TEXT,
    property_type   VARCHAR(30)  CHECK (property_type IN (
                        'residential', 'commercial', 'industrial', 'land', 'mixed')),
    listing_type    VARCHAR(20)  CHECK (listing_type IN (
                        'for_sale', 'for_rent', 'lease', 'auction')),
    price           NUMERIC(15, 2),
    price_per_sqm   NUMERIC(10, 2),
    lot_area_sqm    NUMERIC(10, 2),
    floor_area_sqm  NUMERIC(10, 2),
    bedrooms        SMALLINT,
    bathrooms       SMALLINT,
    address_raw     TEXT,
    -- Spatial
    geom            GEOMETRY(POINT, 4326) NOT NULL,
    -- Administrative (populated by enrichment Lambda)
    psgc_code       VARCHAR(20)  REFERENCES barangay_boundaries(psgc_code),
    barangay_name   VARCHAR(100),
    municipality    VARCHAR(100),
    province        VARCHAR(100),
    -- Audit
    source          VARCHAR(50),                    -- lamudi, dot-property, manual
    created_at      TIMESTAMPTZ DEFAULT NOW(),
    updated_at      TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_listings_geom
    ON property_listings USING GIST (geom);

CREATE INDEX IF NOT EXISTS idx_listings_type
    ON property_listings (property_type, listing_type);

CREATE INDEX IF NOT EXISTS idx_listings_psgc
    ON property_listings (psgc_code);

-- Auto-update updated_at
CREATE OR REPLACE FUNCTION touch_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_listings_updated_at
    BEFORE UPDATE ON property_listings
    FOR EACH ROW EXECUTE FUNCTION touch_updated_at();


-- =============================================================
-- 3. OSM AMENITIES  (weekly full-replace from Geofabrik PBF)
-- =============================================================
CREATE TABLE IF NOT EXISTS osm_amenities (
    id              BIGINT       PRIMARY KEY,        -- OSM element ID
    osm_type        CHAR(1)      NOT NULL            -- N=node, W=way, R=relation
                    CHECK (osm_type IN ('N', 'W', 'R')),
    amenity_class   VARCHAR(50)  NOT NULL,           -- education | healthcare | commercial
                                                     -- transport | recreation | finance | food
    amenity_type    VARCHAR(100) NOT NULL,           -- school | hospital | mall | bus_stop ...
    name            VARCHAR(255),
    name_local      VARCHAR(255),                    -- name:tl (Tagalog)
    geom            GEOMETRY(POINT, 4326) NOT NULL,  -- centroid for ways/relations
    tags            JSONB,                           -- full OSM tag bag
    loaded_at       TIMESTAMPTZ  DEFAULT NOW()
);

-- Primary spatial index (KNN <-> operator uses this)
CREATE INDEX IF NOT EXISTS idx_amenities_geom
    ON osm_amenities USING GIST (geom);

-- Class + type filter index (used in LATERAL nearest queries)
CREATE INDEX IF NOT EXISTS idx_amenities_class_type
    ON osm_amenities (amenity_class, amenity_type);

-- Composite: geometry + type (fastest for filtered KNN)
CREATE INDEX IF NOT EXISTS idx_amenities_geom_class
    ON osm_amenities USING GIST (geom, amenity_class gist_ltree_ops)
    WHERE amenity_class IS NOT NULL;

-- Partial indexes per class (eliminates filter scan on large datasets)
CREATE INDEX IF NOT EXISTS idx_amenities_education
    ON osm_amenities USING GIST (geom) WHERE amenity_class = 'education';

CREATE INDEX IF NOT EXISTS idx_amenities_healthcare
    ON osm_amenities USING GIST (geom) WHERE amenity_class = 'healthcare';

CREATE INDEX IF NOT EXISTS idx_amenities_commercial
    ON osm_amenities USING GIST (geom) WHERE amenity_class = 'commercial';

CREATE INDEX IF NOT EXISTS idx_amenities_transport
    ON osm_amenities USING GIST (geom) WHERE amenity_class = 'transport';

CREATE INDEX IF NOT EXISTS idx_amenities_recreation
    ON osm_amenities USING GIST (geom) WHERE amenity_class = 'recreation';


-- =============================================================
-- 4. PROPERTY METRICS  (materialized view — refresh after ingest)
-- =============================================================
-- Nearest amenity per category via LATERAL KNN (<-> = index-assisted)
-- Density scores: count within radius bands (500m, 1km, 2km)
-- All distances in METERS via ::geography cast
-- =============================================================

CREATE MATERIALIZED VIEW IF NOT EXISTS property_metrics AS

WITH

-- ── Nearest: Education ────────────────────────────────────────
nearest_school AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'education'
          AND  amenity_type  = 'school'
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

nearest_university AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'education'
          AND  amenity_type  IN ('university', 'college')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

-- ── Nearest: Healthcare ───────────────────────────────────────
nearest_hospital AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'healthcare'
          AND  amenity_type  IN ('hospital', 'clinic')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

nearest_pharmacy AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'healthcare'
          AND  amenity_type  = 'pharmacy'
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

-- ── Nearest: Commercial ───────────────────────────────────────
nearest_mall AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'commercial'
          AND  amenity_type  IN ('mall', 'supermarket', 'department_store')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

nearest_market AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'commercial'
          AND  amenity_type  IN ('market', 'wet_market', 'palengke')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

-- ── Nearest: Transport ────────────────────────────────────────
nearest_bus_stop AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'transport'
          AND  amenity_type  IN ('bus_stop', 'bus_station', 'jeepney_stop')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

nearest_lrt_mrt AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'transport'
          AND  amenity_type  IN ('station', 'subway_entrance', 'train_station')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

-- ── Nearest: Recreation ───────────────────────────────────────
nearest_park AS (
    SELECT p.id AS property_id,
           a.name,
           ROUND(ST_Distance(p.geom::geography, a.geom::geography)::NUMERIC, 1) AS dist_m
    FROM   property_listings p
    CROSS JOIN LATERAL (
        SELECT name, geom
        FROM   osm_amenities
        WHERE  amenity_class = 'recreation'
          AND  amenity_type  IN ('park', 'playground', 'garden')
        ORDER BY p.geom <-> geom
        LIMIT 1
    ) a
),

-- ── Density Scores (amenity count within radius) ──────────────
density_500m AS (
    SELECT p.id AS property_id,
           COUNT(*) FILTER (WHERE a.amenity_class = 'education')   AS edu_500m,
           COUNT(*) FILTER (WHERE a.amenity_class = 'healthcare')  AS health_500m,
           COUNT(*) FILTER (WHERE a.amenity_class = 'commercial')  AS commercial_500m,
           COUNT(*) FILTER (WHERE a.amenity_class = 'transport')   AS transport_500m,
           COUNT(*) FILTER (WHERE a.amenity_class = 'recreation')  AS recreation_500m,
           COUNT(*)                                                 AS total_500m
    FROM   property_listings p
    LEFT JOIN osm_amenities a
           ON ST_DWithin(p.geom::geography, a.geom::geography, 500)
    GROUP BY p.id
),

density_1km AS (
    SELECT p.id AS property_id,
           COUNT(*) FILTER (WHERE a.amenity_class = 'education')   AS edu_1km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'healthcare')  AS health_1km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'commercial')  AS commercial_1km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'transport')   AS transport_1km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'recreation')  AS recreation_1km,
           COUNT(*)                                                 AS total_1km
    FROM   property_listings p
    LEFT JOIN osm_amenities a
           ON ST_DWithin(p.geom::geography, a.geom::geography, 1000)
    GROUP BY p.id
),

density_2km AS (
    SELECT p.id AS property_id,
           COUNT(*) FILTER (WHERE a.amenity_class = 'education')   AS edu_2km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'healthcare')  AS health_2km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'commercial')  AS commercial_2km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'transport')   AS transport_2km,
           COUNT(*) FILTER (WHERE a.amenity_class = 'recreation')  AS recreation_2km,
           COUNT(*)                                                 AS total_2km
    FROM   property_listings p
    LEFT JOIN osm_amenities a
           ON ST_DWithin(p.geom::geography, a.geom::geography, 2000)
    GROUP BY p.id
),

-- ── Composite Accessibility Score ─────────────────────────────
-- Score 0–100: weighted sum of proximity and density signals.
-- Adjust weights to reflect what buyers value in PH market.
accessibility_score AS (
    SELECT
        p.id AS property_id,

        -- Proximity sub-scores (closer = higher, capped at 100)
        -- 2000m max useful walk; score = (1 - dist/2000) * 100, floor 0
        GREATEST(0, ROUND((1.0 - LEAST(ns.dist_m, 2000) / 2000.0) * 100)) AS school_prox_score,
        GREATEST(0, ROUND((1.0 - LEAST(nh.dist_m, 2000) / 2000.0) * 100)) AS hospital_prox_score,
        GREATEST(0, ROUND((1.0 - LEAST(nm.dist_m, 3000) / 3000.0) * 100)) AS mall_prox_score,
        GREATEST(0, ROUND((1.0 - LEAST(nb.dist_m, 1000) / 1000.0) * 100)) AS bus_prox_score,
        GREATEST(0, ROUND((1.0 - LEAST(np.dist_m, 1500) / 1500.0) * 100)) AS park_prox_score,

        -- Density sub-score (more amenities nearby = higher, log-scaled)
        ROUND(LEAST(100, LN(1 + d1.total_1km) / LN(51) * 100))            AS density_score_1km

    FROM   property_listings p
    LEFT JOIN nearest_school    ns ON ns.property_id = p.id
    LEFT JOIN nearest_hospital  nh ON nh.property_id = p.id
    LEFT JOIN nearest_mall      nm ON nm.property_id = p.id
    LEFT JOIN nearest_bus_stop  nb ON nb.property_id = p.id
    LEFT JOIN nearest_park      np ON np.property_id = p.id
    LEFT JOIN density_1km       d1 ON d1.property_id = p.id
)

-- ── Final Assembly ────────────────────────────────────────────
SELECT
    p.id                                AS property_id,
    p.listing_id,
    p.geom,

    -- Administrative
    p.psgc_code,
    p.barangay_name,
    p.municipality,
    p.province,

    -- Nearest amenities
    ns.name                             AS nearest_school,
    ns.dist_m                           AS nearest_school_m,
    nu.name                             AS nearest_university,
    nu.dist_m                           AS nearest_university_m,
    nh.name                             AS nearest_hospital,
    nh.dist_m                           AS nearest_hospital_m,
    nph.name                            AS nearest_pharmacy,
    nph.dist_m                          AS nearest_pharmacy_m,
    nm.name                             AS nearest_mall,
    nm.dist_m                           AS nearest_mall_m,
    nmk.name                            AS nearest_market,
    nmk.dist_m                          AS nearest_market_m,
    nb.name                             AS nearest_bus_stop,
    nb.dist_m                           AS nearest_bus_stop_m,
    nlrt.name                           AS nearest_lrt_mrt,
    nlrt.dist_m                         AS nearest_lrt_mrt_m,
    npark.name                          AS nearest_park,
    npark.dist_m                        AS nearest_park_m,

    -- Density @ 500m
    d5.edu_500m,
    d5.health_500m,
    d5.commercial_500m,
    d5.transport_500m,
    d5.recreation_500m,
    d5.total_500m,

    -- Density @ 1km
    d1.edu_1km,
    d1.health_1km,
    d1.commercial_1km,
    d1.transport_1km,
    d1.recreation_1km,
    d1.total_1km,

    -- Density @ 2km
    d2.edu_2km,
    d2.health_2km,
    d2.commercial_2km,
    d2.transport_2km,
    d2.recreation_2km,
    d2.total_2km,

    -- Composite scores
    sc.school_prox_score,
    sc.hospital_prox_score,
    sc.mall_prox_score,
    sc.bus_prox_score,
    sc.park_prox_score,
    sc.density_score_1km,

    -- Overall accessibility score (weighted average)
    ROUND(
        sc.school_prox_score   * 0.20 +
        sc.hospital_prox_score * 0.20 +
        sc.mall_prox_score     * 0.15 +
        sc.bus_prox_score      * 0.25 +
        sc.park_prox_score     * 0.05 +
        sc.density_score_1km   * 0.15
    )                                   AS accessibility_score,

    NOW()                               AS computed_at

FROM   property_listings p
LEFT JOIN nearest_school     ns    ON ns.property_id    = p.id
LEFT JOIN nearest_university nu    ON nu.property_id    = p.id
LEFT JOIN nearest_hospital   nh    ON nh.property_id    = p.id
LEFT JOIN nearest_pharmacy   nph   ON nph.property_id   = p.id
LEFT JOIN nearest_mall       nm    ON nm.property_id    = p.id
LEFT JOIN nearest_market     nmk   ON nmk.property_id   = p.id
LEFT JOIN nearest_bus_stop   nb    ON nb.property_id    = p.id
LEFT JOIN nearest_lrt_mrt    nlrt  ON nlrt.property_id  = p.id
LEFT JOIN nearest_park       npark ON npark.property_id = p.id
LEFT JOIN density_500m       d5    ON d5.property_id    = p.id
LEFT JOIN density_1km        d1    ON d1.property_id    = p.id
LEFT JOIN density_2km        d2    ON d2.property_id    = p.id
LEFT JOIN accessibility_score sc   ON sc.property_id    = p.id

WITH DATA;

-- Index the materialized view for QGIS rendering
CREATE INDEX IF NOT EXISTS idx_metrics_geom
    ON property_metrics USING GIST (geom);

CREATE UNIQUE INDEX IF NOT EXISTS idx_metrics_property_id
    ON property_metrics (property_id);

CREATE INDEX IF NOT EXISTS idx_metrics_score
    ON property_metrics (accessibility_score DESC);

CREATE INDEX IF NOT EXISTS idx_metrics_province
    ON property_metrics (province, municipality);


-- =============================================================
-- 5. REFRESH HELPER
-- Called by the enrichment Lambda after Glue ingest completes
-- =============================================================
CREATE OR REPLACE PROCEDURE refresh_property_metrics()
LANGUAGE plpgsql AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY property_metrics;
    RAISE NOTICE 'property_metrics refreshed at %', NOW();
END;
$$;


-- =============================================================
-- 6. OSM AMENITY TYPE REFERENCE
-- Mapping table used by the Glue job to classify OSM tags
-- =============================================================
CREATE TABLE IF NOT EXISTS osm_amenity_map (
    osm_tag_key     VARCHAR(50)  NOT NULL,
    osm_tag_value   VARCHAR(100) NOT NULL,
    amenity_class   VARCHAR(50)  NOT NULL,
    amenity_type    VARCHAR(100) NOT NULL,
    PRIMARY KEY (osm_tag_key, osm_tag_value)
);

INSERT INTO osm_amenity_map (osm_tag_key, osm_tag_value, amenity_class, amenity_type) VALUES
-- Education
('amenity', 'school',             'education',  'school'),
('amenity', 'university',         'education',  'university'),
('amenity', 'college',            'education',  'college'),
('amenity', 'kindergarten',       'education',  'kindergarten'),
('amenity', 'library',            'education',  'library'),
-- Healthcare
('amenity', 'hospital',           'healthcare', 'hospital'),
('amenity', 'clinic',             'healthcare', 'clinic'),
('amenity', 'pharmacy',           'healthcare', 'pharmacy'),
('amenity', 'doctors',            'healthcare', 'clinic'),
('amenity', 'dentist',            'healthcare', 'clinic'),
-- Commercial
('shop',    'mall',               'commercial', 'mall'),
('shop',    'department_store',   'commercial', 'mall'),
('shop',    'supermarket',        'commercial', 'supermarket'),
('shop',    'convenience',        'commercial', 'convenience'),
('amenity', 'marketplace',        'commercial', 'market'),
-- Transport
('highway', 'bus_stop',           'transport',  'bus_stop'),
('amenity', 'bus_station',        'transport',  'bus_station'),
('railway', 'station',            'transport',  'station'),
('railway', 'subway_entrance',    'transport',  'station'),
-- Recreation
('leisure', 'park',               'recreation', 'park'),
('leisure', 'playground',         'recreation', 'playground'),
('leisure', 'sports_centre',      'recreation', 'sports_centre'),
('leisure', 'garden',             'recreation', 'park'),
-- Finance
('amenity', 'bank',               'finance',    'bank'),
('amenity', 'atm',                'finance',    'atm'),
-- Food
('amenity', 'restaurant',         'food',       'restaurant'),
('amenity', 'fast_food',          'food',       'fast_food'),
('amenity', 'cafe',               'food',       'cafe')
ON CONFLICT DO NOTHING;
