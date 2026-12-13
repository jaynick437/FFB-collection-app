// =============================================================================
// MAPSPACE — LAYER STACK
// =============================================================================
//
// LayerStack is the single authoritative layer registry.
// Conceptually equivalent to the combination of QgsProject.layerStore() and
// QgsLayerTree in QGIS.
//
// KEY DESIGN RULES:
//   • Source geometry is stored in SOURCE CRS — never pre-transformed.
//   • Changing the map extent does NOT touch layers.
//   • Changing the destination CRS clears only the transform cache (in
//     CoordinateTransform), not the layer data.
//   • Layers are identified by a stable string id.
//   • z-index ordering is the canonical render order (low → high = back → front).
//
// RING STRUCTURE:
//   GeoJSON Polygon: coordinates[0] = outer ring, coordinates[1..n] = holes.
//   GeoJSON MultiPolygon: list of Polygon coordinate arrays.
//
//   FeatureGeometry stores a List<PolygonPart> where each PolygonPart holds
//   exactly one outer ring and zero or more hole rings, matching GeoJSON semantics
//   and QgsPolygon / QgsMultiPolygon structure.
//
//   This preserves the outer/hole distinction through the entire pipeline so
//   the renderer can call fmap.Polygon(points: outer, holePointsList: holes)
//   instead of rendering holes as filled polygons on top of the outer fill.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import 'map_settings.dart';

// =============================================================================
// Style types
// =============================================================================

/// Visual style for a vector layer.
/// Equivalent to QgsSimpleFillSymbolLayer / QgsSimpleLineSymbolLayer.
///
/// [strokeDashArray] mirrors the SVG/CSS stroke-dasharray convention:
///   null or empty  → solid line (default)
///   [dash, gap]    → repeating dash–gap pattern in logical pixels
///   e.g. [6, 4]   → 6 px dash, 4 px gap  (road symbology)
class LayerStyle {
  final Color fillColor;
  final Color strokeColor;
  final double strokeWidth;

  /// Dash–gap pattern for line/stroke rendering.  Null = solid.
  final List<double>? strokeDashArray;

  const LayerStyle({
    this.fillColor = Colors.transparent,
    this.strokeColor = Colors.black,
    this.strokeWidth = 1.0,
    this.strokeDashArray,
  });

  LayerStyle copyWith({
    Color? fillColor,
    Color? strokeColor,
    double? strokeWidth,
    List<double>? strokeDashArray,
  }) =>
      LayerStyle(
        fillColor: fillColor ?? this.fillColor,
        strokeColor: strokeColor ?? this.strokeColor,
        strokeWidth: strokeWidth ?? this.strokeWidth,
        strokeDashArray: strokeDashArray ?? this.strokeDashArray,
      );
}

// =============================================================================
// Label configuration
// =============================================================================

/// Per-layer label rendering configuration.
/// Equivalent to QgsVectorLayerSimpleLabeling settings.
class LayerLabelConfig {
  /// GeoJSON property key whose value is used as the label text.
  final String? field;
  final double minimumZoom;
  final double? maximumZoom;
  final int priority;
  final Color textColor;
  final double fontSize;
  final FontWeight fontWeight;
  final String fontFamily;

  const LayerLabelConfig({
    this.field,
    this.minimumZoom = 12.0,
    this.maximumZoom,
    this.priority = 1,
    this.textColor = Colors.black,
    this.fontSize = 5.5,
    this.fontWeight = FontWeight.w600,
    this.fontFamily = 'Times New Roman',
  });
}

// =============================================================================
// Polygon part — single polygon component with outer ring + optional holes
// =============================================================================

/// One polygon component: an outer boundary ring plus zero or more hole rings.
///
/// Equivalent to QgsPolygon (one exterior ring + interior rings).
/// For a MultiPolygon feature each part is a separate [PolygonPart].
///
/// All coordinates are in SOURCE CRS.
class PolygonPart {
  /// The outer boundary ring (counter-clockwise in GeoJSON, clockwise on screen).
  final List<LatLng> outerRing;

  /// Hole rings (clockwise in GeoJSON).  May be empty.
  final List<List<LatLng>> holes;

  const PolygonPart({required this.outerRing, this.holes = const []});

  bool get isEmpty => outerRing.length < 3;

  /// Axis-aligned bounding box of the outer ring.
  MapExtent? get bounds {
    if (outerRing.isEmpty) return null;
    double minLat = outerRing.first.latitude;
    double maxLat = outerRing.first.latitude;
    double minLng = outerRing.first.longitude;
    double maxLng = outerRing.first.longitude;
    for (final p in outerRing) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }
    return MapExtent(xmin: minLng, ymin: minLat, xmax: maxLng, ymax: maxLat);
  }

  /// Shoelace area of the outer ring (in degree² units).
  double get area => _ringArea(outerRing).abs();
}

// =============================================================================
// Feature geometry
// =============================================================================

enum FeatureGeometryType { polygon, line, point }

/// Raw feature geometry stored in SOURCE CRS coordinates.
/// Never transformed here — CoordinateTransform handles that at render time.
/// Equivalent to QgsGeometry.
///
/// For polygon features, [parts] is the authoritative geometry.
/// For backward-compatibility, [rings] returns a flat list of all rings
/// (outer + holes) from all parts — used only where ring-level access is
/// needed without hole awareness.
class FeatureGeometry {
  final FeatureGeometryType type;

  /// For polygon features: one entry per polygon part (outer ring + holes).
  /// For line/point features: one PolygonPart per coordinate sequence,
  /// with only outerRing populated and holes empty.
  final List<PolygonPart> parts;

  const FeatureGeometry({required this.type, required this.parts});

  bool get isEmpty {
    if (parts.isEmpty) return true;
    return switch (type) {
      FeatureGeometryType.polygon => parts.every((part) => part.isEmpty),
      FeatureGeometryType.line =>
        parts.every((part) => part.outerRing.length < 2),
      FeatureGeometryType.point =>
        parts.every((part) => part.outerRing.isEmpty),
    };
  }

  /// Flat list of all rings across all parts (outer rings + holes).
  /// For backward compatibility only — prefer [parts] for rendering.
  List<List<LatLng>> get rings {
    final out = <List<LatLng>>[];
    for (final part in parts) {
      out.add(part.outerRing);
      out.addAll(part.holes);
    }
    return List.unmodifiable(out);
  }

  /// All outer rings across all parts (no holes).
  List<List<LatLng>> get outerRings =>
      List.unmodifiable(parts.map((p) => p.outerRing));

  /// Bounding box in source CRS coordinates, derived from outer rings.
  MapExtent? get bounds {
    MapExtent? result;
    for (final part in parts) {
      final b = part.bounds;
      if (b == null) continue;
      result = result == null ? b : result.union(b);
    }
    return result;
  }
}

// =============================================================================
// Vector feature
// =============================================================================

/// A single map feature with id, geometry, properties, and label anchor.
/// Equivalent to QgsFeature.
class VectorFeature {
  final String id;
  final String name; // resolved label text
  final FeatureGeometry geometry; // SOURCE CRS
  final Map<String, dynamic> properties;

  /// Label anchor in SOURCE CRS — computed once (pole-of-inaccessibility on
  /// the dominant outer ring, verified to be inside the polygon).
  /// Null until first accessed.
  LatLng? _labelAnchorSource;

  VectorFeature({
    required this.id,
    required this.name,
    required this.geometry,
    required this.properties,
    this._labelAnchorSource,
  });

  LatLng get labelAnchorSource {
    _labelAnchorSource ??= _computeAnchor();
    return _labelAnchorSource!;
  }

  /// Compute the label anchor using pole-of-inaccessibility on the dominant
  /// outer ring, with an interior-point fallback.
  ///
  /// Uses ONLY outer rings — never hole rings — matching QgsPalLabeling
  /// point-on-surface behaviour.
  LatLng _computeAnchor() {
    if (geometry.isEmpty) return const LatLng(0, 0);

    // Select the dominant polygon part: the one with the largest outer ring area.
    PolygonPart? dominant;
    double bestArea = -1;
    for (final part in geometry.parts) {
      if (part.isEmpty) continue;
      final a = part.area;
      if (a > bestArea) {
        bestArea = a;
        dominant = part;
      }
    }
    if (dominant == null) return const LatLng(0, 0);

    final outer = dominant.outerRing;
    if (outer.length < 3) return outer.first;

    // Compute pole of inaccessibility on the outer ring.
    final pole = _poleOfInaccessibility(outer);

    // Verify the pole is inside the outer ring (important for concave polygons).
    if (_pointInRing(pole, outer)) return pole;

    // Fallback: walk candidate points along the ring midpoints toward the
    // centroid until we find one inside.
    return _interiorFallback(outer);
  }

  // ── Geometry helpers ──────────────────────────────────────────────────────

  static bool _pointInRing(LatLng pt, List<LatLng> ring) {
    if (ring.length < 3) return false;
    bool inside = false;
    for (var i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final xi = ring[i].longitude, yi = ring[i].latitude;
      final xj = ring[j].longitude, yj = ring[j].latitude;
      if (((yi > pt.latitude) != (yj > pt.latitude)) &&
          (pt.longitude <
              (xj - xi) * (pt.latitude - yi) / (yj - yi + 1e-15) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  static double _distToBoundary(LatLng pt, List<LatLng> ring) {
    double minD = double.infinity;
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i], b = ring[(i + 1) % ring.length];
      final dx = b.longitude - a.longitude;
      final dy = b.latitude - a.latitude;
      final len2 = dx * dx + dy * dy;
      double t = len2 > 0
          ? ((pt.longitude - a.longitude) * dx +
                  (pt.latitude - a.latitude) * dy) /
              len2
          : 0.0;
      t = t.clamp(0.0, 1.0);
      final cx = a.longitude + t * dx;
      final cy = a.latitude + t * dy;
      final ddx = pt.longitude - cx;
      final ddy = pt.latitude - cy;
      final d = math.sqrt(ddx * ddx + ddy * ddy);
      if (d < minD) minD = d;
    }
    return minD;
  }

  /// Pole of inaccessibility via iterative grid refinement.
  /// Equivalent to QGIS QgsInternalGeometryEngine::poleOfInaccessibility().
  static LatLng _poleOfInaccessibility(List<LatLng> ring) {
    if (ring.length < 3) {
      return ring.isEmpty ? const LatLng(0, 0) : ring.first;
    }

    double minLat = ring.first.latitude, maxLat = ring.first.latitude;
    double minLng = ring.first.longitude, maxLng = ring.first.longitude;
    for (final p in ring) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }

    // Start with the bbox centroid.
    LatLng best = LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2);
    double bestDist = _distToBoundary(best, ring);

    // Coarse grid pass.
    const grid = 24;
    for (var gy = 0; gy <= grid; gy++) {
      for (var gx = 0; gx <= grid; gx++) {
        final lat = minLat + (maxLat - minLat) * gy / grid;
        final lng = minLng + (maxLng - minLng) * gx / grid;
        final c = LatLng(lat, lng);
        if (!_pointInRing(c, ring)) continue;
        final d = _distToBoundary(c, ring);
        if (d > bestDist) {
          bestDist = d;
          best = c;
        }
      }
    }

    // Iterative refinement — halve the step size each iteration.
    double step = ((maxLat - minLat) + (maxLng - minLng)) / 2 / (grid * 2);
    for (var iter = 0; iter < 32; iter++) {
      bool improved = false;
      for (var dy = -2; dy <= 2; dy++) {
        for (var dx = -2; dx <= 2; dx++) {
          if (dx == 0 && dy == 0) continue;
          final c = LatLng(
            best.latitude + dy * step,
            best.longitude + dx * step,
          );
          if (!_pointInRing(c, ring)) continue;
          final d = _distToBoundary(c, ring);
          if (d > bestDist + 1e-15) {
            bestDist = d;
            best = c;
            improved = true;
          }
        }
      }
      step *= 0.5;
      if (!improved) break;
    }
    return best;
  }

  /// Interior fallback: walk edge midpoints toward the centroid.
  static LatLng _interiorFallback(List<LatLng> ring) {
    if (ring.isEmpty) return const LatLng(0, 0);

    // Vertex-mean centroid.
    double sLat = 0, sLng = 0;
    for (final p in ring) {
      sLat += p.latitude;
      sLng += p.longitude;
    }
    final centroid = LatLng(sLat / ring.length, sLng / ring.length);
    if (_pointInRing(centroid, ring)) return centroid;

    // Try midpoints of each edge, nudged toward centroid.
    for (var i = 0; i < ring.length; i++) {
      final a = ring[i];
      final b = ring[(i + 1) % ring.length];
      for (var f = 2; f <= 20; f += 2) {
        final mid = LatLng(
          a.latitude + (b.latitude - a.latitude) / f,
          a.longitude + (b.longitude - a.longitude) / f,
        );
        final towards = LatLng(
          mid.latitude + (centroid.latitude - mid.latitude) * 0.05,
          mid.longitude + (centroid.longitude - mid.longitude) * 0.05,
        );
        if (_pointInRing(towards, ring)) return towards;
      }
    }
    return ring.first;
  }
}

// ── Shoelace area helper (module-level, used by PolygonPart) ─────────────────

double _ringArea(List<LatLng> ring) {
  double area = 0;
  for (var i = 0; i < ring.length; i++) {
    final j = (i + 1) % ring.length;
    area += ring[i].longitude * ring[j].latitude;
    area -= ring[j].longitude * ring[i].latitude;
  }
  return area / 2;
}

// =============================================================================
// Map layer types
// =============================================================================

enum LayerType { vector, basemap }

/// Abstract base for all layer types.
/// Equivalent to QgsMapLayer.
abstract class MapLayer {
  final String id;
  final String name;
  final int zIndex;
  final bool visible;

  const MapLayer({
    required this.id,
    required this.name,
    required this.zIndex,
    this.visible = true,
  });

  LayerType get type;

  MapLayer copyWithVisibility(bool visible);
  MapLayer copyWithZIndex(int zIndex);
}

/// A vector layer containing GeoJSON-sourced polygon/line/point features.
/// Equivalent to QgsVectorLayer.
class VectorMapLayer extends MapLayer {
  final CrsDefinition sourceCrs;
  final FeatureGeometryType geometryType;
  final List<VectorFeature> features; // SOURCE CRS — never transformed here
  final LayerStyle style;
  final LayerLabelConfig labelConfig;

  const VectorMapLayer({
    required super.id,
    required super.name,
    required this.sourceCrs,
    required this.geometryType,
    required this.features,
    required super.zIndex,
    super.visible = true,
    this.style = const LayerStyle(),
    this.labelConfig = const LayerLabelConfig(),
  });

  @override
  LayerType get type => LayerType.vector;

  @override
  VectorMapLayer copyWithVisibility(bool visible) => VectorMapLayer(
        id: id,
        name: name,
        sourceCrs: sourceCrs,
        geometryType: geometryType,
        features: features,
        zIndex: zIndex,
        visible: visible,
        style: style,
        labelConfig: labelConfig,
      );

  @override
  VectorMapLayer copyWithZIndex(int zIndex) => VectorMapLayer(
        id: id,
        name: name,
        sourceCrs: sourceCrs,
        geometryType: geometryType,
        features: features,
        zIndex: zIndex,
        visible: visible,
        style: style,
        labelConfig: labelConfig,
      );

  VectorMapLayer copyWithStyle(LayerStyle style) => VectorMapLayer(
        id: id,
        name: name,
        sourceCrs: sourceCrs,
        geometryType: geometryType,
        features: features,
        zIndex: zIndex,
        visible: visible,
        style: style,
        labelConfig: labelConfig,
      );

  VectorMapLayer copyWithLabelConfig(LayerLabelConfig config) => VectorMapLayer(
        id: id,
        name: name,
        sourceCrs: sourceCrs,
        geometryType: geometryType,
        features: features,
        zIndex: zIndex,
        visible: visible,
        style: style,
        labelConfig: config,
      );

  /// Bounding box in SOURCE CRS (outer rings only).
  MapExtent? get extent {
    MapExtent? result;
    for (final f in features) {
      final b = f.geometry.bounds;
      if (b == null) continue;
      result = result == null ? b : result.union(b);
    }
    return result;
  }

  /// Find a feature by its id.
  VectorFeature? featureById(String featureId) {
    for (final f in features) {
      if (f.id == featureId) return f;
    }
    return null;
  }
}

// =============================================================================
// LayerStack
// =============================================================================

/// Single authoritative registry for all map layers.
///
/// Equivalent to QgsProject.layerStore() + QgsLayerTree.
/// Notifies listeners when layers are added, removed, reordered, or mutated.
class LayerStack extends ChangeNotifier {
  final List<MapLayer> _layers = [];

  // ── Read ──────────────────────────────────────────────────────────────────

  List<MapLayer> get layers => List.unmodifiable(_layers);

  /// Layers sorted bottom-first (lowest z-index first).
  List<MapLayer> get orderedLayers {
    final sorted = List<MapLayer>.from(_layers)
      ..sort((a, b) => a.zIndex.compareTo(b.zIndex));
    return List.unmodifiable(sorted);
  }

  List<MapLayer> get visibleLayers =>
      orderedLayers.where((l) => l.visible).toList(growable: false);

  MapLayer? findById(String id) {
    for (final l in _layers) {
      if (l.id == id) return l;
    }
    return null;
  }

  VectorMapLayer? vectorLayerById(String id) {
    final l = findById(id);
    return l is VectorMapLayer ? l : null;
  }

  // ── Write ─────────────────────────────────────────────────────────────────

  /// Add or replace a layer (replace when the same id already exists).
  void addLayer(MapLayer layer) {
    final idx = _layers.indexWhere((l) => l.id == layer.id);
    if (idx >= 0) {
      _layers[idx] = layer;
    } else {
      _layers.add(layer);
    }
    notifyListeners();
  }

  void removeLayer(String layerId) {
    final before = _layers.length;
    _layers.removeWhere((l) => l.id == layerId);
    if (_layers.length != before) notifyListeners();
  }

  void setVisibility(String layerId, bool visible) {
    final idx = _layers.indexWhere((l) => l.id == layerId);
    if (idx < 0) return;
    if (_layers[idx].visible == visible) return;
    _layers[idx] = _layers[idx].copyWithVisibility(visible);
    notifyListeners();
  }

  void setOrder(List<String> orderedIds) {
    final byId = {for (final l in _layers) l.id: l};
    final newList = <MapLayer>[];
    for (var i = 0; i < orderedIds.length; i++) {
      final l = byId[orderedIds[i]];
      if (l != null) newList.add(l.copyWithZIndex(i));
    }
    // Append any layers not in the provided list with a high z-index.
    for (final l in _layers) {
      if (!newList.any((n) => n.id == l.id)) {
        newList.add(l.copyWithZIndex(newList.length));
      }
    }
    _layers
      ..clear()
      ..addAll(newList);
    notifyListeners();
  }

  void updateLayer(String layerId, MapLayer Function(MapLayer) update) {
    final idx = _layers.indexWhere((l) => l.id == layerId);
    if (idx < 0) return;
    _layers[idx] = update(_layers[idx]);
    notifyListeners();
  }

  // ── Extent helpers ────────────────────────────────────────────────────────

  /// Combined extent of a single vector layer (in its source CRS).
  MapExtent? extentOfLayer(String layerId) {
    final l = vectorLayerById(layerId);
    return l?.extent;
  }

  /// Combined extent of all visible vector layers.
  /// Since all current layers use EPSG:4326, direct bbox merging is safe.
  MapExtent? fullExtent() {
    MapExtent? result;
    for (final l in visibleLayers) {
      if (l is! VectorMapLayer) continue;
      final e = l.extent;
      if (e == null) continue;
      result = result == null ? e : result.union(e);
    }
    return result;
  }

  @override
  void dispose() {
    _layers.clear();
    super.dispose();
  }
}
