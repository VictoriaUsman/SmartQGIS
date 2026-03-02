-- =============================================================
-- QGIS-Optimised Views
-- Run once after schema.sql.
-- These are what QGIS layers point to — never the raw tables.
-- =============================================================


-- -------------------------------------------------------------
-- 1. v_properties_map
--    Point layer: one row per listing, all metrics flattened.
--    Drives the main property map + identify-tool popups.
-- -------------------------------------------------------------
CREATE OR REPLACE VIEW v_properties_map AS
SELECT
    pl.id,
    pl.listing_id,
    pl.title,
    pl.property_type,
    pl.listing_type,

    -- Price display
    pl.price,
    TO_CHAR(pl.price, 'FM₱999,999,999,999') AS price_display,
    pl.price_per_sqm,
    TO_CHAR(pl.price_per_sqm, 'FM₱999,999,999') AS price_per_sqm_display,

    pl.lot_area_sqm,
    pl.floor_area_sqm,
    pl.bedrooms,
    pl.bathrooms,
    pl.address_raw,

    -- Admin hierarchy
    pl.barangay_name,
    pl.municipality,
    pl.province,

    -- Nearest amenities (formatted)
    pm.nearest_school,
    ROUND(pm.nearest_school_m)              AS nearest_school_m,
    pm.nearest_hospital,
    ROUND(pm.nearest_hospital_m)            AS nearest_hospital_m,
    pm.nearest_mall,
    ROUND(pm.nearest_mall_m)                AS nearest_mall_m,
    pm.nearest_bus_stop,
    ROUND(pm.nearest_bus_stop_m)            AS nearest_bus_stop_m,
    pm.nearest_lrt_mrt,
    ROUND(pm.nearest_lrt_mrt_m)             AS nearest_lrt_mrt_m,
    pm.nearest_park,
    ROUND(pm.nearest_park_m)                AS nearest_park_m,
    pm.nearest_market,
    ROUND(pm.nearest_market_m)              AS nearest_market_m,

    -- Density counts
    pm.total_500m,
    pm.total_1km,
    pm.total_2km,
    pm.edu_1km,
    pm.health_1km,
    pm.commercial_1km,
    pm.transport_1km,

    -- Scores
    pm.accessibility_score,
    pm.school_prox_score,
    pm.hospital_prox_score,
    pm.mall_prox_score,
    pm.bus_prox_score,
    pm.density_score_1km,

    -- Score band for graduated legend (QGIS value map)
    CASE
        WHEN pm.accessibility_score >= 80 THEN 'Excellent (80–100)'
        WHEN pm.accessibility_score >= 60 THEN 'Good (60–79)'
        WHEN pm.accessibility_score >= 40 THEN 'Fair (40–59)'
        WHEN pm.accessibility_score >= 20 THEN 'Poor (20–39)'
        ELSE                                   'Very Poor (0–19)'
    END AS score_band,

    pm.computed_at,
    pl.source,
    pl.geom

FROM property_listings pl
LEFT JOIN property_metrics pm ON pm.property_id = pl.id;


-- -------------------------------------------------------------
-- 2. v_barangay_stats
--    Polygon layer: barangay boundaries enriched with
--    aggregated property and amenity statistics.
--    Drives choropleth maps.
-- -------------------------------------------------------------
CREATE OR REPLACE VIEW v_barangay_stats AS
SELECT
    b.id,
    b.psgc_code,
    b.barangay_name,
    b.municipality,
    b.city,
    b.province,
    b.region,
    b.area_sqkm,
    b.population,

    -- Property stats within this barangay
    COUNT(pl.id)                            AS listing_count,
    ROUND(AVG(pl.price)::NUMERIC, 0)        AS avg_price,
    ROUND(MIN(pl.price)::NUMERIC, 0)        AS min_price,
    ROUND(MAX(pl.price)::NUMERIC, 0)        AS max_price,
    ROUND(AVG(pl.price_per_sqm)::NUMERIC, 0) AS avg_price_per_sqm,
    ROUND(AVG(pm.accessibility_score))      AS avg_accessibility_score,

    -- Amenity density within barangay polygon
    (SELECT COUNT(*) FROM osm_amenities a WHERE ST_Within(a.geom, b.geom))
                                            AS total_amenities,
    (SELECT COUNT(*) FROM osm_amenities a
     WHERE ST_Within(a.geom, b.geom) AND a.amenity_class = 'education')
                                            AS edu_count,
    (SELECT COUNT(*) FROM osm_amenities a
     WHERE ST_Within(a.geom, b.geom) AND a.amenity_class = 'healthcare')
                                            AS health_count,
    (SELECT COUNT(*) FROM osm_amenities a
     WHERE ST_Within(a.geom, b.geom) AND a.amenity_class = 'transport')
                                            AS transport_count,

    -- Population density
    CASE WHEN b.area_sqkm > 0 AND b.population IS NOT NULL
         THEN ROUND((b.population / b.area_sqkm)::NUMERIC, 0)
         ELSE NULL
    END                                     AS pop_density_per_sqkm,

    b.geom

FROM barangay_boundaries b
LEFT JOIN property_listings pl ON pl.psgc_code = b.psgc_code
LEFT JOIN property_metrics  pm ON pm.property_id = pl.id
GROUP BY
    b.id, b.psgc_code, b.barangay_name, b.municipality,
    b.city, b.province, b.region, b.area_sqkm, b.population, b.geom;


-- -------------------------------------------------------------
-- 3. v_amenities_display
--    Point layer: OSM amenities with display-friendly labels
--    and icon hints for QGIS categorized renderer.
-- -------------------------------------------------------------
CREATE OR REPLACE VIEW v_amenities_display AS
SELECT
    id,
    osm_type,
    amenity_class,
    amenity_type,
    COALESCE(name_local, name, '(' || amenity_type || ')')  AS display_name,
    name,
    name_local,

    -- Icon category for QGIS SVG marker mapping
    CASE amenity_class
        WHEN 'education'  THEN 'education'
        WHEN 'healthcare' THEN 'health'
        WHEN 'commercial' THEN 'shopping'
        WHEN 'transport'  THEN 'transport'
        WHEN 'recreation' THEN 'leisure'
        WHEN 'finance'    THEN 'finance'
        WHEN 'food'       THEN 'food'
        ELSE 'other'
    END                                     AS icon_category,

    -- Colour hex for categorized renderer (paste into QGIS expressions)
    CASE amenity_class
        WHEN 'education'  THEN '#4E79A7'
        WHEN 'healthcare' THEN '#E15759'
        WHEN 'commercial' THEN '#F28E2B'
        WHEN 'transport'  THEN '#76B7B2'
        WHEN 'recreation' THEN '#59A14F'
        WHEN 'finance'    THEN '#EDC948'
        WHEN 'food'       THEN '#B07AA1'
        ELSE '#BAB0AC'
    END                                     AS marker_color,

    loaded_at,
    geom

FROM osm_amenities;


-- -------------------------------------------------------------
-- 4. v_property_score_card
--    Used by QGIS "Identify Features" popup HTML template.
--    Returns a single rich-text summary per listing.
-- -------------------------------------------------------------
CREATE OR REPLACE VIEW v_property_score_card AS
SELECT
    pl.id,
    pl.listing_id,
    pl.geom,

    -- HTML card rendered in QGIS tip / map tip
    '<b>' || COALESCE(pl.title, pl.listing_id) || '</b><br/>' ||
    COALESCE(pl.barangay_name || ', ', '') || COALESCE(pl.municipality, '') || '<br/>' ||
    '─────────────────<br/>' ||
    '<b>Price:</b> ' || COALESCE(TO_CHAR(pl.price, 'FM₱999,999,999,999'), 'N/A') || '<br/>' ||
    '<b>Score:</b> ' || COALESCE(pm.accessibility_score::TEXT, '–') || ' / 100<br/>' ||
    '─────────────────<br/>' ||
    '🏫 School: '    || COALESCE(pm.nearest_school    || ' (' || ROUND(pm.nearest_school_m)    || 'm)', '–') || '<br/>' ||
    '🏥 Hospital: '  || COALESCE(pm.nearest_hospital  || ' (' || ROUND(pm.nearest_hospital_m)  || 'm)', '–') || '<br/>' ||
    '🛍️ Mall: '      || COALESCE(pm.nearest_mall      || ' (' || ROUND(pm.nearest_mall_m)      || 'm)', '–') || '<br/>' ||
    '🚌 Bus: '       || COALESCE(pm.nearest_bus_stop  || ' (' || ROUND(pm.nearest_bus_stop_m)  || 'm)', '–') || '<br/>' ||
    '🚉 LRT/MRT: '   || COALESCE(pm.nearest_lrt_mrt   || ' (' || ROUND(pm.nearest_lrt_mrt_m)   || 'm)', '–') || '<br/>' ||
    '─────────────────<br/>' ||
    'Amenities within 1km: ' || COALESCE(pm.total_1km::TEXT, '–')
                                                    AS map_tip_html

FROM property_listings pl
LEFT JOIN property_metrics pm ON pm.property_id = pl.id;
