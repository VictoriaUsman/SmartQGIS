"""
QGIS Python Console Setup Script
=================================
Paste into: Plugins → Python Console → Show Editor → Run

What it does:
  1. Creates a PostGIS connection using pg_service.conf (no plain-text creds)
  2. Adds all four layers from the QGIS views
  3. Applies graduated / categorized styling
  4. Groups layers and sets draw order
  5. Zooms to the Philippines extent

Requirements:
  - pg_service.conf in place (see pg_service.conf template)
  - schema.sql and qgis_views.sql already run on RDS
  - QGIS 3.16+
"""

from qgis.core import (
    QgsProject,
    QgsDataSourceUri,
    QgsVectorLayer,
    QgsLayerTreeGroup,
    QgsGraduatedSymbolRenderer,
    QgsCategorizedSymbolRenderer,
    QgsRendererCategory,
    QgsRendererRange,
    QgsSymbol,
    QgsFillSymbol,
    QgsMarkerSymbol,
    QgsSimpleMarkerSymbolLayer,
    QgsWkbTypes,
    QgsRectangle,
    QgsCoordinateReferenceSystem,
)
from qgis.utils import iface
from PyQt5.QtGui import QColor

# ── Config ────────────────────────────────────────────────────
PG_SERVICE   = "property-intel"   # must match [service] in pg_service.conf
SCHEMA       = "public"
PROJECT_CRS  = "EPSG:4326"

# Philippines bounding box (WGS84)
PH_EXTENT = QgsRectangle(116.87, 4.59, 126.60, 21.12)


# ── Helper: build PostGIS URI via pg_service ──────────────────
def make_uri(table: str, geom_col: str = "geom", key_col: str = "id",
             where: str = "") -> QgsDataSourceUri:
    uri = QgsDataSourceUri()
    uri.setConnection(
        "",           # host  — empty: taken from pg_service
        "",           # port
        "",           # dbname
        "",           # user
        "",           # password
        QgsDataSourceUri.SslRequire,
    )
    uri.setParam("service", PG_SERVICE)
    uri.setDataSource(SCHEMA, table, geom_col, where, key_col)
    uri.setParam("srid", "4326")
    uri.setParam("type", "POINT" if "amenity" in table or "propert" in table else "MULTIPOLYGON")
    uri.setParam("checkPrimaryKeyUnicity", "0")
    return uri


def add_layer(table: str, display_name: str, geom_col: str = "geom",
              key_col: str = "id", where: str = "") -> QgsVectorLayer:
    uri   = make_uri(table, geom_col, key_col, where)
    layer = QgsVectorLayer(uri.uri(False), display_name, "postgres")
    if not layer.isValid():
        raise RuntimeError(f"Failed to load layer '{display_name}' from view '{table}'")
    return layer


# ── Styling helpers ───────────────────────────────────────────

def style_graduated(layer: QgsVectorLayer, field: str,
                    ranges: list[tuple]) -> None:
    """
    ranges: [(low, high, label, hex_color), ...]
    """
    renderer_ranges = []
    for low, high, label, color in ranges:
        sym = QgsSymbol.defaultSymbol(layer.geometryType())
        sym.setColor(QColor(color))
        sym.setOpacity(0.85)
        renderer_ranges.append(QgsRendererRange(low, high, sym, label))

    renderer = QgsGraduatedSymbolRenderer(field, renderer_ranges)
    layer.setRenderer(renderer)
    layer.triggerRepaint()


def style_categorized(layer: QgsVectorLayer, field: str,
                      categories: list[tuple]) -> None:
    """
    categories: [(value, label, hex_color, size_mm), ...]
    """
    cat_list = []
    for value, label, color, size in categories:
        sym = QgsMarkerSymbol.createSimple({
            "color":       color,
            "size":        str(size),
            "outline_color": "#ffffff",
            "outline_width": "0.2",
        })
        cat_list.append(QgsRendererCategory(value, sym, label))

    renderer = QgsCategorizedSymbolRenderer(field, cat_list)
    layer.setRenderer(renderer)
    layer.triggerRepaint()


def style_barangay_choropleth(layer: QgsVectorLayer) -> None:
    """Choropleth on avg_accessibility_score."""
    style_graduated(
        layer,
        "avg_accessibility_score",
        [
            (0,  20,  "Very Poor (0–19)",    "#d73027"),
            (20, 40,  "Poor (20–39)",        "#fc8d59"),
            (40, 60,  "Fair (40–59)",        "#fee08b"),
            (60, 80,  "Good (60–79)",        "#91cf60"),
            (80, 100, "Excellent (80–100)",  "#1a9850"),
        ],
    )
    # Semi-transparent fill
    layer.renderer().symbols(QgsRenderContext())[0].setOpacity(0.55)


# ── Map tip (popup on hover) ──────────────────────────────────

def set_map_tip(layer: QgsVectorLayer, expression: str) -> None:
    layer.setMapTipTemplate(expression)
    QgsProject.instance().setFlag(QgsProject.Flag.EvaluateDefaultValues)


# ── Main setup ────────────────────────────────────────────────

def setup_project() -> None:
    project = QgsProject.instance()
    root    = project.layerTreeRoot()

    # Set project CRS
    project.setCrs(QgsCoordinateReferenceSystem(PROJECT_CRS))

    # ── Create layer group ────────────────────────────────────
    group: QgsLayerTreeGroup = root.insertGroup(0, "Property Location Intelligence")

    # ── 1. Barangay choropleth (bottom — drawn first) ─────────
    lyr_barangay = add_layer(
        "v_barangay_stats",
        "Barangay Boundaries",
        geom_col="geom",
        key_col="id",
    )
    style_graduated(
        lyr_barangay,
        "avg_accessibility_score",
        [
            (0,  20,  "Very Poor",   "#d73027"),
            (20, 40,  "Poor",        "#fc8d59"),
            (40, 60,  "Fair",        "#fee090"),
            (60, 80,  "Good",        "#91cf60"),
            (80, 100, "Excellent",   "#1a9850"),
        ],
    )
    set_map_tip(
        lyr_barangay,
        "[% \"barangay_name\" %], [% \"municipality\" %]<br/>"
        "Listings: [% \"listing_count\" %]<br/>"
        "Avg score: [% \"avg_accessibility_score\" %]<br/>"
        "Amenities in barangay: [% \"total_amenities\" %]",
    )
    project.addMapLayer(lyr_barangay, False)
    group.addLayer(lyr_barangay)

    # ── 2. OSM Amenities (categorized by class) ───────────────
    lyr_amenities = add_layer(
        "v_amenities_display",
        "OSM Amenities",
        geom_col="geom",
        key_col="id",
    )
    style_categorized(
        lyr_amenities,
        "amenity_class",
        [
            ("education",  "Education",  "#4E79A7", 2.0),
            ("healthcare", "Healthcare", "#E15759", 2.0),
            ("commercial", "Commercial", "#F28E2B", 2.0),
            ("transport",  "Transport",  "#76B7B2", 1.8),
            ("recreation", "Recreation", "#59A14F", 2.0),
            ("finance",    "Finance",    "#EDC948", 1.8),
            ("food",       "Food & Drink","#B07AA1", 1.8),
        ],
    )
    set_map_tip(
        lyr_amenities,
        "[% \"display_name\" %]<br/>[% \"amenity_type\" %]",
    )
    project.addMapLayer(lyr_amenities, False)
    group.addLayer(lyr_amenities)

    # ── 3. Property Metrics — graduated on accessibility score ─
    lyr_metrics = add_layer(
        "v_properties_map",
        "Properties (Scored)",
        geom_col="geom",
        key_col="id",
    )
    style_graduated(
        lyr_metrics,
        "accessibility_score",
        [
            (0,  20,  "Very Poor (0–19)",   "#d73027"),
            (20, 40,  "Poor (20–39)",       "#fc8d59"),
            (40, 60,  "Fair (40–59)",       "#fee090"),
            (60, 80,  "Good (60–79)",       "#91cf60"),
            (80, 100, "Excellent (80–100)", "#1a9850"),
        ],
    )
    set_map_tip(
        lyr_metrics,
        "[% \"map_tip_html\" %]",  # uses v_property_score_card HTML
    )
    # Make markers larger so they're visible over amenity layer
    for sym in lyr_metrics.renderer().symbols(QgsRenderContext()):
        sym.setSize(5.0)
        sym.setOpacity(1.0)

    project.addMapLayer(lyr_metrics, False)
    group.addLayer(lyr_metrics)

    # ── 4. Score card layer (for identify tool detail) ────────
    lyr_scorecard = add_layer(
        "v_property_score_card",
        "Property Score Cards",
        geom_col="geom",
        key_col="id",
    )
    # Invisible layer — only for Identify tool HTML popup
    lyr_scorecard.setOpacity(0)
    set_map_tip(lyr_scorecard, "[% \"map_tip_html\" %]")
    project.addMapLayer(lyr_scorecard, False)
    group.addLayer(lyr_scorecard)

    # ── Zoom to Philippines ───────────────────────────────────
    canvas = iface.mapCanvas()
    canvas.setExtent(PH_EXTENT)
    canvas.refresh()

    print("=" * 50)
    print("Property Location Intelligence layers loaded.")
    print(f"  Barangay boundaries : {lyr_barangay.featureCount()} features")
    print(f"  OSM amenities       : {lyr_amenities.featureCount()} features")
    print(f"  Properties scored   : {lyr_metrics.featureCount()} features")
    print("=" * 50)


# ── Run ───────────────────────────────────────────────────────
setup_project()
